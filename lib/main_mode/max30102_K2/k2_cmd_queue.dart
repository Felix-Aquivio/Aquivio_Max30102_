// ============================================================================
// K2CmdQueue — 送給 MCU 的命令一次只放行一個(0.0.0.12)
// ============================================================================
// ⚠️ MCU 一次只能處理一個命令。Expand_V1 韌體只有一個收包緩衝(uart_port.c):
//    收滿一包之後要等主迴圈處理,處理完之前進來的 byte 會被丟掉
//    (處理前進來的接在後面、處理完被 rx_reset() 清掉;處理中進來的被 busy 擋掉)。
//    連著送兩個 9 byte 的封包(間隔約 0.8ms),第二個一定掉 ——
//    實機量到過:同一批送出的兩個 WRITE_REG,第二個沒生效。
//
// 所以 AGC 的寫入 / 讀回一律經過這裡:送出一個 → 等到**它的**回覆 → 才放行下一個。
//   · WRITE_REG 的回覆是原封回聲:sub、暫存器、值三個都要對上
//   · READ_REG  的回覆:sub、暫存器對上(值是讀回來的,本來就不知道)
//
// 只管「排隊與配對」,不碰串口、不開 Timer:什麼時候送、等多久算逾時,
// 由呼叫端(server 的 SerialSource / App 的 adapter)決定。
// ============================================================================

import 'dart:typed_data';

import 'k2_agc.dart';
import 'k2_protocol.dart';

/// 一個 MCU 命令(寫一顆 LED 電流 / 讀回一顆暫存器)。
class K2Cmd {
  /// 寫 LED 電流。封包由 [K2LedWrite.packet] 組(值已夾在 0~255)。
  K2Cmd.write(K2LedWrite w, {String? label})
      : sub = Max30102Protocol.kSubWriteReg,
        reg = w.reg,
        value = w.value,
        label = label ?? 'WRITE_REG $w',
        _write = w;

  /// 讀回一顆暫存器。[label] 為 null = 呼叫端不寫日誌(定期讀回,每秒一次會洗版)。
  K2Cmd.read(this.reg, {this.label})
      : sub = Max30102Protocol.kSubReadReg,
        value = null,
        _write = null;

  /// sub-command(WRITE_REG 0x01 / READ_REG 0x02)。
  final int sub;

  /// 暫存器位址。
  final int reg;

  /// 寫入的值(讀回 = null)。
  final int? value;

  /// 日誌用的說明;null = 不寫日誌。
  final String? label;

  final K2LedWrite? _write;

  bool get isRead => sub == Max30102Protocol.kSubReadReg;

  /// 組封包(打給 [board] 那塊板子)。
  Uint8List packet(int board) =>
      _write?.packet(board: board) ??
      Max30102Protocol.buildReadReg(reg, board: board);

  /// 這包是不是**這個命令**的回覆。
  bool matches(Uint8List p) =>
      p.length > 6 &&
      p[4] == sub &&
      p[5] == reg &&
      (value == null || p[6] == value);
}

/// 命令佇列:同一時間最多一個命令「已送出、等回覆」。
class K2CmdQueue {
  final List<K2Cmd> _waiting = [];
  K2Cmd? _inflight;

  /// 已送出、還在等回覆的那一個;null = 沒有。
  K2Cmd? get inflight => _inflight;

  /// 沒有命令在等回覆、也沒有排隊中的命令。
  bool get idle => _inflight == null && _waiting.isEmpty;

  void add(K2Cmd c) => _waiting.add(c);

  /// 沒有命令在等回覆時,取出下一個並標成「已送出、等回覆」;否則回傳 null。
  /// 呼叫端拿到就要立刻送出。
  K2Cmd? takeNext() {
    if (_inflight != null || _waiting.isEmpty) return null;
    return _inflight = _waiting.removeAt(0);
  }

  /// 收到一包:是等待中那個命令的回覆 → 結案並回傳它;否則回傳 null(不是它的回覆)。
  K2Cmd? complete(Uint8List p) {
    final c = _inflight;
    if (c == null || !c.matches(p)) return null;
    _inflight = null;
    return c;
  }

  /// 等不到回覆 → 放棄等待中的那個並回傳它(給呼叫端記日誌);佇列裡的照常往下送。
  K2Cmd? abandon() {
    final c = _inflight;
    _inflight = null;
    return c;
  }

  /// 全部丟掉(停止量測:排著的寫入都已經沒有意義)。
  void clear() {
    _waiting.clear();
    _inflight = null;
  }

  /// 只丟掉**還沒送**的,已送出那個照樣等它回覆 —— 接下來要送晶片 init / reset:
  /// 排著的 AGC 寫入在 init 之後送出去會蓋掉韌體剛寫回的 0x24;
  /// 已送出的那個若也丟掉,呼叫端就不知道要先等它回完,會跟 init 疊在一起。
  void clearWaiting() => _waiting.clear();
}
