# M4 測試清單（在你的 Mac 上執行）

需要：macOS 15+、Xcode 16+。每項做完在「結果」欄打 ✅ / ❌ / ⚠️（有限制），失敗時把指令輸出或截圖貼回來。

## 0. 準備

```bash
git clone https://github.com/echoapus/EmotionDamage.git && cd EmotionDamage
swift build -c release
swift test --no-parallel          # 應該 44 個全過（CI 跑過 43 個，360° 偵測測試是之後加的）
mkdir -p ~/StabTest               # 測試影片都放這裡
```

為每段測試影片固定用這組指令（`clip.mov` 換成檔名），輸出會留在同一個資料夾：

```bash
B=.build/release
/usr/bin/time -l $B/stab analyze ~/StabTest/clip.mov 2> ~/StabTest/clip.time.txt | tee ~/StabTest/clip.report.txt
$B/stab render ~/StabTest/clip.mov --crop 5 --smooth 1.0
```

- `clip.report.txt`：分析報告（失敗的幀與原因、切點、需要的裁切、被壓低的幀）
- `clip.time.txt`：`real` = 分析時間，`maximum resident set size` = 峰值記憶體（bytes）
- `clip_stabilized.mov`：輸出。和原檔並排播放（QuickTime 開兩個視窗）比較

> 第二次對同一檔案執行 `analyze` 應該顯示 `sidecar: valid, reused`，不重新分析。若要重測分析時間，先刪掉 `clip.mov.stabilize.json`。

## 1. 冒煙測試（先做，5 分鐘）

| # | 步驟 | 預期 | 結果 |
|---|---|---|---|
| S1 | `stab probe` 一段 iPhone 影片 | 印出尺寸、fps、編碼、HDR、音軌，沒有錯誤 | |
| S2 | `stab analyze` 同一段 | 有進度、有報告、產生 `.stabilize.json` | |
| S3 | 再跑一次 `analyze` | `reused without re-analysis`，幾乎立即完成 | |
| S4 | `stab render` | 產生 `_stabilized` 檔，可在 QuickTime 播放、有聲音 | |
| S5 | 原檔 | 大小和修改時間都沒變 | |

## 2. 驗收影片（RFP §6）

必過：**A1 A2 A6 A9 A10 A11**。A12、A13 要行為正確。A3–A5、A7、A8 可以有記錄下來的限制。
每項都要留下「原檔 + 穩定後」兩個檔案和一句說明（RFP 交付要求）。

| ID | 怎麼拍／取得 | 怎麼看 | 結果與備註 |
|---|---|---|---|
| A1 | 手持站著拍 10–20 秒，輕微晃動 | 殘餘晃動不明顯；沒有黑邊；沒有變形 | |
| A2 | 手持邊走邊拍 30 秒 | 走路的上下左右擺動（約每秒 2 次）被消除；往前走的運動保留 | |
| A3 | 慢慢往一個方向平移 | 平移被保留，不會被當成晃動拉回原位 | |
| A4 | 快速甩鏡頭 | 邊緣的果凍效應沒有被放大，沒有「彎曲」 | |
| A5 | 固定拍背景，有人從前面走過 | 背景不會被扭曲或拉伸 | |
| A6 | 剪接 2 個以上硬切（用「照片」或 iMovie 把 3 段接起來，不加轉場） | 報告的 `cuts` 包含每一個切點（召回率要 100%）；切點前後不會被拉扯 | |
| A7 | 晚上或暗處拍，雜訊多 | 可以殘留晃動，但不能整段崩壞；報告列出失敗幀與原因 | |
| A8 | 用 0.5× 超廣角拍，邊緣運動多 | 邊緣沒有嚴重拉伸 | |
| A9 | 超過 3 分鐘、有聲音（說話或拍手最好判斷） | 結尾聲音仍同步、沒截斷；長度和原檔相同 | |
| A10 | iPhone 錄影（本身就是可變幀率）；最好包含明暗變化 | 對嘴／拍手同步；長度一致 | |
| A11 | iPhone 直拍 | 輸出方向和原檔一樣，不會躺著 | |
| A12 | iPhone 開 HDR 錄影（HLG 杜比視界） | `--codec hevc` 輸出後，QuickTime「顯示影片檢閱器」仍是 HDR；用 `--codec h264` 要被拒絕並說明原因 | |
| A13 | 一個 `.mkv` 檔；一段 360° 影片（Insta360／GoPro Max 匯出的 equirectangular .mp4） | `probe` 直接拒絕，並說明原因。360° 是靠 Spherical Video V2 中繼資料判斷；若沒被拒絕，請回報是哪台相機／哪個 App 匯出的 | |

