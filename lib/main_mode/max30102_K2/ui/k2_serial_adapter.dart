// ============================================================================
// K2SerialAdapter — UI 層:串口橋接 + 歷史儲存
// ============================================================================
// ★ 這一層「不屬於交接內容」—— 它是我們自己驗證用的 UI 層。
//
// 分層界線(很重要):
//   · 核心 Max30102K2:只負責「算」。不碰串口、不開 Timer、不存歷史、不做平滑。
//   · 本檔(UI層)   :負責「收/送/存/顯示前處理」——
//        ① 開串口、定時送 QUERY_FIFO(計時器在這裡,不在核心)
//        ② 收到封包 → 丟給核心 feedData()
//        ③ **儲存歷史**(波形、RR、log)給畫面用 ← 核心不存,存在這裡
//        ④ 切時間窗、算短期 HRV ← 顯示需求,做在這裡
//
// 交接時:整個 ui/ 資料夾都可以不給,或當「參考實作」給對方看怎麼接。
// ============================================================================

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../shared/services/localization_service.dart';
import '../../../shared/services/serial_port_manager.dart';
import '../fixed30/k2_core_fixed30.dart';
import '../k2_agc.dart';
import '../k2_cmd_queue.dart';
import '../k2_config.dart';
import '../realtime/k2_core.dart';
import '../k2_hrv_calculator.dart';
import '../k2_protocol.dart';
import '../k2_vitals_metrics.dart';
import 'k2_breathhold.dart';
import 'k2_fixed_window.dart';
import 'k2_lf_experiment.dart';
import 'k2_snapshot.dart';

class K2SerialAdapter extends ChangeNotifier {
  /// [coreFixed]:測試用(注入假時鐘);正式執行不帶 = 預設時鐘。
  K2SerialAdapter({
    required this.manager,
    Max30102K2? core,
    Max30102K2Fixed30? coreFixed,
  })  // 本專案是「免洗式」量測(一人一次),所以開 resetOnFingerOff:
      // 確認手指離開時核心連絕對索引一起歸零,下一位使用者完全從零開始。
      // 核心預設是 false(交接版的通用行為),這個開關只在這裡打開。
      : core = core ??
            Max30102K2(config: Max30102Config(resetOnFingerOff: true)),
        // AGC(0.0.0.12):App 自己握著串口,LED 寫入送得出去 → 打開(核心預設關)。
        // 測試注入的 coreFixed 照它自己的設定(預設關)。
        coreFixed = coreFixed ??
            Max30102K2Fixed30(config: Max30102Config(agcEnabled: true)) {
    // 兩個核心吃同一份資料、控制同一顆晶片 → AGC 只能有一個在調。
    // 固定核心主控(開始量測 → init → done 的流程本來就由它帶),即時核心跟隨它的狀態。
    this.core.followAgc(this.coreFixed.agc);
    _parser.onPacket = _onPacket;
    _parser.onError = (reason, partial) {
      _log(trParams('k2_log_parse_error', {'reason': reason}));
      // 同一行也丟到 VS Code 的 Debug Console —— 封包層的掉包是 TX/RX 落差的
      // 主要來源,附上當下的計數才看得出「掉在什麼時候、累積多少」。
      // ⚠️ 只有錯誤走這裡,正常收送不印,否則 console 會被洗版。
      debugPrint('[K2:parse] ${DateTime.now().toIso8601String()} $reason'
          ' (RX $rxPackets / TX $txPackets, 落差 ${txPackets - rxPackets},'
          ' 這段 ${partial.length}B)');
    };
  }

  /// 串口管理(由外部提供,與其他模組共用)。
  final SerialPortManager manager;

  /// K2 計算核心(交接的那包)。UI 只透過它的公開介面互動。
  final Max30102K2 core;

  final Max30102RxParser _parser = Max30102RxParser();

  // ── UI 狀態 ────────────────────────────────────────────────────
  bool get measuring => _roundRunning;

  /// 詢問間隔(ms):UI 層決定,核心不管。
  int pollIntervalMs = 100;

  // ══════════════════════════════════════════════════════════════
  // 一問一答的「輪次」(request / response transaction)
  // ══════════════════════════════════════════════════════════════
  //
  // 舊版是 `Timer.periodic(100ms, (_) => _sendQuery())` —— **送出去就不管了**。
  // 沒有任何東西記得「這包送出去了,該有回應」,所以「對方沒回」這件事
  // 只能靠串口層的看門狗去看「多久沒收到任何 byte」,門檻被迫放到 3 秒。
  //
  // 現在每一輪是一個有頭有尾的區塊:送出 → 等回應(最長 roundTimeoutMs)
  //   → 這輪算成功或延遲 → 再開新的一輪。
  //
  // ⚠️ 用 async/await 而**不是** isolate。等待不是運算:
  //    `await` 是編譯器生成的狀態機,在同一條線程上讓出控制權給事件迴圈,
  //    畫面照跑。開 isolate 不但要為零運算量付代價(每秒 10 個),而且多條
  //    線程讀同一個 COM 埠會搶同一個 `read_ovl` —— 那正是我們在消滅的
  //    殭屍讀取的來源,等於主動製造它。
  //
  // ⚠️ 這一層只在 K2 做,**心跳與 UR 面板不套**:心跳 0x30↔0x31 交叉輪替,
  //    兩塊板二選一在線,其中一次本來就不會有回應。套上去會每隔一次誤報。
  //    同理,下面探測期也不計輪次(見 [_runRounds])。

  /// 一輪最長等多久回應。
  ///
  /// 這個數字是**量出來的,不是猜的**。從 9 份停滯現場紀錄取出 2021 筆真實的
  /// 送出→回應延遲:
  /// ```
  ///   中位數 27ms   P90 48ms   P99 64ms   P99.9 77ms   最大 95ms
  ///   門檻 120ms → 會被誤判的正常回應:0 / 2021
  /// ```
  /// 要重設這個值的話請重新量一次,不要憑印象調。
  static const int roundTimeoutMs = 120;

  /// 連續幾輪沒回應才判定通訊異常、請串口層重開。
  ///
  /// 設 2(= 240ms)而不是更保守的數字,理由是**代價不對稱**:
  ///   · 誤判一次 → 白重開一次,成本約 110ms(實測重開 57ms + 首包 51ms)
  ///   · 判對一次 → 省下 500ms 以上的資料空洞
  /// 而且單輪超過 120ms 在 2021 筆裡一次都沒發生過,連續兩輪等於那個機率的
  /// 平方。所以這裡可以也應該積極。
  ///
  /// 空洞:偵測 240ms + 重開 57ms + 首包 51ms ≈ **0.35 秒**
  /// (最初靠 3 秒看門狗時是 3.16 秒)。
  static const int maxLateStreak = 2;

  bool _roundRunning = false;

  /// 這一輪正在等的回應。收到完整封包時由 [_onPacket] 完成它。
  Completer<bool>? _awaiting;

  /// 有回應的輪數。
  int roundsOk = 0;

  /// 逾時沒回應的輪數(= 通訊延遲次數)。
  int roundsLate = 0;

  int _lateStreak = 0;

  /// 通訊品質:有回應的輪數佔比。沒跑過任何一輪時回 null。
  double? get roundSuccessRate {
    final total = roundsOk + roundsLate;
    return total == 0 ? null : roundsOk / total;
  }

  // ── 板子自動偵測(擴充板 0x31 優先)────────────────────────────────
  // 規則:探測期同時問 0x31 與 0x30;**收到 0x31 立刻鎖 0x31**;
  //   若 0x31 一直沒回、只有 0x30 有回,逾時(kProbeTimeoutTicks)後退鎖 0x30;
  //   鎖定後只問贏家那塊。二選一運行,不會同時兩塊。
  /// 目前鎖定的板子;null = 還在探測。
  int? activeBoard;
  int _probeTicks = 0;
  bool _sawMain = false; // 探測期間有沒有收過主板 0x30 的回應
  static const int _probeTimeoutTicks = 15; // ~1.5 秒(@100ms)沒等到 0x31 → 退 0x30

