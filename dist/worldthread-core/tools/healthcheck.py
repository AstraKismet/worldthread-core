# Worldthread 狀態健檢工具：遞迴掃描目錄下的 .json/.jsonl（與 game/state/ 之下的 .md），
# 逐檔回報是否可解析、是否夾帶導演私有識別字串，並附非阻斷的 warning。
# 零依賴：僅使用 Python 標準庫。相容 Python 3.8+。
# 與 tools/healthcheck.mjs 共用同一份輸出契約：同一目錄樹兩支工具的輸出逐位元一致，
# 可互為對照組（契約由 tools/healthcheck.fixtures.jsonl 鎖定）。僅讀取、不修改任何檔案。
# 契約範圍：目標樹為一般檔案與目錄；符號連結一律略過、無法讀取的項目略過而非中止
# （game/state 正常情況下不含符號連結，兩支工具在此範圍內逐位元一致）。
# 編碼：一律以**嚴格** UTF-8 解碼（不合法即視同讀取失敗 → ok:false、leak:null），且不吃掉
# BOM（open(encoding="utf-8") 本來就保留 BOM；Node 端須顯式 ignoreBOM: true 才對齊）。
# 換行以 newline="" 關閉 universal newlines，否則單獨的 \r 會被翻成 \n 而與 Node 分歧。
# 排序：輸出行序以 Unicode code point 排序（Python 的 sorted() 本來就是；Node 端須顯式
# 以 code point 比較，其預設的 UTF-16 code unit 序會讓 BMP 外的檔名相反）。
# 發行包根上溯（find_base）的契約範圍：於 POSIX 根、Windows 磁碟根與一般 UNC 根
# （\\server\share）皆會終止；\\?\UNC\ 延伸路徑的走訪深度兩支實作不同，但在其上找不到
# template.json 時 base 結果仍相同，故不產生輸出差異。豁免比對前提是 base 必為掃描目標
# 的祖先（故與檔案同磁碟）——若日後允許外部指定 base，須先補跨磁碟的雙實作契約案例：
# path.relative 會回傳絕對路徑，而 os.path.relpath 會丟 ValueError。
import json
import os
import re
import sys

HELP = """用法：python healthcheck.py [路徑]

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
"""

# 導演私有檔的識別字串：出現在玩家可見檔即違反公私分層（DATA-SCHEMA〈主持人操作日誌〉）。
# 這六個是協定固定詞彙，命中時照字面回報；戰役專屬的字串（前線 id／name）則只回代碼。
PRIVATE_MARKERS = ["host-log", "hlog-", "campaign-arc", "hook-market", "fronts/", "private/director"]

# 前線命中時回報的固定代碼。不回顯 id／name 本身：健檢輸出會被貼進問題回報，
# 而它們屬戰役私有識別碼（DATA-SCHEMA〈主持人操作日誌〉「私有檔案的存在本身即機密」）。
FRONT_ID_CODE = "front-id"
FRONT_NAME_CODE = "front-name"
PATH_LIKE_CODE = "path-like"

# 這些位置提及私有檔名屬正常，不套用私有字串／前線比對／環境資訊三項檢查：
# game/private/ 內的私有檔本來就會提及自己；tools/ 內的夾具檔以這些字面為測試資料；
# example-campaign/private-director/ 是隨包出貨的範例導演素材，與私有素材同等待遇。
# 只列 private-director 子目錄而非整個 example-campaign/：後者還有玩家可見的
# reference/ 範例素材，那正是最需要受檢的地方（見 PLAYBOOK〈狀態健檢〉）。
EXEMPT_SEGMENTS = ["/game/private/", "/tools/", "/example-campaign/private-director/"]

# .md 只在這個區段之內收集（相對發行包根）。整包掃描時 protocol/ 等說明文件本來就在
# 用白話說明那些路徑，收集它們只會噴假紅；而 game/state/ 底下的 .md（摘要等）是真正的
# 玩家可見文件，適用〈前線資訊禁止清單〉。找不到發行包根時此規則等於停用，故 summary
# 以 base_found 明示。
MD_SCOPE = "game/state/"

# 前線比對來源（相對發行包根）。只讀頂層，不遞迴。
# 註：把已收束的前線移進 archive/fronts/ 的封存慣例目前尚未進協定條文；該慣例一旦
# 落地，須把那個路徑加為第二個來源，否則已收束前線的 id 就不再被攔。
FRONTS_DIR = ["game", "private", "director", "fronts"]

# A14：疑似本機路徑／環境資訊樣式。四類高精度樣式，命中只給 warning。
# 磁碟機路徑用 lookbehind 排除 http:// 這類 scheme——否則每個網址都會誤報。
PATH_LIKE_PATTERNS = [
    re.compile(r"(?<![A-Za-z])[A-Za-z]:[\\/]"),
    re.compile(r"[\\/](?:Users|home)[\\/]"),
    re.compile(r"%(?:USERPROFILE|APPDATA|HOMEPATH|HOMEDRIVE)%"),
    re.compile(r"\$HOME(?![A-Za-z0-9_])"),
    re.compile(r"file://"),
]