**A6 切點補充**：如果有誤判的切點，在 app 裡移除它（見 §4 U6），確認重開後仍然被移除。

**A12 驗證指令**（輸出檔的色彩標記）：
```bash
$B/stab probe ~/StabTest/hdr_stabilized.mov   # 應該顯示 hdr: yes、transfer=ITU_R_2100_HLG、10-bit
```

## 3. 效能與穩健性（RFP §5）

| ID | 測法 | 標準 | 結果 |
|---|---|---|---|
| N1 | 1080p 影片：`clip.time.txt` 的 `real` ÷ 影片長度 | 比值 ≤ 2（至少 0.5× 即時）；目標 ≤ 1 | |
| N1b | 同一段加 `--long-edge 540`（半解析度分析） | 目標 ≤ 1（即時或更快） | |
| N2 | app 載入 1080p 影片，拖動平滑滑桿後放手 | 1 秒內畫面更新 | |
| N3 | 4K 影片跑 `analyze` 和 `render`，看 `maximum resident set size` | ≤ 8 GB（8589934592） | |
| N7 | A9 的長片和一段 30 秒短片比較峰值記憶體 | 長片不會明顯比較多 | |
| N4 | `render` 進行到一半按 Ctrl-C | 資料夾裡沒有 `_stabilized` 檔，也沒有殘留的 `.partial` 暫存檔；原檔不變 | |
| N4b | app 匯出時按 Cancel；分析時按 Cancel | 同上；分析取消後沒有不完整的 `.stabilize.json` | |
| N8 | 關掉 Wi-Fi 後重做 S1–S4 | 全部正常 | |

把每項的數字（分析秒數、影片秒數、峰值記憶體）填在備註裡，M4 報告要用。

## 4. App 介面（`.build/release/StabilizeApp`）

前四項是 CI 測不到、最可能出問題的地方。

| # | 步驟 | 預期 | 結果 |
|---|---|---|---|
| U1 | 從 Finder 把影片拖進視窗 | 檔案被載入（不行的話改用「Open…」並回報） | |
| U2 | 匯出 → 存檔對話框下方的格式與取樣選單 | 選單看得到、點得動，選的格式真的被用上 | |
| U3 | 暫停影片，切換 Before / After | 畫面立即改變，播放位置不變 | |
| U4 | 啟動 app | 視窗出現在最前面 | |
| U5 | 介面上只有：檔案區、分析按鈕／進度、平滑滑桿、模式切換、裁切滑桿、匯出按鈕（＋切點列、Details） | 沒有時間軸、檢閱器、媒體庫（RFP #32–33） | |
| U6 | 切點列：點一個切點跳過去；右鍵「Remove cut」；在別處按「Mark cut here」 | 切點跟著改；關掉 app 重開同一檔案，修改還在（#23） | |
| U7 | 調平滑（秒）、Smooth/Lock、裁切；關掉 app 再開 | 設定被記住（#41） | |
| U8 | 有 sidecar 的檔案重新開啟 | 不用重新分析就能調整與匯出（#34） | |
| U9 | 裁切調到比「needs N.N %」小 | 顯示被壓低的幀數；輸出沒有黑邊（#17） | |
| U10 | ⌘N | 不會開第二個視窗 | |
| U11 | 打開 Details | 失敗的幀有編號和原因，不只寫「failed」（N5） | |

## 5. 回報方式

最少回傳：
1. 這份表格（打勾＋備註）。
2. 每段影片的 `*.report.txt` 和 `*.time.txt`。
3. 不通過的項目附上原檔與輸出檔（或描述／截圖），以及當時用的參數。

我會根據這些調整參數（平滑、切點門檻、殘差門檻）並寫 M4 驗收報告。