  /// 最近一次核心算出的結果(**原始**,含手指離開時的全 null)。
  /// 狀態旗標(手指 / SQI / 沉澱中)請看這個。
  K2Compute? latest;

  // ── 手指離開時的「保留上次數值」(純顯示行為,做在 UI 層)──────────
  //
  // 核心在沒手指時回全 null —— 那是對的,它手上真的沒有資料。
  // 但畫面瞬間變空白很難讀:剛量完想看數字,一鬆手就沒了。
  // 所以呈現層保留最後一筆「有手指且算得出來」的結果,並標示為保留中,
  // 等手指回來、算出新結果才換掉。
  //
  // ⚠ 一定要**看得出來是舊值**([holding] → 畫面上有徽章),
  //   不然使用者會把上一次量測的數字當成這一次的。

  /// 最後一筆「有手指、非沉澱期、真的算出東西」的結果。
  K2Compute? held;

  /// 現在畫面上顯示的是不是保留的舊值。
  bool get holding =>
      held != null && (latest == null || !latest!.fingerPresent);

  /// **數值**要用的那一份(可能是保留的舊值)。旗標請用 [latest]。
  K2Compute? get displayCompute => holding ? held : latest;

  /// 波形重繪版本(照原版 max30102_controller 的 sampleVersionNotifier 做法)。
  /// **單調遞增**,每收到一批樣本 +1 → 波形圖用 ValueListenableBuilder 監聽它,
  /// 以樣本速率(~10Hz)只重繪波形,整頁維持 1Hz(notifyListeners)不被拖累。
  /// ⚠ 千萬不要改用 waveIr.length 當版本:滿了以後長度恆定 → 畫面會凍住。
  final ValueNotifier<int> sampleVersionNotifier = ValueNotifier(0);

  // ── UI 自己儲存的歷史(核心不存)──────────────────────────────
  /// 波形歷史(給波形圖畫)。
  final List<int> waveIr = [];
  final List<int> waveRed = [];

  /// 波形歷史上限 = 核心的保留長度(config.dataHistoryMs)。跟著核心走,不另立一個數字
  /// —— 兩邊不同步的話,波形上看得到的段落在核心裡可能已經沒有對應的拍了。
  int get _waveCap => core.config.dataHistorySamples;

  // ⚠️ 這裡原本有一個「長期 RR 累積池」(allPoints,上限 300 拍),用來顯示跨越
  //    核心 30 秒視窗的長期 HRV。**免洗版已整個移除** —— 一人一次量測的場景下,
  //    跨測試累積的統計會把不同使用者的拍混在一起,不但沒有參考價值還會誤導。
  //    現在畫面上的 HRV 一律來自核心當下的視窗(見 hrvRecentSeconds)。

  /// `waveIr[0]` 的絕對位置。由核心給的 firstAbs 維護,裁掉幾筆就往前推幾筆。
  /// 有了它,谷/RR 的絕對位置才能換算成波形陣列索引。
  int waveBase = 0;

  /// LF 窗長對照實驗(2 分鐘錄製 → 切成 30 秒窗比對)。
  ///
  /// 自己是 ChangeNotifier,畫面用 ListenableBuilder 單獨聽它 ——
  /// 錄製進度的更新頻率跟整頁不同,不要綁在一起。
  /// 每一輪核心算完就餵一次(見 [_onPacket]);沒開始錄的時候 feed 是 no-op。
  final K2LfExperiment lfExperiment = K2LfExperiment();

  /// 憋氣血氧記錄器 —— 同樣是「跨越核心 30 秒視窗」的長期累積,做在 UI 層。
  /// 用途:把血氧壓低,才分得出兩片模組的波長有沒有差(99% 附近曲線太平)。
  final K2BreathHold breathHold = K2BreathHold();

  /// 定長量測:凍結「這次量測的前 N 秒」當對照組。
  /// 它自己是 ChangeNotifier,畫面用 ListenableBuilder 單獨聽(見 k2_fixed_window)。
  final K2FixedWindow fixedWindow = K2FixedWindow();

  // ── 固定 30 秒對照核心(= server 預設的算法)────────────────────────
  //
  // 每一包原始資料同時餵一份給它,畫面上與即時核心並排。兩個核心的絕對位置
  // 規則相同(手指放上 = 0、手指離開歸零、沒手指不前進),所以谷標點可以直接
  // 換算到同一張圖上(見 page 的 srcTroughsAlt)。
  //
  // 量測流程照軟體的做法模擬(見 [startMeasurement]):
  //   開始 → init;固定核心出結果(done)→ 自動送 RESET 關燈、停止輪詢;
  //   中途離開(aborted)→ 停止輪詢,等使用者重按開始(→ 再 init)。
  final Max30102K2Fixed30 coreFixed;

  /// 固定 30 秒的結果(還沒出 / 已清除 = null)。
  K2Fixed30Result? get fixedResult => coreFixed.result;

  // ── AGC(LED 電流自動調整,0.0.0.12)────────────────────────────────────

  /// AGC 狀態(固定核心那一份,即時核心跟隨它)。畫面顯示用。
  Max30102Agc get agc => coreFixed.agc;

  // ── 命令佇列:一個一個送(0.0.0.12)────────────────────────────────────
  //
  // ⚠️ MCU 一次只能處理一個命令(見 k2_cmd_queue.dart):連著送兩個,第二個一定掉。
  //    AGC 的寫入 / 讀回、「套用 LED 電流」都排進這裡,由 [_drainCmds] 一個一個送:
  //    送出 → 等到**它的**回覆 → 才送下一個。量測中在輪次迴圈裡送(QUERY_FIFO
  //    那一輪收尾之後、補節奏之前),所以也不會跟 QUERY_FIFO 疊在一起。

  final K2CmdQueue _cmds = K2CmdQueue();

  /// [_drainCmds] 正在等的那個回覆(由 [_onPacket] 完成)。
  Completer<Uint8List?>? _cmdWait;

  /// 正在送佇列的那一趟;null = 沒有在送。兩邊同時要送(手動按鈕 + 輪次迴圈)時
  /// 共用同一趟,後到的等它送完,不會變成兩邊各送各的、疊在一起。
  Future<void>? _draining;

  // ── 固定核心的原始資料副本(只為了快照)──────────────────────────────
  //
  // 固定核心算完就清掉自己的緩衝,結果裡只有數值。提早結束(≥ 28 秒手指離開)時,
  // 即時核心在同一批資料歸零、waveIr 被清空,快照就沒有東西可存。
  // 所以這裡照固定核心的絕對位置自己存一份,done 那一刻切出
  // `computeBuffer()` 當時吃的那段凍結起來(沉澱 + 窗 + 右緣)。
  // 排列方向 = 固定核心看到的方向(指標 1 已對調),重放時傳同一份 config 即可。
  final List<int> _fxIr = [];
  final List<int> _fxRed = [];
  int _fxBase = 0; // _fxIr[0] 的絕對位置
  /// 40 秒:大於固定核心的緩衝(沉澱 + 30 秒 + 右緣 + 餘裕 ≈ 34.5 秒),不會先被裁掉。
  static const int _fxCap = 4000;

  /// done 時凍結的那段資料;init(開始量測)/ 清空時清除。aborted 沒有結果,也不會有它。
  ({int bufStartAbs, List<int> ir, List<int> red})? fixedBuf;

