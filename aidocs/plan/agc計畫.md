# AGC 計畫（LED 電流自動調整）

> 加入版本：0.0.0.12-fixed30s（2026-12-17）
> 最後修改：0.0.0.12-fixed30s（2026-12-17）
> 狀態：**計畫，尚未實作**

## 目的

展場（尤其冬天的日本）常有人量不到。現在 LED 電流固定在 `0x24`（7.2 mA），每個人手指的透光差異很大，DC 從 25% 到 56% 滿刻度都有；更低的人連手指門檻 50000（約 19%）都過不了。

AGC 在每次量測開始前，把兩路 ADC 的 DC 各自調到 **50~60% 滿刻度**，鎖定後整段量測不再變動。

⚠️ AGC 只能補「DC 太低 / 太高」。脈搏本身弱（灌流低）時，AC/DC 比值與電流無關，AGC 救不了。

### 配合的韌體

`C:\Users\AQUIVIO\Desktop\STM32Cube_project\Expand\Expand_V1_nucleo_L432kc`（NUCLEO-L432KC 擴充板），MAX30102 程式在 `Expand_V1/App/Src/max30102.c`、`App/Inc/max30102.h`。以下行為都是查這份程式確認的（2026-12-17，`main` = `77e7f8f`）：

| 項目 | 韌體行為 |
|---|---|
| init（`MAX30102_Init()`） | 兩顆 LED 都寫 `0x24`，`SPO2_CONFIG = 0x27`（ADC 4096 nA、100 Hz、411 µs、18-bit） |
| 通道順序（`MAX30102_SWAP_LED = 0`） | 原樣送出 FIFO：封包前 3 bytes = 槽 1（`0x0C` 驅動的那顆），由上位對調 |
| 收集（`MAX30102_AutoPoll()`） | 每 100 ms 對齊 PPG_RDY、burst 讀 FIFO，**保留最新一筆不讀**（晚 10 ms），累積在 MCU 緩衝（`MAX30102_BURST_MAX = 24` 筆） |
| `WRITE_REG`（sub `0x01`） | 呼叫 `MAX30102_WriteReg()` 但**不看回傳值**，回應原封回聲 → 回聲不代表寫進去了 |
| `READ_REG`（sub `0x02`） | 回應 `[6]` = 讀回值 |
| 自救（`MAX30102_RecoverI2C()`） | I²C 失敗或等 PPG_RDY 超過 16 ms，**連續第 3 次**時執行 → 重跑 init → LED 回 `0x24`，**不通知上位**；連續 5 次轉離線（5 秒探測一次） |
| reset（sub `0x03`） | 晶片回 POR、LED 關，並設 `max30102_halted` 停止輪詢與自救，只有 re-init 能解除 |
| re-init（sub `0x04`） | `RecoverI2C()` → init（LED 回 `0x24`），解除 `halted` |

---

## 1. 流程

兩個模式（fixed30 / realtime）共用同一份 AGC 判斷，插在同一個位置：**空轉之後、沉澱之前**。

```
等手指（LED 0x24，門檻 30000）
  → 空轉 1.5 秒（照舊丟棄，避開按壓斜坡）
  → AGC（最多 3 + 2 = 5 秒）
      ├ 兩路都鎖定 → 沉澱 2 秒 → fixed30：30 秒倒數 / realtime：開始輸出
      └ 5 秒內沒鎖定 → 失敗
          · LED 立刻寫回 0x24
          · fixed30：phase = aborted、abortReason = agcFailed，等 init
          · realtime：agc.state = failed，不輸出數值，直到手指離開
```

時間（真實時鐘）：

| 情況 | 空轉 | AGC | 沉澱 | 開始倒數 |
|---|---|---|---|---|
| 順利 | 1.5 | 約 1.8 | 2 | 約 5.3 秒 |
| 剛好 3 秒內 | 1.5 | 3 | 2 | 6.5 秒 |
| 用到延長 | 1.5 | 5 | 2 | **8.5 秒（最長）** |

---

## 2. AGC 判斷

