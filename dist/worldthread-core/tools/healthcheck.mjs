// Worldthread 狀態健檢工具：遞迴掃描目錄下的 .json/.jsonl（與 game/state/ 之下的 .md），
// 逐檔回報是否可解析、是否夾帶導演私有識別字串，並附非阻斷的 warning。
// 零依賴：僅使用 Node 內建 node:fs / node:path。相容 Node 18+。
// 與 tools/healthcheck.py 共用同一份輸出契約：同一目錄樹兩支工具的輸出逐位元一致，
// 可互為對照組（契約由 tools/healthcheck.fixtures.jsonl 鎖定）。僅讀取、不修改任何檔案。
// 契約範圍：目標樹為一般檔案與目錄；符號連結一律略過、無法讀取的項目略過而非中止
// （game/state 正常情況下不含符號連結，兩支工具在此範圍內逐位元一致）。
// 編碼：一律以**嚴格** UTF-8 解碼（不合法即視同讀取失敗 → ok:false、leak:null），且不吃掉
// BOM（ignoreBOM: true 才等同 Python 的 open(encoding="utf-8")；預設值會吞掉 BOM 而與
// Python 分歧）。換行不做轉譯（Python 端以 newline="" 對齊），故單獨的 \r 兩支都不當換行。
// 排序：輸出行序以 Unicode code point 排序（JS 預設的 UTF-16 code unit 序會讓 BMP 外的
// 檔名與 Python 的 sorted() 相反）。
// 發行包根上溯（findBase）的契約範圍：於 POSIX 根、Windows 磁碟根與一般 UNC 根
// （\\server\share）皆會終止；\\?\UNC\ 延伸路徑的走訪深度兩支實作不同，但在其上找不到
// template.json 時 base 結果仍相同，故不產生輸出差異。豁免比對前提是 base 必為掃描目標
// 的祖先（故與檔案同磁碟）——若日後允許外部指定 base，須先補跨磁碟的雙實作契約案例：
// path.relative 會回傳絕對路徑，而 os.path.relpath 會丟 ValueError。
import { readFileSync, statSync, lstatSync, readdirSync } from 'node:fs';
import { join, relative, basename, dirname, resolve, sep } from 'node:path';

