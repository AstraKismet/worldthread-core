# AGENTS.md — Worldthread／織世 開發代理指南

本檔是所有 AI 開發代理（OpenAI Codex、Claude Code、其他工具）與人類協作者共用的專案入口。內容保持工具中立；工具專屬設定放各自的命名空間（例如 Claude Code 的 `.claude/`），不要寫進本檔。

## 專案是什麼

Worldthread（織世）是一個**平台中立的單人 TRPG 範本**：使用者解壓發行包、放入自己有權使用的素材，任何能讀寫資料夾的 AI 服務即可依檔案協定主持長期戰役。本儲存庫是**範本的開發來源**，不是遊戲執行現場——不要在 repo 裡實際開局遊玩或建立真實戰役狀態。

單一事實來源（修改前先讀，不要在本檔重複其內容）：

- `PROJECT-DESIGN.md` — 唯一完整設計規格（資料結構、協定、主持行為、驗收標準）。
- `PROJECT-PLAN.md` — 唯一建置計畫與風險登錄；勾選狀態經逐項驗證與 repo 現況一致，是可信的進度基準。
- `dist/worldthread-core/README.md` — 發行包使用者入口（與根目錄開發者 README 用途不同）。
- `dist/worldthread-core/protocol/` — 平台中立主持協定；發行後只有此目錄能改變主持人行為。

## 紅線（違反即錯，無例外）

1. **公開 repo 隱私紅線**：本 repository 公開。任何個人隱私或敏感資訊——電子郵件、本機絕對路徑（含使用者名稱）、API 金鑰、憑證、`.env`、真實戰役資料、私人筆記、音檔——一律不得寫入受版控的檔案。機器特定或個人設定放 `.gitignore` 排除的本機檔。
2. **dist-only 封裝**：`dist/worldthread-core/` 是唯一可發行內容與唯一封裝來源。不得從 repo 根目錄打包；開發文件、CI 原始碼、Git 中繼資料不得混入發行包。
3. **公私分層**：`game/private/director/` 的祕密（前線、伏筆、導演決策）永不得洩漏到玩家可見的文件、範例或敘事中。發行包內的 private 素材僅限可公開發行的範例導演資料。
4. **平台中立**：協定與資料一律 UTF-8 的 Markdown／JSON 加相對路徑；不得綁定特定模型、雲端資料庫、嵌入服務或 RAG 實作。`game/rag/` 是可刪除重建的快取，不得成為唯一真相。
5. **原創／授權素材**：發行包只含原創或明確授權的素材；不得加入規則書摘錄等未授權內容。
6. **版本單一來源**：公開版本只在 `dist/worldthread-core/template.json` 定義，採 SemVer；Git tag 固定為 `v<version>`；不得建立與 manifest 不一致的 tag，已發布的 tag 不得移動。

## 結構速覽

目錄結構以 repo 現況為準（`ls` 即得），帶用途註解的完整版見 `README.md`〈儲存庫結構〉，本檔不重複。以下邊界無法由結構推導，另有出處：`dist/worldthread-core/` 是唯一可發行內容與唯一封裝來源（紅線 2）、`handoff/` 不入庫（見〈Handoff 工作包〉節）、本機不追蹤檔案清單見〈本機、不追蹤的檔案〉節。

## 驗證