  // ── 原始樣本滾動緩衝 —— 只為了還原「被核心丟掉的開頭」──────────────
  //
  // 核心在空轉期(1.5s)直接丟棄樣本、沉澱期(2.0s)只留在自己的緩衝裡當 baseline
  // 前後文,兩段都**永遠不會輸出**。想在畫面上看到那 3.5 秒(確認核心真的做了
  // 該做的事、以及評估能不能縮短),唯一不動核心的辦法就是**自己再解一份**:
  // `decodeFifoResponse` 是純函式,同一個封包解兩次沒有副作用。
  //
  // 只留 10 秒:第一批輸出抵達時要回頭撈的是約 350 筆,10 秒綽綽有餘。
  final List<int> _rawIr = [];
  final List<int> _rawRed = [];
  static const int _rawCap = 1000;

  /// 這一次量測的開頭是否已經還原過(每次 didReset 後重置)。
  bool _preDone = false;

  /// 收發日誌(最新在最後)。
  final List<String> logs = [];
  static const int _logCap = 500;

  int rxPackets = 0;
  int txPackets = 0;

  // ══════════════════════════════════════════════════════════════
  // 量測控制(計時器在 UI 層)
  // ══════════════════════════════════════════════════════════════

  /// 開始量測:掛上串口接收 + 啟動輪次迴圈。
  void start() {
    if (_roundRunning) return;
    manager.onRawBytes = _parser.feed;
    // 每次開始量測重新探測板子(可能換了板子插)
    activeBoard = null;
    _probeTicks = 0;
    _sawMain = false;
    _lateStreak = 0;
    // 讓串口的停滯報告也看得到協定層的視角(看門狗先觸發時,這是唯一的來源)。
    manager.trace.protocolProbe = () => activeBoard == null
        ? '還在探測板子(探測期不計輪次)'
        : '輪次:正常 $roundsOk 輪 / 延遲 $roundsLate 輪,'
            '目前連續延遲 $_lateStreak 輪'
            '(門檻 $maxLateStreak 輪,每輪等 ${roundTimeoutMs}ms)';
    _log(tr('k2_log_start'));
    _roundRunning = true;
    _runRounds(); // 刻意不 await:它會一直跑到 stop()
    notifyListeners();
  }

  /// 正在等 init 的回覆:true = 成功、false = MCU 回報失敗;逾時由呼叫端當 null。
  Completer<bool>? _initWait;

  /// 開始一次量測(照 server 的順序):送 init → 等 MCU 回覆成功 → 全部歸零 → 開始輪詢。
  ///
  /// 為什麼要等:先開始輪詢再送 init 的話,第一輪探測會連續送 QUERY 0x31、QUERY 0x30,
  /// INIT 緊接著擠進去 —— 實測燈沒亮(同一個封包單獨送就會亮)。server 一直是
  /// 「init 等到回覆才開始輪詢」,沒有這個問題。
  /// 歸零放在 init 成功之後,與 server 收到 init 成功才清結果一致;
  /// 固定核心的 done / aborted 也只有在這裡才會解開。
  Future<void> startMeasurement() async {
    if (_roundRunning || _initWait != null) return; // 量測中 / 正在等回覆 → 不重複送
    manager.onRawBytes = _parser.feed; // 先掛上接收,init 的回覆才收得到
    final wait = _initWait = Completer<bool>();
    sendInit();
    notifyListeners();
    final ok = await wait.future
        .then<bool?>((v) => v)
        .timeout(const Duration(seconds: 1), onTimeout: () => null);
    _initWait = null;
    if (ok != true) {
      _log(tr(ok == false ? 'k2_log_init_fail' : 'k2_log_init_timeout'));
      if (!_roundRunning && manager.onRawBytes == _parser.feed) {
        manager.onRawBytes = null;
      }
      notifyListeners();
      return;
    }
    _log(tr('k2_log_init_ok'));
    reset();
    start();
  }

  /// 停止量測:停輪次迴圈 + 卸載接收。
  void stop() {
    _roundRunning = false;
    // 正在等的那一輪不去 complete 它 —— 讓它自己逾時,迴圈下一圈就會退出。
    // 這裡強行完成會讓那一輪被算成「有回應」或「延遲」,兩個都不是事實。
    _awaiting = null;
    // 還沒送的命令丟掉:結束(done)時會送 RESET 關燈、中止時等下一次開始量測的 init,
    // 兩者都由韌體把 LED 重設,排著的寫入已經沒有意義
    _cmds.clear();
    if (manager.onRawBytes == _parser.feed) manager.onRawBytes = null;
    _log(tr('k2_log_stop'));
    notifyListeners();
  }

  /// 輪次迴圈:一輪一輪地送、等、判定。跑到 [stop] 為止。
  ///
  /// 節奏:健康時一輪只花 11~20ms,補到 [pollIntervalMs] 再開下一輪,
  /// 對外行為與舊版的 100ms 定時輪詢一樣。逾時的那一輪會花掉
  /// [roundTimeoutMs] 把節奏往後拖 —— 那是對的,**對方沒在回答的時候
  /// 「準時」毫無意義**。核心吃的是「這批有幾個樣本」,批次大小本來就是
  /// 變動的,節奏浮動只會讓批次大小變一點。
  Future<void> _runRounds() async {
    while (_roundRunning) {
      // 節奏計時器與這一輪**並行**跑,輪次做完再 await 它:
      //   輪次比節奏快(正常,11~20ms) → 等剩下的時間,維持 100ms 節奏
      //   輪次比節奏慢(逾時,150ms)   → 這個 Future 早就完成,await 立刻過
      //
      // ⚠️ 不要改回「量 DateTime.now() 的差再減」。那樣要依賴牆上時鐘,
      //    假時間測試推不動它(測試就是這樣抓到的),而且算出來的節奏還會
      //    被計算耗時帶著漂移。並行等待沒有這兩個問題。
      final pace = Future<void>.delayed(Duration(milliseconds: pollIntervalMs));

      // 探測期:同時問 0x31 與 0x30,**其中一塊本來就不會回**(二選一在線)。
      // 所以這段不做輪次計數,否則每一輪都會被算成延遲。
      final probing = activeBoard == null;
      _sendQuery();

      if (probing) {
        await pace;
        continue;
      }

      final c = Completer<bool>();
      _awaiting = c;
      final ok = await c.future.timeout(
        const Duration(milliseconds: roundTimeoutMs),
        onTimeout: () => false,
      );
      if (_awaiting == c) _awaiting = null;

      if (!_roundRunning) break; // stop() 期間逾時的那一輪不計

      if (ok) {
        roundsOk++;
        _lateStreak = 0;
      } else {
        roundsLate++;
        _lateStreak++;
        // 每一輪延遲都寫進串口的現場紀錄 —— 讓「協定層的視角」和原始
        // bytes 排在同一條時間軸上,停滯報告才看得出是先沒回應還是先沒資料。
        manager.trace.note('K2 第 $_lateStreak 輪沒有回應'
            '(已送出但 ${roundTimeoutMs}ms 內沒有完整回應)');
        if (_lateStreak == 1) {
          // 只記連續失敗的第一次,不然 10Hz 會把日誌洗掉。
          _log(trParams('k2_log_round_late', {'ms': '$roundTimeoutMs'}));
        }
        if (_lateStreak >= maxLateStreak) {
          manager.requestReadRecovery(
            'K2 連續 $maxLateStreak 輪沒有回應 —— '
            '每輪送出後等 ${roundTimeoutMs}ms 都沒有完整回應,'
            '累計延遲 $roundsLate 輪 / 正常 $roundsOk 輪',
          );
          _lateStreak = 0; // 交給串口層了,重新起算
        }
        notifyListeners();
      }

      // 排著的命令(AGC 寫入 / 讀回)在這裡一個一個送:QUERY_FIFO 這一輪已經收尾,
      // 不會跟它疊在一起;每個都等到回覆才送下一個(MCU 一次只收得下一個命令)。
      // 手動按鈕那一趟還在送的話也等它送完,才送下一個 QUERY_FIFO。
      if (!_cmds.idle || _draining != null) await _drainCmds();

      await pace; // 補足節奏(逾時的那輪已經超過,會立刻過)
    }
  }