# 詞界字元。刻意不含 '-'：真實洩漏形態是 <前線 id>-<後綴>。
WORD_CHAR = re.compile(r"[A-Za-z0-9_]")


# 讀成字串；讀不到或不是合法 UTF-8 時回 None。
# newline="" 關閉 universal newlines：預設會把單獨的 \r 翻成 \n，與 Node 的
# split(/\r?\n/) 分歧（且會讓下方剝除尾端 \r 的那行變成死碼）。
def read_text_strict(abs_path):
    try:
        with open(abs_path, "r", encoding="utf-8", newline="") as handle:
            return handle.read()
    except Exception:
        return None


# 整串 needle 當關鍵字尋找，兩端套 ASCII 詞界（needle 該端本身不是詞字元時不套，
# 故 CJK 關鍵字行為與純子字串比對相同）。
def contains_token(haystack, needle):
    if needle == "":
        return False
    head_bound = WORD_CHAR.match(needle[0]) is not None
    tail_bound = WORD_CHAR.match(needle[-1]) is not None
    size = len(needle)
    start = 0
    while True:
        at = haystack.find(needle, start)
        if at < 0:
            return False
        before = haystack[at - 1] if at > 0 else ""
        after = haystack[at + size] if at + size < len(haystack) else ""
        head_ok = (not head_bound) or before == "" or WORD_CHAR.match(before) is None
        tail_ok = (not tail_bound) or after == "" or WORD_CHAR.match(after) is None
        if head_ok and tail_ok:
            return True
        start = at + 1


# 發行包根＝自 start_dir 往上第一個含 template.json 的目錄；找不到則以 fallback 為準。
# 回傳 (dir, found)——found 會進 summary.base_found，因為找不到時 .md 收集、豁免錨定
# 與前線比對三者同時失去基準，不明示就看不出綠燈是「沒問題」還是「沒檢查」。
# 豁免必須以發行包根為基準：發行包會被解壓到任意位置，用絕對路徑比對時祖先目錄名
# （例如某層剛好叫 tools）會讓整棵樹靜默豁免，形成隱私偽陰性。
def find_base(start_dir, fallback):
    d = os.path.abspath(start_dir)
    while True:
        if os.path.isfile(os.path.join(d, "template.json")):
            return d, True
        parent = os.path.dirname(d)
        if parent == d:
            return os.path.abspath(fallback), False
        d = parent


# 相對發行包根的正斜線路徑；豁免、.md 範圍與路徑比對都以它為準。
def rel_to_base(abs_path, base):
    return os.path.relpath(os.path.abspath(abs_path), base).replace(os.sep, "/")


# 前綴錨定（startswith）而非任意位置比對：豁免的是「發行包根底下這幾個目錄」，不是
# 「路徑裡任何一層叫這個名字」。用任意位置比對時，玩家自建的 game/state/tools/ 會讓
# 其下檔案靜默豁免——那是玩家可寫區，正是最需要檢查的地方。
def leak_exempt(rel_base):
    norm = "/" + rel_base + "/"
    for seg in EXEMPT_SEGMENTS:
        if norm.startswith(seg):
            return True
    return False


# 讀前線來源：只取頂層 *.json 的 id 與 name 兩個字串鍵。讀不成者只計數、不記檔名
# ——私有檔案的存在本身即機密，路徑不得進輸出。
def read_fronts(base):
    directory = os.path.join(base, *FRONTS_DIR)
    try:
        names = sorted(os.listdir(directory))
    except Exception:
        return {"ids": [], "names": [], "scanned": 0, "unreadable": 0}
    ids = set()
    front_names = set()
    scanned = 0
    unreadable = 0
    for name in names:
        if not name.endswith(".json"):
            continue
        full = os.path.join(directory, name)
        scanned += 1
        # 符號連結與非一般檔也計入 unreadable：「有這個來源但沒讀成」才是誠實的訊號，
        # 靜默跳過就等於 fronts_scanned 這個欄位存在的理由被繞過。
        if os.path.islink(full) or not os.path.isfile(full):
            unreadable += 1
            continue
        text = read_text_strict(full)
        if text is None:
            unreadable += 1
            continue
        try:
            obj = json.loads(text)
        except Exception:
            unreadable += 1
            continue
        if not isinstance(obj, dict):
            unreadable += 1
            continue
        if isinstance(obj.get("id"), str) and obj["id"] != "":
            ids.add(obj["id"])
        if isinstance(obj.get("name"), str) and obj["name"] != "":
            front_names.add(obj["name"])
    return {
        "ids": sorted(ids),
        "names": sorted(front_names),
        "scanned": scanned,
        "unreadable": unreadable,
    }


def write_out(text):
    # 直接寫位元組：避免 Windows 文字模式把 \n 轉成 \r\n，確保輸出與 healthcheck.mjs 逐位元一致。
    sys.stdout.buffer.write(text.encode("utf-8"))
    sys.stdout.buffer.flush()


def fail(message):
    sys.stderr.buffer.write((message + "\n").encode("utf-8"))
    sys.stderr.buffer.flush()
    sys.exit(1)


