// ============================================================================
// K2Page — K2 獨立驗證畫面(UI 層,不屬於交接內容)
// ============================================================================
// 三段式(對應示意圖):
//   ① 框1:即時數值 + 【短期 HRV:滾動最近 30 秒】
//   ② 新增:【長期 HRV:累積 300 拍】← 與短期並列，直接對照差異
//   ③ 框2:晶片控制(命令 + 可調參數 + 接收日誌)
//
// 這一步先做「骨架 + 數值 + 命令 + 日誌」,確認資料流通;
// 波形圖 / RR趨勢 / Poincaré 下一步再加。
// ============================================================================

import 'dart:math' as math;

import 'package:flutter/gestures.dart'; // PointerDeviceKind(桌面版拖曳)
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'; // 輸入框只收數字
import 'package:flutter_libserialport/flutter_libserialport.dart';

import '../../../shared/services/localization_service.dart';
import '../../../shared/services/serial_port_manager.dart';
import '../fixed30/k2_core_fixed30.dart';
import '../k2_agc.dart';
import '../k2_config.dart';
import '../realtime/k2_core.dart';
import '../k2_hrv_calculator.dart';
import '../k2_protocol.dart';
import '../k2_setting_limits.dart';
import '../k2_signal.dart';
import '../k2_vitals_metrics.dart';
import 'k2_drink_preview.dart';
import 'k2_fixed_window.dart';
import 'k2_formula_panel.dart';
import 'k2_hrv_chart.dart';
import 'k2_breathhold_chart.dart';
import 'k2_lf_experiment.dart';
import 'k2_serial_adapter.dart';
import 'k2_snapshot.dart';
import 'k2_wave_chart.dart';

class K2Page extends StatefulWidget {
  /// **共用**的串口管理(與 UR / MAX30102 等頁面同一個;整個 app 只有一條連線)。
  final SerialPortManager manager;

  /// 由導航層提供的可用埠清單(與其他頁一致)。
  final List<String> availablePorts;

  const K2Page({
    super.key,
    required this.manager,
    this.availablePorts = const [],
  });

  @override
  State<K2Page> createState() => _K2PageState();
}

class _K2PageState extends State<K2Page> {
  SerialPortManager get _manager => widget.manager;
  late final K2SerialAdapter _adapter = K2SerialAdapter(manager: _manager);

  List<String> _ports = const [];
  String? _selected;
  bool _connecting = false;

  /// 可選視窗長度(秒)。波形圖與短期 HRV **共用同一個視窗** —— 兩者本來就是
  /// 同一段時間的兩種呈現(波形=樣本、HRV=那段的拍),分開選只會對不起來。
  static const List<int> _secOptions = [10, 20, 30];

  /// 目前視窗長(秒)。上限受 K2SerialAdapter._waveCap 限制(目前 30s)。
  int _shortSec = 30;

  /// 隱藏空轉段(定長模式,以及滾動模式畫面上還接著開頭段時)。空轉期那 1.5 秒若是
  /// 「先按開始、手指才壓上去」,IR 會從 5 萬爬到 9 萬,p2p 實測到 33554 —— 縱軸是
  /// 跨通道取最大振幅,那根大波會把後面真正的脈搏壓成一條直線。看過一次確認核心在
  /// 做什麼之後就可以收起來。滾動模式原本以為那段會自己滑出畫面,但固定 30 秒量測
  /// 全程約 33 秒、視窗 30 秒,開頭段幾乎整場都在 → 滾動模式也要能藏。
  bool _hideDead = false;

  /// 隱藏抬手段:固定版提早結束時,把抬起點 L 之後(手指拿開那幾筆)從圖上拿掉。
  /// IR 在 0.1 秒內掉好幾萬,圖表自己的濾波線在邊緣甩出大擺動,同樣會把縱軸撐大。
  bool _hideLift = false;

  /// 波形圖上疊原始 IR(白線,獨立刻度)—— 看濾波前的訊號長什麼樣、漂移有多大。
  bool _showRawIr = false;

  /// 完整存檔:開 = 快照額外寫入開頭段與全部衍生數值。**預設關** ——
  /// 關閉時產出的檔案與以往逐位元相同,舊檢視器與既有的比對流程不受影響。
  bool _fullSnapshot = false;

  /// 定長量測:開 = 只算**這次量測的前 [_shortSec] 秒**,之後進來的不列入;
  /// 關 = 回到滾動視窗。資料來源切換而已,背後的開頭緩衝一直都在收。
  bool _fixedMode = false;

  /// 定長窗的唯一取法。⚠️ 所有地方都要走這裡 —— `view()` 的 memo 只記一組參數,
  /// 兩處用不同的 tail 呼叫會互相把對方的 memo 擠掉,每次都重算。
  ///
  /// tail = 核心 newIrWave 壓住的筆數(截尾 4 + 150 = 154,見 Max30102Config.troughGuardSamples):
  /// 圖在窗後多接這一段,窗內最後那段的線才是定下來的(也是核心找谷時看到的)。
  K2FixedView? _fixedView() =>
      _adapter.fixedWindow.view(_shortSec, tail: _waveTail);

  // v0.0.0.7 是 4 + 100 + 6 = 110(三個置中移動平均的半窗)。
  int get _waveTail =>
      Max30102Config.trimWindow ~/ 2 + Max30102Config.troughGuardSamples;

  /// 視窗長度輸入框。用 controller 而不是 `initialValue` + `key` ——
  /// 整頁每秒 rebuild 一次,那種寫法會在打字打到一半時掉焦點。
  late final TextEditingController _secCtl = TextEditingController(
    text: '$_shortSec',
  );
  bool _secInvalid = false;

  /// 視窗長度上限 = 核心保留多久(dataHistoryMs,畫面上可改)。**不寫死 30** ——
  /// 有人把那個參數調大時,這裡要跟著開放,否則會變成無法解釋的上限。
  int get _secMax =>
      (_adapter.core.config.dataHistoryMs ~/ 1000).clamp(10, 300);

  /// 即時區塊的高度(可拖曳調整,比照原本波形圖2 的做法)。
  double _sec1Height = 430;

  // ── 快照檢視 ──
  List<K2Snapshot> _snapshots = const [];

  /// 快照分頁列的捲動控制 —— Scrollbar 與 ListView 必須共用同一個,
  /// 各自給一個會讓捲軸抓不到位置(Flutter 會直接丟例外)。
  final ScrollController _snapScroll = ScrollController();
  K2Snapshot? _openSnap; // 目前展開的那張;null = 沒展開
  bool _snapLoading = false;

  @override
  void initState() {
    super.initState();
    _adapter.addListener(_onUpdate);
    // 連線狀態是非同步變的 → 監聽通知器才會即時反映(只靠 await 後 setState 會漏)
    _manager.isConnectedNotifier.addListener(_onUpdate);
    _refreshPorts();
    _reloadSnapshots(); // 進頁面先掃一次桌面既有快照
  }

  @override
  void dispose() {
    _adapter.removeListener(_onUpdate);
    _manager.isConnectedNotifier.removeListener(_onUpdate);
    // 只停自己的量測與回呼;**不關共用串口**(其他頁還在用)
    _adapter.dispose();
    _snapScroll.dispose();
    _secCtl.dispose();
    super.dispose();
  }

  void _onUpdate() {
    if (mounted) setState(() {});
  }

  void _refreshPorts() {
    List<String> list;
    try {
      // 優先用導航層給的清單(與其他頁一致);沒有才自己掃
      list = widget.availablePorts.isNotEmpty
          ? (widget.availablePorts.toSet().toList()..sort())
          : (SerialPort.availablePorts.toSet().toList()..sort());
    } catch (_) {
      list = const [];
    }
    setState(() {
      _ports = list;
      // 已連線就跟著顯示目前那個埠
      _selected =
          _manager.currentPortName ??
          (_selected != null && list.contains(_selected)
              ? _selected
              : (list.isEmpty ? null : list.first));
    });
  }

  Future<void> _connect() async {
    if (_selected == null) return;
    setState(() => _connecting = true);
    bool ok = false;
    String? err;
    try {
      ok = await _manager.connectRaw(_selected!);
    } catch (e) {
      err = '$e';
    }
    if (!mounted) return;
    setState(() => _connecting = false);
    // 明確提示:成功/失敗都要講,不要默默失敗
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? trParams('k2_snack_connected', {'port': _selected})
              : trParams('k2_snack_connect_failed', {
                  'port': _selected,
                  'detail': err != null ? '：$err' : tr('k2_port_busy'),
                }),
        ),
        backgroundColor: ok ? Colors.green.shade700 : Colors.red.shade700,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _disconnect() {
    _adapter.stop();
    _manager.close();
    setState(() {});
  }