  /// 清空核心 + 波形歷史(開始一段新檢驗前用)。
  ///
  /// 免洗版沒有長期池,這一支就是「全部歸零」的唯一入口。
  void reset() {
    core.reset();
    coreFixed.reset(); // 含 AGC 紀錄歸位(呼叫時機 = init 成功,韌體已把 LED 寫回 0x24)
    _cmds.clear(); // init 之後排著的 AGC 寫入都已過時
    _fxIr.clear();
    _fxRed.clear();
    fixedBuf = null;
    _clearLocal();
    // 「清除」的語意就是全部歸零,定長窗不能留著上一段。
    fixedWindow.hardClear();
    _preDone = false;
    _log(tr('k2_log_cleared_core'));
    notifyListeners();
  }

  /// 照固定核心的絕對位置存原始資料,done 那一刻凍結成 [fixedBuf](見 [_fxIr] 的說明)。
  ///
  /// [before] = 餵這包之前的 `coreFixed.totalSamples`。這批有沒有進核心的時間軸:
  ///   · 位置有前進                → 有,落在 [before, before + n)
  ///   · 這包讓它正常結束(30 秒)  → 有(先進緩衝才算,算完歸零,所以位置看起來沒前進)
  ///   · 提早結束 / 歸零 / 鎖定中   → 沒有(手指離開那批不進緩衝)
  void _trackFixedRaw(Uint8List packet, int before, K2Phase phaseBefore) {
    final res = coreFixed.result;
    final justDone = phaseBefore != K2Phase.done && coreFixed.phase == K2Phase.done;
    final entered = coreFixed.totalSamples > before ||
        (justDone && res != null && res.liftAbs == null);
    if (entered &&
        packet.length > 4 &&
        packet[4] == Max30102Protocol.kSubQueryFifo) {
      // 接不上(新的一次量測、或中間有斷層)就整段重來,不硬接
      if (_fxIr.isEmpty || before != _fxBase + _fxIr.length) {
        _fxIr.clear();
        _fxRed.clear();
        _fxBase = before;
      }
      // 方向照固定核心 feedData 的做法(指標 1 在拆包時對調)
      final swap =
          coreFixed.config.channelMode == Max30102Config.channelModeSwapped;
      for (final s in Max30102Protocol.decodeFifoResponse(packet)) {
        _fxIr.add(swap ? s.red : s.ir);
        _fxRed.add(swap ? s.ir : s.red);
      }
      final over = _fxIr.length - _fxCap;
      if (over > 0) {
        _fxIr.removeRange(0, over);
        _fxRed.removeRange(0, over);
        _fxBase += over;
      }
    }
    if (justDone && res != null) {
      // = computeBuffer() 吃的那段:起點 = 窗起點 − 沉澱;終點 = 正常 窗尾 + 右緣 / 提早 L
      final from = res.windowStartAbs - coreFixed.config.settleSamples;
      final to = res.liftAbs ?? res.windowEndAbs + Max30102K2Fixed30.hold;
      final lo = from - _fxBase, hi = to - _fxBase;
      if (lo >= 0 && hi <= _fxIr.length) {
        fixedBuf = (
          bufStartAbs: from,
          ir: _fxIr.sublist(lo, hi),
          red: _fxRed.sublist(lo, hi),
        );
      } else {
        _log(trParams('k2_log_fx_buf_miss', {
          'need': '$from~$to',
          'have': '$_fxBase~${_fxBase + _fxIr.length}',
        }));
      }
    }
  }

  /// 把核心丟掉的開頭(空轉期 + 沉澱期)從原始緩衝裡撈回來,交給定長窗顯示。
  ///
  /// 對位只做一次,靠「最新的那一筆樣本在兩邊都是最新的」:
  /// ```
  /// 核心這批最後一筆的絕對位置 = r.firstAbs + r.newIr.length − 1
  /// 它在原始緩衝裡的索引       = _rawIr.length − 1
  /// ⇒ 絕對位置 x 的原始索引    = _rawIr.length − (r.firstAbs + r.newIr.length) + x
  /// ```
  /// 要撈的是絕對位置 `[0, r.firstAbs)` —— 也就是零點之前那一整段。
  /// 撈不到(緩衝不夠深、或中途才連上)就放棄,畫面會標「開頭未還原」。
  void _recoverPreRoll(K2FeedResult r) {
    final preLen = r.firstAbs;
    if (preLen <= 0) {
      _preDone = true; // 沒有被丟掉的開頭(理論上不會,保險)
      return;
    }
    final start = _rawIr.length - (r.firstAbs + r.newIr.length);
    if (start < 0 || start + preLen > _rawIr.length) return; // 等下一批再試

    // ⚠️ **結論要往回套用。** 這段資料本身沒有錯,它只是「還沒貼標籤」——
    // 原始封包裡只有槽 1 / 槽 2,哪個是 IR 哪個是 RED 本來就不知道,
    // 空轉 / 沉澱 / 判定這三段做的事情就是在找出答案。核心的做法是
    // 「答案出來之前一個樣本都不送,出來那一刻把壓著的整段貼好標籤再送」,
    // 這裡是同一件事:拿**核心同一個** orient 欄位,往回套用到還原的那段。
    // 不套用的話接縫處兩路互換,實測是近 10,000 counts 的階梯,而波形圖畫的是
    // 「原始值 − 2 秒置中移動平均」,一個階梯會讓前後各約 1 秒整個炸開。
    final orient = r.computed?.orient ?? latest?.orient;
    final swapped = orient == K2ChannelOrient.swapped;
    final sliceIr = _rawIr.sublist(start, start + preLen);
    final sliceRed = _rawRed.sublist(start, start + preLen);
    fixedWindow.setPreRoll(
      swapped ? sliceRed : sliceIr,
      swapped ? sliceIr : sliceRed,
    );
    _preDone = true;
  }

  /// 清掉 **UI 這一側**存的所有東西(核心不動)。
  /// 手動 reset 與核心自行歸零(didReset)兩條路都走這裡,免得有一邊漏清。
  void _clearLocal() {
    waveIr.clear();
    waveRed.clear();
    waveBase = 0;
    latest = null;
    held = null; // 保留值也一起清,不然清空後畫面還掛著上一次的數字
  }

  // ══════════════════════════════════════════════════════════════
  // 晶片命令(都是 UI 層發;核心不碰串口)
  // ══════════════════════════════════════════════════════════════

  void sendInit() => _send(Max30102Protocol.buildReInit(), 'INIT/ReInit');
  void sendQueryOnce() => _send(Max30102Protocol.buildQueryFifo(), 'QUERY_FIFO');
  void sendReset() => _send(Max30102Protocol.buildReset(), 'RESET');
  void sendReadReg(int reg) =>
      _send(Max30102Protocol.buildReadReg(reg), 'READ_REG 0x${reg.toRadixString(16)}');
  void sendWriteReg(int reg, int value) => _send(
        Max30102Protocol.buildWriteReg(reg, value),
        'WRITE_REG 0x${reg.toRadixString(16)}=0x${value.toRadixString(16)}',
      );