- 本機完整驗證：`./scripts/verify-package.ps1 -OutputDirectory artifacts`（**PowerShell 實作已定案維持**，非待議事項；與 Windows PowerShell 5 相容，CI 用 pwsh 執行同一腳本）。改動 `dist/` 內任何內容後必跑。
- 驗證涵蓋：SemVer、必要結構、UTF-8／JSON、Markdown 本地連結、禁止項（狀態／快取／音檔／金鑰樣式）、升級用路徑清單 `template-paths.json` 與檔案樹一致（含 retire 清單合法性、巢狀發行包殘留），並試建 ZIP。
- **增刪 `dist/` 內檔案時**：`template-paths.json` 的 `template_paths` 以 `./scripts/verify-package.ps1 -UpdateTemplatePaths` 重新產生，**不得手改**（它是升級機制的權威清單，手抄必漂移）。新檔落在 `game/`（`game/templates/` 除外）時，腳本會停下要求先決定它屬本體或玩家素材——該斷言的硬編碼清單在腳本內，搬動範例素材的變更須同輪更新。
- 🔴 **刪除隨包本體檔時另須手寫 `retired_paths`**：那是全檔**唯一**須人工登錄的欄位（發行包內無從得知上一版出貨了什麼，無法機械推導），格式 `{"path": …, "removed_in": …}`。**沒有任何機械檢查會提醒你漏登**——漏登的後果是舊條文殘留在玩家資料夾裡。`retired_paths` 不得指向 `game/` 底下任何路徑（含 `game/templates/`），腳本會擋。
- `dist/…/template-paths.json` **刻意不列入〈Handoff 工作包〉的共享接縫清單**：它是衍生檔，平行 lane 撞到時一律以 `-UpdateTemplatePaths` 重生成解決，不做人工 merge。
- 產出的 `artifacts/` 已被 `.gitignore` 排除，不要提交。
- 🔴 **稽核誠實（防假綠，四條硬性）**：①既定的稽核方法**必須套用到該輪的每一個 run**，只做部分就下肯定結論＝假綠 ②**單臂實測只能跨輪比較**，要證明「條文改變了行為」仍須同日對照組 ③判斷「何時發生」用目錄 mtime 與逐回合快照，**產物自身的時間戳不可作為稽核證據**（那是被測對象自己填的值）④**受測 AI 自列的清單不能當盲點清單**。展開說明與實例見 `docs/gotchas.md`〈播測與稽核方法論〉。
- **環境與工具踩坑**（不影響協定，但會讓盤點靜默漏檔、讓雜湊比對得到錯的值）＝`docs/gotchas.md`（版控、on-demand）。做**盤點、雜湊比對、播測稽核**這三類工作前**必讀**。

## 工作流程

- **GitHub Flow**：`main` 永遠保持可發行。任何變更走短生命週期分支（前綴 `feat/`、`fix/`、`docs/`、`chore/`、`ci/`）加 Pull Request；不直接提交 `main`。
- **提交訊息**：conventional commits（`feat:`、`fix:`、`docs:`、`chore:`、`ci:`），一次提交聚焦一件事。
- **決策紀律**：設計、架構、schema、命名等決策由人類使用者定案；AI 只提選項與建議，不自決、不擅自擴張範圍。未定案的事不落地成程式碼或協定文字。
- 🔴 **與既有慣例相反的指令，先量射程再落地**：收到與本檔、`dist/…/protocol/` 條文或全庫既有慣例**相反**的指示時，動手前先量它會推翻多少既有內容。推翻面大者一律先回報該範圍並請使用者確認，**不得直接做成變更**——一個看似單句的指示可能要求全庫反轉。（本條源自一次實際發生的錯誤合併；個案敘事留在該次 commit message，不寫進本檔。）
- **存檔契約與版本相容（前向防呆）**：**任何 `protocol/DATA-SCHEMA.md` 內容變更（連純條文新增在內）都會翻動衍生專案的 DATA-SCHEMA sha256 gate**，故該版 release note 一律須記**相容性註記**（僅 additive／有無破壞性變更／對衍生專案 checksum 的影響），衍生專案據以重跑契約同步輪。若變更進一步觸及存檔契約本身（鍵名、值域或檔案結構）：(a) 相容性註記須載明破壞性程度；(b) **既定遷移策略＝「append-only＋correction 攤平＋寬容讀取」，不建 runtime 遷移執行器**——schema 一律只增選用欄、缺欄給保守預設，讀取端忽略未知內容（原則見 `dist/worldthread-core/protocol/DATA-SCHEMA.md`〈版本相容性與寬容讀取〉）。**射程（2026-07-26 使用者定案，2026-07-27 限縮）**：「不建 runtime 遷移執行器」＝**不建可執行程式**；**條文層與發行包文件層的「相容型」搬遷／升級指示（含資料夾層）一直都屬既定策略之內**——相容型＝**舊路徑仍照讀、順手搬遷一次、不改寫 `game/` 底下既有的使用者資料**（範本本體〔`protocol/`／`tools/`／`template.json` 等〕的整項換版與汰舊刪檔不在此限，見 `dist/worldthread-core/README.md`〈升級到新版〉）（既有先例即 `dist/worldthread-core/protocol/PLAYBOOK.md`〈初始化〉第 5 步「舊路徑 `game/state/npcs/` 視同 `entities/npcs/` 讀取並搬遷一次」，`dist/worldthread-core/protocol/DATA-SCHEMA.md`〈前向相容〉已將其列為既定慣例）。目的形態＝**玩家放入新版壓縮檔＝玩家決定要更新＝進行相容性搬遷**，故此類條文／文件層機制不需以 (c) 另議。**兩類仍須另議**：①**使用者資料的破壞性重定位**（舊路徑不再照讀、或搬遷會改寫 `game/` 底下既有內容）②**會寫入使用者資料夾的可執行升級／遷移程式**（對照現況：既有雙實作工具皆唯讀）；(c) **僅真正破壞性 delta（改既有鍵語意／刪必要鍵／縮值域）才另議遷移機制**，且屬使用者定案的 schema 決策、非 AI 自建。
- **語言**：專案文件與對使用者輸出一律繁體中文；程式碼註解不得混入其他專案語言。
- **交接與任務佇列**：跨 session 脈絡＋狀態見本機交接檔 `WORLDTHREAD-HANDOFF.local.md`（`.gitignore` 排除）。該檔是**開工入口 stub**：只放〈落點地圖〉（哪一類事實去哪裡找）與當前狀態指標，**不維護任務佇列、不留慣例的第二份記帳**——慣例本身在本檔、`docs/`與各工具命名空間。**任務排程＝`handoff/` 工作包佇列**（見下〈Handoff 工作包〉節）。接手時先讀交接檔＋`PROJECT-PLAN.md`，再「取下一個可執行 handoff」；完成階段工作後更新交接檔的狀態指標。

