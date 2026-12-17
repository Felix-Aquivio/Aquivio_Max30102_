// ============================================================================
// Max30102Agc — LED 電流自動調整(AGC,0.0.0.12)
// ============================================================================
// 兩個控制層(即時版 Max30102K2 / 固定版 Max30102K2Fixed30)共用的 AGC 狀態機。
// 計畫與討論結論:aidocs/plan/agc計畫.md。
//
// 只做判斷,**不碰串口**:要寫哪顆暫存器、寫多少,包成 [K2LedWrite] 交給呼叫端送
// (同核心的設計原則 ①)。
//
// 一次量測的流程:
//
//   等手指(0x24) → 空轉 1.5 秒 → [start] → 每批 [feed]:
//       寫入後的前 2 批丟掉(韌體每 100ms 收集一次、再保留最新一筆,
//         寫入後的下一包一定混有寫入前取的樣本,見計畫第 2 節)
//       落在 [agcLoPct]~[agcHiPct] 外 → 按比例重算、寫入,這一路的連續達標歸零
//       落在範圍內 → 累積;滿 [agcWindowMs] 全在範圍內 = 達標 1 次
//       連續達標 [agcHitsToLock] 次 → 這一路鎖定;兩路都鎖定 → locked
//     [agcTimeoutMs] 內沒鎖定 → failed,兩顆 LED 立刻寫回基準 0x24
//     每一批都記進 [trace](用的電流 / 讀數 / 寫入),保留到下一次開始、手指離開或 init
//   鎖定後:[readbackDue] / [onReadback] 定期讀回暫存器 ——
//     韌體自救(MAX30102_RecoverI2C → init)會把 LED 打回 0x24 而且不通知上位,
//     讀回值與鎖定值不符就寫回鎖定值。
//   手指離開 → [end](寫回 0x24);晶片 init → [onChipInit](韌體已寫回,只歸位紀錄)。
//
// 兩路各自閉迴路:FIFO 槽 1 由 `0x0C` 驅動、槽 2 由 `0x0D` 驅動,與「哪顆是紅光」
// 無關。核心標籤(ir / red)→ 暫存器的換算跟著 channelMode 走(見 [regForIr])。
// ============================================================================

import 'dart:typed_data';

import 'k2_config.dart';
import 'k2_protocol.dart';

/// AGC 狀態(對外 `agc.state`,取 `.name`)。
enum K2AgcState {
  /// 沒在調:等手指、空轉中、AGC 關閉(feed 模式)。
  idle,

  /// 調整中(空轉之後、鎖定之前)。
  adjusting,

  /// 兩路都已鎖定,整段量測不再變動。
  locked,

  /// 時限內沒鎖定。LED 已寫回 0x24。
  failed,
}

/// 失敗原因(對外 `agc.failReason`,取 `.name`)。
enum K2AgcFail {
  /// 核心標籤 ir 那一路沒到位(找谷 → HR / HRV 用的那路)。
  agcFailedIr,

  /// 核心標籤 red 那一路沒到位(SpO2 用的那路)。
  agcFailedRed,

  /// 兩路都沒到位。
  agcFailedBoth,
}

/// 一筆 LED 電流寫入要求。
///
/// ⚠️ [value] **建構時就夾在 0~255**,之後才轉成 byte。不可以直接把運算結果丟給
///    `Max30102Protocol.buildWriteReg` —— 它用 `value & 0xFF` 轉 byte,
///    256 會變成 0x00(燈滅)、257 會變成 0x01(幾乎全暗),量測當場報廢。
///    所有 LED 寫入一律經過這裡的 [packet],沒有其他出口。
class K2LedWrite {
  K2LedWrite(this.reg, int value) : value = clampByte(value);

  /// 暫存器位址(0x0C / 0x0D)。
  final int reg;

  /// 要寫入的值(已夾在 0~255)。
  final int value;

  static int clampByte(int v) => v < 0 ? 0 : (v > 0xFF ? 0xFF : v);

  /// 組成 WRITE_REG 封包(值已夾過,轉 byte 不會繞回)。
  Uint8List packet({int board = Max30102Protocol.kDefaultBoard}) =>
      Max30102Protocol.buildWriteReg(reg, value, board: board);

  @override
  String toString() =>
      '0x${reg.toRadixString(16).padLeft(2, '0')}=0x${value.toRadixString(16).padLeft(2, '0')}';
}