### 每一批都判斷，兩路各自獨立

基本節拍 = 上位每次 `QUERY_FIFO` 拿回的一批（約 100 ms、約 10 筆）。

```
每一批、每一路：
  寫入後的前 2 批           → 丟掉（可能混有寫入前取的樣本，原因見下）
  批平均落在 50~60% 外      → 馬上按比例重算並寫入；這一路「連續達標」歸零
  批平均落在 50~60% 內      → 累積；滿 0.4 秒全在範圍內 = 達標 1 次
  連續達標 3 次（1.2 秒）   → 這一路鎖定
兩路都鎖定 → 進沉澱
```

- **不等窗結束才調**：窗內任何一批跑出範圍就立刻調。
- 兩路分屬不同時槽點亮，調一路理論上不影響另一路；鎖定的那一路不再動。
- **為什麼丟 2 批**：韌體每 100 ms 收集一次、再保留最新一筆，所以一包回應裡的樣本，年齡在 10~120 ms 之間（收集與上位詢問的相位不固定）。寫入後的下一包（約 50~70 ms 後）一定混有寫入前的樣本；再下一包（約 150~170 ms 後）最舊的樣本也晚於寫入。丟 2 批 ≈ 200 ms，每次調整一輪約 0.3 秒。
- 前提：呼叫端在收到寫入要求後、**下一次 `QUERY_FIFO` 之前**把寫入送出（serial 輪詢本來就是一問一答，自然成立）。晶片收到寫入後從哪一筆開始用新電流 —— **待上機驗證**。

### 補多少電流

```
新電流 = 目前電流 × 55% ÷ 實測 DC%
```

- 假設 DC 與電流成正比（datasheet 沒保證，**待上機驗證**）。成立的話一次就很接近，通常 1~2 次進範圍。
- 實測接近飽和（≥ 99%）時比例失準 → 直接減半。
- 實測接近 0 → 直接拉到上限。
- 至少變動 1 格，避免算出來等於原值而卡住。

### 電流夾制（防溢位）

- 合法範圍 `0x01 ~ 0xFF`（datasheet Table 8：每格 0.2 mA，`0xFF` = 51.0 mA typical；`0x00` = 關）。
- **先夾再轉 byte**：256 不會變 `0x00`、257 不會變 `0x01`。
- 所有 LED 寫入走同一個出口，送出前再夾一次。
- datasheet 註腳：*"Actual measured LED current for each part can vary widely due to the trimming methodology."* —— 每顆實際電流差很多，所以用閉迴路看 DC，不看電流值本身。
- datasheet：*"0 to 50mA with proper supply voltage"*，VLED+ 最低 3.1 V。我們供 3.3 V，高電流時實際電流可能達不到設定值 —— **待上機驗證**。

### 寫哪一顆：跟著 `channelMode`

目前 `channelModeDefault = 1`（強制對調）：

| 暫存器 | FIFO 位置 | 核心標籤 | 用途 |
|---|---|---|---|
| `0x0C` | 槽 1（前 3 bytes） | `ir` | 找谷 → HR / HRV、手指偵測 |
| `0x0D` | 槽 2（後 3 bytes） | `red` | SpO2 |

AGC 以「標籤 → 槽位 → 暫存器」換算，**不可寫死**。指標改成 2（正常）時，`ir` 對 `0x0D`。

### AGC 期間的樣本

- 另存在 AGC 自己的緩衝，**不進量測緩衝**。
- 失敗時把每一步（時間、兩路電流、兩路 DC%）寫進日誌，App 也顯示得到。
- 鎖定後清掉；量測緩衝從沉澱期重新收（一次性量測）。

---

## 3. 手指門檻

| 階段 | 門檻 | 理由 |
|---|---|---|
| 等手指（`0x24`） | **30000** | 實測沒手指時 8000~11000（公司、`0x24`），約 3 倍餘裕 |
| 空轉 + AGC | **30000** | DC 本來就卡在 3~5 萬的人，用 50000 會一放上去就被判離開 |
| 鎖定後到量完 | **50000** | DC 已被拉到 50~60%（約 13~16 萬），遠高於門檻 |

