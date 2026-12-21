# 委派計畫：Codex + AGY 分工寫碼、交叉互審（v2，重新審視後）

依據：`plan.md`（技術方案）與 `ED_RFP.md`。本文件只規劃「誰寫、誰審、用什麼模型、怎麼交接」。

## 0. v1 → v2 修正了什麼

| # | v1 的問題 | v2 的做法 |
|---|---|---|
| 1 | 兩個 agent 同時在**同一個資料夾**寫碼，但一個資料夾同時只能在一個分支上，`m1-codex` / `m1-agy` 根本分不開 | 每個 agent 用自己的 **git worktree**（§4） |
| 2 | 以為 AGY 的 `workspace-write` 只能寫專案資料夾。實際上 cc-suite 把它轉成 `--dangerously-skip-permissions`，**終端機沒有限制**；這台機器有 `repo`+`workflow` 權限的 gh token | 見 §6：用 `bwrap` 把 agent 關在專案資料夾內，gh 憑證不移動，只在沙盒內隱藏 |
| 3 | 用 `/cc-suite:audit` 做 Codex 審查。它是逐檔的通用品質稽核（SQL injection 之類），**不看 diff、不對照 RFP** | 直接呼叫 codex runner，用自訂的審查提示（§5） |
| 4 | M1 要做「Vision A/B spike 量速度」和「直式影片 spike」。不能在本機跑，CI 是虛擬機、量出來的速度不代表 M5，也沒有測試影片 | 改用 Vision 原生的追蹤式 homographic 註冊（見 `plan.md` v2 §3.1）；正確性用 CI 上**程式合成**的測試影片驗證；速度留到實機 |
| 5 | 要 LLM 手寫 `.xcodeproj`，非常容易壞 | 改成**純 SwiftPM**（app 也是 executable target），CI 用 `swift build` / `swift test` |
| 6 | 每次 push 都問你，但 CI 修正迴圈每輪都要 push | 請你授權「功能分支可直接 push，`main` 才問」（§8） |
| 7 | 沒有人在實機上跑 | 明列 M4 需要你的 Mac 跑效能與驗收（§7） |

## 1. 環境現況

| 項目 | 狀態 |
|---|---|
| Codex CLI 0.179.0 | 可用；runner 以目前目錄為工作區，所以 `cd` 到 worktree 再呼叫即可 |
| AGY 1.6.1 | 可用；同一時間只跑一個 agy 工作（cc-suite 在兩個 agy 同時結束時會拿不到對話 id，無法 resume） |
| git / GitHub | `main` 已推到 https://github.com/echoapus/EmotionDamage（private） |
| Swift / Xcode | 本機沒有，也不裝；編譯交給 GitHub Actions |

## 2. 角色與模型

| | 寫碼 / 修正 | 審查（唯讀） |
|---|---|---|
| Codex | `gpt-reserve` · medium | `gpt-6.3-astra` · high（M3 Export/Render 用 xhigh） |
| AGY | `Gemini Carbon (Medium)` | `Gemini Neon (XHigh)` |
| Claude | 共用介面、CI、整合、合併審查結果、裁決 | — |

交叉：Codex 寫的由 AGY（Neon）審，AGY 寫的由 Codex（astra）審。

升級規則：同一模組連續兩輪審查都還有「必修」問題，該作者的寫碼模型升一階（Codex → `gpt-6.2-sol`，AGY → `Gemini Carbon (High)`）。

## 3. 專案結構與分工

純 SwiftPM，`swift-tools-version: 6.0`，但用 **Swift 5 語言模式**：減少低階模型寫 Swift 6 嚴格並行時的編譯錯誤。

```
Package.swift
Sources/StabCore/Contracts/   ← Claude 寫，鎖定；改動要經過 Claude
Sources/StabCore/<模組>/       ← 依下表分給 Codex 或 AGY
Sources/stab/                  ← CLI
Sources/StabilizeApp/          ← SwiftUI（executable target）
Tests/StabCoreTests/
.github/workflows/build.yml    ← Claude 寫
```