/// AGC 過程的一步(調整期間每批記一筆)。保留到下一次 [Max30102Agc.start]、
/// 手指離開或 init —— 鎖定 / 失敗之後還看得到這次是怎麼調到的(server `agc.steps`)。
///
/// 每一路三個值:
///   · `irLed` —— 這一批讀數用的電流(= 這批決定之前的值)
///   · `irPct` —— 這一批的批平均(% 滿刻度);**null = 寫入後丟掉的批**(混有寫入前的樣本,不看)
///   · `irSet` —— 這一批決定寫入的新值;null = 沒寫
/// RED 同理。
typedef K2AgcStep = ({
  /// 距 [Max30102Agc.start] 的毫秒數。
  int ms,
  int irLed,
  double? irPct,
  int? irSet,
  int redLed,
  double? redPct,
  int? redSet,
});

/// 一路的調整狀態。
class _AgcChannel {
  _AgcChannel(this.reg);

  /// 這一路的暫存器(建構時依 channelMode 定好,channelMode 是 final 不會變)。
  final int reg;

  /// 目前的暫存器值(= 我們最後寫進去的值)。
  int led = Max30102Protocol.kLedBaseline;

  /// 寫入後還要丟掉幾批。
  int skip = 0;

  bool locked = false;

  /// 連續達標次數。
  int hits = 0;

  /// 這一窗開始的時鐘(ms);-1 = 目前不在範圍內。
  int windowStartMs = -1;

  /// 最近一次評估的批平均,佔滿刻度 %。
  double? dcPct;

  void resetProgress() {
    skip = 0;
    locked = false;
    hits = 0;
    windowStartMs = -1;
  }
}

class Max30102Agc {
  Max30102Agc({required this.config, int Function()? clockMs})
      : clockMs = clockMs ?? _stopwatchClock(),
        _ir = _AgcChannel(regForIr(config)),
        _red = _AgcChannel(regForRed(config));

  /// 參數來源(與核心共用同一份)。
  final Max30102Config config;

  /// 時鐘(ms,只看差值)。測試注入假時鐘。
  final int Function() clockMs;

  static int Function() _stopwatchClock() {
    final sw = Stopwatch()..start();
    return () => sw.elapsedMilliseconds;
  }

  /// ADC 滿刻度(18-bit)。
  static const int fullScale = 0x3FFFF;

  /// 寫入後丟掉的批數(原因見檔頭)。
  static const int skipAfterWrite = 2;

  /// 批平均 ≥ 這個 % → 接近飽和,比例失準 → 電流直接減半。
  static const double saturatedPct = 99.0;

  /// 批平均 < 這個 % → 幾乎沒有讀數,比例會爆掉 → 直接拉到上限。
  static const double emptyPct = 0.5;

  /// 過程最多記幾步(超過丟最舊的)。預設時限 5 秒 = 50 步;時限上限 20 秒時也不會無限長。
  static const int traceCap = 100;

  final _AgcChannel _ir;
  final _AgcChannel _red;

  K2AgcState _state = K2AgcState.idle;
  K2AgcFail? _failReason;
  int _startMs = -1;
  int? _lockMs;
  int _fwRecoverCount = 0;
  int _lastReadbackMs = -1;
  bool _readbackIrNext = true;
  final List<K2AgcStep> _trace = [];

  // ══════════════════════════════════════════════════════════════════
  // 取值
  // ══════════════════════════════════════════════════════════════════

  /// AGC 開關(= config.agcEnabled)。跟隨模式的核心也看這個(主控那一份的設定)。
  bool get enabled => config.agcEnabled;

  K2AgcState get state => _state;
  bool get locked => _state == K2AgcState.locked;
  K2AgcFail? get failReason => _failReason;

  /// 核心標籤 ir / red 那一路目前的暫存器值。
  int get ledIr => _ir.led;
  int get ledRed => _red.led;

  /// 兩路的暫存器位址。
  int get regIr => _ir.reg;
  int get regRed => _red.reg;

  /// 最近一次評估的批平均(佔滿刻度 %)。沒手指 / 還沒評估 = null。
  double? get dcIrPct => _ir.dcPct;
  double? get dcRedPct => _red.dcPct;

  /// 鎖定後偵測到暫存器被改回、補寫的次數(這次量測)。
  int get fwRecoverCount => _fwRecoverCount;

  /// 從 [start] 到鎖定花了多久(ms);還沒鎖定 = null。
  int? get lockMs => _lockMs;

  /// 這一次的調整過程(見 [K2AgcStep])。下一次開始、手指離開、init 時清掉。
  List<K2AgcStep> get trace => List.unmodifiable(_trace);

  /// 某顆暫存器目前的紀錄值(`GET /chip` 比對用)。不是 AGC 管的暫存器 → 基準值。
  int ledOfReg(int reg) => reg == _ir.reg
      ? _ir.led
      : (reg == _red.reg ? _red.led : Max30102Protocol.kLedBaseline);

