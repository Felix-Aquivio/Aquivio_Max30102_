// ============================================================================
// AGC(LED 電流自動調整,0.0.0.12)
// ============================================================================
// 模擬晶片 [_Chip]:兩路 DC 與各自的 LED 暫存器成正比(線性是假設,實機待驗證),
// 疊上 70 bpm 的脈搏。核心交出的 ledWrites 套用回模擬晶片 → 閉迴路。
// 0x24 時 IR 30%、RED 20% 滿刻度(都在目標帶 50~60% 之下,AGC 一定要調)。
// 時鐘:每餵一批 10 筆前進 100ms(= 100 Hz 準時到達)。
// ============================================================================

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/fixed30/k2_core_fixed30.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/k2_agc.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/k2_cmd_queue.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/k2_config.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/k2_protocol.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/k2_setting_limits.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/realtime/k2_core.dart';
import 'package:flutter_firmware_tester_unified/main_mode/max30102_K2/ui/k2_serial_adapter.dart';
import 'package:flutter_firmware_tester_unified/shared/services/serial_port_manager.dart';

import '../bin/max30102_server.dart';

int _now = 0;
int _clock() => _now;

const int _fs = Max30102Agc.fullScale;

/// 模擬晶片。[irResponds] / [redResponds] = false → 那一路的寫入不生效(模擬「調不動」)。
class _Chip {
  _Chip(
    this.cfg, {
    this.irResponds = true,
    this.redResponds = true,
  });

  final Max30102Config cfg;

  /// 0x24 時兩路的 DC(佔滿刻度 %)。
  static const double irPctAtBase = 30;
  static const double redPctAtBase = 20;
  bool irResponds;
  bool redResponds;
  bool finger = true;

  /// 沒手指時 IR 的讀數(0x24 下);隨電流等比放大(外殼反光的假設)。
  double noFingerAtBase = 9000;

  final Map<int, int> reg = {
    Max30102Protocol.kRegLedRed: Max30102Protocol.kLedBaseline,
    Max30102Protocol.kRegLedIr: Max30102Protocol.kLedBaseline,
  };
  double _phase = 0;

  int get regIr => Max30102Agc.regForIr(cfg);
  int get regRed => Max30102Agc.regForRed(cfg);
  double irPct() => irPctAtBase * reg[regIr]! / Max30102Protocol.kLedBaseline;
  double redPct() =>
      redPctAtBase * reg[regRed]! / Max30102Protocol.kLedBaseline;

  ({List<int> red, List<int> ir}) next(int n) {
    final red = <int>[], ir = <int>[];
    for (var k = 0; k < n; k++) {
      _phase += 2 * math.pi * (70 / 60) / 100;
      final s = math.sin(_phase);
      if (finger) {
        ir.add(math.min(_fs, (irPct() / 100 * _fs * (1 + 0.01 * s)).round()));
        red.add(
            math.min(_fs, (redPct() / 100 * _fs * (1 + 0.006 * s)).round()));
      } else {
        ir.add((noFingerAtBase * reg[regIr]! / Max30102Protocol.kLedBaseline)
            .round());
        red.add((noFingerAtBase *
                0.8 *
                reg[regRed]! /
                Max30102Protocol.kLedBaseline)
            .round());
      }
    }
    return (red: red, ir: ir);
  }

  void apply(List<K2LedWrite> writes) {
    for (final w in writes) {
      if (w.reg == regIr && !irResponds) continue;
      if (w.reg == regRed && !redResponds) continue;
      reg[w.reg] = w.value;
    }
  }
}

/// 一批固定讀數(佔滿刻度 %)。
List<int> _lvl(double pct) => List.filled(10, (pct / 100 * _fs).round());

/// 組 QUERY_FIFO 回應封包(擴充板 0x31),槽位依預設通道指標排(同 k2_fixed30_test)。
List<int> _packetOf(List<int> red, List<int> ir) {
  const swapped =
      Max30102Config.channelModeDefault == Max30102Config.channelModeSwapped;
  final b = <int>[0x40, 0x71, 0x31, 0x09, 0x00, red.length * 6];
  for (int i = 0; i < red.length; i++) {
    final (s1, s2) = swapped ? (ir[i], red[i]) : (red[i], ir[i]);
    b.addAll([s1 & 0xFF, (s1 >> 8) & 0xFF, (s1 >> 16) & 0xFF]);
    b.addAll([s2 & 0xFF, (s2 >> 8) & 0xFF, (s2 >> 16) & 0xFF]);
  }
  var sum = 0;
  for (final v in b) {
    sum += v;
  }
  b.add((0x100 - (sum & 0xFF)) & 0xFF);
  return b;
}