  /// 套用目前 config 的 LED 電流到晶片(兩顆 reg),一個一個送。
  void applyLedCurrent() {
    // 〔0.0.0.12 舊寫法:兩個 WRITE_REG 連著送。MCU 一次只收得下一個命令,第二個會掉
    //   (見 k2_cmd_queue.dart);改走命令佇列,第一個回覆了才送第二個。〕
    // sendWriteReg(Max30102Protocol.kRegLedRed, core.config.ledCurrentRed);
    // sendWriteReg(Max30102Protocol.kRegLedIr, core.config.ledCurrentIr);
    for (final w in [
      K2LedWrite(Max30102Protocol.kRegLedRed, core.config.ledCurrentRed),
      K2LedWrite(Max30102Protocol.kRegLedIr, core.config.ledCurrentIr),
    ]) {
      _cmds.add(K2Cmd.write(w));
    }
    // 量測中由輪次迴圈送;沒在量測就現在送(要收得到回覆才能確認,先掛上接收)
    if (!_roundRunning) {
      manager.onRawBytes ??= _parser.feed;
      unawaited(_drainCmds());
    }
  }

  void _sendQuery() {
    if (activeBoard != null) {
      // 已鎖定:只問贏家那塊
      _send(Max30102Protocol.buildQueryFifo(board: activeBoard!), null);
      return;
    }
    // 探測期:兩塊都問,看誰回(收到 0x31 立刻鎖,見 _onPacket)
    _send(Max30102Protocol.buildQueryFifo(board: Max30102Protocol.kBoardExpansion), null);
    _send(Max30102Protocol.buildQueryFifo(board: Max30102Protocol.kBoardMain), null);
    _probeTicks++;
    // 逾時仍沒鎖 → 若期間有收過主板 0x30,退鎖 0x30;否則繼續探測
    if (_probeTicks >= _probeTimeoutTicks && _sawMain) {
      activeBoard = Max30102Protocol.kBoardMain;
      _log(tr('k2_log_board_main'));
      notifyListeners();
    }
  }

  void _send(Uint8List packet, String? label) {
    if (!manager.sendHex(packet)) {
      _log(trParams('k2_log_tx_failed', {'label': label ?? 'QUERY'}));
      return;
    }
    txPackets++;
    if (label != null) _log(trParams('k2_log_tx', {'label': label}));
  }

  /// 把佇列裡的命令一個一個送:送出 → 等**它的**回覆(最多 [roundTimeoutMs])→ 才送下一個。
  ///
  /// 量測中由輪次迴圈呼叫(QUERY_FIFO 那一輪收尾之後、補節奏之前),兩個寫入也都在
  /// 下一次 QUERY_FIFO 之前送達 —— 核心「寫入後丟 2 批」的前提不變。
  /// 沒在量測時(「套用 LED 電流」)直接呼叫。
  Future<void> _drainCmds() =>
      _draining ??= _drainLoop().whenComplete(() => _draining = null);

  Future<void> _drainLoop() async {
    while (true) {
      final c = _cmds.takeNext();
      if (c == null) break;
      final w = _cmdWait = Completer<Uint8List?>();
      _send(c.packet(activeBoard ?? Max30102Protocol.kDefaultBoard), c.label);
      final reply = await w.future.timeout(
        const Duration(milliseconds: roundTimeoutMs),
        onTimeout: () => null,
      );
      _cmdWait = null;
      if (reply == null) {
        _cmds.abandon();
        _log(trParams('k2_log_cmd_no_reply', {
          'label': c.label ?? 'READ_REG 0x${c.reg.toRadixString(16)}',
          'ms': '$roundTimeoutMs',
        }));
        continue; // 放棄這一個,換下一個
      }
      if (c.isRead) _onAgcReadback(reply);
    }
  }

  /// AGC 讀回的回覆:與鎖定值不符(韌體自救把 LED 打回 0x24)→ 補寫排進佇列。
  void _onAgcReadback(Uint8List reply) {
    final w = coreFixed.agcOnReadback(reply[5], reply[6]);
    if (w.isEmpty) return;
    for (final x in w) {
      _cmds.add(K2Cmd.write(x, label: 'AGC WRITE_REG $x'));
    }
    _log(trParams('k2_log_agc_fw_recover', {'w': w.join(' ')}));
    notifyListeners();
  }

  /// AGC(0.0.0.12):固定核心(主控)這一批交出的 LED 寫入排進佇列、狀態變化寫進日誌、
  /// 鎖定後定期排一個讀回(韌體自救偵測)。只在收到 FIFO 回應時呼叫。
  /// 真正送出由輪次迴圈的 [_drainCmds] 負責(一個一個來)。
  void _agcAfterFeed(K2AgcState before, List<K2LedWrite> writes) {
    for (final w in writes) {
      _cmds.add(K2Cmd.write(w, label: 'AGC WRITE_REG $w'));
    }

    final a = coreFixed.agc;
    if (a.state != before) {
      String led(int v) =>
          '0x${v.toRadixString(16).padLeft(2, '0')}(${(v * 0.2).toStringAsFixed(1)}mA)';
      String pct(double? p) => p == null ? '—' : p.toStringAsFixed(1);
      switch (a.state) {
        case K2AgcState.adjusting:
          _log(tr('k2_log_agc_start'));
        case K2AgcState.locked:
          _log(trParams('k2_log_agc_locked', {
            'ir': led(a.ledIr),
            'irPct': pct(a.dcIrPct),
            'red': led(a.ledRed),
            'redPct': pct(a.dcRedPct),
            'sec': ((a.lockMs ?? 0) / 1000).toStringAsFixed(1),
          }));
        case K2AgcState.failed:
          _log(trParams('k2_log_agc_failed', {'reason': a.failReason?.name ?? ''}));
          // 一路:`0x24 30.1% → 0x42`(丟掉的批讀數印 —;沒寫入就沒有箭頭)
          String step(int l, double? p, int? s) =>
              '0x${l.toRadixString(16).padLeft(2, '0')} '
              '${p == null ? '—' : '${p.toStringAsFixed(1)}%'}'
              '${s == null ? '' : ' → 0x${s.toRadixString(16).padLeft(2, '0')}'}';
          for (final t in a.trace) {
            _log(trParams('k2_log_agc_step', {
              't': (t.ms / 1000).toStringAsFixed(1),
              'ir': step(t.irLed, t.irPct, t.irSet),
              'red': step(t.redLed, t.redPct, t.redSet),
            }));
          }
        case K2AgcState.idle:
          break; // 手指離開 / init:每次量測都會發生,不寫
      }
      notifyListeners();
    }

    // 讀回(韌體自救偵測):只在沒有其他命令時排;時機由核心決定(每秒一顆)。
    // label 留空 = 不寫日誌(每秒一次會洗版),回覆在 [_drainCmds] 交給 [_onAgcReadback]。
    if (_cmds.idle) {
      final reg = coreFixed.agcReadbackDue();
      if (reg != null) _cmds.add(K2Cmd.read(reg));
    }
  }

  // ══════════════════════════════════════════════════════════════
  // 收到封包 → 餵核心
  // ══════════════════════════════════════════════════════════════