  /// 核心標籤 ir 的緩衝來自哪個暫存器驅動的槽位。
  ///
  /// 指標 1(強制對調)在拆包時把槽 1 當成 ir → ir = 槽 1 = `0x0C`;
  /// 指標 0 / 2 照 datasheet 拆 → ir = 槽 2 = `0x0D`。
  /// (`Max30102Protocol.kRegLedRed` / `kRegLedIr` 是照 datasheet 命名的,
  ///  我們的模組裝反了,所以強制對調時「ir」用的是名叫 kRegLedRed 的那顆。)
  static int regForIr(Max30102Config c) =>
      c.channelMode == Max30102Config.channelModeSwapped
          ? Max30102Protocol.kRegLedRed
          : Max30102Protocol.kRegLedIr;

  /// 核心標籤 red 的緩衝來自哪個暫存器驅動的槽位(與 [regForIr] 相反)。
  static int regForRed(Max30102Config c) =>
      c.channelMode == Max30102Config.channelModeSwapped
          ? Max30102Protocol.kRegLedIr
          : Max30102Protocol.kRegLedRed;

  // ══════════════════════════════════════════════════════════════════
  // 流程
  // ══════════════════════════════════════════════════════════════════

  /// 空轉結束、開始調整。電流從目前的紀錄值(通常是 0x24)起算。
  void start() {
    _ir.resetProgress();
    _red.resetProgress();
    _state = K2AgcState.adjusting;
    _failReason = null;
    _startMs = clockMs();
    _lockMs = null;
    _fwRecoverCount = 0;
    _trace.clear();
  }

  /// 每批(空轉之後)呼叫一次,[red] / [ir] = 核心標籤的這一批樣本。
  /// 回傳要寫的暫存器(空 = 這批不用寫)。
  ///
  /// 鎖定 / 失敗之後只更新讀數(給人看),不再調整。
  List<K2LedWrite> feed(List<int> red, List<int> ir) {
    if (_state == K2AgcState.idle) return const [];
    if (_state != K2AgcState.adjusting) {
      if (ir.isNotEmpty) _ir.dcPct = _pctOf(ir);
      if (red.isNotEmpty) _red.dcPct = _pctOf(red);
      return const [];
    }

    final now = clockMs();
    final writes = <K2LedWrite>[];
    final irLed = _ir.led, redLed = _red.led; // 這批讀數用的電流(決定之前)
    final irStep = _step(_ir, ir, now, writes);
    final redStep = _step(_red, red, now, writes);
    if (_trace.length >= traceCap) _trace.removeAt(0);
    _trace.add((
      ms: now - _startMs,
      irLed: irLed,
      irPct: irStep.pct,
      irSet: irStep.set,
      redLed: redLed,
      redPct: redStep.pct,
      redSet: redStep.set,
    ));

    if (_ir.locked && _red.locked) {
      _state = K2AgcState.locked;
      _lockMs = now - _startMs;
      _lastReadbackMs = now; // 讀回從鎖定那一刻起算
      _readbackIrNext = true;
      // 過程不清:保留到下一次開始 / 手指離開 / init,鎖定後還看得到這次怎麼調到的
      return writes; // 鎖定的那一批兩路都在範圍內,不會有寫入
    }

    if (now - _startMs >= config.agcTimeoutMs) {
      _state = K2AgcState.failed;
      _failReason = (!_ir.locked && !_red.locked)
          ? K2AgcFail.agcFailedBoth
          : (!_ir.locked ? K2AgcFail.agcFailedIr : K2AgcFail.agcFailedRed);
      // 這批算出來的調整作廢,改成寫回基準 —— 電流停在高檔的話,
      // 沒手指的讀數可能高於門檻,手指離開會判不出來。
      return _restore();
    }
    return writes;
  }

  /// 手指離開:兩顆寫回基準(已經是基準的不寫),狀態回 idle。
  List<K2LedWrite> end() {
    final w = _restore();
    _clearSession();
    return w;
  }

  /// 晶片剛 init(韌體 `MAX30102_Init()` 已把兩顆寫回 0x24)或 reset 關燈:
  /// 只把紀錄歸位,不必送。
  void onChipInit() {
    _ir.led = Max30102Protocol.kLedBaseline;
    _red.led = Max30102Protocol.kLedBaseline;
    _clearSession();
  }