/// 固定長度回覆(WRITE_REG 回聲 / READ_REG 讀回):40 71 31 09 [sub] [reg] [val] 00 [cs]。
Uint8List _reply(int sub, int reg, int val) {
  final b = <int>[0x40, 0x71, 0x31, 0x09, sub, reg, val, 0x00];
  var sum = 0;
  for (final v in b) {
    sum += v;
  }
  return Uint8List.fromList([...b, (0x100 - (sum & 0xFF)) & 0xFF]);
}

/// 把送出的封包記下來、不碰真的串口(App 端測試用)。
class _CapManager extends SerialPortManager {
  _CapManager() : super('TEST', isTextMode: false);
  final List<List<int>> sent = [];

  @override
  bool sendHex(List<int> bytes) {
    sent.add(List.of(bytes));
    return true;
  }
}

/// AGC 單體跑到鎖定(或 [maxBatches] 用完)。回傳最後一次 feed 的寫入。
List<K2LedWrite> _runAgc(Max30102Agc agc, _Chip chip, {int maxBatches = 80}) {
  var last = const <K2LedWrite>[];
  for (var i = 0; i < maxBatches && agc.state == K2AgcState.adjusting; i++) {
    final b = chip.next(10);
    last = agc.feed(b.red, b.ir);
    chip.apply(last);
    _now += 100;
  }
  return last;
}