  void _onPacket(Uint8List packet) {
    rxPackets++;

    // ── 這一輪有回應了 ──────────────────────────────────────────────
    // ⚠️ 協定裡沒有序號欄位,所以無法百分之百確認「這包是哪一輪的回應」。
    //    極端情況:第 N 輪逾時後它的回應才到,會被算在第 N+1 輪頭上。
    //    這個誤差是協定本身造成的、無法消除,而且無所謂 —— 這套機制要抓的
    //    是「完全沒有回應」,不是逐包對帳。
    final waiting = _awaiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete(true);

    // 開始量測正在等的 init 回覆:byte[4] = sub、byte[5] = 1 成功 / 0 失敗(同 server 的判法)
    final initWait = _initWait;
    if (initWait != null &&
        !initWait.isCompleted &&
        packet.length > 5 &&
        packet[4] == Max30102Protocol.kSubReInit) {
      initWait.complete(packet[5] == 1);
    }

    // 佇列裡那個命令的回覆(WRITE 回聲 / READ 讀回值)→ 交給等在那裡的 [_drainCmds]
    if (_cmds.complete(packet) != null) {
      final w = _cmdWait;
      if (w != null && !w.isCompleted) w.complete(packet);
    }

    // ── 板子偵測:packet[2] 是來源板子身分 ──────────────────────────
    if (packet.length >= 3) {
      final board = packet[2];
      if (activeBoard == null) {
        if (board == Max30102Protocol.kBoardExpansion) {
          activeBoard = board; // 收到 0x31 → 立刻鎖擴充板
          _log(tr('k2_log_board_expansion'));
          notifyListeners();
        } else if (board == Max30102Protocol.kBoardMain) {
          _sawMain = true; // 記下主板有回,但先不鎖(等 0x31 逾時)
        }
      }
    }

    // 原始樣本另存一份(只為了還原核心丟掉的開頭,見 _rawIr 的說明)。
    // 必須在 feedData 之前解:解碼是純函式,順序其實無關,但放前面讀起來
    // 才符合「這是同一批 bytes 的兩種用途」。
    if (packet.length > 4 && packet[4] == Max30102Protocol.kSubQueryFifo) {
      for (final s in Max30102Protocol.decodeFifoResponse(packet)) {
        _rawIr.add(s.ir);
        _rawRed.add(s.red);
      }
      final rawOver = _rawIr.length - _rawCap;
      if (rawOver > 0) {
        _rawIr.removeRange(0, rawOver);
        _rawRed.removeRange(0, rawOver);
      }
    }

    // ★ 唯一與核心互動的地方:原封丟進去,核心自己驗 CS、拆 red/ir、累積、算。
    final r = core.feedData(packet);

    // 定長量測:每一個封包都要餵,**不可以只在有樣本或有 computed 時餵** ——
    // didReset 與 computed 是兩條獨立的資訊,少接一條就會漏掉量測結束或漏掉拍。
    fixedWindow.feed(
      firstAbs: r.firstAbs,
      newIr: r.newIr,
      newRed: r.newRed,
      computed: r.computed,
      didReset: r.didReset,
      cap: _waveCap,
      deadSamples: core.config.fingerDeadSamples,
      agcSamples: core.agcSamples,
      settleSamples: core.config.settleSamples,
      // 畫圖用 IR(= server 送出的 wave),定長模式的波形圖直接畫這個
      waveFirstAbs: r.waveFirstAbs,
      newIrWave: r.newIrWave,
    );
    // 固定 30 秒對照:同一包原封丟進去
    final phaseBefore = coreFixed.phase;
    final fxBefore = coreFixed.totalSamples;
    final agcBefore = coreFixed.agc.state;
    final fr = coreFixed.feedData(packet);
    // AGC 的寫入 / 讀回排進佇列,這一輪收尾之後由輪次迴圈一個一個送
    if (packet.length > 4 && packet[4] == Max30102Protocol.kSubQueryFifo) {
      _agcAfterFeed(agcBefore, fr.ledWrites);
    }
    final phaseNow = coreFixed.phase;
    _trackFixedRaw(packet, fxBefore, phaseBefore);
    if (phaseNow != phaseBefore) {
      if (phaseNow == K2Phase.done) {
        // 軟體收到 done 會下 RESET 關燈並停在結果畫面 —— 照做
        _log(tr('k2_log_fx_done'));
        sendReset();
        stop();
      } else if (phaseNow == K2Phase.aborted) {
        _log(tr(coreFixed.abortReason == K2AbortReason.agcFailed
            ? 'k2_log_fx_agc_failed'
            : 'k2_log_fx_aborted'));
        stop(); // 等使用者重按「開始量測」(→ init)
      }
      notifyListeners();
    }

    if (!_preDone && r.newIr.isNotEmpty) _recoverPreRoll(r);

    // 核心自行歸零過 → 我們存的座標全失效,一起丟掉重來。
    // 兩種來源:①免洗模式下確認手指離開(常態) ②絕對索引到頂(約 497 天才一次)。
    // 旗標只有一個、分不出來,所以訊息寫中性的。
    //
    // 例外:固定核心在**這一批**提早結束(≥ 28 秒手指離開)—— 結束的原因就是手指離開,
    // 兩者必然同一批。這時畫面保留,與正常結束(done 後停輪詢、收不到手指離開)一致;
    // 下次「開始量測」/「清空」走 reset() 才清。即時核心內部照樣歸零。
    final fxEarlyDone = phaseBefore != K2Phase.done &&
        phaseNow == K2Phase.done &&
        coreFixed.result?.liftAbs != null;
    if (r.didReset) {
      if (!fxEarlyDone) _clearLocal();
      _preDone = false; // 下一次量測要重新還原它自己的開頭
      _log(tr('k2_log_core_reset'));
    }

    // UI 自己存波形歷史(核心不存)
    if (r.newIr.isNotEmpty) {
      // 核心在「沒手指 / 沉澱期」會丟棄樣本 → 絕對位置可能出現斷層。
      // 對不上就把舊波形丟掉重接,不能硬接(硬接會讓整條波形的座標整段錯位)。
      if (waveIr.isEmpty || r.firstAbs != waveBase + waveIr.length) {
        waveIr.clear();
        waveRed.clear();
        waveBase = r.firstAbs;
      }
      waveIr.addAll(r.newIr);
      waveRed.addAll(r.newRed);
      final over = waveIr.length - _waveCap;
      if (over > 0) {
        waveIr.removeRange(0, over);
        waveRed.removeRange(0, over);
        waveBase += over; // 裁掉幾筆,base 就往前推幾筆
      }
      // 波形有新資料 → 只叫波形圖重畫(不整頁 rebuild)
      sampleVersionNotifier.value++;
    }

    if (r.computed != null) {
      final c = r.computed!;
      // 提早結束那一批是 noFinger:不覆蓋,谷標與 RR 數字(讀 latest)才留得住,同正常結束
      if (!fxEarlyDone) latest = c;
      // LF 實驗:錄製中才會真的收,沒在錄就直接返回。
      // 傳 core.totalSamples 讓它自己算進度,順便偵測核心歸零
      // (免洗模式手指離開 → 索引倒退 → 實驗必須中止,不能把兩段接起來)。
      lfExperiment.feed(c.rrPoints, core.totalSamples);
      // 憋氣曲線:同上,沒在錄就是 no-op。方向未定時 spo2 是 null,
      // 記錄器會跳過不記(不要補值,那會在曲線上造一段假的平台)。
      breathHold.feed(c.spo2, c.fingerPresent, core.totalSamples);
      // 只有「有手指、過了沉澱期、真的算出東西」才更新保留值。
      // 沉澱期的結果是全 null,拿它當保留值等於一放手指就把畫面清空。
      if (c.fingerPresent && !c.settling && c.rrPoints.isNotEmpty) {
        held = c;
      }
      notifyListeners(); // 約每秒一次才刷新畫面
      // 手指離開時**不清波形** —— 與數值一致地保留原樣,等手指回來才更新。
      // (畫面上有「保留上次」徽章,不會被誤認成即時資料。)
    }
  }

  // ══════════════════════════════════════════════════════════════
  // 顯示用:切時間窗 + 算短期 HRV(這是「顯示需求」,做在 UI 層)
  // ══════════════════════════════════════════════════════════════