## Handoff 工作包

任務佇列＝`handoff/`（gitignored、**不入庫**；一包一檔、完成即刪、`ls` 即看板）。完整操作手冊／可攜移植指南＝`docs/handoff-system.md`（版控、on-demand）；**因 `handoff/` 不入庫，版控內權威規則以本節為準**、衝突時本節優先。

- **目錄／id 段**：`00-inbox/`（未定序）→ `10-handoff-bootstrap/`（001–099）→ 依需擴 `20-<主題>/`（101–199）、`30-<主題>/`（201–299）→ `90-later/`（901–999）。資料夾數字前綴＝執行順序；里程碑以**功能／主題名**命名，**已發行版本號可入名、未發行不預占**；搬資料夾＝插隊、**id 不變、永不重用**；檔名 `HANDOFF-{id}-{slug}.md`。**開新里程碑（新資料夾＋新 id 段）先建 prep／scoping 包**（產出＝該里程碑的細顆粒度包拆分計畫），再依拆分建近期包；尚早／不確定子項落 `90-later/` 只留指標＋摘要。
- **取包**：最小資料夾（字典序）→ 最小 `priority`（1=最高、同值依 id）→ **跳過 `blocked-by` 未全清者** → **跳過 `90-later/`**（遠期只有指標＋摘要、須經 user 搬入近期並補完 distill 才可執行）。動工前檔內改 `status: in-progress（日期）` 認領。
- **模板欄位**：frontmatter `id/title/status/created/milestone/priority/labels/acceptance/blocked-by/blocked-cleared`。🔴 **`acceptance` 必填**、值域 `self-station`（自身即驗收站，**須 user 明確表態才可刪包**——對接「AI 不自行勾銷」紅線）｜`deferred`（驗收累積至後續驗收包）｜`none`（無 user 表態產出：純機械、無行為變更）；**缺欄一律視為 `self-station`**。正文＝目標／背景與定案引用（**distilled**）／範圍 IN-OUT／實作指引／驗收標準（含指令）／完成後動作。**近期包必須自足**；`90-later/` 可「指標＋摘要」、搬入近期時補完 distill。
- **blocked-by kind**：`user:`（表態後移入 `blocked-cleared` 附日期）｜`package: HANDOFF-xxx`（該包**刪除＝完成**即自動清除）｜`data:`（資料落地即清除）｜`design:`（定案落協定條文／`docs/`／memory 即清除）｜`external:`（外部條件滿足即清除）。
- **生命週期**：①階段完成→寫下一包（僅「內容因剛完成階段而過時」可替換沿 id）②新排程→新增檔（未定序進 inbox、不覆蓋既有包）③認領改 `status` ④**驗收全過→先落點再刪檔**（依賴自動解鎖）⑤中斷→檔尾「## 進度」記續作指引。
- 🔴 **落點先於刪包**：包內產生的定案／查證／user 表態，**必須先寫入分級落點才可刪包**（協定行為→`dist/…/protocol/` 條文；架構／契約決策／慣例→本檔或 `docs/`；**環境踩坑／方法論教訓→`docs/gotchas.md`**，其中僅對單一 AI 工具成立者→該工具的命名空間如 `.claude/rules/`；跨 session 狀態→交接檔；durable 事實→AI memory；驗證留痕→commit message）。這是驗收標準一項、非刪檔後補。
- 🔴 **留痕不落刪檔包**：`handoff/` 不入庫且包完成即刪 → **對抗審查三份 verdict＋單一最重要 finding 一律寫入該輪實作 commit 的 message body**；包內「## 進度」僅工作副本。
  **該輪沒有任何版控改動時**（例如純盤點、純建題、只動本機檔的輪次）沒有 commit 可寫 → 仍須留痕，落點為**該工具體系在自身命名空間定義的兩處本機工作紀錄**（本 repo 的 Claude Code 設定見 `.claude/rules/claude-workflow.md`〈對抗審查格式〉）。**兩處**都寫，是因為單一本機檔已發生過一次資料遺失。**不得因為「這輪沒 commit」就不留痕。**
  ⚠ 本條另鏡像於 `docs/handoff-system.md` §7 與 `.claude/rules/claude-workflow.md`〈對抗審查格式〉；**本檔為權威，改須同步三處**。