const HELP = `用法：node healthcheck.mjs [路徑]

  遞迴掃描 [路徑]（省略時預設 game/state）下所有 .json 與 .jsonl 檔，逐檔輸出一行
  JSON 回報是否可解析，末行輸出彙總；路徑亦可為單一檔案。**相對發行包根落在
  game/state/ 之下的 .md 一併收集**（只做下列字串檢查、不做解析檢查）；其他位置的
  .md 不收集——protocol/ 等說明文件本來就在用白話說明那些路徑，收集它們只會噴假紅。
  單檔模式掃描你指定的那一個檔，不套用上述 .md 範圍限制。
  🔴 找不到發行包根時（summary 的 base_found 為 false，例如只把 game/state/ 複製到
  別處掃），.md 一個都不會被收集、豁免退回以掃描起點為基準、前線比對也沒有來源。
  任何檔案未通過時結束碼為 1，全部通過為 0；warning 不影響結束碼。
  檔案不是合法 UTF-8 時視同讀不到內容：ok:false、leak:null、不做字串檢查——讀不出
  內容的檔案不應該拿到一張「檢查過了」的綠燈（協定要求資料一律 UTF-8）。

輸出每行：{"file":<相對路徑>,"kind":"json"|"jsonl"|"md","ok":<布林>,"line":<行號|null>,"leak":<字串|null>,"warn":<字串陣列>}
  file 為**相對掃描起點**的路徑（單檔模式為檔名）；下列字串檢查比對的則是**相對發行
  包根**的路徑，兩者不同。
  line 僅 .jsonl 解析失敗時給出第一個壞行的 1-based 行號，其餘為 null。
  leak 為命中的私有識別字串或其代碼，未命中為 null；命中即 ok:false。
  warn 為本檔的警示代碼陣列（無警示為 []），不影響 ok 與結束碼。
末行：{"summary":{"scanned":N,"ok":N,"failed":N,"warned":N,"base_found":<布林>,"fronts_scanned":N,"fronts_unreadable":N}}
  warned＝至少有一個 warn 的檔案數。
  base_found＝有沒有找到發行包根；為 false 時 .md 收集、豁免錨定與前線比對三者都沒有
  基準（見上）。
  fronts_scanned／fronts_unreadable＝前線比對的來源檔數與其中讀不成的數量（不含檔名）。
  fronts_scanned 為 0 即代表前線比對這一項等於沒做——沒有這兩個數字就看不出綠燈是
  「沒問題」還是「沒檢查」。

一、私有識別字串檢查（命中＝leak、ok:false、結束碼 1）：
  依 DATA-SCHEMA〈主持人操作日誌〉，game/private/director/ 底下任何檔案的存在、
  檔名與紀錄 id 都不得出現在玩家可見輸出。**檔案內容與檔案路徑都比對**（路徑取相對
  發行包根者，故玩家可見層出現名為 fronts/ 的資料夾或叫 campaign-arc.md 的檔案同樣
  會被攔下）。固定字串：host-log、hlog-、campaign-arc、hook-market、fronts/、
  private/director。這六個是協定固定詞彙、不是戰役祕密，故命中時照字面回報。
  豁免為逐檔判定，且**錨定在發行包根**：只有發行包根底下的 game/private/、tools/、
  example-campaign/private-director/ 三個目錄之內的檔案略過本節與下列二、三兩項檢查
  （私有檔與隨包範例的導演素材本來就會提及自己；夾具檔以這些字面為測試資料）。
  ⚠ 豁免只及於 example-campaign/private-director/，**不及於 example-campaign/
  reference/**——那是玩家可見的範例素材，照樣受檢。
  發行包根＝自掃描目標往上尋找到的第一個含 template.json 的目錄；找不到時退回以掃描
  起點為基準（掃描目標為單一檔案時＝該檔所在目錄）。
  往上不以絕對路徑比對，因為發行包會被解壓到任意位置、祖先目錄名不受控（例如整包
  放在名為 tools 的資料夾下，絕對路徑比對會讓整棵樹靜默豁免＝隱私偽陰性）；往下
  豁免不遞及更深層的同名目錄（自建的 game/state/tools/ 底下照樣會被檢查）。

二、前線識別資訊跨檔比對（來源＝發行包根底下 game/private/director/fronts/ 頂層的
  *.json，只取 id 與 name 兩個結構化鍵）：
  以整串 id／name 當關鍵字在內容與路徑中尋找，**子字串命中即算**，但兩端套 ASCII
  詞界：命中處的前後一個字元不得是 [A-Za-z0-9_]（關鍵字該端本身不是這類字元時此限
  不適用，故中日韓字串不受影響）。詞界**刻意不含連字號**——真實洩漏形態正是
  <前線 id>-<後綴>（例如 scene_id 用前線 id 當字首），把 - 算進詞界會把它放過。
  - 命中前線 id → leak 記為固定代碼 front-id、ok:false、結束碼 1。
  - 命中前線 name → warn 加 front-name，不影響 ok 與結束碼（任務名逐字等於前線
    name 不算違反，命名不劇透的職責不在本協定）。
  - **命中的前線字串本身不會進 leak／warn 欄**（健檢輸出正是回報問題時會被貼出去的
    東西）。但命中若來自**檔名**，該檔名仍會出現在 file 欄——那是指出問題所必需。
  - 診斷：leak 為 front-id 卻看不出原因時，多半是某個前線 id 太短、或剛好是一般用語，
    請自行以 game/private/director/fronts/ 各檔的 id 去搜尋被回報的檔案；若命中落在
    無關詞裡，該改的是前線 id（換更具辨識度的 slug），不是玩家可見檔。
  - goal／resources／omens／secret／next_reasonable_action 等散文欄位與 clocks 讀數
    **不**納入比對來源：它們與玩家可見素材本來就會重疊，納入必然誤報。條文層的禁止
    範圍大於本工具的機械覆蓋範圍，見 DATA-SCHEMA〈前線資訊禁止清單〉。
  - 前線檔讀不成（不是合法 UTF-8、無法解析、頂層不是物件、不是一般檔）時只計入
    fronts_unreadable，不輸出其檔名。
  - 只讀 fronts/ 頂層、不遞迴。

三、環境資訊警示（命中→warn 加 path-like，不影響 ok 與結束碼）：
  狀態檔的欄位值應只含遊戲內容，不含本機路徑、使用者名稱等環境資訊。偵測四類樣式：
  磁碟機路徑（C:\\ 、D:/）、家目錄片段（/Users/、\\Users\\、/home/）、環境變數
  （%USERPROFILE%、%APPDATA%、%HOMEPATH%、%HOMEDRIVE%、$HOME）、檔案 URL
  （file://）。精度說明：第一類要求冒號前那個字母之前不得是字母，故 http:// 這類
  scheme 不誤報；**第二類則可能被路徑含 /home/ 或 /Users/ 的一般網址打到**，屬預期的
  低成本誤報（只是 warning）。比對的是整份檔案文字（不只欄位值）。命中內容一律不
  回顯——那串正是本項要防的東西。

路徑語意：
  路徑不存在 → 結束碼 1 並於 stderr 報錯；路徑存在但其下無可掃檔案 → 結束碼 0
  且彙總為 {"scanned":0,...}。兩者可據此區分，供自動化盲跑使用。

選項：
  --help  顯示本說明並結束。

本工具僅讀取、不修改任何檔案；它是輔助自查、非寫入驗證的替代（見 PLAYBOOK〈每回合〉第 5 步）。
`;