  /// 取「最近 [seconds] 秒」的拍 —— **用絕對索引切,不是把 RR 累加回推**。
  ///
  /// 為什麼:過濾器長側剔/SQI 差時會在序列上留下洞,那段時間沒有任何 RR。
  /// 累加法看不見洞 → 累到 30 秒時其實已經跨了 35 秒的真實時間,視窗會偷偷變長。
  /// 改看 endAbs:落在 `totalSamples - 秒數×fs` 之後的才算,洞多長都不影響。
  ///
  /// 手指離開時([holding])改吃保留的那份,而且**時間基準也一起凍結** ——
  /// 用「保留那批最後一拍的終谷」當基準,不用一直在跑的 `core.totalSamples`。
  /// 否則畫面雖然保留了拍,視窗卻繼續往前滑,幾秒後就把它們全部滑出去變空白。
  List<HrvRrPoint> pointsRecentSeconds(int seconds) {
    final pts = displayCompute?.rrPoints ?? const <HrvRrPoint>[];
    if (pts.isEmpty) return const [];
    final ref = holding ? pts.last.endAbs : core.totalSamples;
    final cutoff = ref - seconds * Max30102Config.samplingRateHz;
    return [for (final p in pts) if (p.startAbs >= cutoff) p];
  }

  /// 最近 [seconds] 秒的 RR 值(只要數字時用)。
  List<double> rrRecentSeconds(int seconds) =>
      [for (final p in pointsRecentSeconds(seconds)) p.rr];

  /// 短期 HRV(滾動最近 [seconds] 秒)。
  /// 帶著真實的 startAbs/endAbs 進去算 → 跨洞的配對會被正確跳過,
  /// RMSSD / pNN50 / SD1 與核心用的是**同一套連續性規則**,不再偏高。
  HrvStats? hrvRecentSeconds(int seconds) {
    final pts = pointsRecentSeconds(seconds);
    if (pts.isEmpty) return null;
    return Max30102HrvCalculator.hrvFrom(pts);
  }

  /// 真實涵蓋時間(秒)= 最後一拍終谷 − 第一拍起谷。含洞在內,與「最近 N 秒」對照用。
  double spanSeconds(List<HrvRrPoint> pts) => pts.isEmpty
      ? 0
      : (pts.last.endAbs - pts.first.startAbs) /
          Max30102Config.samplingRateHz;

  /// 連續性旗標(給 Poincaré 上色/SD1 用):本筆起谷 == 前筆終谷 才算時間相鄰。
  List<bool> contOf(List<HrvRrPoint> pts) => [
        for (int i = 0; i < pts.length; i++)
          i > 0 && pts[i].startAbs == pts[i - 1].endAbs,
      ];

  /// 波形上要標的谷 → **直接用核心採用的那批**(K2Compute.troughAbs),
  /// 這裡只做「絕對位置 → waveIr 索引」的座標換算,不做任何偵測。
  ///
  /// ⚠ 早期版本是在這裡用同一套 k2_signal 重跑一次找谷 —— 那是錯的:
  ///   核心在 **500 筆(5s)演算視窗** 上偵測、還要過生理閘門/誤拍/SQI/clean;
  ///   UI 在 **整個顯示視窗(最多 3000 筆)** 上重抓,門檻被大尖峰墊高、也沒過濾器,
  ///   結果是兩批不同的谷 → 標點與 RR/HRV 數字對不起來。
  ///   現在標點與數字保證同源。
  List<int> displayTroughs() {
    final abs = latest?.troughAbs;
    if (abs == null || abs.isEmpty || waveIr.isEmpty) return const [];
    final out = <int>[];
    for (final a in abs) {
      final i = a - waveBase;
      if (i >= 0 && i < waveIr.length) out.add(i);
    }
    return out;
  }

  /// 波形底部時間線要標數字的 RR → waveIr 索引(起谷, 終谷)。
  /// 與 [displayTroughs] 同一批(核心採用的拍),只是成對給:數字只標真正的 RR,
  /// 空洞兩端的谷之間不會冒出一個「不是 RR 的距離」。
  List<({int from, int to})> displaySpans() => _spansOf(latest?.rrPoints);

  List<({int from, int to})> _spansOf(List<HrvRrPoint>? pts) {
    if (pts == null || pts.isEmpty || waveIr.isEmpty) return const [];
    return [
      for (final p in pts)
        if (p.startAbs - waveBase >= 0 && p.endAbs - waveBase < waveIr.length)
          (from: p.startAbs - waveBase, to: p.endAbs - waveBase),
    ];
  }

  // ══════════════════════════════════════════════════════════════
  // 快照(UI 層存檔;核心不參與)
  // ══════════════════════════════════════════════════════════════