已知限制：

- **電流超過約 `0xA4`（32.8 mA）後，量測中可能判不出手指離開。** 推法：沒手指 11000 × 放大倍數 ≥ 50000 → 倍數約 4.5 → 7.2 mA × 4.5 ≈ 32.8 mA。上限仍照規格 `0xFF`，風險留到上機觀察。
- AGC 進行中手指拿開、電流已被拉高時可能判不出離開 → AGC 會加到上限，5 秒後以失敗收場，不會卡住。
- 30000 是否適用所有環境（展場燈光）尚未確認。

---

## 4. 回到 `0x24` 的時機

| 時機 | 誰寫 |
|---|---|
| 手指離開（倒數前或量測中） | server / App 主動寫回（只在已經不是 `0x24` 時寫） |
| AGC 失敗 | server / App 立刻寫回（否則電流停在高檔，沒手指的讀數可能高於 30000，偵測不到手指離開） |
| 量完送 init（sub `0x04`） | 韌體 `MAX30102_Init()` 自己寫回 `0x24`，上位只要把記錄歸位 |
| 送 reset（sub `0x03`） | 晶片回 POR（LED 關），下次 init 時回到 `0x24` |

---

## 5. 韌體自救的偵測與補寫

韌體 `MAX30102_RecoverI2C()`（I²C 或 PPG_RDY 連續失敗第 3 次時自動執行）會重跑 `MAX30102_Init()`，把 LED 打回 `0x24`、清掉 MCU 累積緩衝，**不通知上位**。另外 `WRITE_REG` 的回應是原封回聲，不代表真的寫進去。

做法：

- 鎖定後到量完，每 **1 秒**送一次 `READ_REG` 讀回 `0x0C` / `0x0D`（兩者輪流）。
- 讀回值 ≠ 鎖定值 → 寫回鎖定值、繼續量測，次數記在 `agc.fwRecoverCount`、寫日誌。
- 代價：每秒多一輪約 30 ms 的問答。韌體累積緩衝可存 24 筆（240 ms），不會漏資料。
- 已知影響：自救瞬間 DC 有階躍，帶通濾波會振鈴約 1.5 秒，那段可能出假谷，靠既有 RR 分類濾掉一部分。這狀況目前沒發生過。

---

## 6. 對外回報

### `agc` 區塊（`/vitals` 與 `/stream` 都有，兩個模式都有）

AGC 相關的資訊全部放這裡，上位只看這一塊。

```json
"agc": {
  "state": "idle",          // idle | adjusting | locked | failed
  "ledIr": 36,              // 目前暫存器值 0~255（核心標籤 ir 那一路）
  "ledRed": 36,             // 同上（red 那一路）
  "dcIrPct": 54.2,          // 最近一批平均 ADC，佔滿刻度 %
  "dcRedPct": 57.8,
  "failReason": null,       // agcFailedIr | agcFailedRed | agcFailedBoth
  "fwRecoverCount": 0       // 鎖定後偵測到韌體自救、補寫的次數
}
```

- `idle`：等手指 / 空轉中 / feed 模式。
- feed 模式：server 沒有串口可寫 → **AGC 不啟動**，維持 `0x24`，行為與現在相同，`state` 固定 `idle`。

### fixed30

- AGC 失敗：`phase = aborted`、`abortReason = agcFailed`（只有這一個值，詳情看 `agc.failReason`）。
- 既有 `abortReason = fingerRemoved` 不變。

### realtime

- 沒有 `phase` / `abortReason`，只靠 `agc` 區塊。
- ⚠️ 舊的站台頁面（World Gym）不看 `agc` → AGC 失敗時只會看到 `bpm` 一直沒出來。

---

## 7. 參數（`Max30102Config`，全部納入 `k2_setting_limits`）