// 導演私有檔的識別字串：出現在玩家可見檔即違反公私分層（DATA-SCHEMA〈主持人操作日誌〉）。
// 這六個是協定固定詞彙，命中時照字面回報；戰役專屬的字串（前線 id／name）則只回代碼。
const PRIVATE_MARKERS = ['host-log', 'hlog-', 'campaign-arc', 'hook-market', 'fronts/', 'private/director'];

// 前線命中時回報的固定代碼。不回顯 id／name 本身：健檢輸出會被貼進問題回報，
// 而它們屬戰役私有識別碼（DATA-SCHEMA〈主持人操作日誌〉「私有檔案的存在本身即機密」）。
const FRONT_ID_CODE = 'front-id';
const FRONT_NAME_CODE = 'front-name';
const PATH_LIKE_CODE = 'path-like';

// 這些位置提及私有檔名屬正常，不套用私有字串／前線比對／環境資訊三項檢查：
// game/private/ 內的私有檔本來就會提及自己；tools/ 內的夾具檔以這些字面為測試資料；
// example-campaign/private-director/ 是隨包出貨的範例導演素材，與私有素材同等待遇。
// 只列 private-director 子目錄而非整個 example-campaign/：後者還有玩家可見的
// reference/ 範例素材，那正是最需要受檢的地方（見 PLAYBOOK〈狀態健檢〉）。
const EXEMPT_SEGMENTS = ['/game/private/', '/tools/', '/example-campaign/private-director/'];

// .md 只在這個區段之內收集（相對發行包根）。整包掃描時 protocol/ 等說明文件本來就在
// 用白話說明那些路徑，收集它們只會噴假紅；而 game/state/ 底下的 .md（摘要等）是真正的
// 玩家可見文件，適用〈前線資訊禁止清單〉。找不到發行包根時此規則等於停用，故 summary
// 以 base_found 明示。
const MD_SCOPE = 'game/state/';

// 前線比對來源（相對發行包根）。只讀頂層，不遞迴。
// 註：把已收束的前線移進 archive/fronts/ 的封存慣例目前尚未進協定條文；該慣例一旦
// 落地，須把那個路徑加為第二個來源，否則已收束前線的 id 就不再被攔。
const FRONTS_DIR = ['game', 'private', 'director', 'fronts'];