  /// 組一份快照 JSON:核心視窗內的 ir/red 波形、goldTroughs(視窗內索引)、
  /// 當下數值與短期 HRV。
  ///
  /// 格式與舊版快照相容(ir/red/goldTroughs/fs 同名),可餵回核心重放。
  /// ⚠️ 免洗版**不再寫 longTerm 欄位**(長期池已移除)。舊快照檔裡若有,讀取時忽略。
  /// [fixed] 非 null → 存**定長窗**那一份(凍結的前 N 秒)而不是滾動視窗。
  ///
  /// [full] = 完整存檔(預設關)。關閉時產出的 JSON **與以往逐位元相同** ——
  /// 欄位名、結構、版本號一個都不動,舊檢視器完全不受影響。
  /// 打開時**額外**附加幾組 key(不改既有的任何一個):
  ///   · `pre*`    —— 還原回來的開頭段(空轉 + 沉澱)與區塊邊界
  ///   · `fixed`   —— 定長窗的狀態(秒數、是否凍結、SQI 輪數、斷層次數)
  ///   · `derived` —— 畫面上「軟體端衍生」那一區的全部數值
  ///   · `hrvFull` —— HrvStats 的全部欄位(含 pairs / totalPairs / hrvScore)
  /// 舊檔沒有這些 key,新檔多了也不影響解析(fromJson 只讀它認得的)。
  ///
  /// ⚠️ 這是**桌面上的快照檔**,與 server `/vitals` 送出去的 JSON 無關 ——
  ///    那份契約在 k2_vitals_metrics.toStrapiJson(),這裡一個字都碰不到。
  Map<String, dynamic> buildSnapshot({
    K2FixedView? fixed,
    int? windowSec,
    bool full = false,
  }) {
    const fs = Max30102Config.samplingRateHz;
    final c = latest;
    final hv = fixed != null ? fixed.hv : c?.hrv;
    final pts = fixed?.pts ?? c?.rrPoints ?? const <HrvRrPoint>[];

    return {
      'version': 'k2-1',
      'tsMillis': DateTime.now().millisecondsSinceEpoch,
      'fs': fs,
      'windowSeconds': fixed != null ? (windowSec ?? _waveCap ~/ fs) : _waveCap ~/ fs,
      // 核心視窗(畫面上看得到的那段);定長模式存的是凍結的那一段
      'ir': List<int>.of(fixed?.ir ?? waveIr),
      'red': List<int>.of(fixed?.red ?? waveRed),
      // 視窗內索引(不是絕對索引),重放對拍用。定長模式的 ir 從 fixed.base
      // 起算,所以谷的索引要減掉那個零點。
      'goldTroughs': fixed != null
          ? [
              for (final p in pts)
                if (p.endAbs - fixed.base < fixed.ir.length)
                  p.endAbs - fixed.base
            ]
          : displayTroughs(),
      // 30 秒視窗的 RR(帶起訖谷)→ 檢視器重畫 RR 趨勢 / Poincaré 用
      'rr': [for (final p in pts) p.rr],
      'rrStartAbs': [for (final p in pts) p.startAbs],
      'rrEndAbs': [for (final p in pts) p.endAbs],
      'bpm': fixed != null ? hv?.meanHr : c?.bpm,
      'spo2': fixed != null ? fixed.spo2 : c?.spo2,
      'fingerPresent': c?.fingerPresent ?? false,
      // 給檢視器重算 confidence / sqi 用 —— 那兩個從 rr/ir 推不出來,
      // 只能存當下的狀態。舊快照沒有,讀取時會是 null(顯示「—」)。
      'sqiOk': fixed != null ? fixed.sqiOkRounds * 2 >= fixed.rounds : (c?.sqiOk ?? false),
      'settling': fixed != null ? false : (c?.settling ?? false),
      // 通道方向 —— `'swapped'` 是**仿製模組的指紋**(把兩顆 LED 晶粒裝反;
      // 原廠封裝不會這樣,而 PART_ID / REV_ID 都偽造得一模一樣,讀暫存器分不出來)。
      // 存下來,幾個月後回頭看歷史資料還答得出「這筆是用哪種板子量的」。
      'channelOrient':
          (fixed != null ? fixed.orient : (c?.orient ?? K2ChannelOrient.unknown))
              .name,
      if (hv != null)
        'shortHrv': {
          'sdnn': hv.sdnn,
          'rmssd': hv.rmssd,
          'sd1': hv.sd1,
          'sd2': hv.sd2,
          'pnn50': hv.pnn50,
          'meanRr': hv.meanRr,
          'meanHr': hv.meanHr,
          'beats': hv.beats,
        },
      // ── 以下只有「完整存檔」打開時才有 ────────────────────────────
      if (full) ...{
        'full': true,
        // 核心丟掉的開頭:空轉期直接丟棄、沉澱期只當 baseline 前後文,
        // 兩段都不會出現在上面的 ir/red 裡。這是從原始封包另外解回來的。
        if (fixedWindow.preIr.isNotEmpty) ...{
          // 定長模式的窗從「計入」才開始 → 開頭段 = 空轉 + 沉澱 + 判定段,
          // 接上 ir 正好連續;滾動模式照舊只有空轉 + 沉澱。
          'preIr': fixed != null
              ? fixed.chartIr.sublist(
                  0, fixed.chartIr.length - fixed.ir.length - fixed.tailLen)
              : List<int>.of(fixedWindow.preIr),
          'preRed': fixed != null
              ? fixed.chartRed.sublist(
                  0, fixed.chartRed.length - fixed.red.length - fixed.tailLen)
              : List<int>.of(fixedWindow.preRed),
          'preDeadSamples': fixedWindow.deadSamples,
          'preAgcSamples': fixedWindow.agcSamples, // 0.0.0.12:空轉與沉澱之間的 AGC 段
          'preSettleSamples': fixedWindow.settleSamples,
          // 開頭段的最後一筆 + 1 = 這個值 = ir[0] 的絕對位置
          'preBaseAbs': fixed != null ? fixed.base : fixedWindow.base,
          'orientWaitSamples': fixedWindow.firstBatchLen,
        },
        if (fixed != null)
          'fixed': {
            'seconds': windowSec,
            'sealed': fixed.sealed,
            'ended': fixed.ended,
            'rebases': fixed.rebases,
            'sqiOkRounds': fixed.sqiOkRounds,
            'rounds': fixed.rounds,
            'filledSamples': fixed.filledSamples,
          },
        // 畫面上「軟體端衍生」那一區的全部數值。存下來的理由:公式日後會改,
        // 存了才知道「當時畫面上看到的是什麼」;檢視器照樣會從 rr/ir 重算,
        // 兩者對不上就是公式動過 —— 那本身就是有用的資訊。
        'derived': Max30102VitalsMetrics.compute(
          pts: fixed?.pts ?? c?.rrPoints ?? const <HrvRrPoint>[],
          hv: hv,
          sqiOk: fixed != null
              ? fixed.sqiOkRounds * 2 >= fixed.rounds
              : (c?.sqiOk ?? false),
          settling: fixed != null ? false : (c?.settling ?? false),
          bpm: fixed != null ? hv?.meanHr : c?.bpm,
          ir: fixed?.ir ?? waveIr,
        ).toStrapiJson(),
        if (hv != null)
          'hrvFull': {
            'meanRr': hv.meanRr,
            'meanHr': hv.meanHr,
            'sdnn': hv.sdnn,
            'rmssd': hv.rmssd,
            'pnn50': hv.pnn50,
            'sd1': hv.sd1,
            'sd2': hv.sd2,
            'hrvScore': hv.hrvScore,
            'beats': hv.beats,
            'pairs': hv.pairs,
            'totalPairs': hv.totalPairs,
          },
        // 固定 30 秒對照的結果(絕對位置;與 rrStartAbs / preBaseAbs 同一套座標)
        if (fixedResult != null)
          'fixed30': {
            'windowStartAbs': fixedResult!.windowStartAbs,
            'windowEndAbs': fixedResult!.windowEndAbs,
            'liftAbs': fixedResult!.liftAbs,
            'troughAbs': fixedResult!.compute.troughAbs,
            'rr': [for (final p in fixedResult!.compute.rrPoints) p.rr],
            'rrStartAbs': [
              for (final p in fixedResult!.compute.rrPoints) p.startAbs,
            ],
            'rrEndAbs': [
              for (final p in fixedResult!.compute.rrPoints) p.endAbs,
            ],
            'bpm': fixedResult!.compute.bpm,
            'spo2': fixedResult!.compute.spo2,
            'channelOrient': fixedResult!.compute.orient.name,
            'sqiOk': fixedResult!.compute.sqiOk,
            // computeBuffer() 當時吃的那段(沉澱 + 窗 + 右緣),方向 = 固定核心看到的方向。
            // 重放:computeBuffer(red: bufRed, ir: bufIr, bufStartAbs, windowStartAbs,
            //        windowEndAbs, liftAbs, config: 同一份設定) → 應與上面的結果相同。
            if (fixedBuf != null) ...{
              'bufStartAbs': fixedBuf!.bufStartAbs,
              'bufIr': fixedBuf!.ir,
              'bufRed': fixedBuf!.red,
              'channelMode': coreFixed.config.channelMode,
            },
          },
      },
    };
  }

  /// 存快照到桌面 `max30102_snapshots`。回傳存檔路徑(失敗回 null)。
  Future<String?> saveSnapshot({
    K2FixedView? fixed,
    int? windowSec,
    bool full = false,
  }) async {
    // 即時版波形是空的、但有凍結的固定版資料時照樣存
    if ((fixed?.ir ?? waveIr).isEmpty && fixedBuf == null) {
      _log(tr('k2_log_no_wave'));
      notifyListeners();
      return null;
    }
    final snap = buildSnapshot(fixed: fixed, windowSec: windowSec, full: full);
    final path = await K2SnapshotStore.save(
      snap,
      snap['tsMillis'] as int,
    );
    if (path != null) {
      _log(trParams('k2_log_snap_saved', {
        'name': path.split(RegExp(r'[\\/]')).last,
      }));
    } else {
      _log(tr('k2_log_snap_failed'));
    }
    notifyListeners();
    return path;
  }

  // ══════════════════════════════════════════════════════════════

  /// 對外寫一行日誌(給頁面把設定檢查結果寫進同一條時間軸)。
  void log(String s) {
    _log(s);
    notifyListeners();
  }

  void _log(String s) {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    logs.add('[${two(t.hour)}:${two(t.minute)}:${two(t.second)}] $s');
    while (logs.length > _logCap) {
      logs.removeAt(0);
    }
  }

  @override
  void dispose() {
    stop();
    sampleVersionNotifier.dispose();
    lfExperiment.dispose();
    breathHold.dispose();
    fixedWindow.dispose();
    super.dispose();
  }
}