- **與既有紅線接合**：`verify-package`／CI 綠只是門檻、**機械驗證 ≠ 驗收、AI 不自行勾銷**；涉 `dist/` 改動的包驗收必跑 `./scripts/verify-package.ps1`（＋dice／healthcheck 雙契約測試），涉打 tag 的包必列**版本五處同步**（`dist/…/template.json`／發行包 `README.md` 版本行／`PROJECT-DESIGN.md:3` 狀態列／**`PROJECT-PLAN.md:3` 狀態列**／`PROJECT-PLAN.md` 歷版表）＋Release 綠。⚠ **不是「四處」**——`PROJECT-PLAN.md:3` 狀態列同樣帶版本字串且持續維護，而該行自述的存在目的正是「防版本字串遺漏未更新」；另有第六處（`starter-state/` 的來歷日誌出生行）**待 A9 定案後才成立**，屆時由收版包補入。**佇列在 `handoff/`、交接檔不維護佇列**。
- **隱私**：包內若列真實路徑／識別碼僅供本機操作，**不得沿用進任何入庫檔案（含 commit message、程式註解）或對外發布物**（紅線 1、3）。
- **labels 池**：`protocol｜schema｜packaging｜tooling｜ci｜docs｜playtest｜journal-sync｜ceremony｜acceptance｜decision-board｜modularization｜privacy`。
- **共享接縫**（單點所有權、平行 lane 不同時碰；**單檔改一律主迴圈 surgical 手做**）：`dist/…/protocol/*.md`（PLAYBOOK／DATA-SCHEMA 等契約條文）｜`dist/…/template.json`（版本單一來源）｜`scripts/verify-package.ps1`｜`dist/…/tools/healthcheck.{mjs,py}`＋`healthcheck.fixtures.jsonl`（雙實作 mjs/py 必同輪同步）｜`scripts/test-dice-contract.ps1`／`test-healthcheck-contract.ps1`｜`PROJECT-DESIGN.md`／`PROJECT-PLAN.md`｜`AGENTS.md`。

## 本機、不追蹤的檔案（供理解，內容不進版控）

- `WORLDTHREAD-HANDOFF.local.md` — 開工入口 stub：落點地圖＋當前狀態指標（agent 中立）。
- `GITHUB_REMOTE_SETUP.local.md` — GitHub 遠端、tag 與 Release 操作備忘。
- `.claude/dev-rituals.config.json` — Claude Code 個人方法論設定（含本機絕對路徑，依隱私紅線不追蹤）。
- `handoff/` — 任務佇列工作包（一包一檔、完成即刪；規範見〈Handoff 工作包〉節、完整指南見 `docs/handoff-system.md`）。