// A14：疑似本機路徑／環境資訊樣式。四類高精度樣式，命中只給 warning。
// 磁碟機路徑用 lookbehind 排除 http:// 這類 scheme——否則每個網址都會誤報。
const PATH_LIKE_PATTERNS = [
  /(?<![A-Za-z])[A-Za-z]:[\\/]/u,
  /[\\/](?:Users|home)[\\/]/u,
  /%(?:USERPROFILE|APPDATA|HOMEPATH|HOMEDRIVE)%/u,
  /\$HOME(?![A-Za-z0-9_])/u,
  /file:\/\//u,
];

// 詞界字元。刻意不含 '-'：真實洩漏形態是 <前線 id>-<後綴>。
const WORD_CHAR = /[A-Za-z0-9_]/u;

// fatal ＋ ignoreBOM 才等同 Python 的 open(encoding="utf-8")：
// fatal → 不合法位元組丟例外（而非靜默換成 U+FFFD）；
// ignoreBOM: true → **不**吃掉開頭的 BOM（預設會吃掉，Python 不會，會造成分歧）。
const UTF8_STRICT = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// 讀成字串；讀不到或不是合法 UTF-8 時回 null。
function readTextStrict(absPath) {
  let buf;
  try {
    buf = readFileSync(absPath);
  } catch {
    return null;
  }
  try {
    return UTF8_STRICT.decode(buf);
  } catch {
    return null;
  }
}

// 整串 needle 當關鍵字尋找，兩端套 ASCII 詞界（needle 該端本身不是詞字元時不套，
// 故 CJK 關鍵字行為與純子字串比對相同）。
function containsToken(haystack, needle) {
  if (needle === '') return false;
  const headBound = WORD_CHAR.test(needle[0]);
  const tailBound = WORD_CHAR.test(needle[needle.length - 1]);
  let from = 0;
  for (;;) {
    const at = haystack.indexOf(needle, from);
    if (at < 0) return false;
    const before = at > 0 ? haystack[at - 1] : '';
    const after = at + needle.length < haystack.length ? haystack[at + needle.length] : '';
    const headOk = !headBound || before === '' || !WORD_CHAR.test(before);
    const tailOk = !tailBound || after === '' || !WORD_CHAR.test(after);
    if (headOk && tailOk) return true;
    from = at + 1;
  }
}

// 依 Unicode code point 比較，與 Python 的字串排序一致。
// JS 預設的 `<` 比的是 UTF-16 code unit，BMP 外的檔名會與 Python 相反。
function compareCodePoints(a, b) {
  const ca = Array.from(a);
  const cb = Array.from(b);
  const shared = Math.min(ca.length, cb.length);
  for (let i = 0; i < shared; i += 1) {
    const x = ca[i].codePointAt(0);
    const y = cb[i].codePointAt(0);
    if (x !== y) return x < y ? -1 : 1;
  }
  if (ca.length === cb.length) return 0;
  return ca.length < cb.length ? -1 : 1;
}

// 發行包根＝自 startDir 往上第一個含 template.json 的目錄；找不到則以 fallback 為準。
// 回傳 {dir, found}——found 會進 summary.base_found，因為找不到時 .md 收集、豁免錨定
// 與前線比對三者同時失去基準，不明示就看不出綠燈是「沒問題」還是「沒檢查」。
// 豁免必須以發行包根為基準：發行包會被解壓到任意位置，用絕對路徑比對時祖先目錄名
// （例如某層剛好叫 tools）會讓整棵樹靜默豁免，形成隱私偽陰性。
// isFile 而非 existsSync：existsSync 對同名目錄也回 true，healthcheck.py 用的是
// os.path.isfile，兩支實作在「有人放了一個叫 template.json 的資料夾」時必須一致。
function isFile(p) {
  try {
    return statSync(p).isFile();
  } catch {
    return false;
  }
}