| 參數 | 預設 | 說明 |
|---|---|---|
| `fingerThreshold` | **30000**（原 50000） | 等手指 + 空轉 + AGC 期間 |
| `fingerOffThresholdLocked` | 50000 | 鎖定後判斷手指離開 |
| `agcEnabled` | true | 快照重放、測試要關（見第 8 節） |
| `agcLoPct` / `agcHiPct` | 50 / 60 | 目標帶 |
| `agcAimPct` | 55 | 按比例重算的瞄準點 |
| `agcWindowMs` | 400 | 一次達標的長度 |
| `agcHitsToLock` | 3 | 連續達標幾次鎖定 |
| `agcTimeoutMs` | 5000 | 3 + 2 秒，超過判失敗 |
| `agcLedMin` / `agcLedMax` | `0x01` / `0xFF` | 電流夾制 |
| `agcReadbackMs` | 1000 | 鎖定後讀回暫存器的間隔 |
| 基準電流 | `0x24` | 沿用 `Max30102Protocol.kLedBaseline` |

時間一律用真實時鐘（與 fixed30 倒數相同，可注入假時鐘給測試）。

---

## 8. 程式改動範圍

| 檔案 | 改什麼 |
|---|---|
| `lib/main_mode/max30102_K2/k2_agc.dart`（新） | AGC 狀態機，兩個核心共用。純 Dart、不碰串口：只吐「要寫哪個暫存器、什麼值」 |
| `k2_config.dart` / `k2_setting_limits.dart` | 第 7 節參數與合法範圍 |
| `realtime/k2_core.dart` | 空轉後插入 AGC；鎖定後換門檻；`K2FeedResult` 多帶 LED 寫入要求 |
| `fixed30/k2_core_fixed30.dart` | 同上；`K2AbortReason` 加 `agcFailed` |
| `bin/max30102_server.dart` | serial 模式把 LED 寫入、讀回插進輪詢；手指離開 / 失敗時寫回 `0x24` |
| `bin/engine_fixed30.dart` / `bin/engine_realtime.dart` | `vitalsJson()` 加 `agc` 區塊 |
| `bin/server_version.dart` | `kServerVersion = '0.0.0.12-fixed30s'` + 沿革列 |
| `ui/k2_serial_adapter.dart` | App 端同樣送寫入、讀回、寫回 `0x24` |
| `ui/k2_page.dart` / `localization_service.dart` | 顯示 AGC 狀態、兩路電流、DC%（動 UI 前先載入 flutter-ui skill） |

注意事項：

- **快照重放與測試必須關 AGC**：重放的資料不會對 LED 寫入起反應，開著 AGC 一定失敗。`feedSamples` 走重放時 `agcEnabled = false`，直接當作已鎖定。
- 依規則，被取代的判斷邏輯（門檻、流程）先註解保留，標〔0.0.0.12 原因〕；上機確認後再搬 `old_code/`。
- 不動：韌體（Expand_V1）、文件（CLAUDE.md / README / SERVER_GUIDE，等使用者說「同步更新」）。

---

## 9. 驗證

### 可在開發機做

- `flutter analyze`、`flutter test`、`dart compile exe bin/max30102_server.dart`
- 新增 `k2_agc` 單元測試：按比例收斂、連續 3 次鎖定、窗內出界重來、寫入後丟 2 批、夾制（含 256/257 不溢位）、三種失敗原因、逾時、讀回不符補寫

### 待上機驗證

- 寫入後幾筆生效
- DC 與電流是否線性（收斂次數）
- 實際收斂時間是否在 3 秒內
- 高電流時沒手指的讀數（量測中手指離開判不判得出）
- 3.3 V 供電下高電流設定是否達得到
- 展場環境下 30000 門檻是否合適

---

## 文件修改紀錄

| 版本 | 日期 | 改了什麼 |
|---|---|---|
| 0.0.0.12-fixed30s | 2026-12-17 | 補上配合的韌體（Expand_V1）與查證結果；寫入後改丟 2 批（依韌體收集時序） |
| 0.0.0.12-fixed30s | 2026-12-17 | 初版：討論結論整理成計畫 |