# 遞迴收集 .json/.jsonl（全樹）與 .md（僅 MD_SCOPE 之內），回傳 [{abs, rel}]，
# 依 rel（相對於 root 的正斜線路徑）排序。
# 符號連結一律略過（不追蹤目錄符號連結、也不納入檔案符號連結），與 healthcheck.mjs 行為對齊。
def collect(root, base):
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(
            d for d in dirnames if not os.path.islink(os.path.join(dirpath, d))
        )
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            if os.path.islink(full):
                continue
            if name.endswith(".json") or name.endswith(".jsonl"):
                files.append(full)
            elif name.endswith(".md") and rel_to_base(full, base).startswith(MD_SCOPE):
                files.append(full)
    entries = [{"abs": f, "rel": os.path.relpath(f, root).replace(os.sep, "/")} for f in files]
    entries.sort(key=lambda e: e["rel"])
    return entries


# 檢查單一檔案，回傳 {kind, ok, line, leak, warn}。
# check_leak 為 False 時（該檔相對發行包根落在 EXEMPT_SEGMENTS 之內）三項字串檢查全跳過。
def check(abs_path, rel_base, check_leak, fronts):
    if abs_path.endswith(".jsonl"):
        kind = "jsonl"
    elif abs_path.endswith(".md"):
        kind = "md"
    else:
        kind = "json"
    text = read_text_strict(abs_path)
    if text is None:
        return {"kind": kind, "ok": False, "line": None, "leak": None, "warn": []}
    leak = None
    warn = []
    if check_leak:
        # 內容與路徑同一輪比對，故「清單順序決定回報哪一個」的既有語意不變。
        for marker in PRIVATE_MARKERS:
            if marker in text or marker in rel_base:
                leak = marker
                break
        if leak is None:
            for front_id in fronts["ids"]:
                if contains_token(text, front_id) or contains_token(rel_base, front_id):
                    leak = FRONT_ID_CODE
                    break
        for front_name in fronts["names"]:
            if contains_token(text, front_name) or contains_token(rel_base, front_name):
                warn.append(FRONT_NAME_CODE)
                break
        for pattern in PATH_LIKE_PATTERNS:
            if pattern.search(text):
                warn.append(PATH_LIKE_CODE)
                break
    if kind == "md":
        return {"kind": kind, "ok": leak is None, "line": None, "leak": leak, "warn": warn}
    if kind == "jsonl":
        lines = text.split("\n")
        for i, raw in enumerate(lines):
            line = raw[:-1] if raw.endswith("\r") else raw
            if line.strip() == "":
                continue
            try:
                json.loads(line)
            except Exception:
                return {"kind": kind, "ok": False, "line": i + 1, "leak": leak, "warn": warn}
        return {"kind": kind, "ok": leak is None, "line": None, "leak": leak, "warn": warn}
    try:
        json.loads(text)
        return {"kind": kind, "ok": leak is None, "line": None, "leak": leak, "warn": warn}
    except Exception:
        return {"kind": kind, "ok": False, "line": None, "leak": leak, "warn": warn}


def dumps(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def main():
    argv = sys.argv[1:]
    if "--help" in argv or "-h" in argv:
        write_out(HELP)
        return
    for a in argv:
        if a.startswith("-"):
            fail("錯誤：未知參數：{0}".format(a))
    if len(argv) > 1:
        fail("錯誤：只能提供一個路徑。")
    target = argv[0] if len(argv) == 1 else "game/state"

    if not os.path.exists(target):
        fail("錯誤：路徑不存在：{0}".format(target))

    # 豁免基準：目標為檔案時自其所在目錄起算；找不到發行包根時退回掃描起點。
    if os.path.isdir(target):
        start_dir = target
    else:
        start_dir = os.path.dirname(os.path.abspath(target))
    base_dir, base_found = find_base(start_dir, start_dir)
    fronts = read_fronts(base_dir)

    if os.path.isdir(target):
        entries = collect(target, base_dir)
    else:
        entries = [{"abs": target, "rel": os.path.basename(target)}]

    ok = 0
    failed = 0
    warned = 0
    out = []
    for e in entries:
        # 逐檔判定豁免：祖先目錄掃描時，私有檔與夾具檔仍各自豁免。
        rel_base = rel_to_base(e["abs"], base_dir)
        r = check(e["abs"], rel_base, not leak_exempt(rel_base), fronts)
        if r["ok"]:
            ok += 1
        else:
            failed += 1
        if len(r["warn"]) > 0:
            warned += 1
        out.append(
            dumps(
                {
                    "file": e["rel"],
                    "kind": r["kind"],
                    "ok": r["ok"],
                    "line": r["line"],
                    "leak": r["leak"],
                    "warn": r["warn"],
                }
            )
        )
    out.append(
        dumps(
            {
                "summary": {
                    "scanned": len(entries),
                    "ok": ok,
                    "failed": failed,
                    "warned": warned,
                    "base_found": base_found,
                    "fronts_scanned": fronts["scanned"],
                    "fronts_unreadable": fronts["unreadable"],
                }
            }
        )
    )
    write_out("\n".join(out) + "\n")
    sys.exit(1 if failed > 0 else 0)


if __name__ == "__main__":
    main()