function findBase(startDir, fallback) {
  let dir = resolve(startDir);
  for (;;) {
    if (isFile(join(dir, 'template.json'))) return { dir, found: true };
    const parent = dirname(dir);
    if (parent === dir) return { dir: resolve(fallback), found: false };
    dir = parent;
  }
}

// 相對發行包根的正斜線路徑；豁免、.md 範圍與路徑比對都以它為準。
function relToBase(absPath, base) {
  return relative(base, resolve(absPath)).split(sep).join('/');
}

// 前綴錨定（startsWith）而非任意位置比對：豁免的是「發行包根底下這幾個目錄」，不是
// 「路徑裡任何一層叫這個名字」。用任意位置比對時，玩家自建的 game/state/tools/ 會讓
// 其下檔案靜默豁免——那是玩家可寫區，正是最需要檢查的地方。
function leakExempt(relBase) {
  const norm = `/${relBase}/`;
  return EXEMPT_SEGMENTS.some((seg) => norm.startsWith(seg));
}

// 讀前線來源：只取頂層 *.json 的 id 與 name 兩個字串鍵。讀不成者只計數、不記檔名
// ——私有檔案的存在本身即機密，路徑不得進輸出。
function readFronts(base) {
  const dir = join(base, ...FRONTS_DIR);
  let names;
  try {
    names = readdirSync(dir).sort(compareCodePoints);
  } catch {
    return { ids: [], names: [], scanned: 0, unreadable: 0 };
  }
  const ids = new Set();
  const frontNames = new Set();
  let scanned = 0;
  let unreadable = 0;
  for (const name of names) {
    if (!/\.json$/u.test(name)) continue;
    const full = join(dir, name);
    scanned += 1;
    let st;
    try {
      st = lstatSync(full);
    } catch {
      unreadable += 1;
      continue;
    }
    // 符號連結與非一般檔也計入 unreadable：「有這個來源但沒讀成」才是誠實的訊號，
    // 靜默跳過就等於 fronts_scanned 這個欄位存在的理由被繞過。
    if (st.isSymbolicLink() || !st.isFile()) {
      unreadable += 1;
      continue;
    }
    const text = readTextStrict(full);
    if (text === null) {
      unreadable += 1;
      continue;
    }
    let obj;
    try {
      obj = JSON.parse(text);
    } catch {
      unreadable += 1;
      continue;
    }
    if (obj === null || typeof obj !== 'object' || Array.isArray(obj)) {
      unreadable += 1;
      continue;
    }
    if (typeof obj.id === 'string' && obj.id !== '') ids.add(obj.id);
    if (typeof obj.name === 'string' && obj.name !== '') frontNames.add(obj.name);
  }
  return {
    ids: [...ids].sort(compareCodePoints),
    names: [...frontNames].sort(compareCodePoints),
    scanned,
    unreadable,
  };
}

function fail(message) {
  process.stderr.write(`${message}\n`);
  process.exit(1);
}

// 遞迴收集 .json/.jsonl（全樹）與 .md（僅 MD_SCOPE 之內），回傳 {abs, rel} 陣列。
// 符號連結一律略過，無法讀取的目錄／項目略過（與 healthcheck.py 行為對齊）。
function collect(root, base) {
  const files = [];
  const walk = (dir) => {
    let names;
    try {
      names = readdirSync(dir).sort(compareCodePoints);
    } catch {
      return;
    }
    for (const name of names) {
      const full = join(dir, name);
      let st;
      try {
        st = lstatSync(full);
      } catch {
        continue;
      }
      if (st.isSymbolicLink()) continue;
      if (st.isDirectory()) walk(full);
      else if (/\.(?:json|jsonl)$/u.test(name)) files.push(full);
      else if (/\.md$/u.test(name) && relToBase(full, base).startsWith(MD_SCOPE)) files.push(full);
    }
  };
  walk(root);
  return files
    .map((abs) => ({ abs, rel: relative(root, abs).split(sep).join('/') }))
    .sort((a, b) => compareCodePoints(a.rel, b.rel));
}