| 里程碑 | Codex（純邏輯） | AGY（Apple 框架 / GPU / UI） |
|---|---|---|
| M0 | — | — （Claude：Package.swift、Contracts、CI） |
| M1 | Sidecar（Codable、`.atomic` 寫入、CryptoKit 指紋）、Trajectory（vDSP 平滑、Lock、按切點分段）、homography → similarity 擬合 + 單元測試 | 合成測試影片產生器、Probe、Analysis（Vision 追蹤式 homographic 註冊、Core Image 殘差、feature print）+ 座標測試 |
| M1 整合 | Claude：`stab analyze` | |
| M2 | 裁切求解器 + clamp、Report/診斷文字 | Composition（AVVideoComposition + Core Image + bicubic CIKernel）、Export（AVOutputSettingsAssistant、音訊直通）、`stab render` |
| M3 | 手動切點寫回 sidecar、設定持久化、取消/暫存檔清理 | SwiftUI + AVKit 預覽、before/after、HDR 規則、metadata、拒收路徑、Lanczos |
| M4 | 驗收腳本（A1–A13 報表、A/V 同步檢查） | 文件（README、ARCHITECTURE、SIDECAR.md） |

原則：**能用 macOS 原生 API 就不自己寫**（對照表見 `plan.md` §2）。任務單會列出該用的原生 API；審查時，「自己重寫了原生 API 已經提供的功能」算必修問題。

## 4. 每輪流程

```
0. Claude 寫任務單 tasks/M<N>-<agent>.md：
   範圍、允許修改的資料夾、要用的 Contracts、對應的 RFP 條目、要寫的測試
1. 建 worktree（各自一個分支）
   git worktree add .worktrees/codex -b m<N>-codex main     （在專案資料夾內，已加進 .gitignore）
   git worktree add .worktrees/agy   -b m<N>-agy   main
2. 寫碼（並行、背景）
   都透過 §6 的沙盒包裝執行，CLAUDE_PLUGIN_DATA=<專案>/.agent-state
   cd .worktrees/codex && codex runner --kind implement  (gpt-reserve, medium, workspace-write)
   cd .worktrees/agy   && agy runner   --kind agy        ("Gemini Carbon (Medium)", workspace-write)
   AGY 的寫碼與修正提示一律以 tasks/AGY-RULES.md 開頭（不上網搜尋、先寫檔、不確定的 API 標 // VERIFY:）
3. Claude：確認只動了允許的資料夾、沒改 Contracts → 在本機 commit（**不 push 功能分支、不跑 CI**，使用者決定 2026-12-21）
4. 交叉審查（read-only，在對方的 worktree 裡；審查者同時負責「能不能編譯、測試會不會過」）
   AGY 審 m<N>-codex：agy runner, "Gemini Neon (XHigh)", read-only
   Codex 審 m<N>-agy：codex runner --kind review, gpt-6.3-astra, high, read-only
5. Claude 合併兩份審查：去重、去誤報、分成「必修 / 可延後」，可延後的記到 plan.md
6. 必修交回原作者修 → CI → 只審修正的 diff；最多 2 輪，仍有爭議由 Claude 裁決
7. 在本機合併進 main，提交里程碑 commit，push main（CI 只能手動觸發，所以 push 不會跑 CI）→ 移除 worktree → 下一個里程碑
```

## 5. 審查提示（兩邊共用）

審查者會拿到：任務單、`git diff main...m<N>-<agent>`、Contracts，以及對應的 RFP 條目原文。要求：

1. 逐條對照 RFP 條目：做到、沒做到、做錯。
2. 正確性：座標方向、單位（秒還是幀）、邊界（切點、第一幀和最後一幀）、Vision/AVFoundation/Metal 的 API 用法。
3. 會造成資料遺失或輸出壞檔的錯誤處理（#8、#42、#44、N4）。
4. CI 抓不到的執行期問題，例如 HDR metadata 是否真的複製、音訊是否真的直通。
5. 不確定某個 Apple API 的行為就標「待確認」，不能直接放過。
6. 有原生 API 可用卻自己重寫的地方，一律列為必修（對照 `plan.md` §2）。

回報格式：`檔案:行號 | 必修/建議 | RFP 條目 | 問題 | 失敗情境`。不要回報風格問題。

## 6. 安全：除了 LLM 和 GitHub，任何東西都不離開專案資料夾（使用者要求；gh 憑證不移動）

允許離開的只有兩項：
1. **LLM**：Codex、AGY 呼叫各自的模型 API，以及寫入它們自己的 `~/.codex`、`~/.gemini`。
2. **GitHub**：Claude push 到 private repo `echoapus/EmotionDamage`，讓 CI 編譯。

其他一律留在專案內：檔案寫入、暫存檔、工作紀錄，以及 agent 執行的指令所產生的網路連線。

**問題**：cc-suite 會把 AGY 的 `workspace-write` 轉成 `--dangerously-skip-permissions`，等於沒有檔案系統沙盒，而且以 root 執行。Codex 的沙盒只限制寫入，不限制讀取。cc-suite 的工作紀錄預設寫在專案外（`~/.claude/plugins/data/...`）。