void main() {
  setUp(() => _now = 0);

  group('K2LedWrite:先夾再轉 byte', () {
    test('★ 256 / 257 不會繞回 0x00 / 0x01;負數夾成 0', () {
      expect(K2LedWrite(0x0C, 256).value, 0xFF);
      expect(K2LedWrite(0x0C, 257).value, 0xFF);
      expect(K2LedWrite(0x0C, -3).value, 0);
      // 對照:直接丟給 buildWriteReg 會被 & 0xFF 截成 0x00(燈滅)—— 所以一律走 K2LedWrite
      expect(Max30102Protocol.buildWriteReg(0x0C, 256)[6], 0x00);
      final p = K2LedWrite(0x0C, 256).packet(board: 0x31);
      expect(p[2], 0x31);
      expect(p[4], Max30102Protocol.kSubWriteReg);
      expect(p[5], 0x0C);
      expect(p[6], 0xFF);
      expect(Max30102Protocol.verifyCs(p), isTrue);
    });

    test('暫存器對應跟著 channelMode:強制對調 ir = 0x0C,正常 / 自動 ir = 0x0D', () {
      Max30102Config c(int m) => Max30102Config(channelMode: m);
      expect(Max30102Agc.regForIr(c(Max30102Config.channelModeSwapped)), 0x0C);
      expect(Max30102Agc.regForRed(c(Max30102Config.channelModeSwapped)), 0x0D);
      expect(Max30102Agc.regForIr(c(Max30102Config.channelModeNormal)), 0x0D);
      expect(Max30102Agc.regForIr(c(Max30102Config.channelModeAuto)), 0x0D);
      expect(Max30102Agc.regForRed(c(Max30102Config.channelModeNormal)), 0x0C);
    });
  });

  group('Max30102Agc 狀態機', () {
    late Max30102Config cfg;
    late Max30102Agc agc;
    setUp(() {
      cfg = Max30102Config(agcEnabled: true);
      agc = Max30102Agc(config: cfg, clockMs: _clock);
    });

    test('★ 按比例一次到位,連續 3 個 0.4 秒窗都在範圍內才鎖定(約 1.5 秒)', () {
      final chip = _Chip(cfg);
      agc.start();
      // 第一批:IR 30% → 36×55/30 ≈ 66;RED 20% → 36×55/20 ≈ 99
      // (批平均含脈搏起伏,用 AGC 實際讀到的 % 算)
      final b = chip.next(10);
      final w = agc.feed(b.red, b.ir);
      chip.apply(w);
      _now += 100;
      expect({for (final x in w) x.reg: x.value}, {
        chip.regIr: (36 * 55 / agc.dcIrPct!).round(),
        chip.regRed: (36 * 55 / agc.dcRedPct!).round(),
      });
      expect(agc.ledIr, closeTo(66, 2));
      expect(agc.ledRed, closeTo(99, 2));
      _runAgc(agc, chip);
      expect(agc.state, K2AgcState.locked);
      // 丟 2 批(到 300ms)→ 300ms 進範圍 → 700 / 1100 / 1500 達標 → 1500 鎖定
      expect(agc.lockMs, 1500);
      expect(chip.irPct(), inInclusiveRange(50, 60));
      expect(chip.redPct(), inInclusiveRange(50, 60));
      expect(agc.ledIr, chip.reg[chip.regIr]);
      // 過程保留(鎖定後還看得到怎麼調到的):第 1 批寫入、第 2~3 批丟掉(讀數 null)、
      // 第 4 批起在範圍內
      final t = agc.trace;
      expect(t.first.irLed, 0x24);
      expect(t.first.irPct, closeTo(30, 1));
      expect(t.first.irSet, agc.ledIr);
      expect(t[1].irPct, isNull);
      expect(t[2].irPct, isNull);
      expect(t[1].irLed, agc.ledIr, reason: '丟掉的批記的是寫入後的電流');
      expect(t[3].irPct, inInclusiveRange(50, 60));
      expect(t.skip(1).every((s) => s.irSet == null && s.redSet == null), isTrue,
          reason: '一次到位,之後沒有再寫');
      expect(t.last.ms, 1500);
    });

    test('★ 寫入後丟 2 批:那兩批不看、不寫、讀數不更新', () {
      final chip = _Chip(cfg, irResponds: false, redResponds: false);
      agc.start();
      final w1 = agc.feed(chip.next(10).red, chip.next(10).ir);
      expect(w1, isNotEmpty);
      final dc1 = agc.dcIrPct;
      _now += 100;
      for (var i = 0; i < 2; i++) {
        final b = chip.next(10);
        expect(agc.feed(b.red, b.ir), isEmpty, reason: '第 ${i + 1} 批要丟');
        expect(agc.dcIrPct, dc1);
        _now += 100;
      }
      // 第 4 批:晶片沒反應,仍在 30% 附近 → 再調一次(66 × 55 / 30 ≈ 121;
      // 批平均含脈搏的起伏,用 AGC 實際讀到的 % 算)
      final cur = agc.ledIr;
      final b = chip.next(10);
      final w4 = agc.feed(b.red, b.ir);
      expect(agc.dcIrPct, closeTo(30, 1));
      expect({for (final x in w4) x.reg: x.value}[chip.regIr],
          (cur * 55 / agc.dcIrPct!).round());
    });

    test('窗內有一批出界 → 連續達標歸零、馬上重調(不等窗結束)', () {
      agc.start();
      void feedAt(double pct) {
        agc.feed(_lvl(pct), _lvl(pct));
        _now += 100;
      }

      for (var i = 0; i < 9; i++) {
        feedAt(55); // 0~800ms:兩次達標(400、800)
      }
      expect(agc.locked, isFalse);
      // 900ms 出界 → 這一批就寫
      final w = agc.feed(_lvl(45), _lvl(45));
      _now += 100;
      expect(w, isNotEmpty);
      feedAt(55); // 1000:丟
      feedAt(55); // 1100:丟
      for (var i = 0; i < 12; i++) {
        feedAt(55); // 1200 起重新起算:1600 / 2000 / 2400 達標
      }
      expect(agc.locked, isFalse, reason: '沒歸零的話 1200ms 就鎖了');
      feedAt(55); // 2400
      expect(agc.locked, isTrue);
      expect(agc.lockMs, 2400);
    });

    test('★ 兩路都調不動 → 5 秒判失敗(agcFailedBoth),寫回 0x24', () {
      final chip = _Chip(cfg, irResponds: false, redResponds: false);
      agc.start();
      final last = _runAgc(agc, chip);
      expect(agc.state, K2AgcState.failed);
      expect(agc.failReason, K2AgcFail.agcFailedBoth);
      expect({for (final x in last) x.reg: x.value},
          {chip.regIr: 0x24, chip.regRed: 0x24});
      expect(agc.ledIr, 0x24);
      expect(agc.ledRed, 0x24);
      expect(agc.trace, isNotEmpty, reason: '失敗時留下過程給日誌');
      expect(agc.trace.last.ms, greaterThanOrEqualTo(cfg.agcTimeoutMs));
    });

    test('只有 RED 調不動 → agcFailedRed(IR 已鎖定也一樣判失敗)', () {
      final chip = _Chip(cfg, redResponds: false);
      agc.start();
      _runAgc(agc, chip);
      expect(agc.state, K2AgcState.failed);
      expect(agc.failReason, K2AgcFail.agcFailedRed);
    });

    test('★ 電流夾制:幾乎沒讀數 → 拉到上限 0xFF;上限設 0xA4 就停在 0xA4;不會超過', () {
      agc.start();
      var w = agc.feed(_lvl(0.04), _lvl(0.04));
      expect(w.map((x) => x.value), everyElement(0xFF));

      final capped = Max30102Agc(
          config: Max30102Config(agcEnabled: true, agcLedMax: 0xA4),
          clockMs: _clock)
        ..start();
      w = capped.feed(_lvl(1), _lvl(1)); // 36 × 55 / 1 = 1980 → 夾成 0xA4
      expect(w.map((x) => x.value), everyElement(0xA4));
    });

    test('接近飽和(≥ 99%)→ 電流直接減半(比例被削頂會低估)', () {
      agc.start();
      final w = agc.feed(_lvl(100), _lvl(100));
      expect(w.map((x) => x.value), everyElement(0x24 ~/ 2));
    });

    test('★ 鎖定後每 1 秒讀回一顆(輪流);不符 → 補寫鎖定值、fwRecoverCount +1', () {
      final chip = _Chip(cfg);
      agc.start();
      _runAgc(agc, chip);
      expect(agc.locked, isTrue);
      expect(agc.readbackDue(), isNull, reason: '從鎖定那一刻起算');
      _now += cfg.agcReadbackMs;
      expect(agc.readbackDue(), chip.regIr);
      expect(agc.readbackDue(), isNull);
      _now += cfg.agcReadbackMs;
      expect(agc.readbackDue(), chip.regRed);

      // 韌體自救把 IR 打回 0x24
      final w = agc.onReadback(chip.regIr, 0x24);
      expect(w.single.reg, chip.regIr);
      expect(w.single.value, agc.ledIr);
      expect(agc.fwRecoverCount, 1);
      // 讀回相符 / 不是 AGC 管的暫存器 → 不寫
      expect(agc.onReadback(chip.regRed, agc.ledRed), isEmpty);
      expect(agc.onReadback(0xFF, 0x15), isEmpty);
    });

    test('手指離開(end)→ 改過的才寫回 0x24、狀態回 idle;init(onChipInit)只歸位紀錄', () {
      final chip = _Chip(cfg);
      agc.start();
      _runAgc(agc, chip);
      final w = agc.end();
      expect({for (final x in w) x.reg: x.value},
          {chip.regIr: 0x24, chip.regRed: 0x24});
      expect(agc.state, K2AgcState.idle);
      expect(agc.dcIrPct, isNull);
      expect(agc.trace, isEmpty, reason: '手指離開 = 這次量測結束,過程一起清');
      expect(agc.end(), isEmpty, reason: '已經是基準就不寫');

      agc.start();
      _runAgc(agc, _Chip(cfg));
      agc.onChipInit();
      expect(agc.ledIr, 0x24);
      expect(agc.ledRed, 0x24);
      expect(agc.state, K2AgcState.idle);
    });
  });

  group('MCU 命令一個一個送(K2CmdQueue)', () {
    test('★ 同一時間只放行一個;回覆對上(sub + 暫存器 + 值)才放行下一個', () {
      final q = K2CmdQueue()
        ..add(K2Cmd.write(K2LedWrite(0x0C, 0x41)))
        ..add(K2Cmd.write(K2LedWrite(0x0D, 0x36)));
      final a = q.takeNext()!;
      expect(a.reg, 0x0C);
      expect(q.takeNext(), isNull, reason: '第一個還沒回覆,不能送第二個');
      // FIFO 回應、別顆的回聲、值不對的回聲都不算它的回覆
      expect(q.complete(Uint8List.fromList(_packetOf(_lvl(30), _lvl(30)))), isNull);
      expect(q.complete(_reply(Max30102Protocol.kSubWriteReg, 0x0D, 0x36)), isNull);
      expect(q.complete(_reply(Max30102Protocol.kSubWriteReg, 0x0C, 0x40)), isNull);
      expect(q.complete(_reply(Max30102Protocol.kSubWriteReg, 0x0C, 0x41)), same(a));
      final b = q.takeNext()!;
      expect(b.reg, 0x0D);
      expect(q.complete(_reply(Max30102Protocol.kSubWriteReg, 0x0D, 0x36)), same(b));
      expect(q.idle, isTrue);
    });

    test('READ_REG 只比對暫存器(值本來就不知道);逾時 abandon 之後換下一個', () {
      final q = K2CmdQueue()
        ..add(K2Cmd.read(0x0C))
        ..add(K2Cmd.read(0x0D));
      final a = q.takeNext()!;
      expect(a.isRead, isTrue);
      expect(q.complete(_reply(Max30102Protocol.kSubReadReg, 0x0D, 0x24)), isNull);
      expect(q.abandon(), same(a), reason: '等不到回覆 → 放棄');
      final b = q.takeNext()!;
      expect(q.complete(_reply(Max30102Protocol.kSubReadReg, 0x0D, 0x77)), same(b));
    });

    test('晶片 init / reset 前 clearWaiting:排著的丟掉,已送出的照樣等回覆', () {
      final q = K2CmdQueue()
        ..add(K2Cmd.write(K2LedWrite(0x0C, 0x41)))
        ..add(K2Cmd.write(K2LedWrite(0x0D, 0x36)));
      final a = q.takeNext()!;
      q.clearWaiting();
      expect(q.inflight, same(a), reason: '已送出的要等它回完,才能送 init');
      expect(q.complete(_reply(Max30102Protocol.kSubWriteReg, 0x0C, 0x41)), same(a));
      expect(q.takeNext(), isNull, reason: '0x0D 那個已作廢');
      expect(q.idle, isTrue);
    });

    test('★ App:AGC 兩路同時要調時,先送 0x0C、等它的回聲才送 0x0D,最後照樣鎖定', () {
      fakeAsync((async) {
        final mgr = _CapManager();
        final fx = Max30102K2Fixed30(
            config: Max30102Config(agcEnabled: true), clockMs: _clock);
        final ad = K2SerialAdapter(manager: mgr, coreFixed: fx);
        final chip = _Chip(fx.config);
        ad.start();
        final feed = mgr.onRawBytes!;
        var cursor = 0;
        // 板子鎖定之後才送出的封包,同時「已送出、還沒回覆」的最多幾個。
        // (探測期本來就會同一拍問 0x31 與 0x30 兩塊板 —— 既有行為,不在這次範圍)
        int? lockedFrom;
        var maxBacklog = 0;
        final order = <String>[]; // AGC 寫入的送出 / 回覆順序

        // 模擬 MCU:照順序一包一包回;回之前先檢查有沒有兩個疊在一起送
        void mcu() {
          async.flushMicrotasks();
          while (cursor < mgr.sent.length) {
            if (lockedFrom != null && cursor >= lockedFrom!) {
              maxBacklog = math.max(maxBacklog, mgr.sent.length - cursor);
            }
            if (lockedFrom == null && ad.activeBoard != null) {
              lockedFrom = mgr.sent.length; // 從現在起送出的才算
            }
            final p = mgr.sent[cursor++];
            if (p[2] != 0x31) continue; // 主板 0x30 不在線(探測期會兩塊都問)
            final sub = p[4];
            if (sub == Max30102Protocol.kSubQueryFifo) {
              final b = chip.next(10);
              feed(Uint8List.fromList(_packetOf(b.red, b.ir)));
            } else if (sub == Max30102Protocol.kSubWriteReg) {
              order.add('送 0x${p[5].toRadixString(16)}');
              chip.reg[p[5]] = p[6];
              feed(_reply(sub, p[5], p[6]));
              order.add('回 0x${p[5].toRadixString(16)}');
            } else if (sub == Max30102Protocol.kSubReadReg) {
              feed(_reply(sub, p[5], chip.reg[p[5]] ?? 0));
            }
            async.flushMicrotasks();
          }
        }

        for (var i = 0; i < 60 && !fx.agc.locked; i++) {
          async.elapse(const Duration(milliseconds: 100));
          _now += 100;
          mcu();
        }
        expect(fx.agc.locked, isTrue);
        expect(chip.irPct(), inInclusiveRange(50, 60));
        expect(chip.redPct(), inInclusiveRange(50, 60));
        expect(maxBacklog, 1, reason: '每送一包都要等上一包回覆完');
        // 第一批兩路都要調:0x0C 送出 → 回聲 → 才送 0x0D
        expect(order.take(4).toList(), ['送 0xc', '回 0xc', '送 0xd', '回 0xd']);
        ad.stop();
        async.elapse(const Duration(seconds: 1));
      });
    });

    test('App:回聲沒回來 → 等 120ms 放棄、再送下一個(不會兩個一起送)', () {
      fakeAsync((async) {
        final mgr = _CapManager();
        final ad = K2SerialAdapter(
            manager: mgr,
            coreFixed: Max30102K2Fixed30(clockMs: _clock));
        ad.applyLedCurrent(); // 沒在量測 → 直接送佇列
        async.flushMicrotasks();
        expect(mgr.sent, hasLength(1), reason: '先只送第一個');
        async.elapse(const Duration(milliseconds: 119));
        expect(mgr.sent, hasLength(1), reason: '還在等它的回覆');
        async.elapse(const Duration(milliseconds: 2));
        expect(mgr.sent, hasLength(2), reason: '逾時放棄 → 才送第二個');
        expect(mgr.sent[0][5], Max30102Protocol.kRegLedRed);
        expect(mgr.sent[1][5], Max30102Protocol.kRegLedIr);
        expect(ad.logs.any((l) => l.contains('120')), isTrue, reason: '逾時要寫日誌');
        async.elapse(const Duration(seconds: 1));
      });
    });
  });

  group('設定檢查(k2_setting_limits)', () {
    test('電流範圍夾在 1~255、目標帶上限必須大於下限、瞄準點在帶內', () {
      final c = Max30102Config(
        agcLedMin: 0,
        agcLedMax: 300,
        agcLoPct: 70,
        agcHiPct: 40,
        agcAimPct: 20,
      );
      Max30102SettingLimits.enforce(c);
      expect(c.agcLedMin, 1);
      expect(c.agcLedMax, 255);
      expect(c.agcHiPct, greaterThan(c.agcLoPct));
      expect(c.agcAimPct, inInclusiveRange(c.agcLoPct, c.agcHiPct));
    });
  });

  group('固定 30 秒核心 + AGC', () {
    test('★ 空轉 → AGC → 鎖定 → 沉澱 → 倒數 → done;計算窗起點 = 空轉 + AGC + 沉澱', () {
      final k = Max30102K2Fixed30(
          config: Max30102Config(agcEnabled: true), clockMs: _clock);
      final chip = _Chip(k.config);
      int? agcAtMeasure;
      for (var i = 0; i < 500 && k.phase != K2Phase.done; i++) {
        final b = chip.next(10);
        final r = k.feedSamples(b.red, b.ir);
        chip.apply(r.ledWrites);
        if (k.phase == K2Phase.measuring && agcAtMeasure == null) {
          agcAtMeasure = k.agcSamples;
          expect(k.agc.locked, isTrue);
        }
        if (k.phase == K2Phase.waiting && k.agc.state == K2AgcState.adjusting) {
          expect(r.newIr, isEmpty, reason: 'AGC 期間不輸出樣本');
        }
        _now += 100;
      }
      expect(k.phase, K2Phase.done);
      expect(agcAtMeasure, 160, reason: '鎖定在 1.5 秒那一批,含該批共 16 批');
      final res = k.result!;
      expect(res.windowStartAbs, 150 + agcAtMeasure! + k.config.settleSamples);
      expect(res.compute.bpm, closeTo(70, 2));
      expect(chip.irPct(), inInclusiveRange(50, 60));
      expect(chip.redPct(), inInclusiveRange(50, 60));
      // 出結果之後不再讀回
      _now += 5000;
      expect(k.agcReadbackDue(), isNull);
    });

    test('★ AGC 失敗 → aborted(agcFailed),LED 寫回 0x24,鎖到 reset()(init)', () {
      final k = Max30102K2Fixed30(
          config: Max30102Config(agcEnabled: true), clockMs: _clock);
      final chip = _Chip(k.config, irResponds: false, redResponds: false);
      var last = const <K2LedWrite>[];
      for (var i = 0; i < 100 && k.phase == K2Phase.waiting; i++) {
        final b = chip.next(10);
        final r = k.feedSamples(b.red, b.ir);
        last = r.ledWrites;
        _now += 100;
      }
      expect(k.phase, K2Phase.aborted);
      expect(k.abortReason, K2AbortReason.agcFailed);
      expect(k.agc.failReason, K2AgcFail.agcFailedBoth);
      expect(last.map((x) => x.value), everyElement(0x24));
      expect(last, hasLength(2));

      // 鎖住:再餵也不動;reset 關燈(dropMeasurement)保留失敗原因
      final b = chip.next(10);
      expect(k.feedSamples(b.red, b.ir).ledWrites, isEmpty);
      k.dropMeasurement();
      expect(k.phase, K2Phase.aborted);
      expect(k.agc.failReason, K2AgcFail.agcFailedBoth);
      // init → 全清
      k.reset();
      expect(k.phase, K2Phase.waiting);
      expect(k.abortReason, isNull);
      expect(k.agc.state, K2AgcState.idle);
      expect(k.agc.failReason, isNull);
    });

    test('★ 鎖定後判斷手指離開用 50000:沒手指讀 40000(> 30000)也判得出來', () {
      final k = Max30102K2Fixed30(
          config: Max30102Config(agcEnabled: true), clockMs: _clock);
      final chip = _Chip(k.config);
      for (var i = 0; i < 100; i++) {
        final b = chip.next(10);
        chip.apply(k.feedSamples(b.red, b.ir).ledWrites);
        _now += 100;
      }
      expect(k.phase, K2Phase.measuring);
      // 拿開手指:電流已拉高,沒手指的讀數放大成約 40000
      chip.finger = false;
      chip.noFingerAtBase = 40000 * 0x24 / chip.reg[chip.regIr]!;
      var restore = const <K2LedWrite>[];
      for (var i = 0; i < 10 && k.phase == K2Phase.measuring; i++) {
        final b = chip.next(10);
        expect(b.ir.first, inInclusiveRange(39000, 41000));
        restore = k.feedSamples(b.red, b.ir).ledWrites;
        _now += 100;
      }
      expect(k.phase, K2Phase.aborted);
      expect(k.abortReason, K2AbortReason.fingerRemoved);
      expect(restore.map((x) => x.value), everyElement(0x24));
      expect(restore, hasLength(2));

      // 對照:AGC 關閉(全程 30000)→ 讀 40000 仍當作有手指
      _now = 0;
      final off = Max30102K2Fixed30(clockMs: _clock);
      final chip2 = _Chip(off.config);
      for (var i = 0; i < 60; i++) {
        final b = chip2.next(10);
        expect(off.feedSamples(b.red, b.ir).ledWrites, isEmpty);
        _now += 100;
      }
      expect(off.phase, K2Phase.measuring);
      chip2.finger = false;
      chip2.noFingerAtBase = 40000;
      for (var i = 0; i < 10; i++) {
        final b = chip2.next(10);
        off.feedSamples(b.red, b.ir);
        _now += 100;
      }
      expect(off.phase, K2Phase.measuring);
      expect(off.fingerPresent, isTrue);
    });
  });

  group('即時核心 + AGC', () {
    test('★ 主控:鎖定前不輸出樣本;失敗 → 數值全 null(agcFailed)直到手指離開', () {
      final k = Max30102K2(
          config: Max30102Config(agcEnabled: true, resetOnFingerOff: true),
          clockMs: _clock);
      final chip = _Chip(k.config, irResponds: false, redResponds: false);
      for (var i = 0; i < 80; i++) {
        final b = chip.next(10);
        final r = k.feedSamples(b.red, b.ir);
        expect(r.newIr, isEmpty, reason: '沒鎖定就不輸出');
        _now += 100;
      }
      expect(k.agc.state, K2AgcState.failed);
      final c = k.latest!;
      expect(c.fingerPresent, isTrue);
      expect(c.settling, isFalse);
      expect(c.bpm, isNull);

      // 手指離開 → idle,回到等手指
      chip.finger = false;
      for (var i = 0; i < 4; i++) {
        final b = chip.next(10);
        k.feedSamples(b.red, b.ir);
        _now += 100;
      }
      expect(k.agc.state, K2AgcState.idle);
      expect(k.agc.failReason, isNull);
      expect(k.latest!.fingerPresent, isFalse);
    });

    test('主控:鎖定之後才開始輸出,心率出得來;手指離開寫回 0x24', () {
      final k = Max30102K2(
          config: Max30102Config(agcEnabled: true, resetOnFingerOff: true),
          clockMs: _clock);
      final chip = _Chip(k.config);
      var sawOutput = false;
      for (var i = 0; i < 150; i++) {
        final b = chip.next(10);
        final r = k.feedSamples(b.red, b.ir);
        chip.apply(r.ledWrites);
        if (r.newIr.isNotEmpty) {
          expect(k.agc.locked, isTrue);
          sawOutput = true;
        }
        _now += 100;
      }
      expect(sawOutput, isTrue);
      expect(k.bpm, closeTo(70, 3));
      chip.finger = false;
      var restore = const <K2LedWrite>[];
      for (var i = 0; i < 4; i++) {
        final b = chip.next(10);
        final r = k.feedSamples(b.red, b.ir);
        if (r.ledWrites.isNotEmpty) restore = r.ledWrites;
        _now += 100;
      }
      expect(restore.map((x) => x.value), everyElement(0x24));
      expect(restore, hasLength(2));
    });

    test('★ 跟隨模式(App):即時核心跟著固定核心的 AGC,同一批開始沉澱、自己不吐寫入', () {
      final fx = Max30102K2Fixed30(
          config: Max30102Config(agcEnabled: true), clockMs: _clock);
      final rt = Max30102K2(
          config: Max30102Config(resetOnFingerOff: true), clockMs: _clock)
        ..followAgc(fx.agc);
      final chip = _Chip(fx.config);
      int? rtFirstOut, fxMeasureAt;
      for (var i = 0; i < 80; i++) {
        final b = chip.next(10);
        // 順序同 adapter:即時核心先吃、固定核心後吃
        final r1 = rt.feedSamples(b.red, b.ir);
        expect(r1.ledWrites, isEmpty);
        final r2 = fx.feedSamples(b.red, b.ir);
        chip.apply(r2.ledWrites);
        if (rtFirstOut == null && r1.newIr.isNotEmpty) rtFirstOut = i;
        if (fxMeasureAt == null && fx.phase == K2Phase.measuring) {
          fxMeasureAt = i;
        }
        _now += 100;
      }
      expect(fxMeasureAt, isNotNull);
      expect(rtFirstOut, fxMeasureAt);
      expect(rt.agcSamples, fx.agcSamples);
      expect(rt.agcReadbackDue(), isNull, reason: '跟隨的不做讀回');
    });
  });

  group('server 引擎', () {
    test('★ agc 區塊:預設(feed 模式)idle;serial 開 AGC 後鎖定;失敗 → aborted + agcFailed',
        () async {
      final e = K2EngineFixed30(clockMs: _clock);
      expect((e.vitalsJson()['agc'] as Map)['state'], 'idle');

      e.agcEnabled = true; // = ApiServer 換成 SerialSource 時做的事
      final chip = _Chip(e.config);
      for (var i = 0; i < 60 && !e.agc.locked; i++) {
        final b = chip.next(10);
        e.feedPacket(_packetOf(b.red, b.ir));
        chip.apply(e.takeLedWrites());
        _now += 100;
      }
      var agc = e.vitalsJson()['agc'] as Map;
      expect(agc['state'], 'locked');
      expect(agc['ledIr'], chip.reg[chip.regIr]);
      expect(agc['dcIrPct'] as double, inInclusiveRange(50, 60));
      expect(agc['dcRedPct'] as double, inInclusiveRange(50, 60));
      expect(agc['failReason'], isNull);
      expect(agc['fwRecoverCount'], 0);
      expect(agc['loPct'], 50);
      expect(agc['hiPct'], 60);
      expect(agc['lockMs'], inInclusiveRange(1200, 3000));
      final steps = agc['steps'] as List;
      expect(steps, isNotEmpty);
      final s0 = steps.first as Map;
      expect((s0['ir'] as Map)['led'], 0x24);
      expect((s0['ir'] as Map)['set'], agc['ledIr']);
      expect(((steps[1] as Map)['ir'] as Map)['pct'], isNull,
          reason: '寫入後丟掉的批,讀數送 null');

      // init → 重新量;這次晶片調不動
      e.afterChipCommand(initialized: true);
      chip.reg
        ..[0x0C] = 0x24
        ..[0x0D] = 0x24;
      chip.irResponds = false;
      chip.redResponds = false;
      for (var i = 0; i < 100 && e.core.phase == K2Phase.waiting; i++) {
        final b = chip.next(10);
        e.feedPacket(_packetOf(b.red, b.ir));
        chip.apply(e.takeLedWrites());
        _now += 100;
      }
      final j = e.vitalsJson();
      expect(j['phase'], 'aborted');
      expect(j['abortReason'], 'agcFailed');
      agc = j['agc'] as Map;
      expect(agc['state'], 'failed');
      expect(agc['failReason'], 'agcFailedBoth');
      expect(agc['ledIr'], 0x24);
      await e.dispose();
    });

    test('即時引擎也有 agc 區塊', () async {
      final e = K2Engine();
      expect(e.vitalsJson()['agc'], isA<Map>());
      expect((e.vitalsJson()['agc'] as Map)['state'], 'idle');
      await e.dispose();
    });
  });
}