// 檢查單一檔案，回傳 {kind, ok, line, leak, warn}。
// checkLeak 為 false 時（該檔相對發行包根落在 EXEMPT_SEGMENTS 之內）三項字串檢查全跳過。
function check(absPath, relBase, checkLeak, fronts) {
  const kind = absPath.endsWith('.jsonl') ? 'jsonl' : absPath.endsWith('.md') ? 'md' : 'json';
  const text = readTextStrict(absPath);
  if (text === null) return { kind, ok: false, line: null, leak: null, warn: [] };
  let leak = null;
  const warn = [];
  if (checkLeak) {
    // 內容與路徑同一輪比對，故「清單順序決定回報哪一個」的既有語意不變。
    leak = PRIVATE_MARKERS.find((m) => text.includes(m) || relBase.includes(m)) ?? null;
    if (leak === null && fronts.ids.some((id) => containsToken(text, id) || containsToken(relBase, id))) {
      leak = FRONT_ID_CODE;
    }
    if (fronts.names.some((n) => containsToken(text, n) || containsToken(relBase, n))) warn.push(FRONT_NAME_CODE);
    if (PATH_LIKE_PATTERNS.some((re) => re.test(text))) warn.push(PATH_LIKE_CODE);
  }
  if (kind === 'md') return { kind, ok: leak === null, line: null, leak, warn };
  if (kind === 'jsonl') {
    const lines = text.split(/\r?\n/u);
    for (let i = 0; i < lines.length; i += 1) {
      if (lines[i].trim() === '') continue;
      try {
        JSON.parse(lines[i]);
      } catch {
        return { kind, ok: false, line: i + 1, leak, warn };
      }
    }
    return { kind, ok: leak === null, line: null, leak, warn };
  }
  try {
    JSON.parse(text);
    return { kind, ok: leak === null, line: null, leak, warn };
  } catch {
    return { kind, ok: false, line: null, leak, warn };
  }
}

function main() {
  const argv = process.argv.slice(2);
  if (argv.includes('--help') || argv.includes('-h')) {
    process.stdout.write(HELP);
    return;
  }
  for (const a of argv) {
    if (a.startsWith('-')) fail(`錯誤：未知參數：${a}`);
  }
  if (argv.length > 1) fail('錯誤：只能提供一個路徑。');
  const target = argv.length === 1 ? argv[0] : 'game/state';

  let st;
  try {
    st = statSync(target);
  } catch {
    fail(`錯誤：路徑不存在：${target}`);
    return;
  }

  // 豁免基準：目標為檔案時自其所在目錄起算；找不到發行包根時退回掃描起點。
  const startDir = st.isDirectory() ? target : dirname(resolve(target));
  const base = findBase(startDir, startDir);
  const fronts = readFronts(base.dir);

  const entries = st.isDirectory() ? collect(target, base.dir) : [{ abs: target, rel: basename(target) }];

  let ok = 0;
  let failed = 0;
  let warned = 0;
  const out = [];
  for (const e of entries) {
    // 逐檔判定豁免：祖先目錄掃描時，私有檔與夾具檔仍各自豁免。
    const relBase = relToBase(e.abs, base.dir);
    const r = check(e.abs, relBase, !leakExempt(relBase), fronts);
    if (r.ok) ok += 1;
    else failed += 1;
    if (r.warn.length > 0) warned += 1;
    out.push(JSON.stringify({ file: e.rel, kind: r.kind, ok: r.ok, line: r.line, leak: r.leak, warn: r.warn }));
  }
  out.push(
    JSON.stringify({
      summary: {
        scanned: entries.length,
        ok,
        failed,
        warned,
        base_found: base.found,
        fronts_scanned: fronts.scanned,
        fronts_unreadable: fronts.unreadable,
      },
    }),
  );
  process.stdout.write(`${out.join('\n')}\n`);
  process.exit(failed > 0 ? 1 : 0);
}

main();