**做法（已實作並測試，2026-12-21）**：`.sandbox/`

| 檔案 | 作用 |
|---|---|
| `run.sh` | 用 `bwrap` 啟動指令：整個檔案系統唯讀；`$HOME` 換成空白（gh、ssh、Claude 憑證看不到，但原檔不動）；只放回 `~/.local/bin`、`~/.gitconfig`（唯讀）和 LLM 的 `~/.gemini`、`~/.config/antigravity`、`~/.codex`（可寫）；`rw` 只允許 `.worktrees/` 底下；沒有網路，只能走代理 |
| `proxy.py` | 在沙盒外執行，透過 `.agent-state/proxy.sock` 只放行 `*.googleapis.com`、`*.google.com`、`*.openai.com`、`*.chatgpt.com` 的 443 連線，每次決定都記到 `.agent-state/proxy.log` |
| `bin/codex`、`bin/agy` | 放在 PATH 最前面，cc-suite runner 不用改。讀寫由 `ED_SANDBOX=rw|ro` 決定，預設唯讀。agent 自己的沙盒參數會被拿掉（沙盒內無法再開沙盒），限制全由外層負責 |

呼叫方式：先在背景跑 `python3 -I .sandbox/proxy.py serve`，再以
`PATH=<專案>/.sandbox/bin:$PATH CLAUDE_PLUGIN_DATA=<專案>/.agent-state ED_SANDBOX=rw|ro` 在 worktree 內呼叫 runner。

**測試結果**：
- 沙盒內看不到 `~/.config/gh`、`~/.ssh`、`~/.claude`。
- 寫專案根目錄 → Read-only file system；寫自己的 worktree → 成功。
- 在 `.worktrees/` 以外要求 `rw` → 拒絕。
- `curl https://github.com` → 代理回 403；不走代理 → 解析不到網址。
- AGY（Gemini Carbon）和 Codex（gpt-reserve）透過 cc-suite runner 都正常完成；唯讀模式下 AGY 拒絕執行指令。
- 被擋下的連線：GitHub（Codex 想更新 ponytail 外掛、AGY 的某個檢查）、`lh3.googleusercontent.com`（頭像）。都不影響執行。

**已知限制**：
- 允許清單以網域為單位：`*.googleapis.com` 底下的任何 Google 服務都能連，不只 Gemini。
- Codex 的 `-o /tmp/...` 輸出檔會寫進沙盒私有的 `/tmp`，結束就消失；runner 改從 JSON 串流取得結果，測試中沒有影響。

## 6.5 CI 暫停（使用者決定，2026-12-21）

平時不跑線上 CI，只靠交叉審查。workflow 改成只能手動觸發（`workflow_dispatch`），push 不會自動執行。

**M3 完成時手動跑一次 CI**（`gh workflow run build.yml --ref main`），把 M1–M3 累積的編譯錯誤和測試失敗一起修掉，綠燈後才進入 M4。

## 7. 驗證層級（誰能證明什麼）

| 層級 | 能抓到 | 抓不到 |
|---|---|---|
| 交叉審查 | 邏輯錯誤、RFP 漏項、API 誤用 | 實際行為 |
| GitHub Actions（macos-15 VM） | 編譯錯誤；純邏輯單元測試；用合成影片跑的 Vision 位移測試、旋轉、音訊直通、sidecar 重用 | Metal 可能沒有 GPU（測試要能 skip）；速度和記憶體數字不代表 M5 |
| 你的 Mac（M4） | N1–N3 效能、A1–A13 真實影片驗收、首次使用者測試 | — |

M4 一定要有人在實機上跑。RFP §6.2 要求在 base M5 上量效能數據，CI 無法取代。

CI 費用：private repo 的 macOS 分鐘以 10 倍計費。workflow 只在功能分支 push 和 PR 時觸發，並設定 `concurrency` 取消舊的執行。

## 8. 決定（使用者授權 Claude 決定，2026-12-21）

1. 沙盒：已測試通過，AGY 和 Codex 都可以寫碼。
2. push：Claude 可以直接 push `m<N>-*` 功能分支觸發 CI；交叉審查通過、CI 綠燈後，Claude 自行合併進 `main` 並回報。
3. M4：效能與真實影片驗收必須在 Mac 實機上執行，到 M4 時再找使用者。
4. 需求方問題（`plan.md` §10）：sidecar 放來源旁邊、找不到寫入權限時退到 Application Support；裁切不夠時預設 clamp 並列出幀號；§7 的三項偏離接受，寫進 README。