  /// 存快照 → 桌面 max30102_snapshots,SnackBar 回報,並刷新清單。
  Future<void> _saveSnapshot() async {
    // 定長模式存凍結的那一段(不是滾動視窗)—— 存兩次應該得到一模一樣的檔。
    final path = await _adapter.saveSnapshot(
      fixed: _fixedMode ? _fixedView() : null,
      windowSec: _shortSec,
      full: _fullSnapshot,
    );
    if (!mounted) return;
    final name = path?.split(RegExp(r'[\\/]')).last;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          path != null
              ? trParams('k2_snap_saved', {'name': name})
              : tr('k2_snap_save_failed'),
        ),
        duration: const Duration(seconds: 3),
      ),
    );
    if (path != null) _reloadSnapshots();
  }

  /// 重新掃描桌面的快照清單。
  Future<void> _reloadSnapshots() async {
    setState(() => _snapLoading = true);
    final list = await K2SnapshotStore.loadAll();
    if (!mounted) return;
    setState(() {
      _snapshots = list;
      _snapLoading = false;
      // 若目前展開的那張已不在清單(被刪)→ 收起
      if (_openSnap != null && !list.any((s) => s.path == _openSnap!.path)) {
        _openSnap = null;
      }
    });
  }

  // ══════════════════════════════════════════════════════════════
  // ③ 快照檢視(存檔重畫,重用即時畫面的圖表元件)
  // ══════════════════════════════════════════════════════════════
  Widget _snapshotViewer() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              tr('k2_snap_hint'),
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: _snapLoading ? null : _reloadSnapshots,
              icon: const Icon(Icons.refresh, size: 15),
              label: Text(_snapLoading ? tr('k2_scanning') : tr('k2_refresh')),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_snapshots.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 16),
            alignment: Alignment.center,
            child: Text(
              _snapLoading ? tr('k2_scanning') : tr('k2_snap_empty'),
              style: TextStyle(fontSize: 12, color: Colors.grey.shade500),
            ),
          )
        else
          // 清單:橫向捲動的檔案膠囊,點一個就在下方展開
          //
          // ⚠️ 桌面版要多做兩件事,不然「看起來不能捲」:
          //   ① Flutter 的預設 dragDevices **不含滑鼠** —— 觸控裝置拖得動,
          //      滑鼠拖不動。桌面版是主要平台,一定要補上。
          //   ② 沒有捲軸的話,使用者連「它可以捲」都看不出來,
          //      只會以為舊快照不見了(實測就是這樣被回報的)。
          SizedBox(
            height: 48,
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context).copyWith(
                dragDevices: {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.mouse,
                  PointerDeviceKind.trackpad,
                  PointerDeviceKind.stylus,
                },
              ),
              child: Scrollbar(
                controller: _snapScroll,
                thumbVisibility: true, // 一直顯示,不要只在捲動時才浮現
                child: ListView.separated(
                  controller: _snapScroll,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.only(bottom: 8),
                  itemCount: _snapshots.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 6),
                  itemBuilder: (_, i) {
                    final s = _snapshots[i];
                    final open = _openSnap?.path == s.path;
                    final t = s.time;
                    String two(int v) => v.toString().padLeft(2, '0');
                    final label =
                        '${two(t.month)}/${two(t.day)} '
                        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
                    return ChoiceChip(
                      label: Text(label, style: const TextStyle(fontSize: 11)),
                      selected: open,
                      onSelected: (_) =>
                          setState(() => _openSnap = open ? null : s),
                    );
                  },
                ),
              ),
            ),
          ),
        if (_openSnap != null) ...[
          const SizedBox(height: 10),
          _snapshotDetail(_openSnap!),
        ],
      ],
    );
  }

  Widget _snapshotDetail(K2Snapshot s) {
    final cfg = _adapter.core.config;
    final shortRr = [for (final p in s.rrPoints) p.rr];
    final shortCont = _adapter.contOf(s.rrPoints);
    final shortHv = s.rrPoints.isEmpty
        ? null
        : Max30102HrvCalculator.hrvFrom(s.rrPoints);
    final marks = [
      for (final sec in _secOptions)
        if (sec < s.windowSeconds) sec,
    ];

    Widget kv(String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Row(
        children: [
          SizedBox(
            width: 78,
            child: Text(
              k,
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
            ),
          ),
          Text(
            v,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 頂列:摘要 + 刪除
          Row(
            children: [
              Text(
                trParams('k2_snap_saved_at', {'time': s.time}),
                style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
              ),
              const SizedBox(width: 12),
              Text(
                trParams('k2_snap_summary', {
                  'wave': s.ir.length,
                  'trough': s.goldTroughs.length,
                  'rr': s.rrPoints.length,
                }),
                style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: () async {
                  await K2SnapshotStore.delete(s.path);
                  _reloadSnapshots();
                },
                icon: const Icon(Icons.delete_outline, size: 15),
                label: Text(tr('k2_delete')),
                style: TextButton.styleFrom(foregroundColor: Colors.red),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // ── 30 秒視窗:左數值面板 + 右(上波形 / 下 RR趨勢+Poincaré)──
          SizedBox(
            height: 380,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 150,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 原本寫死「30 秒視窗」，改用快照自己的 windowSeconds
                      // （快照可能是 10s / 20s 存的，寫死會標錯）
                      Text(
                        trParams('k2_window_sec', {'sec': s.windowSeconds}),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 4),
                      kv(tr('k2_hr'), s.bpm?.toStringAsFixed(0) ?? '—'),
                      kv(tr('k2_spo2'), s.spo2?.toStringAsFixed(1) ?? '—'),
                      kv('SDNN', shortHv?.sdnn.toStringAsFixed(1) ?? '—'),
                      kv('RMSSD', shortHv?.rmssd.toStringAsFixed(1) ?? '—'),
                      kv('SD1', shortHv?.sd1.toStringAsFixed(1) ?? '—'),
                      kv('SD2', shortHv?.sd2.toStringAsFixed(1) ?? '—'),
                      kv(
                        'pNN50',
                        shortHv != null
                            ? '${shortHv.pnn50.toStringAsFixed(0)}%'
                            : '—',
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        flex: 5,
                        child: K2WaveChart(
                          ir: s.ir,
                          red: s.red,
                          troughs: s.goldTroughs,
                          version: s.tsMillis, // 靜態:固定值即可
                          markSeconds: marks,
                          displaySamples: s.windowSeconds * s.fs,
                          windowSeconds: s.windowSeconds,
                          baselineWindow: (100 / cfg.bandLowHz).round(),
                          lowpassWindow: Max30102Signal.lowpassWindow(
                            Max30102Config.samplingRateHz,
                            cfg.bandHighHz,
                          ),
                          trimWindow: 9,
                          promRatio: cfg.promRatio,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Expanded(
                        flex: 4,
                        child: Max30102HrvChartView(
                          rr: shortRr,
                          cont: shortCont,
                          hv: shortHv,
                          markSeconds: marks,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // ── 軟體端衍生:從快照的 rr / ir 現場重算 ────────────────────
          //
          // **不存進快照,每次開檔重算。** 這樣有三個好處:
          //   ① 舊快照(存檔時還沒有這些欄位)照樣看得到
          //   ② 演算法之後改了,舊快照會反映新結果 —— 這正是回頭檢查
          //      「換了公式之後那次量測會變怎樣」的用途
          //   ③ 快照格式不用動
          // 原料快照裡本來就有:rrPoints(帶起訖谷)、ir 波形、bpm。
          const SizedBox(height: 8),
          _snapshotStrapiPanel(s, shortHv),
        ],
      ),
    );
  }

  /// 快照的「軟體端衍生」區塊(全寬,從快照資料現場重算)。
  Widget _snapshotStrapiPanel(K2Snapshot s, HrvStats? hv) {
    // sqiOk / settling 是舊快照沒有的欄位 —— 缺了就不能算 confidence / sqi。
    final qualityKnown = s.sqiOk != null;
    final m = Max30102VitalsMetrics.compute(
      pts: s.rrPoints,
      hv: hv,
      sqiOk: s.sqiOk ?? false,
      settling: s.settling ?? false,
      bpm: s.bpm,
      ir: s.ir,
    );
    final spec = m.spectrum;

    String f(double? v, {int d = 2}) => v == null ? '—' : v.toStringAsFixed(d);

    Widget stat(String k, String v, {Color? color, String? api}) => Padding(
      padding: const EdgeInsets.only(right: 18, bottom: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(k, style: TextStyle(fontSize: 11, color: Colors.grey.shade700)),
          if (api != null)
            Text(
              ' ($api)',
              style: TextStyle(
                fontSize: 9,
                color: Colors.blueGrey.shade300,
                fontFamily: 'monospace',
              ),
            ),
          const SizedBox(width: 4),
          Text(
            v,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              color: color,
            ),
          ),
        ],
      ),
    );

    final lfColor = (spec?.lfUsable ?? false) ? null : Colors.grey.shade400;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '軟體端衍生 (Strapi)',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 8),
              Text(
                '開檔時從快照的 RR 與波形重算',
                style: TextStyle(fontSize: 9.5, color: Colors.grey.shade600),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 送出去的那一套(對齊 aquivio-vitals 的公式與單位)
          Wrap(
            children: [
              stat('ln(RMSSD)', f(m.lnRmssd), api: 'ln_rmssd'),
              stat('副交感', f(m.pnsScore, d: 1), api: 'pns'),
              stat('自律平衡', f(m.ansScore, d: 1), api: 'ans'),
              stat('壓力', f(m.stressScore, d: 1), api: 'stress'),
              stat('活動量', f(m.activityScore, d: 1), api: 'activity'),
              // confidence 要看 SQI(v0.0.0.7 起),與 sqi 一樣:舊快照沒存 sqiOk → 留白
              stat(
                '可信度',
                qualityKnown ? m.confidenceByPulse : '—',
                api: 'confidence',
                color: qualityKnown ? null : Colors.grey.shade400,
              ),
              stat(
                '乾淨比例',
                qualityKnown ? _cleanSharePct(m) : '—',
                color: qualityKnown
                    ? _cleanShareColor(m.cleanShare)
                    : Colors.grey.shade400,
              ),
              // SNR 版只當對照,不再送出(confidence_video 欄位改送與 confidence 同值)
              stat('可信度(SNR,不送出)', m.confidenceVideo ?? '—'),
              stat(
                '訊噪比',
                m.snrDb == null ? '—' : '${f(m.snrDb, d: 1)} dB',
                api: 'snr_db',
              ),
              // sqi 的輸入(sqiOk)舊快照沒存 → 算不出來就誠實留白
              stat(
                'SQI',
                qualityKnown ? '${m.sqi}' : '—',
                api: 'sqi',
                color: qualityKnown ? null : Colors.grey.shade400,
              ),
            ],
          ),
          Wrap(
            children: [
              stat(
                'LF',
                spec == null ? '—' : spec.lfAquivio.toStringAsFixed(3),
                api: 'lf',
                color: lfColor,
              ),
              stat(
                'HF',
                spec == null ? '—' : spec.hfAquivio.toStringAsFixed(3),
                api: 'hf',
                color: (spec?.hfUsable ?? false) ? null : Colors.grey.shade400,
              ),
              stat(
                'LF/HF',
                spec == null
                    ? '—'
                    : (spec.lfUsable ? f(spec.lfHf) : '${f(spec.lfHf)} ⚠'),
                api: 'lf_hf',
                color: lfColor,
              ),
              if (spec != null)
                stat(
                  'LF 圈數',
                  '${spec.lfCycles.toStringAsFixed(1)} / 需 ≥'
                      '${HrvSpectrum.minBandCycles.toStringAsFixed(0)}',
                  color: lfColor,
                ),
            ],
          ),
          // 我們自己的判讀 —— 同一批 RR,不同尺度,不送出去
          const Divider(height: 12),
          Row(
            children: [
              Text(
                '我們自己的判讀',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: Colors.blueGrey.shade600,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '不送出 · Kubios 式 z-score,與上面尺度不同',
                style: TextStyle(fontSize: 9, color: Colors.grey.shade500),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            children: [
              stat('副交感 z', f(m.pns)),
              stat('交感 z', f(m.sns)),
              stat('自律平衡', f(m.ansTimeDomain)),
              stat('壓力(Baevsky)', f(m.stress, d: 1)),
              stat(
                '可信度(拍數)',
                qualityKnown ? (m.confidence ?? '—') : '—',
                color: qualityKnown ? null : Colors.grey.shade400,
              ),
              stat(
                'LF',
                spec == null ? '—' : '${spec.lf.toStringAsFixed(0)} ms²',
              ),
              stat(
                'HF',
                spec == null ? '—' : '${spec.hf.toStringAsFixed(0)} ms²',
              ),
              // 通道方向 —— 存這個是為了事後還答得出「這筆是哪種板子量的」。
              // 'swapped' 代表當時那片把兩顆 LED 裝反了(仿製品的指紋)。
              stat(
                tr('k2_orient'),
                switch (s.channelOrient) {
                  'normal' => tr('k2_orient_normal'),
                  'swapped' => tr('k2_orient_swapped'),
                  'unknown' => tr('k2_orient_unknown'),
                  _ => '—', // 舊快照沒有這個欄位
                },
                color: s.channelOrient == 'swapped'
                    ? Colors.orange.shade800
                    : (s.channelOrient == null ? Colors.grey.shade400 : null),
              ),
            ],
          ),
          if (!qualityKnown)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '⚠ 這張快照存檔時還沒有記錄 SQI 與沉澱狀態,'
                '所以 SQI 與「可信度(拍數)」無法重建(顯示「—」而不是猜一個值)。'
                '上面的可信度看 SNR,不受影響。',
                style: TextStyle(fontSize: 9, color: Colors.orange.shade700),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final connected = _manager.isConnected;
    return Scaffold(
      // 標題與連線列同一行(連線列放 AppBar 內,省一整條版面高度)
      appBar: AppBar(
        titleSpacing: 12,
        title: Row(
          children: [
            Text(
              tr('k2_title'),
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 14),
            Expanded(child: _connectionBar(connected)),
          ],
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 免洗版移除了原本的「② 長期 HRV(UI 累積 300 拍)」——
            // 跨測試累積會把不同使用者的拍混在一起。剩下三區重新編號。
            _sectionBox(
              trParams('k2_sec1', {'sec': _shortSec}),
              _liveAndShortHrv(),
              trailing: _sec1Controls(),
            ),
            const SizedBox(height: 12),
            _sectionBox(tr('k2_sec2'), _snapshotViewer()),
            const SizedBox(height: 12),
            _sectionBox(tr('k2_sec3'), _chipControl()),
          ],
        ),
      ),
    );
  }

  // ── 連線 / 量測控制 ────────────────────────────────────────────
  Widget _connectionBar(bool connected) {
    // 緊湊工具列:小按鈕 + 小字;不用 VerticalDivider(它在 Wrap 裡會把高度撐開)
    final small = FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      textStyle: const TextStyle(fontSize: 12),
      minimumSize: const Size(0, 30),
    );
    final smallOut = OutlinedButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      textStyle: const TextStyle(fontSize: 12),
      minimumSize: const Size(0, 30),
    );
    // 在 AppBar 內 → 高度固定,不能用 Wrap(換行會 overflow);改單行橫向捲動。
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        spacing: 6,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 連線狀態燈(一眼看出有沒有連上)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: connected ? Colors.green.shade50 : Colors.grey.shade200,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: connected ? Colors.green : Colors.grey.shade400,
              ),
            ),
            child: Text(
              connected
                  ? trParams('k2_connected', {
                      'port': _manager.currentPortName ?? '',
                    })
                  : tr('k2_not_connected'),
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: connected ? Colors.green.shade800 : Colors.grey.shade600,
              ),
            ),
          ),
          SizedBox(
            width: 108,
            height: 32,
            child: DropdownButtonFormField<String>(
              initialValue: _selected,
              isDense: true,
              style: const TextStyle(fontSize: 12, color: Colors.black87),
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 6,
                ),
              ),
              items: [
                for (final p in _ports)
                  DropdownMenuItem(
                    value: p,
                    child: Text(p, style: const TextStyle(fontSize: 12)),
                  ),
              ],
              onChanged: connected
                  ? null
                  : (v) => setState(() => _selected = v),
            ),
          ),
          IconButton(
            tooltip: tr('k2_rescan'),
            onPressed: _refreshPorts,
            icon: const Icon(Icons.refresh, size: 16),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            padding: EdgeInsets.zero,
          ),
          if (!connected)
            FilledButton(
              onPressed: _connecting || _selected == null ? null : _connect,
              style: small,
              child: Text(_connecting ? tr('k2_connecting') : tr('k2_connect')),
            )
          else
            OutlinedButton(
              onPressed: _disconnect,
              style: smallOut,
              child: Text(tr('k2_disconnect')),
            ),
          if (!_adapter.measuring)
            FilledButton(
              // 推演結果不另外存 —— 它是從當下的緩衝區即時算的,所以
              // 開始新的一次、核心歸零之後自然就跟著換掉,沒有「殘留上一位
              // 使用者的結果」這個問題。
              // 模擬軟體的流程:每次開始都先歸零、送 init(見 adapter.startMeasurement)
              onPressed: connected ? () => _adapter.startMeasurement() : null,
              style: small.copyWith(
                backgroundColor: WidgetStatePropertyAll(Colors.teal),
              ),
              child: Text(tr('k2_start_measure')),
            )
          else
            FilledButton(
              // 停止量測 = 這次量完了 → 順手把「這組數字會換到哪一杯」彈出來。
              // 關掉之後還能從即時數值列最右邊那顆按鈕重開（見 _liveValuesBar）。
              onPressed: () {
                _adapter.stop();
                _showDrinkPreview();
              },
              style: small.copyWith(
                backgroundColor: WidgetStatePropertyAll(Colors.orange),
              ),
              child: Text(tr('k2_stop_measure')),
            ),
          OutlinedButton(
            // 兩個池分開清:核心(緩衝+RR池)與 UI 長期池是各自獨立的東西,
            // 按鈕這裡決定「要清哪些」,而不是把它綁死在 adapter.reset() 裡。
            // 免洗版沒有長期池了,reset() 就是全部歸零的唯一入口。
            onPressed: _adapter.reset,
            style: smallOut,
            child: Text(tr('k2_clear')),
          ),
          Text(
            'RX ${_adapter.rxPackets} / TX ${_adapter.txPackets}',
            style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }

  /// 區塊 ① 標題列右側的控制項:視窗長度、實際涵蓋、存快照、進料計數。
  ///
  /// 這排本來自己佔一列,現在併進標題列 —— 側欄高度是稀缺資源,
  /// 省下的那一列直接變成多看得到一列資料。
  Widget _sec1Controls() {
    // 定長模式要顯示凍結那一段的涵蓋時間,不是滾動窗的 —— 兩邊不同步的話,
    // 左欄說「本次前 12 秒」而這裡說「實際 28.4s」,看的人會以為哪邊算錯了。
    final fx = _fixedMode ? _fixedView() : null;
    final shortPts = fx?.pts ?? _adapter.pointsRecentSeconds(_shortSec);
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Text(
          tr('k2_window'),
          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
        ),
        const SizedBox(width: 6),
        for (final s in _secOptions)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: ChoiceChip(
              label: Text('${s}s', style: const TextStyle(fontSize: 11)),
              selected: _shortSec == s,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => setState(() {
                _shortSec = s;
                _secCtl.text = '$s'; // 不同步的話框裡的數字會與實際窗長不一致
                _secInvalid = false;
              }),
            ),
          ),
        // 任意秒數:快捷鈕以外的長度(12 / 15 / 18…)打字輸入。
        SizedBox(
          width: 44,
          child: TextField(
            controller: _secCtl,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 12),
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(3),
            ],
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 4,
                vertical: 6,
              ),
              border: const OutlineInputBorder(),
              enabledBorder: _secInvalid
                  ? const OutlineInputBorder(
                      borderSide: BorderSide(color: Colors.red),
                    )
                  : null,
            ),
            // 落在範圍內就立刻套用(波形即時連動,手感好);超出只畫紅框**不套用**
            // —— 否則打「1」會先被夾成 10,接著打「2」變成 102 再夾,很難用。
            onChanged: (t) {
              final v = int.tryParse(t);
              setState(() {
                if (v != null && v >= 10 && v <= _secMax) {
                  _shortSec = v;
                  _secInvalid = false;
                } else {
                  _secInvalid = true;
                }
              });
            },
            onSubmitted: (_) => setState(() {
              _secCtl.text = '$_shortSec'; // 無效就還原成目前真正在用的值
              _secInvalid = false;
            }),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          trParams('k2_window_range', {'max': _secMax}),
          style: TextStyle(fontSize: 10, color: Colors.grey.shade500),
        ),
        const SizedBox(width: 8),
        // 實際涵蓋時間 = 末拍終谷 − 首拍起谷(用絕對索引算,**含洞**)。
        // 它與「RR 加總」的差就是被過濾器剔掉的空窗長度 → 對照著看很有用。
        Text(
          trParams('k2_actual_span', {
            'sec': _adapter.spanSeconds(shortPts).toStringAsFixed(1),
            'beats': shortPts.length,
          }),
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const SizedBox(width: 12),
        // 完整存檔開關:預設關,要查開頭段或事後對帳時才打開。
        Tooltip(
          message: tr('k2_snap_full_tip'),
          child: FilterChip(
            label: Text(
              tr('k2_snap_full'),
              style: const TextStyle(fontSize: 11),
            ),
            selected: _fullSnapshot,
            visualDensity: VisualDensity.compact,
            onSelected: (b) => setState(() => _fullSnapshot = b),
          ),
        ),
        const SizedBox(width: 6),
        // 存快照:把當下 30 秒視窗存成 JSON。純 UI 行為。
        OutlinedButton.icon(
          onPressed: _saveSnapshot,
          icon: const Icon(Icons.photo_camera_outlined, size: 15),
          label: Text(tr('k2_save_snapshot')),
          style: OutlinedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            textStyle: const TextStyle(fontSize: 12),
          ),
        ),
        const Spacer(),
        // 即時心跳計數:直接聽 sampleVersionNotifier(10Hz),不靠整頁 rebuild。
        // 用途:一眼分辨「資料停了」vs「畫面沒重繪」——
        //   數字不動 = 串口/解析停了;數字在動但波形不動 = 繪圖問題。
        //
        // ⚠️ 一定要包 Flexible + ellipsis。這串**會隨 App 跑越久變越長**
        //    (進料 #39531 / RX 79999 都會長到 5~6 位數),而這一行前面是
        //    固定寬度的控制項,[Spacer] 擠不下時會被壓成 0 → 整行溢位,
        //    debug 模式直接丟 RenderFlex overflow。
        //    寬度夠時行為完全一樣,不夠時從尾巴截斷 —— 反正溢位時尾巴本來
        //    就被切掉了,包起來只是讓它別再報錯。
        Flexible(
          child: ValueListenableBuilder<int>(
            valueListenable: _adapter.sampleVersionNotifier,
            builder: (context, ver, _) => Text(
              trParams('k2_feed_stats', {
                'ver': ver,
                'rx': _adapter.rxPackets,
                'wave': _adapter.waveIr.length,
              }),
              overflow: TextOverflow.ellipsis,
              softWrap: false,
              style: TextStyle(
                fontSize: 11,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: Colors.blueGrey.shade400,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ══════════════════════════════════════════════════════════════
  // 推薦飲品預覽（離線推演，不連外）
  // ══════════════════════════════════════════════════════════════

  /// 模擬這台機器實際有哪幾款營養劑。預設全有。
  ///
  /// ⚠️ 這只是**模擬**。真實情況是對方的 `loadMachineInfusions()` 在組提示詞
  ///    之前就把這台機器的清單撈出來，所以 **LLM 根本看不到沒進貨的那幾款** ——
  ///    不是挑完再刪。少一款不只是少一個選項，而是整個推薦會改挑別的組合。
  final Set<String> _stocked = {for (final i in kK2Infusions) i.slug};

  /// 「只看機器有的」開關。做成 notifier 是因為彈窗裡也有一份，
  /// 共用同一個來源才不會兩邊不一致。
  final ValueNotifier<bool> _applyStock = ValueNotifier(false);

  /// 現在這一刻的 metrics —— 推薦飲品視窗與「?」說明視窗共用這一條路,
  /// 與頁面上的公式帶入面板吃同一批資料(定長 → 凍結窗那份;滾動 → 最近 N 秒)。
  /// 一拍都沒有就回 null。
  ({VitalsMetrics metrics, int beats, K2FixedView? fx})? _currentMetrics() {
    final fx = _fixedMode ? _fixedView() : null;
    final pts = fx?.pts ?? _adapter.pointsRecentSeconds(_shortSec);
    if (pts.isEmpty) return null;
    final hv = fx != null ? fx.hv : _adapter.hrvRecentSeconds(_shortSec);
    final c = _adapter.latest;
    final metrics =
        fx?.metrics ??
        Max30102VitalsMetrics.compute(
          pts: pts,
          hv: hv,
          sqiOk: c?.sqiOk ?? false,
          settling: c?.settling ?? false,
          bpm: _adapter.displayCompute?.bpm,
          ir: _adapter.waveIr,
        );
    return (metrics: metrics, beats: pts.length + 1, fx: fx);
  }

  /// 從現在的狀態推演一次。對話框開著時每次 [K2SerialAdapter] 通知就重算。
  ///
  /// **兩種模式共用這一條路，不用判斷模式**：定長下 `fixedWindow.view()` 有
  /// memo，重算回同一份 ⇒ 畫面凍結；滾動下每秒重算 ⇒ 持續更新。
  ///
  /// 成本：對話框開著時每秒多算一份 metrics（Lomb-Scargle 約 250 個頻率）。
  /// 頁面本來就每秒算一份，等於多一倍 —— 這個量級可忽略，所以不另外做快取。
  /// 對話框關著就完全沒有這筆開銷。
  K2DrinkPreview? _computeDrinkPreview() {
    final cur = _currentMetrics();
    if (cur == null) return null; // 一拍都沒有就沒東西好推演
    final fx = cur.fx;
    final metrics = cur.metrics;

    // 灌流指數 PI = AC/DC。核心沒算這個（它不在交接契約裡），所以在這裡
    // 從波形現算 —— 這是「這到底是不是手指」最有鑑別力的一個數字：
    // 實測木頭桌面 0.149%、真手指 10.1%，差兩個量級。
    final ir = fx?.ir ?? _adapter.waveIr;
    double? pi;
    if (ir.isNotEmpty) {
      var lo = ir.first, hi = ir.first, sum = 0.0;
      for (final s in ir) {
        if (s < lo) lo = s;
        if (s > hi) hi = s;
        sum += s;
      }
      final dc = sum / ir.length;
      if (dc > 0) pi = (hi - lo) / dc * 100;
    }

    return K2DrinkPreview.from(
      metrics.toStrapiJson(),
      perfusionPct: pi,
      stocked: _applyStock.value ? _stocked : null,
    );
  }

  /// 彈窗。算不出來（還沒有拍）就不彈，避免跳出一個全是 n/a 的框。
  ///
  /// listenable 要把 [_applyStock] 併進去 —— 不然在彈窗裡切那個勾選框，
  /// 畫面不會重算。
  void _showDrinkPreview() {
    if (_computeDrinkPreview() == null) return;
    showK2DrinkPreview(
      context,
      listenable: Listenable.merge([_adapter, _applyStock]),
      compute: _computeDrinkPreview,
      applyStock: _applyStock,
    );
  }

  /// 機器庫存模擬列：一排可勾選的營養劑 + 「只看機器有的」開關。
  Widget _stockRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: _applyStock,
      builder: (context, apply, _) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          border: Border.all(color: Colors.grey.shade300),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              tr('k2_drink_stock_row'),
              style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
            ),
            const SizedBox(width: 6),
            Checkbox(
              value: apply,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (b) => _applyStock.value = b ?? false,
            ),
            Text(
              tr('k2_drink_apply_stock'),
              style: const TextStyle(fontSize: 11),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (final i in kK2Infusions)
                    FilterChip(
                      label: Text(
                        '${i.slug} ${i.zh}',
                        style: const TextStyle(fontSize: 10.5),
                      ),
                      selected: _stocked.contains(i.slug),
                      visualDensity: VisualDensity.compact,
                      // 沒打開「只看機器有的」時，勾選不影響任何結果 ——
                      // 用淡化提示這件事，不要讓人以為自己在調整推薦。
                      showCheckmark: apply,
                      onSelected: (on) => setState(() {
                        on ? _stocked.add(i.slug) : _stocked.remove(i.slug);
                      }),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 即時數值列:心率 / 血氧 / 手指 / SQI / spike **橫排**,擺在區塊最上面。
  ///
  /// [c] 看狀態旗標(原始結果),[v] 看數值(手指離開時是保留的舊值)。
  /// 兩個狀態橫幅(保留中 / 沉澱期)接在同一列右側 —— 它們互斥,
  /// 而且放右邊剛好用掉本來空著的水平空間,不再另外吃掉一列高度。
  /// [canPreview] 由呼叫端用 build() 已經算好的 `shortPts` 判斷，
  /// 避免為了決定一顆按鈕要不要 enable 而每秒多跑一次完整的 metrics。
  Widget _liveValuesBar(
    K2Compute? c,
    K2Compute? v,
    bool holding,
    bool canPreview,
  ) {
    final settling = c?.settling ?? false;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _bigValue(
            tr('k2_hr_new'),
            v?.bpm?.toStringAsFixed(0),
            'bpm',
            Colors.red,
            dim: holding,
          ),
          const SizedBox(width: 28),
          _bigValue(
            tr('k2_spo2_new'),
            v?.spo2?.toStringAsFixed(1),
            '%',
            Colors.blue,
            dim: holding,
          ),
          const SizedBox(width: 28),
          _flag(tr('k2_finger'), c?.fingerPresent ?? false),
          const SizedBox(width: 14),
          _flag('SQI', c?.sqiOk ?? false),
          const SizedBox(width: 14),
          _orientFlag(c?.orient ?? K2ChannelOrient.unknown),
          const SizedBox(width: 14),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'spike',
                style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
              ),
              const SizedBox(height: 4),
              Text(
                c?.spikeMax.toStringAsFixed(2) ?? '—',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Colors.orange.shade800,
                ),
              ),
            ],
          ),
          const SizedBox(width: 16),
          // 手指離開 → 顯示保留的舊值,但一定要標示出來,
          // 不然會被當成這一次量測的即時數字。
          if (holding)
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.blueGrey.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.blueGrey.shade200),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.pause_circle_outline,
                      size: 14,
                      color: Colors.blueGrey.shade600,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        tr('k2_finger_off_hold'),
                        style: TextStyle(
                          fontSize: 10.5,
                          color: Colors.blueGrey.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          // 沉澱期:明確講「在等什麼」,不要放一個 0 或殘留的舊值誤導人
          else if (settling)
            Expanded(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.amber.shade300),
                ),
                child: Text(
                  // AGC 調整中(0.0.0.12)也算「手指在、數值還沒出來」,講清楚在等什麼
                  _adapter.agc.state == K2AgcState.adjusting
                      ? trParams('k2_agc_adjusting_hint', {
                          'lo': _adapter.agc.config.agcLoPct,
                          'hi': _adapter.agc.config.agcHiPct,
                          'sec': (_adapter.agc.config.agcTimeoutMs / 1000)
                              .toStringAsFixed(0),
                        })
                      : trParams('k2_settling', {
                          'dead': (_adapter.core.config.fingerDeadMs / 1000)
                              .toStringAsFixed(1),
                          'settle': (_adapter.core.config.settleSamples / 100)
                              .toStringAsFixed(1),
                        }),
                  style: TextStyle(fontSize: 11, color: Colors.amber.shade900),
                ),
              ),
            )
          else
            const Spacer(),
          // ── 推薦飲品:這一列最右邊 ──────────────────────────────────
          //
          // 停止量測時會自動彈窗,這顆是給「關掉之後再看一次」以及
          // 「量測中想即時盯著它變」用的 —— 所以**只要有拍就能開**,
          // 不必等量完。一拍都沒有時 disabled,免得開出一個全是 n/a 的框。
          const SizedBox(width: 10),
          OutlinedButton.icon(
            onPressed: canPreview ? _showDrinkPreview : null,
            icon: const Icon(Icons.local_cafe_outlined, size: 15),
            label: Text(tr('k2_drink_btn')),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              textStyle: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  // ── ① 即時數值 + 短期 HRV ─────────────────────────────────────
  /// 定長量測的開關 + 狀態(側欄最上方)。
  ///
  /// 放在側欄而不是標題列:它只管左欄這些數值,放在它作用的範圍內最不會誤解;
  /// 而且標題列已經有快捷鈕 + 輸入框 + 實際涵蓋 + 存快照 + 進料計數,再塞會 overflow。
  /// [headInRolling]:滾動模式下波形前面接著開頭段(空轉 + 沉澱)—— 這時也顯示「隱藏空轉段」。
  /// [hasLift]:固定版提早結束、有抬起點 L —— 顯示「隱藏抬手段」。
  Widget _fixedSwitch(
    K2FixedView? fx, {
    bool headInRolling = false,
    bool hasLift = false,
  }) {
    final lines = <({String text, Color color})>[];
    if (_fixedMode) {
      if (fx == null) {
        lines.add((text: tr('k2_fixed_waiting'), color: Colors.grey.shade500));
      } else {
        final got = (fx.filledSamples / 100).toStringAsFixed(1);
        if (fx.sealed) {
          lines.add((
            text: trParams('k2_fixed_frozen', {'sec': _shortSec}),
            color: Colors.green.shade700,
          ));
        } else if (fx.ended) {
          lines.add((
            text: tr('k2_fixed_ended'),
            color: Colors.blueGrey.shade600,
          ));
          lines.add((
            text: trParams('k2_fixed_short', {'got': got}),
            color: Colors.orange.shade800,
          ));
        } else {
          lines.add((
            text: trParams('k2_fixed_collecting', {
              'got': got,
              'sec': _shortSec,
            }),
            color: Colors.blue.shade700,
          ));
        }
        // 可信度與原因 —— 沒過的條件逐條列出;有位置的(空洞、SQI 輪次)
        // 同時標在波形上,拍數不足沒有位置,只寫在這裡。
        final m = fx.metrics;
        final conf = m.confidenceByPulse;
        lines.add((
          text: trParams('k2_fixed_conf', {'conf': conf}),
          color: _confColor(conf),
        ));
        // 乾淨比例(v0.0.0.8 的可信度依據):≥ 80% 灰、65~80% 橘、< 65% 紅
        final shareColor =
            _cleanShareColor(m.cleanShare) ?? Colors.grey.shade600;
        lines.add((
          text: trParams('k2_fixed_conf_clean', {'pct': _cleanSharePct(m)}),
          color: shareColor,
        ));
        // SQI 沒過:最多 rough(比例看整個窗,SQI 看「現在」)
        if (!m.sqiOk) {
          lines.add((
            text: trParams('k2_fixed_conf_sqi', {
              'ok': fx.sqiOkRounds,
              'n': fx.rounds,
            }),
            color: Colors.orange.shade800,
          ));
        }
        // 拍數是先決條件:乾淨拍不到 9 就直接 very rough
        if (m.beats < Max30102HrvCalculator.minBeatsForHrv) {
          lines.add((
            text: trParams('k2_fixed_conf_beats', {
              'n': m.beats,
              'min': Max30102HrvCalculator.minBeatsForHrv,
            }),
            color: Colors.red.shade700,
          ));
        }
        final anomalyColor = shareColor; // 空洞列表沿用乾淨比例的顏色
        if (m.rrGaps > 0) {
          final secs = [
            for (int i = 0; i + 1 < fx.pts.length; i++)
              if (fx.pts[i + 1].startAbs != fx.pts[i].endAbs)
                '${((fx.pts[i + 1].startAbs - fx.pts[i].endAbs) / 100).toStringAsFixed(2)}s',
          ];
          lines.add((
            text: trParams('k2_fixed_conf_gaps', {
              'n': m.rrGaps,
              'list': secs.join(', '),
            }),
            color: anomalyColor,
          ));
        }
        // SQI 在定長窗裡是「窗內多數票」,所以把原始比例一起亮出來讓人自己判斷。
        if (fx.rounds > 0) {
          lines.add((
            text: trParams('k2_fixed_sqi_rounds', {
              'ok': fx.sqiOkRounds,
              'n': fx.rounds,
            }),
            color: Colors.grey.shade600,
          ));
        }
        if (fx.rebases > 0) {
          lines.add((
            text: trParams('k2_fixed_rebased', {'n': fx.rebases}),
            color: Colors.orange.shade800,
          ));
        }
        if (fx.preMissing) {
          lines.add((
            text: tr('k2_fixed_pre_missing'),
            color: Colors.grey.shade500,
          ));
        }
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Transform.scale(
              scale: 0.8,
              alignment: Alignment.centerLeft,
              child: Switch(
                value: _fixedMode,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: (b) => setState(() => _fixedMode = b),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              tr('k2_fixed_mode'),
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        // 空轉段的開關:定長模式真的還原到開頭時、或滾動模式畫面上接著開頭段時才出現。
        if ((_fixedMode && fx != null && !fx.preMissing) ||
            (!_fixedMode && headInRolling))
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Tooltip(
              message: tr('k2_hide_dead_tip'),
              child: FilterChip(
                label: Text(
                  tr('k2_hide_dead'),
                  style: const TextStyle(fontSize: 10),
                ),
                selected: _hideDead,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onSelected: (b) => setState(() => _hideDead = b),
              ),
            ),
          ),
        // 抬手段的開關:只有提早結束(有 L 點)時才出現,定長 / 滾動都適用。
        if (hasLift)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Tooltip(
              message: tr('k2_hide_lift_tip'),
              child: FilterChip(
                label: Text(
                  tr('k2_hide_lift'),
                  style: const TextStyle(fontSize: 10),
                ),
                selected: _hideLift,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onSelected: (b) => setState(() => _hideLift = b),
              ),
            ),
          ),
        for (final l in lines)
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text(l.text, style: TextStyle(fontSize: 10, color: l.color)),
          ),
        // 關閉時說明零點在哪 —— 沒有這句,第一個看到的人一定會以為漏算了 3.5 秒。
        if (!_fixedMode)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              trParams('k2_fixed_hint', {'sec': _shortSec}),
              style: TextStyle(fontSize: 9, color: Colors.grey.shade500),
            ),
          ),
      ],
    );
  }

  /// 滾動模式的開頭區塊 —— 定長窗沒開時也要看得到空轉 / 沉澱 / 方向判定。
  /// 索引相對「還原段 + waveIr」接起來之後的第 0 筆。
  List<({int from, int to, K2HeadBand kind})> _headBands(
    K2FixedWindow fw,
    int total,
  ) {
    final pre = fw.preIr.length;
    final dead = fw.deadSamples < pre ? fw.deadSamples : pre;
    final agcEnd = dead + fw.agcSamples < pre ? dead + fw.agcSamples : pre;
    final orientEnd = (pre + fw.firstBatchLen).clamp(pre, total);
    return [
      if (dead > 0) (from: 0, to: dead, kind: K2HeadBand.dead),
      if (agcEnd > dead) (from: dead, to: agcEnd, kind: K2HeadBand.agc),
      if (pre > agcEnd) (from: agcEnd, to: pre, kind: K2HeadBand.settle),
      if (orientEnd > pre)
        (from: pre, to: orientEnd, kind: K2HeadBand.orientWait),
      if (total > orientEnd)
        (from: orientEnd, to: total, kind: K2HeadBand.normal),
    ];
  }

  /// 區塊語意([K2HeadBand])→ 畫面上的顏色與文字。
  /// 定長窗模組刻意不 import material(才能被純 Dart 測試直接用),所以配色在這裡。
  List<({int from, int to, String label, Color color})> _paintBands(
    List<({int from, int to, K2HeadBand kind})> src,
  ) {
    return [
      for (final b in src)
        (
          from: b.from,
          to: b.to,
          // 區塊上直接標它實際多長 —— 判定花了多久(0.5s 還是 3.2s)一眼看得到。
          label: switch (b.kind) {
            K2HeadBand.dead => trParams('k2_band_dead', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(1),
            }),
            K2HeadBand.agc => trParams('k2_band_agc', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(1),
            }),
            K2HeadBand.settle => trParams('k2_band_settle', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(1),
            }),
            K2HeadBand.orientWait => trParams('k2_band_orient', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(1),
            }),
            K2HeadBand.normal => tr('k2_band_normal'),
            K2HeadBand.tail => trParams('k2_band_tail', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(2),
              'n': _shortSec,
            }),
            K2HeadBand.gap => trParams('k2_band_gap', {
              'sec': ((b.to - b.from) / 100).toStringAsFixed(2),
            }),
            K2HeadBand.sqiBad => tr('k2_band_sqi_bad'),
          },
          // 問題點比開頭那幾塊深,一眼就分得出「流程階段」與「出問題的地方」
          color: switch (b.kind) {
            K2HeadBand.dead => Colors.red.withValues(alpha: 0.14),
            K2HeadBand.agc => Colors.teal.withValues(alpha: 0.14),
            K2HeadBand.settle => Colors.orange.withValues(alpha: 0.12),
            K2HeadBand.orientWait => Colors.blue.withValues(alpha: 0.10),
            K2HeadBand.normal => Colors.transparent,
            K2HeadBand.tail => Colors.grey.withValues(alpha: 0.22),
            K2HeadBand.gap => Colors.redAccent.withValues(alpha: 0.30),
            K2HeadBand.sqiBad => Colors.purpleAccent.withValues(alpha: 0.22),
          },
        ),
    ];
  }

  Widget _liveAndShortHrv() {
    final c = _adapter.latest; // 狀態旗標(手指 / SQI / 沉澱中)看原始的
    final v = _adapter.displayCompute; // 數值看這個 —— 手指離開時是保留的舊值
    final holding = _adapter.holding;
    // 短期窗一律先拿「帶索引的拍」,值與連續性都從它導出 → 三者保證同一批
    // ── 唯一的分流點:定長模式改吃凍結的那一份,其餘程式一字不動 ──────
    //    滾動路徑(pointsRecentSeconds / hrvRecentSeconds / displayTroughs)
    //    刻意保持原樣,它是定長模式的對照組。
    final fx = _fixedMode ? _fixedView() : null;
    final shortPts = fx?.pts ?? _adapter.pointsRecentSeconds(_shortSec);
    final shortHrv = fx != null ? fx.hv : _adapter.hrvRecentSeconds(_shortSec);
    final shortRr = [for (final p in shortPts) p.rr];
    // 軟體端(Strapi)要的衍生欄位 —— 用**同一批** shortPts/shortHrv 算,
    // 保證畫面上的 SDNN 跟 pns/stress 那些是同一段資料導出來的。
    // 每秒算一次:Lomb-Scargle 約 250 個頻率 × 35 拍、FFT 4096 點,都可忽略。
    // 定長模式下這一份是凍結窗自己算好的(而且有 memo,不會每秒重算)。
    final metrics =
        fx?.metrics ??
        Max30102VitalsMetrics.compute(
          pts: shortPts,
          hv: shortHrv,
          sqiOk: c?.sqiOk ?? false,
          settling: c?.settling ?? false,
          bpm: v?.bpm,
          ir: _adapter.waveIr,
        );
    // ── 固定 30 秒對照:30 秒到了才一次算(= server 預設的算法)──────────────
    //    與 server 的 strapi 區塊同一套取法:傳計算窗起訖 → 乾淨比例連頭尾也算。
    final fr = _adapter.fixedResult;
    final metricsFx = fr == null
        ? null
        : Max30102VitalsMetrics.compute(
            pts: fr.compute.rrPoints,
            hv: fr.compute.hrv,
            sqiOk: fr.compute.sqiOk,
            settling: false,
            bpm: fr.compute.bpm,
            ir: fr.windowIr,
            spanStart: fr.windowStartAbs,
            spanEnd: fr.windowEndAbs,
          );
    // ── 波形圖的輸入:定長 / 滾動兩條路在這裡收斂成同一組變數 ──────────
    //
    // 開頭那 3.5 秒(空轉 + 沉澱 + 方向判定)**兩種模式都要看得到** ——
    // 滾動模式只在「這次量測還沒長到超過視窗長度」時成立,一旦超過,畫面本來
    // 就只剩尾端那 N 秒,開頭沒有東西可畫(下面的條件會自動不成立)。
    final fw = _adapter.fixedWindow;
    final headInRolling =
        fx == null &&
        fw.preIr.isNotEmpty &&
        _adapter.waveBase == fw.base && // 波形沒被裁過 → 頭還在陣列裡
        _adapter.waveIr.length <= _shortSec * 100;
    final preLen = fx != null
        ? fx.chartIr.length - fx.ir.length - fx.tailLen
        : (headInRolling ? fw.preIr.length : 0);

    // ── 隱藏空轉段:把陣列開頭那一截整個拿掉,索引全部往前移 ────────────
    //    只是顯示上的裁切 —— 那段資料本來就沒有進入任何計算。
    final dropHead = (_hideDead && preLen > 0)
        ? math.min(fw.deadSamples, preLen)
        : 0;
    final headLen = preLen - dropHead; // 裁切後,開頭段還剩多長
    // 還原段(空轉 + 沉澱)的長度。定長模式的開頭段 preLen 還多了判定段
    // (窗從「計入」才開始),事件線的位置要以還原段的尾端(= 沉澱結束)為準。
    final rollLen = fx != null ? fw.preIr.length : preLen;
    final rollEnd = rollLen - dropHead; // 裁切後,沉澱結束在圖上的位置

    // ── 事件標記:核心裡那幾個精確的瞬間 ────────────────────────────
    //
    // ⚠️ 「沉澱結束」「開始累積待釋放」「開始判定」是**同一個瞬間** ——
    //    核心的沉澱期 return 寫在計算之前,所以那段連 _compute() 都不會跑,
    //    自然沒有 R、沒有投票;_pendingOut 也是從沉澱結束那一批才開始累加。
    //    三件事收斂成一條線,不必畫三條。
    //
    // 「釋放」= 方向鎖定那一刻,把壓著的整段一次吐出(= 第一批輸出的尾端)。
    //
    // 「baseline 可信起點」= 陣列開頭 + 半個 baseline 視窗。置中移動平均在
    //    陣列最前面取不到左半邊 → 那 1 秒的 baseline 是偏的,去趨勢後會凸一塊。
    //    這正是「釋放出來最前面 0.x 秒波形異常大」的來源 —— 核心自己不受影響
    //    (它緩衝裡有沉澱期那 200 筆當左緣前後文),問題只在畫圖端。
    //    接上還原的開頭之後,釋放段不再位於陣列左緣,那個假凸起就會消失。
    final baselineWin = (100 / _adapter.core.config.bandLowHz).round();
    // ⚠️ **只有「有開頭段」或「定長模式」時才標。** 平常的滾動視窗維持原樣 ——
    //    這次要做的是「把前面還原出來」,後面本來就看得到的東西不該被動到。
    final showEvents = fx != null || preLen > 0;
    // ⚠️ 時間標籤一律用「距手指偵測」的絕對秒數(所以用 preLen 不是 headLen)——
    //    裁掉空轉段只是把畫面往後挪,事件發生的時刻不會因此改變。
    //    但**位置**要用裁切後的 headLen,否則線會畫錯地方。
    final chartEvents = !showEvents
        ? const <({int at, String label, Color color})>[]
        : <({int at, String label, Color color})>[
            if (headLen > 0 && rollEnd > 0) ...[
              (
                at: rollEnd,
                label: trParams('k2_ev_settled', {
                  'sec': (rollLen / 100).toStringAsFixed(2),
                }),
                color: Colors.lightBlueAccent.withValues(alpha: 0.75),
              ),
              if (fw.firstBatchLen > 0)
                (
                  at: rollEnd + fw.firstBatchLen,
                  label: trParams('k2_ev_release', {
                    'sec': ((rollLen + fw.firstBatchLen) / 100).toStringAsFixed(
                      2,
                    ),
                  }),
                  color: Colors.greenAccent.withValues(alpha: 0.75),
                ),
            ],
            (
              at: baselineWin ~/ 2,
              label: trParams('k2_ev_baseline_ok', {
                'sec': (baselineWin / 2 / 100).toStringAsFixed(2),
              }),
              color: Colors.white.withValues(alpha: 0.45),
            ),
          ];
    // 多了開頭段 → 圖要變寬才放得下(裁掉空轉段之後就再縮回來)。
    // 定長模式再多留窗後的前後文(_waveTail):寬度固定,不隨後文長出來而縮放。
    final waveSamples =
        (fx != null
            ? preLen + fx.needSamples + _waveTail
            : preLen + _shortSec * 100) -
        dropHead;
    // 「N 秒前」參考線:比目前視窗小的那幾檔(視窗 30s → 畫 10s/20s 線,
    //  最左緣本身就是 30s,不另外畫)。波形圖與 RR 趨勢圖用同一組 → 兩張圖對得起來。
    final marks = [
      for (final s in _secOptions)
        if (s < _shortSec) s,
    ];
    // 佈局(對應示意圖):最上一列切視窗;下方左右分欄 —
    //   左(黃)= 垂直資料面板;右(綠)= 上波形、下 RR趨勢+Poincaré(藍)
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── 即時數值:橫排一列,擺在最上面 ────────────────────────────
        // 心率 / 血氧 / 手指 / SQI / spike 原本是直向擠在側欄最上方,
        // 佔掉約 150px 的欄高。橫排之後側欄那段高度全部還給 HRV 與衍生指標,
        // 而且這五個值本來就該一眼掃過去,不需要垂直排列。
        _liveValuesBar(c, v, holding, shortPts.isNotEmpty),
        _stockRow(),
        const SizedBox(height: 8),
        SizedBox(
          height: _sec1Height,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ── 黃:左側垂直資料面板 ──
              _sidePanel([
                _fixedSwitch(
                  fx,
                  headInRolling: headInRolling,
                  hasLift: fr?.liftAbs != null,
                ),
                const Divider(height: 14),
                Text(
                  trParams(_fixedMode ? 'k2_hrv_fixed' : 'k2_hrv_short', {
                    'sec': _shortSec,
                  }),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                // 短期不顯示拍數/對數:拍數上面已有、對數因近似成連續而恆為 N/N
                _kvList(shortHrv, shortRr.length, showCounts: false),
                const Divider(height: 18),
                Text(
                  '軟體端衍生 (Strapi)',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                _strapiPanel(metrics),
              ]),
              const SizedBox(width: 8),
              // ── 固定 30 秒對照欄:同一份原始資料,並排比數字 ──
              _fixedPanel(fr, metricsFx),
              const SizedBox(width: 8),
              // ── 綠:右側(上波形 / 下 RR趨勢+Poincaré)──
              Expanded(
                child: Column(
                  children: [
                    // ── 波形圖上方的對照開關:原始 IR(白)──
                    Row(
                      children: [
                        for (final (label, on, set) in [
                          (
                            tr('k2_toggle_raw_ir'),
                            _showRawIr,
                            (bool b) => _showRawIr = b,
                          ),
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 6, bottom: 4),
                            child: FilterChip(
                              label: Text(
                                label,
                                style: const TextStyle(fontSize: 10),
                              ),
                              selected: on,
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                              onSelected: (b) => setState(() => set(b)),
                            ),
                          ),
                      ],
                    ),
                    // 波形圖吃剩餘空間 → 拖曳把手變高時，只有它長大。
                    // 照原版 max30102_waveform_chart2 的做法:用 sampleVersionNotifier
                    // 讓波形自己以樣本速率(~10Hz)重繪,不必整頁 rebuild;
                    // 谷標點也在 builder 內每次重算(不能在外層凍結,否則標點不會跟著動)。
                    Expanded(
                      child: ValueListenableBuilder<int>(
                        // 定長模式聽 growVersion:收滿之後它就不再遞增 → 波形
                        // 一次都不重繪。「畫面真的靜止」本身就是凍結的證明。
                        valueListenable: _fixedMode
                            ? _adapter.fixedWindow.growVersion
                            : _adapter.sampleVersionNotifier,
                        builder: (context, ver, _) {
                          // ⚠️ **波形與谷標點必須在 builder 內組**(10Hz),
                          //    不能在外層算好傳進來(外層是 1Hz 的整頁 rebuild)——
                          //    否則波形往前滑、標點卻停在原地,一秒才跳一次。
                          //    定長模式的資料是靜態的,走同一條路不受影響。
                          final srcIr =
                              fx?.chartIr ??
                              (headInRolling
                                  ? <int>[...fw.preIr, ..._adapter.waveIr]
                                  : _adapter.waveIr);
                          final srcRed =
                              fx?.chartRed ??
                              (headInRolling
                                  ? <int>[...fw.preRed, ..._adapter.waveRed]
                                  : _adapter.waveRed);
                          // 谷標點是「陣列索引」,前面接了開頭段就要整批往後平移。
                          final srcTroughs =
                              fx?.chartTroughs ??
                              [
                                for (final t in _adapter.displayTroughs())
                                  t + preLen,
                              ];
                          // 固定 30 秒的谷:絕對位置 → 圖上索引。兩個核心的絕對位置規則相同,
                          // 換算照即時版那份(定長 = abs − base + 開頭段;滾動 = abs − waveBase + 開頭段)。
                          int toChart(int abs) => fx != null
                              ? abs + fw.preIr.length - fw.base
                              : abs - _adapter.waveBase + preLen;
                          bool onChart(int i) => i >= 0 && i < srcIr.length;
                          // 隱藏抬手段:陣列只留到 L(含),之後的索引一律不畫。只是顯示上的裁切。
                          final liftAt = (_hideLift && fr?.liftAbs != null)
                              ? toChart(fr!.liftAbs!) + 1
                              : null;
                          final keepTo =
                              (liftAt != null && liftAt > dropHead && liftAt < srcIr.length)
                                  ? liftAt
                                  : srcIr.length;
                          final srcTroughsAlt = [
                            for (final a in fr?.compute.troughAbs ?? const <int>[])
                              if (onChart(toChart(a))) toChart(a),
                          ];
                          // 底部時間線要標數字的 RR(起谷, 終谷)→ 圖上索引。
                          // 定長照定長窗自己的換算(abs − base + 開頭段長度,同 chartTroughs);
                          // 滾動照波形陣列,前面接了開頭段就整批平移。
                          List<({int from, int to})> spans(
                            K2FixedView? v,
                            K2FixedWindow w,
                            List<({int from, int to})> rolling,
                          ) {
                            if (v == null) {
                              return [
                                for (final s in rolling)
                                  (from: s.from + preLen, to: s.to + preLen),
                              ];
                            }
                            final off = w.preIr.length - w.base;
                            return [
                              for (final p in v.pts)
                                (from: p.startAbs + off, to: p.endAbs + off),
                            ];
                          }

                          List<({int from, int to})> cut(
                            List<({int from, int to})> s,
                          ) => [
                            for (final x in s)
                              if (x.from >= dropHead && x.to < keepTo)
                                (from: x.from - dropHead, to: x.to - dropHead),
                          ];
                          final srcSpans = spans(fx, fw, _adapter.displaySpans());
                          final srcSpansAlt = [
                            for (final p in fr?.compute.rrPoints ?? const <HrvRrPoint>[])
                              if (onChart(toChart(p.startAbs)) &&
                                  onChart(toChart(p.endAbs)))
                                (from: toChart(p.startAbs), to: toChart(p.endAbs)),
                          ];
                          // 固定 30 秒的計算窗起訖、提早結束時的抬起點 L 與切點(L − 154)
                          final fxEvents = <({int at, String label, Color color})>[
                            if (fr != null)
                              for (final (abs, label, color) in [
                                (fr.windowStartAbs, tr('k2_ev_fx_start'), const Color(0xFFFFD740)),
                                (fr.windowEndAbs, tr('k2_ev_fx_end'), const Color(0xFFFFD740)),
                                if (fr.liftAbs != null) ...[
                                  (fr.liftAbs!, tr('k2_ev_fx_lift'), Colors.pinkAccent),
                                  (
                                    fr.liftAbs! - Max30102K2Fixed30.hold,
                                    tr('k2_ev_fx_cut'),
                                    Colors.pinkAccent.withValues(alpha: 0.7),
                                  ),
                                ],
                              ])
                                if (onChart(toChart(abs)) &&
                                    toChart(abs) >= dropHead &&
                                    toChart(abs) < keepTo)
                                  (at: toChart(abs) - dropHead, label: label, color: color),
                          ];
                          final srcBands = fx != null
                              ? fx.bands
                              : (headInRolling
                                    ? _headBands(fw, srcIr.length)
                                    : const <
                                        ({int from, int to, K2HeadBand kind})
                                      >[]);
                          return K2WaveChart(
                            // ⚠ shouldRepaint 不比對 ir:切換開關時 displaySamples
                            //   與 version 可能都沒變 → 不換 key 波形不會更新。
                            // ⚠ 不可以把 keepTo 本身放進 key:它隨樣本每筆都在長,
                            //   key 一直換 = 圖每 0.1 秒重建一次(縮放 / 點選全被清掉)。
                            key: ValueKey(
                              '$_fixedMode/${preLen > 0}/$dropHead/${keepTo < srcIr.length}',
                            ),
                            ir: srcIr.sublist(dropHead, keepTo),
                            red: srcRed.sublist(dropHead, keepTo),
                            // 定長模式:IR 那條線直接畫核心的 newIrWave(= server 送出的
                            // wave);還沒到的位置(開頭段、右邊資料未齊)圖自己算。
                            irWave: fx?.chartWave.sublist(
                              dropHead,
                              math.min(keepTo, fx.chartWave.length),
                            ),
                            troughs: [
                              for (final t in srcTroughs)
                                if (t >= dropHead && t < keepTo) t - dropHead,
                            ],
                            troughsAlt: [
                              for (final t in srcTroughsAlt)
                                if (t >= dropHead && t < keepTo) t - dropHead,
                            ],
                            rrSpans: cut(srcSpans),
                            rrSpansAlt: cut(srcSpansAlt),
                            showRawIr: _showRawIr,
                            // 圖上第 0 筆的絕對位置(點選的谷靠它記住,滾動時直線才跟得住):
                            // 定長 = 定長窗的換算(abs − base + 開頭段)反過來,再加上裁掉的空轉段;
                            // 滾動 = 波形陣列的起點,前面接了開頭段就往前推 preLen(再加回裁掉的空轉段)。
                            absOffset: fx != null
                                ? fw.base - fw.preIr.length + dropHead
                                : _adapter.waveBase - preLen + dropHead,
                            bands: _paintBands([
                              for (final b in srcBands)
                                if (b.to > dropHead && b.from < keepTo)
                                  (
                                    from: b.from > dropHead ? b.from - dropHead : 0,
                                    to: math.min(b.to, keepTo) - dropHead,
                                    kind: b.kind,
                                  ),
                            ]),
                            events: [
                              for (final e in chartEvents)
                                if (e.at < keepTo - dropHead) e,
                              ...fxEvents,
                            ],
                            version: ver,
                            markSeconds: preLen > 0 ? const [] : marks,
                            displaySamples: waveSamples,
                            windowSeconds: (waveSamples / 100).round(),
                            baselineWindow:
                                (100 / _adapter.core.config.bandLowHz).round(),
                            lowpassWindow: Max30102Signal.lowpassWindow(
                              Max30102Config.samplingRateHz,
                              _adapter.core.config.bandHighHz,
                            ),
                            trimWindow: 9,
                            promRatio: _adapter.core.config.promRatio,
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 6),
                    // ── 藍:RR 趨勢 + Poincaré ── 固定高,不隨拖曳變大
                    SizedBox(
                      height: 175,
                      child: Max30102HrvChartView(
                        rr: shortRr,
                        cont: _adapter.contOf(shortPts),
                        hv: shortHrv,
                        markSeconds: marks, // 與上方波形圖同一組秒數線
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        _resizeHandle(_sec1Height, (v) => _sec1Height = v),
        // ── 公式帶入:送給 LLM 的欄位逐一攤開 ──────────────────────────
        // 吃同一份 metrics → 滾動模式每秒更新、定長模式停在量測結束那一刻,
        // 而且數字與左側欄、② 投票表、送出的 JSON 是同一份。
        const SizedBox(height: 10),
        K2FormulaPanel(
          metrics: metrics,
          beats: shortPts.length + 1,
          fixedMode: fx != null,
          seconds: _shortSec,
          // 「?」視窗開著時跟著更新(同推薦飲品視窗的機制)
          listenable: _adapter,
          liveRows: () {
            final cur = _currentMetrics();
            return cur == null
                ? null
                : k2FormulaRows(cur.metrics, beats: cur.beats);
          },
        ),
        // ── LF 窗長對照實驗:全寬 ────────────────────────────────────
        // 不放側欄的理由:10 個窗 + 基準 + 統計在 215px 寬裡一定要捲,
        // 而這一塊的重點就是「一眼看完整個分布」。全寬才排得下兩欄。
        const SizedBox(height: 10),
        _lfExperimentPanelWide(),
        const SizedBox(height: 10),
        _breathHoldPanel(),
      ],
    );
  }

  /// 憋氣血氧曲線 —— 驗證波長用。
  ///
  /// 為什麼要憋氣:血氧的校正曲線綁定波長,仿製模組若用了波長偏掉的 LED,
  /// 數字會系統性偏移而看起來完全正常。但在 99% 附近曲線很平(靈敏度只有
  /// 中段的 1/8),兩片板子擠在一起看不出差 —— **要把血氧壓下去才分得出來**。
  Widget _breathHoldPanel() {
    final rec = _adapter.breathHold;
    final c = _adapter.latest;
    final orientLabel = switch (c?.orient) {
      K2ChannelOrient.normal => tr('k2_orient_normal'),
      K2ChannelOrient.swapped => tr('k2_orient_swapped'),
      _ => '',
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(4),
      ),
      child: AnimatedBuilder(
        animation: rec,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  tr('k2_bh_title'),
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(width: 12),
                // 未開始 → 只能「開始」;錄製中 → 可標記恢復呼吸、可結束
                if (!rec.active)
                  FilledButton.tonal(
                    onPressed: () => rec.start(
                      _adapter.core.totalSamples,
                      orientLabel: orientLabel,
                    ),
                    child: Text(tr('k2_bh_start')),
                  )
                else ...[
                  FilledButton.tonal(
                    onPressed: rec.resumeT == null
                        ? () => rec.markResume(_adapter.core.totalSamples)
                        : null,
                    child: Text(tr('k2_bh_resume')),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: rec.stop,
                    child: Text(tr('k2_bh_stop')),
                  ),
                ],
                const SizedBox(width: 8),
                TextButton(
                  onPressed: rec.clear,
                  child: Text(tr('k2_bh_clear')),
                ),
                const Spacer(),
                Text(
                  tr('k2_bh_hint'),
                  style: TextStyle(fontSize: 9, color: Colors.grey.shade600),
                ),
              ],
            ),
            if (rec.abortReason != null)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  tr('k2_bh_abort'),
                  style: TextStyle(fontSize: 10, color: Colors.orange.shade800),
                ),
              ),
            const SizedBox(height: 6),
            SizedBox(
              height: 180,
              child: K2BreathHoldChart(
                rec: rec,
                lang: LocalizationService().currentLanguage,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 黃框:左側垂直資料面板(比照原本 `_buildChart2Panel` 的定寬側欄)。
  Widget _sidePanel(List<Widget> children) => SizedBox(
    width: 215,
    child: Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(4),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    ),
  );

  // ── 可信度(v0.0.0.8 三級)的顯示共用 ─────────────────────────────────

  /// good 綠 / rough 橘 / very rough 紅。
  Color _confColor(String conf) => switch (conf) {
        'good' => Colors.green.shade700,
        'rough' => Colors.orange.shade800,
        _ => Colors.red.shade700,
      };

  /// 乾淨比例的顏色,門檻與 confidence 同一組:≥ 80% 不上色、65~80% 橘、< 65% 紅。
  Color? _cleanShareColor(double share) =>
      share < VitalsMetrics.confidenceRoughCleanShare
          ? Colors.red.shade700
          : (share < VitalsMetrics.confidenceGoodCleanShare
                ? Colors.orange.shade800
                : null);

  String _cleanSharePct(VitalsMetrics m) =>
      '${(m.cleanShare * 100).toStringAsFixed(0)} %';

  /// 固定 30 秒對照欄 —— 同一批原始資料,30 秒到了才一次找谷(= server 預設的算法)。
  ///
  /// 階段 / 倒數照 server 的 `phase` / `remainingSec`;結果出來前數值一律「—」。
  /// [m] 用計算窗起訖算(乾淨比例連頭尾沒拍的兩段也算),與 server 的 strapi 同一套。
  Widget _fixedPanel(K2Fixed30Result? r, VitalsMetrics? m) {
    // 圖上固定版一律金色;白底上用深一點的金,才看得清楚
    const gold = Color(0xFFB8860B);
    final k = _adapter.coreFixed;
    final c = r?.compute;
    final phase = switch (k.phase) {
      K2Phase.waiting => tr('k2_f30_phase_waiting'),
      K2Phase.measuring =>
        trParams('k2_f30_phase_measuring', {'sec': k.remainingSec ?? 0}),
      K2Phase.done => tr('k2_f30_phase_done'),
      K2Phase.aborted => tr('k2_f30_phase_aborted'),
    };
    return _sidePanel([
      Text(
        tr('k2_f30_title'),
        style: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.bold,
          color: gold,
        ),
      ),
      Text(
        tr('k2_f30_note'),
        style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
      ),
      const Divider(height: 14),
      _kv(
        tr('k2_f30_phase'),
        phase,
        color: k.phase == K2Phase.aborted ? Colors.red.shade700 : null,
        api: 'phase',
      ),
      // 提示另起一行:值那一欄沒有 Flexible,長句子放在值裡會撐爆 215px 的側欄
      if (k.phase == K2Phase.aborted || k.phase == K2Phase.done)
        Text(
          tr(k.phase == K2Phase.done
              ? 'k2_f30_done_hint'
              : (k.abortReason == K2AbortReason.agcFailed
                  ? 'k2_f30_abort_hint_agc'
                  : 'k2_f30_abort_hint')),
          style: TextStyle(
            fontSize: 10,
            color: k.phase == K2Phase.aborted
                ? Colors.red.shade700
                : Colors.grey.shade600,
          ),
        ),
      const Divider(height: 14),
      ..._agcRows(),
      const Divider(height: 14),
      Text(
        tr('k2_f30_hrv_title'),
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 4),
      _kvList(c?.hrv, c?.rr.length ?? 0, showCounts: false),
      const Divider(height: 18),
      _kv(
        'confidence',
        m?.confidenceByPulse ?? '—',
        color: m == null ? null : _confColor(m.confidenceByPulse),
        api: 'confidence',
      ),
      _kv(
        tr('k2_f30_clean_share'),
        m == null ? '—' : _cleanSharePct(m),
        color: m == null ? null : _cleanShareColor(m.cleanShare),
      ),
      _kv(tr('k2_f30_beats'), m == null ? '—' : '${m.beats} (≥ 9)'),
      _kv('SQI', c == null ? '—' : (c.sqiOk ? 'OK' : '✗')),
      _kv(
        tr('k2_f30_spo2'),
        c?.spo2 == null ? '—' : '${c!.spo2!.toStringAsFixed(1)} %',
        api: 'spo2',
      ),
      _kv(tr('k2_f30_orient'), c == null ? '—' : c.orient.name),
      if (r?.liftAbs != null) _kv(tr('k2_f30_lift'), '#${r!.liftAbs}'),
      const SizedBox(height: 6),
      Text(
        tr('k2_f30_rule'),
        style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
      ),
    ]);
  }

  /// AGC 區塊(0.0.0.12):狀態、兩路電流、兩路 DC、失敗原因、韌體自救補寫次數。
  /// 與 server 的 `agc` 區塊同一份來源(固定核心那一份 AGC,即時核心跟隨它)。
  /// 值一律是固定長度的短字串(電流 `0x50 16.0mA`、DC `55.2 %`),放得進 215px 的側欄;
  /// 標籤那一欄由 [_kv] 包 Flexible + 省略號。
  List<Widget> _agcRows() {
    final a = _adapter.agc;
    final on = a.enabled;
    String led(int v) =>
        '0x${v.toRadixString(16).padLeft(2, '0')} ${(v * 0.2).toStringAsFixed(1)}mA';
    String pct(double? p) => p == null ? '—' : '${p.toStringAsFixed(1)} %';
    // 落在目標帶內不上色、帶外橘色 —— 一眼看出是哪一路沒調到
    Color? pctColor(double? p) => (p == null ||
            (p >= a.config.agcLoPct && p <= a.config.agcHiPct))
        ? null
        : Colors.orange.shade800;
    final state = switch (a.state) {
      K2AgcState.idle => tr('k2_agc_state_idle'),
      K2AgcState.adjusting => tr('k2_agc_state_adjusting'),
      K2AgcState.locked => tr('k2_agc_state_locked'),
      K2AgcState.failed => tr('k2_agc_state_failed'),
    };
    return [
      Text(
        tr('k2_agc_title'),
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
      ),
      Text(
        on
            ? trParams('k2_agc_target', {
                'lo': a.config.agcLoPct,
                'hi': a.config.agcHiPct,
              })
            : tr('k2_agc_off'),
        style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
      ),
      const SizedBox(height: 2),
      _kv(
        tr('k2_agc_state'),
        state,
        color: switch (a.state) {
          K2AgcState.locked => Colors.green.shade700,
          K2AgcState.failed => Colors.red.shade700,
          K2AgcState.adjusting => Colors.orange.shade800,
          K2AgcState.idle => null,
        },
        api: 'agc.state',
      ),
      _kv(tr('k2_agc_led_ir'), led(a.ledIr), api: 'agc.ledIr'),
      _kv(tr('k2_agc_led_red'), led(a.ledRed), api: 'agc.ledRed'),
      _kv(
        tr('k2_agc_dc_ir'),
        pct(a.dcIrPct),
        color: pctColor(a.dcIrPct),
        api: 'agc.dcIrPct',
      ),
      _kv(
        tr('k2_agc_dc_red'),
        pct(a.dcRedPct),
        color: pctColor(a.dcRedPct),
        api: 'agc.dcRedPct',
      ),
      if (a.failReason != null)
        _kv(
          tr('k2_agc_fail'),
          a.failReason!.name,
          color: Colors.red.shade700,
          api: 'agc.failReason',
        ),
      if (a.fwRecoverCount > 0)
        _kv(
          tr('k2_agc_fw_recover'),
          '${a.fwRecoverCount}',
          color: Colors.orange.shade800,
          api: 'agc.fwRecoverCount',
        ),
    ];
  }

  /// 側欄的一列:左標籤、右數值。
  ///
  /// [api] 是這個值在整合方介面(aquivio-strapi / aquivio-station)裡的欄位名,
  /// 用小灰字標在標籤後面。給的話畫面上會長成 `SDNN (sdnn)` —— 對接時
  /// 不用再回頭查對照表。沒有對應欄位就不要給。
  Widget _kv(String k, String v, {Color? color, String? api}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: RichText(
            overflow: TextOverflow.ellipsis,
            text: TextSpan(
              style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
              children: [
                TextSpan(text: k),
                if (api != null)
                  TextSpan(
                    text: '  ($api)',
                    style: TextStyle(
                      fontSize: 9.5,
                      color: Colors.blueGrey.shade300,
                      fontFamily: 'monospace',
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          v,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.bold,
            fontFamily: 'monospace',
            color: color,
          ),
        ),
      ],
    ),
  );

  /// 0~100 分的分數**撞到量表的邊**時回傳標記(`⤓` 底 / `⤒` 頂),否則空字串。
  ///
  /// 為什麼需要:那四個分數(pns / ans / stress / activity)全都是 clamp 出來的,
  /// 撞邊時畫面上會出現 `0.0` 或 `100.0` —— **看起來像極端生理讀數,其實是
  /// 「這個值已經沒有解析度」**。實測 mean_hr 59 → activity 恆為 0.0、
  /// LF/HF 0.23(量表下緣 0.25,只低 8%)→ ans 夾成 0.0。
  ///
  /// [score] 為 null 就不標(那是「算不出來」,不是撞邊,兩件事不能混)。
  /// 邊界值來自 [Max30102VitalsMetrics] 的公式,**判斷全用 UI 手上已有的輸入,
  /// 不改交接核心**。
  String _railMark(double? score, double? input, double lo, double hi) {
    if (score == null || input == null) return '';
    if (input <= lo) return ' ⤓';
    if (input >= hi) return ' ⤒';
    return '';
  }

  /// HRV 統計:**垂直列**(左標籤右數值),放進側欄用。
  /// [showCounts]:短期(UI 切窗)→ false;長期(核心算)→ true。
  Widget _kvList(HrvStats? hv, int beats, {bool showCounts = true}) {
    if (hv == null) {
      return Text(
        trParams('k2_hrv_insufficient', {'beats': beats}),
        style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _kv(
          tr('k2_hrv_score'),
          hv.hrvScore.toStringAsFixed(0),
          color: Colors.purple,
        ),
        // api: 整合方(aquivio-strapi / aquivio-station)介面裡的欄位名。
        // 標在這裡是為了讓「我們的名字」與「他們的名字」一眼對得起來 ——
        // 沒標 api 的欄位代表對方介面沒有要,不是我們漏給。
        _kv('SDNN', '${hv.sdnn.toStringAsFixed(1)} ms', api: 'sdnn'),
        _kv('RMSSD', '${hv.rmssd.toStringAsFixed(1)} ms', api: 'rmssd'),
        _kv('pNN50', '${hv.pnn50.toStringAsFixed(0)} %'),
        _kv('SD1', hv.sd1.toStringAsFixed(1)),
        _kv('SD2', hv.sd2.toStringAsFixed(1)),
        _kv(tr('k2_mean_rr'), '${hv.meanRr.toStringAsFixed(0)} ms'),
        _kv(
          tr('k2_mean_hr'),
          '${hv.meanHr.toStringAsFixed(0)} bpm',
          api: 'mean_hr',
        ),
        if (showCounts) ...[
          _kv(tr('k2_beats_total'), '${hv.beats} / 300'),
          _kv(
            tr('k2_valid_pairs'),
            '${hv.pairs}/${hv.totalPairs}'
            '${hv.totalPairs > hv.pairs ? trParams('k2_skipped', {'n': hv.totalPairs - hv.pairs}) : ""}',
            color: hv.totalPairs > hv.pairs ? Colors.orange.shade800 : null,
          ),
        ],
      ],
    );
  }

  // ══════════════════════════════════════════════════════════════
  // 軟體端(Strapi)衍生指標
  // ══════════════════════════════════════════════════════════════

  /// 整合方介面要的欄位 + 我們自己的判讀。**同一批 RR,兩種尺度。**
  ///
  /// 上半是實際送出去的(對齊 aquivio-vitals 的公式與單位);
  /// 下半是我們自己的 Kubios 式 z-score,不送出去,但判讀比較有依據。
  /// 兩套並排是刻意的 —— 之前只顯示我們那套,結果「看得到的」與
  /// 「送出去的」不一致,查問題時很容易誤判。
  ///
  /// 全部由 [Max30102VitalsMetrics] 從同一批 RR 算出來,這裡只負責顯示。
  Widget _strapiPanel(VitalsMetrics m) {
    String f(double? v, {int digits = 2}) =>
        v == null ? '—' : v.toStringAsFixed(digits);

    final spec = m.spectrum;

    // ── 撞邊偵測(見 [_railMark])────────────────────────────────────
    //
    // 四個分數的量表端點,直接對應 k2_vitals_metrics 的公式:
    //   pns      RMSSD 10ms → 0 分、80ms → 100 分
    //   ans      LF/HF 0.25 → 0 分、4.0 → 100 分
    //   activity mean_hr 60bpm → 0 分、140bpm → 100 分
    //   stress   自己不會撞邊(0.6/0.4 的加權本來就落在範圍內),但 ans 撞底時
    //            它的 40% 恆為 0 —— 這件事寫在說明行裡,不在數值旁標記。
    final rmssd = m.hrv?.rmssd;
    final meanHr = m.hrv?.meanHr;
    final lfHf = spec?.lfHf;
    final pnsRail = _railMark(m.pnsScore, rmssd, 10, 80);
    final ansRail = _railMark(m.ansScore, lfHf, 0.25, 4.0);
    final actRail = _railMark(m.activityScore, meanHr, 60, 140);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _kv('ln(RMSSD)', f(m.lnRmssd), api: 'ln_rmssd'),
        // ── 以下四個是 aquivio-vitals 的公式,0~100 分 ──────────────
        //    pns 就是 RMSSD、ans 就是 LF/HF、stress 是前兩者的組合、
        //    activity 就是心率。它們沒有引入新資訊,只是換尺度。
        _kv(
          '副交感',
          '${f(m.pnsScore, digits: 1)}$pnsRail',
          api: 'pns',
          color: pnsRail.isEmpty ? null : Colors.grey.shade400,
        ),
        _kv(
          '自律平衡',
          '${f(m.ansScore, digits: 1)}$ansRail',
          api: 'ans',
          color: ansRail.isEmpty ? null : Colors.grey.shade400,
        ),
        _kv('壓力', f(m.stressScore, digits: 1), api: 'stress'),
        _kv(
          '活動量',
          '${f(m.activityScore, digits: 1)}$actRail',
          api: 'activity',
          color: actRail.isEmpty ? null : Colors.grey.shade400,
        ),
        if (pnsRail.isNotEmpty || ansRail.isNotEmpty || actRail.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 2),
            child: Text(
              [
                if (ansRail.isNotEmpty)
                  '⚠ ans ${f(m.ansScore, digits: 1)} 是夾制的邊,不是極端讀數:'
                      'LF/HF ${f(lfHf)} 落在量表(0.25~4.0)之外。\n'
                      '  LF 只走 ${spec == null ? '?' : spec.lfCycles.toStringAsFixed(1)} 圈 '
                      '→ 這個值沒有解析度;stress 的 40% 也跟著失去意義',
                if (actRail.isNotEmpty)
                  '⚠ activity ${f(m.activityScore, digits: 1)} 是量表的邊:'
                      'mean_hr ${f(meanHr, digits: 1)} 落在 60~140bpm 之外。\n'
                      '  這與視窗長度無關 —— 靜息心率低於 60 的人這一欄恆為 0',
                if (pnsRail.isNotEmpty)
                  '⚠ pns ${f(m.pnsScore, digits: 1)} 是夾制的邊:'
                      'RMSSD ${f(rmssd, digits: 1)}ms 落在量表(10~80ms)之外',
              ].join('\n'),
              style: TextStyle(fontSize: 9, color: Colors.orange.shade800),
            ),
          ),
        _kv(
          '可信度',
          m.confidenceByPulse,
          api: 'confidence',
          color: _confColor(m.confidenceByPulse),
        ),
        // 乾淨比例 —— 不是送出去的欄位,是 confidence 的依據(v0.0.0.8)
        _kv(
          '乾淨比例',
          _cleanSharePct(m),
          color: _cleanShareColor(m.cleanShare),
        ),
        // SNR 版只當對照,不再送出(confidence_video 欄位改送與 confidence 同值)
        _kv('可信度(SNR,不送出)', m.confidenceVideo ?? '—'),
        _kv('SQI', '${m.sqi}', api: 'sqi'),
        _kv(
          '訊噪比',
          m.snrDb == null ? '—' : '${f(m.snrDb, digits: 1)} dB',
          api: 'snr_db',
        ),
        // ── 頻域:LF / HF 分開顯示,比值另外一列 ──────────────────────
        //
        // 為什麼要分開列:比值會把資訊丟掉。LF/HF 從 0.91 變成 2.42 可能是
        // LF 漲、也可能是 HF 掉,兩者的生理意涵完全不同(後者往往只是
        // 呼吸變淺)。只看比值分不出來,看絕對值就一目瞭然。
        //
        // 顏色編碼帶著判讀:HF 在 30 秒窗是**勉強可用**的(0.15Hz 週期只有
        // 6.7 秒,30 秒有 4.5 圈),LF 則完全不可用(0.04Hz 只走 1.2 圈)。
        // 所以 LF 與比值會被灰掉,HF 維持正常色 —— 灰不灰直接對應可不可信。
        // LF / HF 用**整合方的單位**(= 我們的 ms² × 1.024e-3),因為送出去的
        // 就是這個值。ms² 的原始值放在下面「我們自己的判讀」那一區,
        // 兩者名字不同、單位標明,不會混。
        _kv(
          'LF',
          spec == null ? '—' : spec.lfAquivio.toStringAsFixed(3),
          api: 'lf',
          color: (spec?.lfUsable ?? false) ? null : Colors.grey.shade400,
        ),
        _kv(
          'HF',
          spec == null ? '—' : spec.hfAquivio.toStringAsFixed(3),
          api: 'hf',
          color: (spec?.hfUsable ?? false) ? null : Colors.grey.shade400,
        ),
        // LF/HF 在 30 秒窗一定是 null。顯示原始值(灰)讓人看得到「它算得出來,
        // 只是不可信」,而不是一個看不出原因的空白。
        _kv(
          'LF/HF',
          spec == null
              ? '—'
              : (spec.lfUsable ? f(spec.lfHf) : '${f(spec.lfHf)} ⚠'),
          api: 'lf_hf',
          color: (spec?.lfUsable ?? false) ? null : Colors.grey.shade400,
        ),
        if (spec != null && !spec.lfUsable)
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 2),
            child: Text(
              // 圈數用**兩位**小數:HF 常常剛好卡在門檻附近(3.97 圈),
              // 一位小數會顯示成「4.0 圈,同樣不足」,看起來像判斷錯了。
              '⚠ LF 只走 ${spec.lfCycles.toStringAsFixed(2)} 圈'
              '(需 ≥${HrvSpectrum.minBandCycles.toStringAsFixed(0)})。'
              'HF 有 ${spec.hfCycles.toStringAsFixed(2)} 圈'
              '${spec.hfUsable ? ',是可用的那一半' : ',同樣不足'}。\n'
              '  數字照送(攝影機端也是 30 秒),可信度另以 lf_reliable 標明',
              style: TextStyle(fontSize: 9, color: Colors.orange.shade800),
            ),
          ),

        // ── 我們自己的判讀:同一批 RR,Kubios 式 z-score ──────────────
        //
        // 不送出去。上面那套是整合方的啟發式縮放(pns 就是 RMSSD、
        // ans 就是 LF/HF),這一套有常模依據,適合我們自己判斷。
        // 兩套並排,才看得出「送出去的」與「我們認為的」差在哪。
        const Divider(height: 14),
        Row(
          children: [
            Text(
              '我們自己的判讀',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.bold,
                color: Colors.blueGrey.shade600,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '不送出',
              style: TextStyle(fontSize: 9, color: Colors.grey.shade500),
            ),
          ],
        ),
        const SizedBox(height: 2),
        _kv('副交感 z', f(m.pns)),
        _kv('交感 z', f(m.sns)),
        _kv('自律平衡', f(m.ansTimeDomain)),
        _kv('壓力(Baevsky)', f(m.stress, digits: 1)),
        // 活動量的**靜息基準改成 50bpm**(送出去的那個是 60,不動)。
        //
        // 為什麼要這一列:整合方的 `activity = (mean_hr − 60)/80` 用固定 60bpm
        // 當「靜息」,但靜息心率 50 幾的人不少(坐著量更常見)——那些人送出去的
        // activity 會**恆為 0**,看起來像量壞了。50 起算至少分得出高低。
        //
        // ⚠️ 這只是換基準,不是更好的指標。真正對的做法是拿**這個人自己的**
        //    靜息心率當起點,但一次性量測拿不到那個基準。
        _kv(
          '活動量(50起算)',
          meanHr == null
              ? '—'
              : (((meanHr - 50) / 80).clamp(0.0, 1.0) * 100).toStringAsFixed(1),
        ),
        _kv('可信度(拍數)', m.confidence ?? '—'),
        _kv('LF', spec == null ? '—' : '${spec.lf.toStringAsFixed(0)} ms²'),
        _kv('HF', spec == null ? '—' : '${spec.hf.toStringAsFixed(0)} ms²'),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            '上半是實際送出去的(對齊 aquivio-vitals 的公式與單位);\n'
            '下半是同一批 RR 的 Kubios 式 z-score,兩者尺度不同,不可互比。',
            style: TextStyle(fontSize: 9, color: Colors.grey.shade500),
          ),
        ),
      ],
    );
  }

  // ══════════════════════════════════════════════════════════════
  // LF 窗長對照實驗
  // ══════════════════════════════════════════════════════════════

  /// 2 分鐘錄一段 → 用完整長度算基準,再切成 30 秒窗跟基準比。**全寬版**。
  ///
  /// 為什麼不是「量兩次」:兩次之間人的呼吸與狀態都變了,測到的差異
  /// 分不清是窗長造成的還是生理變化造成的。同一段切窗才是對照。
  Widget _lfExperimentPanelWide() {
    final exp = _adapter.lfExperiment;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: Colors.grey.shade300),
        borderRadius: BorderRadius.circular(4),
      ),
      child: ListenableBuilder(
        listenable: exp,
        builder: (context, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                const Text(
                  'LF 窗長對照實驗',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    exp.targetSeconds >= 300
                        ? '同一段錄 5 分鐘(國際標準長度),切成 30 秒窗與 2 分鐘窗跟全長比'
                        : '同一段錄 2 分鐘,切成 30 秒窗跟全長比',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: Colors.grey.shade600,
                    ),
                  ),
                ),
                // 錄製長度:錄製中不給改(改了進度條的分母會跳)。
                for (final s in K2LfExperiment.durationOptions)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: ChoiceChip(
                      label: Text(
                        '${s ~/ 60} 分鐘',
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: exp.targetSeconds == s,
                      visualDensity: VisualDensity.compact,
                      onSelected: exp.running
                          ? null
                          : (_) => setState(() => exp.targetSeconds = s),
                    ),
                  ),
                const SizedBox(width: 8),
                _lfExperimentAction(exp),
              ],
            ),
            if (exp.running) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: exp.progress, minHeight: 6),
              const SizedBox(height: 4),
              Text(
                '${exp.elapsedSeconds} / ${exp.targetSeconds} 秒'
                '  ·  已收 ${exp.collectedBeats} 拍'
                '  ·  手指請保持不動,中途離開會中止實驗',
                style: TextStyle(fontSize: 11, color: Colors.orange.shade800),
              ),
              // 途中的即時頻譜 —— 看得到「窗長變長時 LF/HF 怎麼變」,
              // 尤其是圈數爬過 4 的那一刻可信度會翻轉。那個過程本身就是
              // 這個實驗要展示的東西。
              if (exp.liveSpectrum != null) _lfLiveRow(exp.liveSpectrum!),
            ],
            if (!exp.running && exp.abortReason != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  switch (exp.abortReason!) {
                    'reset' =>
                      '⚠ 手指離開,核心已歸零 → 實驗中止'
                          '(兩段時間軸不能接起來,硬接會算出無意義的數字)',
                    'cancelled' => '已取消',
                    'insufficient' => '⚠ 拍數不足,算不出頻譜',
                    _ => '已停止',
                  },
                  style: TextStyle(fontSize: 11, color: Colors.orange.shade800),
                ),
              ),
            if (exp.result != null) _lfResultBody(exp.result!),
            if (exp.history.isNotEmpty) _lfHistoryBody(exp),
          ],
        ),
      ),
    );
  }

  /// 歷次錄製的摘要表。
  ///
  /// 為什麼需要它:實測發現**單次結果不能下結論** —— 第一次量到偏差中位數
  /// 75%(2/10 在 ±20% 內),第二次卻是 15%(7/10),兩次的結論完全相反。
  /// 連 2 分鐘的基準本身都從 1.06 跳到 1.97。所以要看的是**多次的分布**,
  /// 不是任何單獨一次。最下面那兩個範圍就是真正要回報的東西。
  Widget _lfHistoryBody(K2LfExperiment exp) {
    final h = exp.history;
    final bRange = exp.baselineRange;
    final mRange = exp.medianDevRange;

    Widget cell(
      String s,
      double w, {
      Color? color,
      bool bold = false,
      TextAlign align = TextAlign.right,
    }) => SizedBox(
      width: w,
      child: Text(
        s,
        textAlign: align,
        style: TextStyle(
          fontSize: 11,
          fontFamily: 'monospace',
          fontWeight: bold ? FontWeight.bold : FontWeight.normal,
          color: color,
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 16),
        Row(
          children: [
            Text(
              '歷次結果 (${h.length} 次)',
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
            ),
            const Spacer(),
            TextButton(
              onPressed: exp.clearHistory,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(fontSize: 11),
              ),
              child: const Text('清空歷史'),
            ),
          ],
        ),
        // 表頭
        Row(
          children: [
            cell('#', 26, align: TextAlign.left),
            cell('時間', 52),
            cell('長度', 46),
            cell('基準LF/HF', 74),
            cell('偏差中位數', 76),
            cell('偏差範圍', 76),
            cell('±20%內', 56),
            cell('拍數', 46),
          ],
        ),
        const SizedBox(height: 2),
        for (final r in h)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            child: Row(
              children: [
                cell('${r.index}', 26, align: TextAlign.left),
                cell(
                  '${r.time.hour.toString().padLeft(2, '0')}:'
                  '${r.time.minute.toString().padLeft(2, '0')}',
                  52,
                  color: Colors.grey.shade600,
                ),
                // 不同錄製長度的結果不能混著比 —— 標出來免得看串行
                cell(
                  '${r.targetSeconds ~/ 60} 分',
                  46,
                  color: Colors.blueGrey.shade400,
                ),
                cell(r.baselineLfHf.toStringAsFixed(2), 74, bold: true),
                cell(
                  '${r.medianAbsDevPct?.toStringAsFixed(0) ?? '—'}%',
                  76,
                  bold: true,
                  color: (r.medianAbsDevPct ?? 0) <= 20
                      ? Colors.green.shade700
                      : ((r.medianAbsDevPct ?? 0) <= 50
                            ? Colors.orange.shade800
                            : Colors.red.shade700),
                ),
                cell(
                  '${r.minAbsDevPct?.toStringAsFixed(0) ?? '—'}'
                  '~${r.maxAbsDevPct?.toStringAsFixed(0) ?? '—'}%',
                  76,
                  color: Colors.grey.shade700,
                ),
                cell('${r.within20}/${r.windowCount}', 56),
                cell('${r.beats}', 46, color: Colors.grey.shade600),
              ],
            ),
          ),
        if (h.length >= 2) ...[
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: Colors.blueGrey.shade50,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '跨次分布  ·  基準 LF/HF '
                  '${bRange!.$1.toStringAsFixed(2)}~${bRange.$2.toStringAsFixed(2)}'
                  '  ·  偏差中位數 '
                  '${mRange == null ? '—' : '${mRange.$1.toStringAsFixed(0)}~${mRange.$2.toStringAsFixed(0)}%'}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '基準本身若跨次差很多,代表連 2 分鐘的尺都在動;'
                  '偏差中位數若跨次差很多,代表「30 秒差多少」這件事本身不可預測。',
                  style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// 錄製途中的即時頻譜列。
  ///
  /// 重點是 LF 的圈數 —— 錄製開始時只有一兩圈(灰、✗),隨著窗長變長爬升,
  /// 過 4 之後翻成可信(綠、✓)。**同一段資料,只是看得更久,結論就不一樣**,
  /// 這正是整個實驗要說明的事,所以讓它在畫面上發生一次比看結果表更有感。
  Widget _lfLiveRow(HrvSpectrum s) {
    Widget item(String k, String v, {Color? color}) => Padding(
      padding: const EdgeInsets.only(right: 18),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$k ',
            style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
          ),
          Text(
            v,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              color: color,
            ),
          ),
        ],
      ),
    );

    final ok = s.lfUsable;
    final okColor = ok ? Colors.green.shade700 : Colors.grey.shade500;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          item('目前累積', '${s.spanSeconds.toStringAsFixed(0)}s'),
          item('LF/HF', s.lfHf.toStringAsFixed(2), color: okColor),
          item('LF', '${s.lf.toStringAsFixed(0)} ms²', color: okColor),
          item('HF', '${s.hf.toStringAsFixed(0)} ms²'),
          item(
            'LF 圈數',
            '${s.lfCycles.toStringAsFixed(1)} '
                '${ok ? "✓ 可信" : "✗ 需 ≥${HrvSpectrum.minBandCycles.toStringAsFixed(0)}"}',
            color: okColor,
          ),
        ],
      ),
    );
  }

  /// 右上角那顆按鈕:依狀態換成 開始 / 取消 / 再測一次。
  Widget _lfExperimentAction(K2LfExperiment exp) {
    if (exp.running) {
      return OutlinedButton(
        onPressed: exp.cancel,
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          textStyle: const TextStyle(fontSize: 12),
        ),
        child: const Text('取消'),
      );
    }
    if (exp.result != null) {
      return OutlinedButton(
        onPressed: exp.clear,
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          textStyle: const TextStyle(fontSize: 12),
        ),
        child: const Text('清除,再測一次'),
      );
    }
    return FilledButton.tonal(
      onPressed: () => exp.start(_adapter.core.totalSamples),
      style: FilledButton.styleFrom(
        visualDensity: VisualDensity.compact,
        textStyle: const TextStyle(fontSize: 12),
      ),
      child: const Text('開始 2 分鐘錄製'),
    );
  }

  /// 帶正負號的百分比。**先四捨五入再決定符號** —— 否則 −0.3 會顯示成「-0%」。
  static String _pct(double v) {
    final n = v.round();
    return '${n > 0 ? '+' : ''}$n%';
  }

  /// 結果本體:基準一列、10 個窗分兩欄、結論一列。
  Widget _lfResultBody(LfExperimentResult r) {
    final b = r.baseline;
    Color devColor(double d) {
      final a = d.abs();
      if (a <= 20) return Colors.green.shade700;
      if (a <= 50) return Colors.orange.shade800;
      return Colors.red.shade700;
    }

    Widget stat(String k, String v, {Color? color}) => Padding(
      padding: const EdgeInsets.only(right: 20),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$k ',
            style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
          ),
          Text(
            v,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              color: color,
            ),
          ),
        ],
      ),
    );

    Widget windowRow(LfWindow w) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Row(
        children: [
          SizedBox(
            width: 62,
            child: Text(
              '${w.startSec.toInt()}-${w.endSec.toInt()}s',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
            ),
          ),
          SizedBox(
            width: 50,
            child: Text(
              w.spec.lfHf.toStringAsFixed(2),
              textAlign: TextAlign.right,
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            ),
          ),
          SizedBox(
            width: 62,
            child: Text(
              // 先四捨五入再決定正負號 —— 直接 toStringAsFixed(0) 會讓
              // −0.3 顯示成「-0%」。
              _pct(w.lfHfDevPct),
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                fontWeight: FontWeight.bold,
                color: devColor(w.lfHfDevPct),
              ),
            ),
          ),
        ],
      ),
    );

    /// 一組窗:標題 + 表格(自動分欄,每欄最多 10 列)+ 該組的結論。
    Widget groupBlock(LfWindowGroup g) {
      final n = g.windows.length;
      final cols = math.max(2, (n / 10).ceil());
      final rows = (n / cols).ceil();
      final median = g.medianAbsDevPct ?? 0;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 8),
          Text(
            '${g.windowSeconds} 秒窗 ($n 個,每 ${g.stepSeconds} 秒滑動一次)',
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (int cIdx = 0; cIdx < cols; cIdx++) ...[
                if (cIdx > 0) const SizedBox(width: 24),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final w in g.windows.skip(cIdx * rows).take(rows))
                      windowRow(w),
                  ],
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            children: [
              stat(
                '偏差中位數',
                '${g.medianAbsDevPct?.toStringAsFixed(0) ?? '—'}%',
                color: median <= 20
                    ? Colors.green.shade700
                    : (median <= 50
                          ? Colors.orange.shade800
                          : Colors.red.shade700),
              ),
              stat(
                '偏差範圍',
                '${g.minAbsDevPct?.toStringAsFixed(0) ?? '—'}'
                    '~${g.maxAbsDevPct?.toStringAsFixed(0) ?? '—'}%',
              ),
              stat('±20% 內', '${g.within20}/$n'),
            ],
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 16),
        Wrap(
          children: [
            stat('基準', '${b.spanSeconds.toStringAsFixed(0)}s · ${b.beats} 拍'),
            stat('LF/HF', b.lfHf.toStringAsFixed(2)),
            stat('LF', '${b.lf.toStringAsFixed(0)} ms²'),
            stat('HF', '${b.hf.toStringAsFixed(0)} ms²'),
          ],
        ),
        for (int i = 0; i < r.groups.length; i++) ...[
          if (i > 0) const Divider(height: 14),
          groupBlock(r.groups[i]),
        ],
        // 錄 5 分鐘時會有 2 分鐘那一組 —— 它回答的是「我們前面一直拿來當基準
        // 的 2 分鐘,本身夠不夠格當基準」。這句話點出該怎麼讀那組數字。
        if (r.groups.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '2 分鐘窗那一組的偏差 = 「拿 2 分鐘當基準」本身的誤差有多大。'
              '若它也偏得多,代表先前用 2 分鐘當基準的那幾次實驗,尺本身就不準。',
              style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
            ),
          ),
      ],
    );
  }

  /// 高度拖曳把手(比照原本 `_buildResizeHandle2`)。
  Widget _resizeHandle(double h, void Function(double) onSet) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpDown,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (d) =>
            setState(() => onSet((h + d.delta.dy).clamp(200.0, 1200.0))),
        child: Container(
          height: 16,
          alignment: Alignment.center,
          child: Container(
            width: 48,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.shade400,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
      ),
    );
  }

  // ── ③ 晶片控制 ────────────────────────────────────────────────
  Widget _chipControl() {
    final cfg = _adapter.core.config;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _adapter.sendInit,
              icon: const Icon(Icons.power_settings_new, size: 16),
              label: Text(tr('k2_btn_init')),
            ),
            OutlinedButton.icon(
              onPressed: _adapter.sendQueryOnce,
              icon: const Icon(Icons.download, size: 16),
              label: Text(tr('k2_btn_query')),
            ),
            OutlinedButton.icon(
              onPressed: () => _adapter.sendReadReg(Max30102Protocol.kRegLedIr),
              icon: const Icon(Icons.search, size: 16),
              label: Text(tr('k2_btn_read_reg')),
            ),
            OutlinedButton.icon(
              onPressed: _adapter.applyLedCurrent,
              icon: const Icon(Icons.edit, size: 16),
              label: Text(tr('k2_btn_apply_led')),
            ),
            OutlinedButton.icon(
              onPressed: _adapter.sendReset,
              icon: const Icon(Icons.restart_alt, size: 16),
              label: Text(tr('k2_btn_reset')),
              style: OutlinedButton.styleFrom(foregroundColor: Colors.orange),
            ),
          ],
        ),
        const Divider(height: 20),
        Text(
          tr('k2_params_title'),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: Colors.grey.shade800,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            _numField(
              tr('k2_f_finger_threshold'),
              cfg.fingerThreshold,
              (v) => cfg.fingerThreshold = v,
              hint: tr('k2_f_finger_threshold_hint'),
            ),
            _numField(
              tr('k2_f_hr_min'),
              cfg.hrMin,
              (v) => cfg.hrMin = v,
              hint: trParams('k2_f_filter_hint', {
                'hz': cfg.bandLowHz.toStringAsFixed(2),
              }),
            ),
            _numField(
              tr('k2_f_hr_max'),
              cfg.hrMax,
              (v) => cfg.hrMax = v,
              hint: trParams('k2_f_filter_hint', {
                'hz': cfg.bandHighHz.toStringAsFixed(2),
              }),
            ),
            _dblField(
              tr('k2_f_prom_ratio'),
              cfg.promRatio,
              (v) => cfg.promRatio = v,
              hint: '0.05 ~ 2.0',
            ),
            // 計算窗已改成固定常數(500,不開放調)→ 這裡只顯示不給改
            _roField(
              tr('k2_f_compute_window'),
              '${Max30102Config.computeWindow}',
              tr('k2_f_fixed'),
            ),
            _numField(
              tr('k2_f_compute_every'),
              cfg.computeEvery,
              (v) => cfg.computeEvery = v,
              hint: '10 ~ ${Max30102Config.computeWindow}',
            ),
            _numField(
              tr('k2_f_finger_dead'),
              cfg.fingerDeadMs,
              (v) => cfg.fingerDeadMs = v,
              hint: '0 ~ 2000',
            ),
            _roField(
              tr('k2_f_settle_samples'),
              '${cfg.settleSamples}',
              tr('k2_f_settle_hint'),
            ),
            _numField(
              tr('k2_f_data_history'),
              cfg.dataHistoryMs,
              (v) => cfg.dataHistoryMs = v,
              hint: tr('k2_f_data_history_hint'),
            ),
            _numField(
              tr('k2_f_finger_off_batches'),
              cfg.fingerOffBatches,
              (v) => cfg.fingerOffBatches = v,
              hint: '1 ~ 100',
            ),
            _numField(
              tr('k2_f_led_red'),
              cfg.ledCurrentRed,
              (v) => cfg.ledCurrentRed = v,
              hint: '0 ~ 255',
            ),
            _numField(
              tr('k2_f_led_ir'),
              cfg.ledCurrentIr,
              (v) => cfg.ledCurrentIr = v,
              hint: '0 ~ 255',
            ),
            _numField(
              tr('k2_f_poll_interval'),
              _adapter.pollIntervalMs,
              (v) => _adapter.pollIntervalMs = v,
              hint: tr('k2_f_poll_hint'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _switchField(
              tr('k2_sw_searchback'),
              cfg.searchBackEnabled,
              (v) => cfg.searchBackEnabled = v,
            ),
            _switchField(
              tr('k2_sw_clean'),
              cfg.cleanEnabled,
              (v) => cfg.cleanEnabled = v,
            ),
            OutlinedButton.icon(
              onPressed: _checkSettings,
              icon: const Icon(Icons.rule, size: 15),
              label: Text(tr('k2_btn_check')),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const Divider(height: 20),
        Row(
          children: [
            Text(
              tr('k2_log_title'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Colors.grey.shade800,
              ),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () => setState(_adapter.logs.clear),
              icon: const Icon(Icons.delete_outline, size: 14),
              label: Text(tr('k2_clear_log')),
            ),
          ],
        ),
        Container(
          height: 220,
          width: double.infinity,
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: const Color(0xFF101418),
            borderRadius: BorderRadius.circular(4),
          ),
          child: ListView.builder(
            reverse: true,
            itemCount: _adapter.logs.length,
            itemBuilder: (_, i) {
              final line = _adapter.logs[_adapter.logs.length - 1 - i];
              return Padding(
                padding: const EdgeInsets.only(bottom: 1),
                child: Text(
                  line,
                  style: TextStyle(
                    fontSize: 10,
                    fontFamily: 'monospace',
                    height: 1.35,
                    color: _logColor(line),
                    // UI 註解用斜體 → 一眼分辨「這行是核心說的」還是「UI 加的」
                    fontStyle: line.contains('↳ UI:')
                        ? FontStyle.italic
                        : FontStyle.normal,
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // ── 小元件 ────────────────────────────────────────────────────
  /// [trailing] 會擺在**標題的同一列**(靠右)。
  /// 控制項併進標題列可以省下一整列的高度 —— 側欄本來就不夠高,
  /// 少一列就多看得到一列資料。
  Widget _sectionBox(String title, Widget child, {Widget? trailing}) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 16),
                  Expanded(child: trailing),
                ],
              ],
            ),
            const SizedBox(height: 8),
            child,
          ],
        ),
      ),
    );
  }

  /// [dim] = 這是保留的舊值 → 淡化顯示,與即時數值區分開。
  Widget _bigValue(
    String label,
    String? v,
    String unit,
    Color color, {
    bool dim = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              v ?? '—',
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.bold,
                color: dim ? color.withValues(alpha: 0.45) : color,
              ),
            ),
            const SizedBox(width: 3),
            Text(
              unit,
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
            ),
          ],
        ),
      ],
    );
  }

  /// 通道方向指示 —— **除錯用，這是這個 App 存在的理由之一**。
  ///
  /// 有些 MAX30102 模組把兩顆 LED 晶粒裝反(實測 8 片中 7 片如此),核心會
  /// 每次量測自己判定一次。沒有這個指示的話,只能從「波形晚兩秒出現」、
  /// 「血氧一開始是空的」這些間接現象去猜,插上板子看不出答案。
  ///
  /// 標題帶上目前的指標(見 [Max30102Config.channelModeDefault]),內容依指標決定:
  ///   · 指標 0(自動偵測)—— 判定中(灰)/ 正常(綠)/ 相反(橘)
  ///       判定中時沒有波形、沒有血氧,心率照給;相反 = 這片裝反了、核心已經轉正,
  ///       不是錯誤狀態但值得注意,所以用橘色而不是綠色
  ///   · 指標 1 —— 相反(橘),寫死,不看核心回報(沒手指時也不會跳回「判定中」)
  ///   · 指標 2 —— 不變(綠),同上
  /// 標題分得出「判定出來的相反」與「指標寫死的相反」,看快照時才知道是哪一種。
  Widget _orientFlag(K2ChannelOrient o) {
    final mode = _adapter.core.config.channelMode;
    final shown = switch (mode) {
      Max30102Config.channelModeSwapped => K2ChannelOrient.swapped,
      Max30102Config.channelModeNormal => K2ChannelOrient.normal,
      _ => o,
    };
    final (String key, Color bg, Color fg) = switch (shown) {
      K2ChannelOrient.unknown => (
        'k2_orient_unknown',
        Colors.grey.shade300,
        Colors.grey.shade600,
      ),
      K2ChannelOrient.normal => (
        mode == Max30102Config.channelModeNormal
            ? 'k2_orient_unchanged'
            : 'k2_orient_normal',
        Colors.green.shade100,
        Colors.green.shade800,
      ),
      K2ChannelOrient.swapped => (
        'k2_orient_swapped',
        Colors.orange.shade100,
        Colors.orange.shade900,
      ),
    };
    final modeLabel = mode == Max30102Config.channelModeAuto
        ? tr('k2_orient_mode_auto')
        : trParams('k2_orient_mode_fixed', {'n': '$mode'});
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${tr('k2_orient')} · $modeLabel',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            tr(key),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: fg,
            ),
          ),
        ),
      ],
    );
  }

  Widget _flag(String label, bool ok) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: ok ? Colors.green.shade100 : Colors.grey.shade300,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(
            ok ? 'OK' : '—',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: ok ? Colors.green.shade800 : Colors.grey.shade600,
            ),
          ),
        ),
      ],
    );
  }

  // ══════════════════════════════════════════════════════════════
  // 設定檢查 → 寫進日誌
  // ══════════════════════════════════════════════════════════════
  //
  // 呈現原則(交接時對方也會這樣接):
  //   ① **先原封輸出核心回傳的東西** —— severity / field / message / applied
  //      一個字都不改。對方看到的跟核心說的完全一致,不會被 UI 的轉譯誤導。
  //   ② **再補一行 UI 自己的註解** —— 例如「這對應畫面上哪個欄位」。
  //      這是呈現層的加值,所以標明「↳ UI:」與原始訊息區分開。

  /// 這個欄位對應畫面上哪個控制項(純 UI 知識,核心不會也不該知道)。
  ///
  /// 存的是**欄位標籤的翻譯 key**而非寫死字串 —— 日誌裡提到的欄位名必須跟
  /// 畫面上那個輸入框的 label 完全一致,否則切成英文後會叫使用者去找一個
  /// 畫面上根本不存在的中文欄位。
  static const Map<String, String> _fieldToLabelKey = {
    'fingerThreshold': 'k2_f_finger_threshold',
    'hrMin': 'k2_f_hr_min',
    'hrMax': 'k2_f_hr_max',
    'promRatio': 'k2_f_prom_ratio',
    'computeEvery': 'k2_f_compute_every',
    'fingerDeadMs': 'k2_f_finger_dead',
    'dataHistoryMs': 'k2_f_data_history',
    'fingerOffBatches': 'k2_f_finger_off_batches',
    'ledCurrentRed': 'k2_f_led_red',
    'ledCurrentIr': 'k2_f_led_ir',
  };

  /// 對應到開關而非輸入框的欄位(措辭不同:「開關」而非「欄位」)。
  static const Map<String, String> _switchToLabelKey = {
    'searchBackEnabled': 'k2_sw_searchback',
    'cleanEnabled': 'k2_sw_clean',
  };

  /// 只有 UI 會用、核心不讀的欄位 —— 畫面上沒有對應控制項。
  static const Set<String> _uiOnlyFields = {
    'spo2SmoothFactor',
    'hrSmoothFactor',
  };

  /// 組出「這個欄位在畫面上叫什麼」;畫面上沒有對應控制項就回 null。
  String? _uiLabelFor(String field) {
    final fieldKey = _fieldToLabelKey[field];
    if (fieldKey != null) {
      return trParams('k2_chk_field_ref', {'label': tr(fieldKey)});
    }
    final switchKey = _switchToLabelKey[field];
    if (switchKey != null) {
      return trParams('k2_chk_switch_ref', {'label': tr(switchKey)});
    }
    if (_uiOnlyFields.contains(field)) return tr('k2_chk_ui_smooth');
    return null;
  }

  static const Map<ConfigSeverity, String> _sevMark = {
    ConfigSeverity.error: '🔴',
    ConfigSeverity.warn: '🟠',
    ConfigSeverity.info: 'ℹ️',
  };

  /// 日誌一行的顏色。原始訊息依 severity 上色,UI 註解用灰藍(次要資訊)。
  Color _logColor(String line) {
    if (line.startsWith('   ↳ UI:')) return Colors.blueGrey.shade300;
    if (line.startsWith('🔴')) return Colors.redAccent.shade100;
    if (line.startsWith('🟠')) return Colors.orangeAccent.shade100;
    if (line.startsWith('ℹ️')) return Colors.lightBlueAccent.shade100;
    if (line.contains('✅')) return Colors.greenAccent;
    if (line.contains('⚙') || line.contains('──')) return Colors.white70;
    return Colors.greenAccent;
  }

  /// 跑一次設定檢查,把結果寫進下方日誌。
  /// 用 [Max30102SettingLimits.check](**不改值**),讓使用者先看到問題再自己決定;
  /// 核心那邊每次進料都會 enforce,所以就算不理會也不會壞。
  void _checkSettings() {
    final issues = Max30102SettingLimits.check(_adapter.core.config);
    // info 不是問題,只是提醒 → 標題的數字只算真正要處理的那些,
    // 不然「設定檢查:1 則」配上一則純說明,看起來像出事了。
    final problems = issues
        .where((e) => e.severity != ConfigSeverity.info)
        .length;
    final notes = issues.length - problems;

    if (problems == 0) {
      _adapter.log(
        notes == 0
            ? tr('k2_chk_all_ok')
            : trParams('k2_chk_all_ok_notes', {'notes': notes}),
      );
    } else {
      _adapter.log(
        trParams('k2_chk_problems', {
          'problems': problems,
          'notes': notes > 0
              ? trParams('k2_chk_notes_tail', {'notes': notes})
              : '',
        }),
      );
    }

    for (final e in issues) {
      // ① 原始:核心回傳什麼就印什麼(applied 為空代表沒有東西要處置 → 不加尾巴)
      final tail = e.applied.isEmpty ? '' : ' → ${e.applied}';
      _adapter.log('${_sevMark[e.severity]} [${e.field}] ${e.message}$tail');
      // ② UI 註解:對應到畫面上哪裡
      final where = _uiLabelFor(e.field);
      if (where != null) {
        _adapter.log(trParams('k2_chk_ui_ref', {'where': where}));
      }
    }
  }

  /// 唯讀欄位:核心固定不開放調的常數,只顯示不給改。
  Widget _roField(String label, String value, String hint) {
    return SizedBox(
      width: 140,
      child: TextFormField(
        key: ValueKey('ro$label$value'),
        initialValue: value,
        readOnly: true,
        enabled: false,
        decoration: InputDecoration(
          labelText: label,
          helperText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 10,
          ),
        ),
        style: const TextStyle(fontSize: 12),
      ),
    );
  }

  /// 小數欄位(promRatio 之類)。改完一樣自動跑一次設定檢查。
  Widget _dblField(
    String label,
    double value,
    void Function(double) onSet, {
    String? hint,
  }) {
    return SizedBox(
      width: 140,
      child: TextFormField(
        key: ValueKey('$label$value'),
        initialValue: value.toString(),
        decoration: InputDecoration(
          labelText: label,
          helperText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 10,
          ),
        ),
        style: const TextStyle(fontSize: 12),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        onFieldSubmitted: (s) {
          final v = double.tryParse(s.trim());
          if (v == null) return;
          setState(() => onSet(v));
          _checkSettings(); // 改完立刻回報,不用等使用者自己按
        },
      ),
    );
  }

  /// 開關型設定(布林,沒有範圍問題,但值得在日誌留一筆)。
  Widget _switchField(String label, bool value, void Function(bool) onSet) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Switch(
          value: value,
          onChanged: (v) {
            setState(() => onSet(v));
            _adapter.log(
              trParams('k2_sw_log', {
                'label': label,
                'state': v ? tr('k2_state_on') : tr('k2_state_off'),
              }),
            );
            _checkSettings();
          },
        ),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }

  Widget _numField(
    String label,
    int value,
    void Function(int) onSet, {
    String? hint,
  }) {
    return SizedBox(
      width: 140,
      child: TextFormField(
        key: ValueKey('$label$value'),
        initialValue: '$value',
        decoration: InputDecoration(
          labelText: label,
          helperText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 10,
          ),
        ),
        style: const TextStyle(fontSize: 12),
        keyboardType: TextInputType.number,
        onFieldSubmitted: (s) {
          final v = int.tryParse(s.trim());
          if (v == null) return;
          setState(() => onSet(v));
          _checkSettings(); // 改完立刻回報,不用等使用者自己按
        },
      ),
    );
  }
}