  /// 鎖定後該不該讀回暫存器(韌體自救偵測)。回傳要讀的暫存器;null = 還不用。
  /// 每 [agcReadbackMs] 一次,兩顆輪流。
  int? readbackDue() {
    if (_state != K2AgcState.locked) return null;
    final now = clockMs();
    if (now - _lastReadbackMs < config.agcReadbackMs) return null;
    _lastReadbackMs = now;
    final reg = _readbackIrNext ? _ir.reg : _red.reg;
    _readbackIrNext = !_readbackIrNext;
    return reg;
  }

  /// 讀回結果。與鎖定值不符(韌體自救把它打回 0x24)→ 回傳補寫並計數。
  List<K2LedWrite> onReadback(int reg, int value) {
    if (_state != K2AgcState.locked) return const [];
    final ch = reg == _ir.reg ? _ir : (reg == _red.reg ? _red : null);
    if (ch == null || value == ch.led) return const [];
    _fwRecoverCount++;
    return [K2LedWrite(ch.reg, ch.led)];
  }

  // ══════════════════════════════════════════════════════════════════
  // 內部
  // ══════════════════════════════════════════════════════════════════

  /// 一路評估一批。回傳這批的讀數(丟掉的批 = null)與寫入的新值(沒寫 = null)。
  ({double? pct, int? set}) _step(
      _AgcChannel ch, List<int> v, int now, List<K2LedWrite> out) {
    if (v.isEmpty) return (pct: null, set: null);
    if (ch.skip > 0) {
      ch.skip--; // 這批可能混有寫入前的樣本,不看
      return (pct: null, set: null);
    }
    final pct = _pctOf(v);
    ch.dcPct = pct;
    if (ch.locked) return (pct: pct, set: null); // 已鎖定的那一路只更新讀數,不再調

    if (pct >= config.agcLoPct && pct <= config.agcHiPct) {
      // 落在範圍內:滿一窗(全在範圍內)= 達標 1 次,下一窗從這裡起算
      if (ch.windowStartMs < 0) {
        ch.windowStartMs = now;
      } else if (now - ch.windowStartMs >= config.agcWindowMs) {
        ch.hits++;
        ch.windowStartMs = now;
        if (ch.hits >= config.agcHitsToLock) ch.locked = true;
      }
      return (pct: pct, set: null);
    }

    // 出界:連續達標歸零,馬上按比例重算(不等這一窗結束)
    ch.hits = 0;
    ch.windowStartMs = -1;
    final next = _nextLed(ch.led, pct);
    if (next != ch.led) {
      ch.led = next;
      ch.skip = skipAfterWrite;
      out.add(K2LedWrite(ch.reg, next));
      return (pct: pct, set: next);
    }
    // next == ch.led:已經頂到上限 / 下限,沒得調 → 不寫,等時限到判失敗
    return (pct: pct, set: null);
  }

  /// 新電流 = 目前電流 × 瞄準點 ÷ 實測(假設 DC 與電流成正比,待上機驗證)。
  int _nextLed(int cur, double pct) {
    int next;
    if (pct >= saturatedPct) {
      next = cur ~/ 2; // 接近飽和:實測值被削頂,比例會低估 → 直接減半
    } else if (pct < emptyPct) {
      next = config.agcLedMax; // 幾乎沒讀數:比例會爆掉 → 直接拉到上限
    } else {
      next = (cur * config.agcAimPct / pct).round();
    }
    // 至少動 1 格,免得算出來等於原值而卡住
    if (next == cur) next = pct < config.agcLoPct ? cur + 1 : cur - 1;
    return _clampLed(next);
  }

  /// 夾在 [agcLedMin, agcLedMax](合法範圍由 k2_setting_limits 保證在 1~255 內)。
  int _clampLed(int v) => v < config.agcLedMin
      ? config.agcLedMin
      : (v > config.agcLedMax ? config.agcLedMax : v);

  List<K2LedWrite> _restore() {
    final out = <K2LedWrite>[];
    for (final ch in [_ir, _red]) {
      if (ch.led != Max30102Protocol.kLedBaseline) {
        ch.led = Max30102Protocol.kLedBaseline;
        out.add(K2LedWrite(ch.reg, ch.led));
      }
    }
    return out;
  }

  void _clearSession() {
    _ir.resetProgress();
    _red.resetProgress();
    _ir.dcPct = null;
    _red.dcPct = null;
    _state = K2AgcState.idle;
    _failReason = null;
    _startMs = -1;
    _lockMs = null;
    _fwRecoverCount = 0;
    _trace.clear();
  }

  static double _pctOf(List<int> v) {
    var sum = 0;
    for (final x in v) {
      sum += x;
    }
    return sum / v.length / fullScale * 100;
  }
}
