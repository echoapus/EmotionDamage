# 委派計畫：Codex + AGY 分工寫碼、交叉互審

依據：`plan.md`（技術方案）與 `ED_RFP.md`。本文件只規劃「誰寫、誰審、用什麼模型、怎麼交接」。

## 0. 環境現況（已檢查）

| 項目 | 狀態 | 影響 |
|---|---|---|
| Codex CLI 0.179.0 | 可用，13 個模型 | 走 `/cc-suite:implement`、`/cc-suite:audit` |
| AGY 1.6.1 | 可用，23 個模型 | 走 `/cc-suite:agy` |
| git | 有，但專案**還不是 repo** | 互審需要 diff，第一步要 `git init` |
| Swift / Xcode | **沒有**（這台是 Linux） | 本機不編譯；編譯交給 GitHub Actions，見 §6 |
| `.cc-suite.md` | 沒有 | 可選；用 `/cc-suite:init` 產生預設值 |

## 1. 角色

- **Claude（我）**：架構師與整合者。先寫共用介面，把工作切成小任務單，收集審查結果，決定哪些問題要修。
- **Codex**：負責「純邏輯 + 資料」模組。
- **AGY**：負責「Apple 框架 + GPU + UI」模組。
- **交叉互審**：Codex 寫的由 AGY 審，AGY 寫的由 Codex 審。審查一律 `read-only` sandbox。

## 2. 模型分配

| 用途 | Codex | AGY |
|---|---|---|
| 寫碼（低階） | `gpt-reserve` · effort `medium`（官方描述「fast and affordable agentic coding model」；Codex 負責的是純邏輯模組，這個等級足夠。如果審查發現問題太多，再升回 `gpt-6.2-sol`） | `Gemini Carbon (Medium)`（使用者指定）＊ |
| 審查（高階） | `gpt-6.3-astra` · effort `high`（最強模型；`xhigh` 留給 M3 Metal/Export 這類高風險模組） | `Gemini Neon (XHigh)`（AGY 預設旗艦 Neon 的最高 effort） |
| 修正 | 回到原作者，用寫碼模型 | 同左 |

＊AGY 的 Gemini 家族（Neon / Carbon / Helium / Hydrogen）在 preflight 裡沒有標示誰高誰低，只知道 Neon 是預設。`agy models` 也沒有附說明。寫碼由使用者指定用 Carbon。AGY 負責的是 Metal、AVFoundation 這類最難的模組，所以 effort 用 Medium，不降到 Low；如果審查問題太多，再改用 Carbon (High)。AGY 也能跑 Claude Sonnet/Opus，但審查用 Gemini 可以讓兩個審查者來自不同的模型家族，比較容易抓到對方的盲點。

## 3. 模組分工（對應 `plan.md` §1）

先由 Claude 寫 `StabCore/Contracts/`：共用的型別與 protocol（`FrameMotion`、`Sidecar`、`Correction`、`ProbeResult`、`MotionEstimator`、`FrameRenderer` 等），然後鎖定，避免兩邊各自發明介面。

| 里程碑 | Codex 寫 | AGY 寫 |
|---|---|---|
| M1 | Sidecar（Codable、版本、指紋、原子寫入）、Trajectory（累積、Smooth/Lock、切點分段）、單元測試 | Probe（格式白名單、HDR/360/旋轉偵測）、Analysis（Vision 兩條路線 spike A/B）、`stab` CLI 骨架 |
| M2 | 設定持久化、取消流程（暫存檔清理）、Report/診斷文字 | Render（Metal YUV warp、bicubic、CVMetalTextureCache）、SwiftUI 預覽與滑桿 |
| M3 | 裁切求解器 + clamp、場景切點分數、手動切點寫回 sidecar | Export（AVAssetWriter、音訊直通、metadata、HDR 規則、檔名衝突）、Lanczos、before/after |
| M4 | 驗收腳本（A1–A13 報表、A/V 同步檢查） | 文件（README、ARCHITECTURE、SIDECAR.md） |

分法原則：兩邊**不寫同一個檔案**，只透過 Contracts 溝通，所以可以並行，不會衝突。

## 4. 每輪流程

```
1. Claude：寫任務單 tasks/<M>-<agent>.md（範圍、檔案清單、要遵守的 Contracts、驗收條件）
2. 寫碼（並行，背景執行）
   Codex: /cc-suite:implement tasks/M1-codex.md --background   （gpt-reserve, medium, workspace-write）
   AGY:   /cc-suite:agy --model "Gemini Carbon (Medium)" --sandbox workspace-write --background <任務單內容>
3. Claude：檢查兩邊只動了自己的檔案 → 各自 git commit（分支 m1-codex / m1-agy）→ 推上 GitHub，等 CI
   CI 失敗：錯誤訊息直接交回原作者修（寫碼模型），修到綠燈才進入審查
4. 交叉審查（read-only）
   AGY 審 Codex 的 diff：/cc-suite:agy --model "Gemini Neon (XHigh)" --sandbox read-only
   Codex 審 AGY 的 diff：/cc-suite:audit（gpt-6.3-astra, high）
   審查重點：正確性、是否符合 RFP 對應條目、違反 Contracts、會造成資料遺失的錯誤處理
5. Claude：合併兩份審查，去掉重複與誤報，分成「必修 / 可延後」
6. 修正：必修項目交回原作者（/cc-suite:continue 或新的 implement，用寫碼模型）
7. 複審：只審修正的 diff，最多 2 輪；還有爭議就由 Claude 裁決並寫進 plan.md 風險表
8. 合併進 main，進下一個里程碑
```

## 5. 品質關卡

- 每份任務單都列出它對應的 RFP 條目編號（例如 #17、#25），審查者用這些條目逐條對照。
- 審查回報的格式統一：`檔案:行號 / 嚴重度 / 違反哪條 / 失敗情境`，方便 Claude 合併。
- 座標方向測試（`plan.md` §2.1）和旋轉 spike 排在 M1 的最前面，因為 RFP §9 把這兩項列為最常見的隱性失敗。

## 6. 驗證方式：本機只審查，編譯交給 GitHub Actions（使用者決定）

這台機器不編譯。程式推上 GitHub 後，由 macOS runner 編譯和跑測試：

- **CI 設定**（M1 第一個任務，由 Claude 寫）：`.github/workflows/build.yml`，用 `macos-15` runner，對 Swift package 跑 `swift build` + `swift test`，對 app 跑 `xcodebuild build`。
- **Metal 測試**：GitHub 的 macOS runner 是虛擬機，GPU/Metal 支援可能不完整。需要 Metal 的測試在拿不到 `MTLCreateSystemDefaultDevice()` 時要標成 skip，不能讓 CI 一直紅燈。真正的 Metal 驗證留到 M4 在實機上做。
- **進入流程**：每輪審查前先看 CI 結果。編譯錯誤直接交回原作者修，不浪費高階模型去審一份編譯不過的程式。
- **審查仍要抓 API 誤用**：CI 只能抓編譯錯誤和測試失敗。Vision 座標方向、Metal 取樣、HDR metadata 這類執行期問題，還是要靠審查和 M4 的實機驗收。
- **費用提醒**：private repo 的 macOS runner 分鐘數以 10 倍計費。

## 7. 已確認的決定

- git：已 `git init`，`main` 為主分支，Codex/AGY 各用 `m<N>-codex` / `m<N>-agy` 分支。
- 寫碼 sandbox：`workspace-write`；審查一律 `read-only`。
- GitHub：https://github.com/echoapus/EmotionDamage（private）。之後每次 push 前先詢問。
