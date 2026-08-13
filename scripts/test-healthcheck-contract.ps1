[CmdletBinding()]
param(
    [string]$PackagePath = 'dist/worldthread-core'
)

$ErrorActionPreference = 'Stop'

# THIS FILE MUST STAY UTF-8 *WITH BOM*. Windows PowerShell 5.1 reads a BOM-less script
# as ANSI, which mangles the Chinese string literals in the blocks below -- usually into
# a parse error, but the guards below make a survivable mangling loud instead of silent.
#
# Two guards, because neither alone is enough: the byte check catches a lost BOM even on
# pwsh/Linux (CI), where UTF-8 decodes fine and the probe would pass silently; the probe
# catches an editor that re-encoded the text while keeping a BOM.
$scriptBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
if ($scriptBytes.Length -lt 3 -or $scriptBytes[0] -ne 239 -or $scriptBytes[1] -ne 187 -or $scriptBytes[2] -ne 191) {
    throw "BOM lost: $PSCommandPath must be saved as UTF-8 WITH BOM (Windows PowerShell 5.1 reads a BOM-less script as ANSI and mangles its Chinese literals)."
}
$encodingProbe = '靜默的搖鐘人'
if ($encodingProbe.Length -ne 6) {
    throw "Encoding lost: this script must be saved as UTF-8 with BOM (probe decoded to $($encodingProbe.Length) chars, expected 6)."
}

if (-not (Test-Path -LiteralPath $PackagePath -PathType Container)) {
    throw "Package directory not found: $PackagePath"
}
$PackagePath = (Resolve-Path -LiteralPath $PackagePath).Path

$fixturesPath = Join-Path $PackagePath 'tools/healthcheck.fixtures.jsonl'
$mjsPath = Join-Path $PackagePath 'tools/healthcheck.mjs'
$pyPath = Join-Path $PackagePath 'tools/healthcheck.py'
foreach ($required in @($fixturesPath, $mjsPath, $pyPath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
        throw "Missing required file: $required"
    }
}

# Runs a tool and captures exit code plus UTF-8 stdout/stderr. Uses
# System.Diagnostics.Process directly: PowerShell 5.1 wraps native stderr in
# ErrorRecords and its stream redirection mangles the raw bytes we compare.
function Invoke-Tool([string]$Exe, [string[]]$ArgumentParts) {
    $rendered = foreach ($part in $ArgumentParts) {
        if ($part -match '"') { throw "Tool arguments must not contain quotes: $part" }
        if ($part -match '\s') { '"' + $part + '"' } else { $part }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = ($rendered -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $process = [System.Diagnostics.Process]::Start($psi)
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

# Picks the first candidate that exists and answers --version with exit 0
# (skips e.g. the Windows Store python stub). Returns exe plus prefix args.
function Find-Runtime([object[]]$Candidates, [string]$Label) {
    foreach ($candidate in $Candidates) {
        $command = Get-Command $candidate.Name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $command) { continue }
        try {
            $probe = Invoke-Tool $command.Source ($candidate.Prefix + @('--version'))
        } catch {
            continue
        }
        if ($probe.ExitCode -eq 0) {
            return [pscustomobject]@{ Exe = $command.Source; Prefix = $candidate.Prefix }
        }
    }
    $names = ($Candidates | ForEach-Object { $_.Name }) -join ', '
    throw "Runtime not found for ${Label} (tried: $names)."
}

$node = Find-Runtime @(@{ Name = 'node'; Prefix = @() }) 'Node.js 18+'
$python = Find-Runtime @(
    @{ Name = 'python3'; Prefix = @() },
    @{ Name = 'python'; Prefix = @() },
    @{ Name = 'py'; Prefix = @('-3') }
) 'Python 3.8+'
$nodePrefix = @($node.Prefix + @($mjsPath))
$pyPrefix = @($python.Prefix + @($pyPath))

# Runs both tools with the same args; returns their captured results.
function Invoke-Both([string[]]$ToolArgs) {
    return [pscustomobject]@{
        Node = Invoke-Tool $node.Exe ($nodePrefix + $ToolArgs)
        Python = Invoke-Tool $python.Exe ($pyPrefix + $ToolArgs)
    }
}

$script:failures = New-Object System.Collections.Generic.List[string]
function Assert-True($Condition, $Message) {
    if (-not $Condition) { $script:failures.Add($Message) }
}

# Splits tool stdout into a file->result map plus the summary object.
function Read-Report([string]$StdOut) {
    $map = @{}
    $summary = $null
    foreach ($outLine in ($StdOut -split "`n")) {
        $trimmed = $outLine.Trim()
        if ($trimmed -eq '') { continue }
        $obj = $trimmed | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains 'summary') { $summary = $obj.summary } else { $map[$obj.file] = $obj }
    }
    return [pscustomobject]@{ Files = $map; Summary = $summary }
}

# Renders a warn array for comparison. PowerShell 5.1 unwraps single-element JSON
# arrays into a bare string, so both sides go through @() before joining.
function Format-Warn($Value) {
    if ($null -eq $Value) { return '<null>' }
    return (@($Value) -join ',')
}

# Load fixtures: each line describes one file (name + content) + expected result.
$fixtures = @()
foreach ($line in Get-Content -LiteralPath $fixturesPath -Encoding UTF8) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $fixtures += , ($line | ConvertFrom-Json)
}
if ($fixtures.Count -eq 0) { throw "No fixtures found in $fixturesPath" }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Marks a temp tree as a package root. The leak exemption is judged relative to the
# first ancestor holding template.json, so blocks that assert exemption must place
# one; blocks that assert NO exemption must not.
function Write-Manifest([string]$Root) {
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    [System.IO.File]::WriteAllText(
        (Join-Path $Root 'template.json'),
        '{"name":"worldthread-core","version":"0.0.0"}',
        $utf8NoBom)
}

function Write-Fixtures([string]$Root, [object[]]$Items) {
    foreach ($fx in $Items) {
        $dest = Join-Path $Root ($fx.name -replace '/', [System.IO.Path]::DirectorySeparatorChar)
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        [System.IO.File]::WriteAllText($dest, [string]$fx.content, $utf8NoBom)
    }
}

# Builds an ad-hoc file list for the blocks that need shapes no fixture describes.
function New-File([string]$Name, [string]$Content) {
    return [pscustomobject]@{ name = $Name; content = $Content }
}

# Two temp trees: all fixtures (has failures) and clean subset (all valid).
# Both are real packages with the fixtures under game/state/, because .md files are
# only collected when their package-root-relative path falls under game/state/.
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-" + [System.Guid]::NewGuid().ToString('N'))
$tempClean = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-clean-" + [System.Guid]::NewGuid().ToString('N'))
$tempState = Join-Path (Join-Path $tempRoot 'game') 'state'
$tempCleanState = Join-Path (Join-Path $tempClean 'game') 'state'
New-Item -ItemType Directory -Force -Path $tempState | Out-Null
New-Item -ItemType Directory -Force -Path $tempCleanState | Out-Null
try {
    # Inside the try: if manifest writing throws, the finally block must still clean up.
    Write-Manifest $tempRoot
    Write-Manifest $tempClean
    Write-Fixtures $tempState $fixtures
    $cleanFixtures = @($fixtures | Where-Object { $_.expect_ok })
    Write-Fixtures $tempCleanState $cleanFixtures

    $expFailed = @($fixtures | Where-Object { -not $_.expect_ok }).Count
    $expOk = @($fixtures | Where-Object { $_.expect_ok }).Count
    # A fixture missing expect_warn would silently inflate $expWarned: PS 5.1 turns a missing
    # property into $null, and @($null).Count is 1, not 0. Require the key explicitly.
    foreach ($fx in $fixtures) {
        Assert-True ($fx.PSObject.Properties.Name -contains 'expect_warn') "$($fx.name): fixture is missing the required expect_warn key"
    }
    $expWarned = @($fixtures | Where-Object { @($_.expect_warn).Count -gt 0 }).Count
    Assert-True ($expWarned -gt 0) "no fixture expects a warning; the warn assertions would be vacuous"
    Assert-True (@($fixtures | Where-Object { $_.kind -eq 'md' }).Count -gt 0) "no .md fixtures; the md-scanning assertions would be vacuous"

    # === Block 1: full dir scan (has failures -> exit 1), per-file + summary ===
    $r = Invoke-Both @($tempState)
    Assert-True ($r.Node.ExitCode -eq 1) "full-scan: node exit $($r.Node.ExitCode), expected 1"
    Assert-True ($r.Python.ExitCode -eq 1) "full-scan: python exit $($r.Python.ExitCode), expected 1"
    Assert-True ($r.Node.StdOut -ceq $r.Python.StdOut) "full-scan: node and python stdout differ"
    Assert-True ($r.Node.StdErr -eq '') "full-scan: node unexpected stderr: $($r.Node.StdErr.TrimEnd())"
    Assert-True ($r.Python.StdErr -eq '') "full-scan: python unexpected stderr: $($r.Python.StdErr.TrimEnd())"

    $report = Read-Report $r.Node.StdOut
    $byFile = $report.Files
    $summary = $report.Summary
    Assert-True ($null -ne $summary) "full-scan: missing summary line"
    if ($null -ne $summary) {
        Assert-True ($summary.scanned -eq $fixtures.Count) "summary.scanned $($summary.scanned), expected $($fixtures.Count)"
        Assert-True ($summary.failed -eq $expFailed) "summary.failed $($summary.failed), expected $expFailed"
        Assert-True ($summary.ok -eq $expOk) "summary.ok $($summary.ok), expected $expOk"
        Assert-True ($summary.warned -eq $expWarned) "summary.warned $($summary.warned), expected $expWarned"
        # No fronts/ directory in this tree: the cross-file comparison had no source at all,
        # and the summary must say so rather than looking like a clean pass.
        Assert-True ($summary.fronts_scanned -eq 0) "summary.fronts_scanned $($summary.fronts_scanned), expected 0"
        Assert-True ($summary.fronts_unreadable -eq 0) "summary.fronts_unreadable $($summary.fronts_unreadable), expected 0"
        Assert-True ([bool]$summary.base_found) "summary.base_found $($summary.base_found), expected true (this temp tree has a template.json)"
    }
    foreach ($fx in $fixtures) {
        $obj = $byFile[$fx.name]
        if ($null -eq $obj) { Assert-True $false "full-scan: missing result for $($fx.name)"; continue }
        Assert-True ([bool]$obj.ok -eq [bool]$fx.expect_ok) "$($fx.name): ok=$($obj.ok), expected $($fx.expect_ok)"
        Assert-True ($obj.kind -eq $fx.kind) "$($fx.name): kind=$($obj.kind), expected $($fx.kind)"
        $expLine = if ($null -eq $fx.expect_line) { $null } else { [int]$fx.expect_line }
        $actLine = if ($null -eq $obj.line) { $null } else { [int]$obj.line }
        Assert-True ($actLine -eq $expLine) "$($fx.name): line=$actLine, expected $expLine"
        $expLeak = if ($null -eq $fx.expect_leak) { $null } else { [string]$fx.expect_leak }
        $actLeak = if ($null -eq $obj.leak) { $null } else { [string]$obj.leak }
        Assert-True ($actLeak -eq $expLeak) "$($fx.name): leak=$actLeak, expected $expLeak"
        Assert-True ((Format-Warn $obj.warn) -ceq (Format-Warn $fx.expect_warn)) "$($fx.name): warn=$(Format-Warn $obj.warn), expected $(Format-Warn $fx.expect_warn)"
    }

    # === Block 2: clean subset -> exit 0 ===
    # Includes a fixture that carries a path-like warning, so this block also pins
    # "warnings never change the exit code".
    $rc = Invoke-Both @($tempCleanState)
    Assert-True ($rc.Node.ExitCode -eq 0) "clean: node exit $($rc.Node.ExitCode), expected 0"
    Assert-True ($rc.Python.ExitCode -eq 0) "clean: python exit $($rc.Python.ExitCode), expected 0"
    Assert-True ($rc.Node.StdOut -ceq $rc.Python.StdOut) "clean: node and python stdout differ"
    $cleanSummary = (Read-Report $rc.Node.StdOut).Summary
    Assert-True ($cleanSummary.warned -gt 0) "clean: summary.warned $($cleanSummary.warned), expected > 0 (warning must not affect exit code)"

    # === Block 2b: private-dir exemption (leak markers allowed under game/private/) ===
    # A tree ending in game/private must skip the private-marker check entirely:
    # private files legitimately mention host-log / campaign-arc etc.
    #
    # The exemption is judged relative to the PACKAGE ROOT (first ancestor holding
    # template.json), not the absolute path -- so this temp tree must be a real
    # package or the base falls back to the scan root and nothing is exempt.
    # Writing template.json here is the point of the block, not a workaround.
    #
    # .md fixtures are excluded from every block that writes outside game/state/:
    # they would not be collected there, so their absence is expected, not a finding.
    $leakFixtures = @($fixtures | Where-Object { $null -ne $_.expect_leak -and $_.kind -ne 'md' })
    Assert-True ($leakFixtures.Count -gt 0) "no leak fixtures found; private-exemption block would be vacuous"
    $privRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-priv-" + [System.Guid]::NewGuid().ToString('N'))
    $privTarget = Join-Path (Join-Path $privRoot 'game') 'private'
    New-Item -ItemType Directory -Force -Path $privTarget | Out-Null
    Write-Manifest $privRoot
    try {
        Write-Fixtures $privTarget $leakFixtures
        # Only fixtures whose sole defect is a leak marker; parse-valid ones must now pass.
        $parseOkLeaks = @($leakFixtures | Where-Object { $_.parse_ok })
        Assert-True ($parseOkLeaks.Count -gt 0) "no parse-clean leak fixtures; private-exempt assertions would be vacuous"
        $badLineLeaks = @($leakFixtures | Where-Object { -not $_.parse_ok })
        Assert-True ($badLineLeaks.Count -gt 0) "no unparseable leak fixtures; exemption-vs-parse assertions would be vacuous"
        $rp = Invoke-Both @($privTarget)
        Assert-True ($rp.Node.StdOut -ceq $rp.Python.StdOut) "private-exempt: node and python stdout differ"
        $rpByFile = (Read-Report $rp.Node.StdOut).Files
        # Exemption must only disable the leak check; parse failures still surface.
        foreach ($fx in $badLineLeaks) {
            $o = $rpByFile[$fx.name]
            Assert-True ($null -ne $o) "private-exempt: missing result for $($fx.name)"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "private-exempt: $($fx.name) ok=$($o.ok), expected false (parse failure still detected)"
                $expL = if ($null -eq $fx.expect_line) { $null } else { [int]$fx.expect_line }
                $actL = if ($null -eq $o.line) { $null } else { [int]$o.line }
                Assert-True ($actL -eq $expL) "private-exempt: $($fx.name) line=$actL, expected $expL"
                Assert-True ($null -eq $o.leak) "private-exempt: $($fx.name) leak=$($o.leak), expected null"
            }
        }
        $expRpExit = if ($badLineLeaks.Count -gt 0) { 1 } else { 0 }
        Assert-True ($rp.Node.ExitCode -eq $expRpExit) "private-exempt: node exit $($rp.Node.ExitCode), expected $expRpExit"
        Assert-True ($rp.Python.ExitCode -eq $expRpExit) "private-exempt: python exit $($rp.Python.ExitCode), expected $expRpExit"
        foreach ($fx in $parseOkLeaks) {
            $lineObj = $rpByFile[$fx.name]
            Assert-True ($null -ne $lineObj) "private-exempt: missing result for $($fx.name)"
            Assert-True ([bool]$lineObj.ok) "private-exempt: $($fx.name) ok=$($lineObj.ok), expected true (leak check skipped)"
            Assert-True ($null -eq $lineObj.leak) "private-exempt: $($fx.name) leak=$($lineObj.leak), expected null"
        }
        # Same fixtures outside game/private must still be flagged.
        $outRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-pub-" + [System.Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $outRoot | Out-Null
        try {
            Write-Fixtures $outRoot $parseOkLeaks
            $ro = Invoke-Both @($outRoot)
            Assert-True ($ro.Node.ExitCode -eq 1) "private-exempt control: node exit $($ro.Node.ExitCode), expected 1"
            Assert-True ($ro.Node.StdOut -ceq $ro.Python.StdOut) "private-exempt control: node and python stdout differ"
        } finally {
            Remove-Item -LiteralPath $outRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    } finally {
        Remove-Item -LiteralPath $privRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Fixtures whose ONLY defect is a leak marker (parse-clean): used by the blocks below
    # to assert leak detection without parse failures muddying the exit code.
    $leakOnly = @($fixtures | Where-Object { $null -ne $_.expect_leak -and $_.parse_ok })
    Assert-True ($leakOnly.Count -gt 0) "no parse-clean leak fixtures; blocks 2c/2d would be vacuous"
    $leakOnlyNonMd = @($leakOnly | Where-Object { $_.kind -ne 'md' })
    Assert-True ($leakOnlyNonMd.Count -gt 0) "no parse-clean non-md leak fixtures; blocks writing outside game/state/ would be vacuous"

    # === Block 2c: a package unpacked under an ancestor named "tools" is STILL checked ===
    # Regression guard for the privacy false negative fixed in this round. The pre-fix
    # implementation matched the ABSOLUTE path against '/tools/', so a package placed under
    # any directory literally named "tools" had its entire tree silently exempted
    # (ok:true, exit 0) with no visible sign -- a green light with no leak check performed.
    # Judging the exemption relative to the package root (template.json) removes that.
    $ancRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-anc-" + [System.Guid]::NewGuid().ToString('N'))
    $ancPkg = Join-Path (Join-Path $ancRoot 'tools') 'pkg'
    $ancTarget = Join-Path (Join-Path $ancPkg 'game') 'state'
    New-Item -ItemType Directory -Force -Path $ancTarget | Out-Null
    Write-Manifest $ancPkg
    try {
        Write-Fixtures $ancTarget $leakOnly
        $ra = Invoke-Both @($ancTarget)
        Assert-True ($ra.Node.ExitCode -eq 1) "tools-ancestor: node exit $($ra.Node.ExitCode), expected 1 (leak must NOT be exempted by an ancestor dir named tools)"
        Assert-True ($ra.Python.ExitCode -eq 1) "tools-ancestor: python exit $($ra.Python.ExitCode), expected 1"
        Assert-True ($ra.Node.StdOut -ceq $ra.Python.StdOut) "tools-ancestor: node and python stdout differ"
        $raByFile = (Read-Report $ra.Node.StdOut).Files
        Assert-True ($raByFile.Count -eq $leakOnly.Count) "tools-ancestor: got $($raByFile.Count) file results, expected $($leakOnly.Count)"
        foreach ($fx in $leakOnly) {
            $o = $raByFile[$fx.name]
            Assert-True ($null -ne $o) "tools-ancestor: missing result for $($fx.name)"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "tools-ancestor: $($fx.name) ok=$($o.ok), expected false"
                Assert-True ([string]$o.leak -ceq [string]$fx.expect_leak) "tools-ancestor: $($fx.name) leak=$($o.leak), expected $($fx.expect_leak)"
            }
        }
    } finally {
        Remove-Item -LiteralPath $ancRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2cc: an exempt-looking directory BELOW the package root is not exempt ===
    # The exemption is anchored at the package root: game/private/, tools/ and
    # example-campaign/ are exempt only as direct children of it. A player-created
    # game/state/tools/ is inside the player-writable area and must still be checked --
    # matching the segment at any depth would silently exempt exactly the wrong place.
    $depRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-dep-" + [System.Guid]::NewGuid().ToString('N'))
    $depState = Join-Path (Join-Path $depRoot 'game') 'state'
    $depTarget = Join-Path $depState 'tools'
    New-Item -ItemType Directory -Force -Path $depTarget | Out-Null
    Write-Manifest $depRoot
    try {
        Write-Fixtures $depTarget $leakOnly
        $rd = Invoke-Both @($depState)
        Assert-True ($rd.Node.ExitCode -eq 1) "nested-exempt-name: node exit $($rd.Node.ExitCode), expected 1 (game/state/tools/ is player-writable, not the package tools dir)"
        Assert-True ($rd.Python.ExitCode -eq 1) "nested-exempt-name: python exit $($rd.Python.ExitCode), expected 1"
        Assert-True ($rd.Node.StdOut -ceq $rd.Python.StdOut) "nested-exempt-name: node and python stdout differ"
        $rdByFile = (Read-Report $rd.Node.StdOut).Files
        Assert-True ($rdByFile.Count -eq $leakOnly.Count) "nested-exempt-name: got $($rdByFile.Count) file results, expected $($leakOnly.Count)"
        foreach ($fx in $leakOnly) {
            $o = $rdByFile["tools/$($fx.name)"]
            Assert-True ($null -ne $o) "nested-exempt-name: missing result for tools/$($fx.name)"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "nested-exempt-name: tools/$($fx.name) ok=$($o.ok), expected false"
                Assert-True ([string]$o.leak -ceq [string]$fx.expect_leak) "nested-exempt-name: tools/$($fx.name) leak=$($o.leak), expected $($fx.expect_leak)"
            }
        }
    } finally {
        Remove-Item -LiteralPath $depRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2d: example-campaign/private-director/ exemption, and ONLY that subtree ===
    # example-campaign/private-director/ holds the packaged sample's director material, which
    # legitimately names campaign-arc / hook-market / fronts. It gets the same treatment as
    # game/private/ (PLAYBOOK〈狀態健檢〉). The sibling example-campaign/reference/ is
    # player-visible sample material and must stay checked -- the exemption prefix was
    # narrowed from /example-campaign/ to /example-campaign/private-director/ for exactly
    # that reason (Q8), so the negative half below is the point of this block.
    $exRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-ex-" + [System.Guid]::NewGuid().ToString('N'))
    $exTarget = Join-Path (Join-Path $exRoot 'example-campaign') 'private-director'
    New-Item -ItemType Directory -Force -Path $exTarget | Out-Null
    Write-Manifest $exRoot
    try {
        Write-Fixtures $exTarget $leakOnlyNonMd
        $re = Invoke-Both @($exTarget)
        Assert-True ($re.Node.ExitCode -eq 0) "example-campaign-exempt: node exit $($re.Node.ExitCode), expected 0"
        Assert-True ($re.Python.ExitCode -eq 0) "example-campaign-exempt: python exit $($re.Python.ExitCode), expected 0"
        Assert-True ($re.Node.StdOut -ceq $re.Python.StdOut) "example-campaign-exempt: node and python stdout differ"
        # Index by file name and then assert per fixture, so a regression that produces
        # FEWER result lines fails loudly instead of silently running fewer assertions.
        $exByFile = (Read-Report $re.Node.StdOut).Files
        Assert-True ($exByFile.Count -eq $leakOnlyNonMd.Count) "example-campaign-exempt: got $($exByFile.Count) file results, expected $($leakOnlyNonMd.Count)"
        foreach ($fx in $leakOnlyNonMd) {
            $o = $exByFile[$fx.name]
            Assert-True ($null -ne $o) "example-campaign-exempt: missing result for $($fx.name)"
            if ($null -ne $o) {
                Assert-True ([bool]$o.ok) "example-campaign-exempt: $($fx.name) ok=$($o.ok), expected true"
                Assert-True ($null -eq $o.leak) "example-campaign-exempt: $($fx.name) leak=$($o.leak), expected null"
            }
        }
        # Negative half: the player-visible sibling is NOT exempt.
        $exRef = Join-Path (Join-Path $exRoot 'example-campaign') 'reference'
        New-Item -ItemType Directory -Force -Path $exRef | Out-Null
        Write-Fixtures $exRef $leakOnlyNonMd
        $rer = Invoke-Both @((Join-Path $exRoot 'example-campaign'))
        Assert-True ($rer.Node.ExitCode -eq 1) "example-campaign-reference: node exit $($rer.Node.ExitCode), expected 1 (reference/ is player-visible and must stay checked)"
        Assert-True ($rer.Python.ExitCode -eq 1) "example-campaign-reference: python exit $($rer.Python.ExitCode), expected 1"
        Assert-True ($rer.Node.StdOut -ceq $rer.Python.StdOut) "example-campaign-reference: node and python stdout differ"
        $rerByFile = (Read-Report $rer.Node.StdOut).Files
        foreach ($fx in $leakOnlyNonMd) {
            $o = $rerByFile["reference/$($fx.name)"]
            Assert-True ($null -ne $o) "example-campaign-reference: missing result for reference/$($fx.name)"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "example-campaign-reference: reference/$($fx.name) ok=$($o.ok), expected false"
                Assert-True ([string]$o.leak -ceq [string]$fx.expect_leak) "example-campaign-reference: reference/$($fx.name) leak=$($o.leak), expected $($fx.expect_leak)"
            }
            # ...while the private-director sibling in the same scan stays exempt.
            $p = $rerByFile["private-director/$($fx.name)"]
            Assert-True ($null -ne $p) "example-campaign-reference: missing result for private-director/$($fx.name)"
            if ($null -ne $p) {
                Assert-True ([bool]$p.ok) "example-campaign-reference: private-director/$($fx.name) ok=$($p.ok), expected true"
            }
        }
    } finally {
        Remove-Item -LiteralPath $exRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2e: existing-but-empty path is distinguishable from a missing path ===
    # Missing path -> exit 1 + stderr (Block 4). Existing path with nothing scannable ->
    # exit 0 and summary.scanned == 0, so blind automation can tell the two apart.
    $emptyRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-empty-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    try {
        $rz = Invoke-Both @($emptyRoot)
        Assert-True ($rz.Node.ExitCode -eq 0) "empty-dir: node exit $($rz.Node.ExitCode), expected 0"
        Assert-True ($rz.Python.ExitCode -eq 0) "empty-dir: python exit $($rz.Python.ExitCode), expected 0"
        Assert-True ($rz.Node.StdOut -ceq $rz.Python.StdOut) "empty-dir: node and python stdout differ"
        Assert-True ($rz.Node.StdErr -eq '') "empty-dir: node unexpected stderr: $($rz.Node.StdErr.TrimEnd())"
        $zLines = @(($rz.Node.StdOut -split "`n") | Where-Object { $_.Trim() -ne '' })
        Assert-True ($zLines.Count -eq 1) "empty-dir: expected exactly 1 output line (summary), got $($zLines.Count)"
        if ($zLines.Count -ge 1) {
            $zObj = $zLines[0] | ConvertFrom-Json
            Assert-True ($zObj.PSObject.Properties.Name -contains 'summary') "empty-dir: sole line is not the summary"
            if ($zObj.PSObject.Properties.Name -contains 'summary') {
                Assert-True ($zObj.summary.scanned -eq 0) "empty-dir: summary.scanned $($zObj.summary.scanned), expected 0"
                Assert-True ($zObj.summary.failed -eq 0) "empty-dir: summary.failed $($zObj.summary.failed), expected 0"
            }
        }
    } finally {
        Remove-Item -LiteralPath $emptyRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2f: .md is collected only under game/state/ (relative to the package root) ===
    # Scanning the whole package must not drag in protocol/ and friends: those documents
    # explain the private paths in prose and would all go red. game/state/ .md files
    # (summaries) ARE player-visible documents and must be checked.
    $mdRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-md-" + [System.Guid]::NewGuid().ToString('N'))
    $mdState = Join-Path (Join-Path $mdRoot 'game') 'state'
    New-Item -ItemType Directory -Force -Path $mdState | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $mdRoot 'protocol') | Out-Null
    Write-Manifest $mdRoot
    try {
        Write-Fixtures $mdRoot @(
            (New-File 'game/state/summaries/current.md' "# 摘要`n依 campaign-arc 的里程碑推進。`n"),
            (New-File 'game/state/keep.json' '{"revision":1}'),
            (New-File 'notes.md' "# 筆記`n提到 hook-market 與 fronts/ 的私有素材。`n"),
            (New-File 'protocol/PLAYBOOK.md' "# 手冊`n導演素材放在 private/director，含 campaign-arc。`n")
        )
        $rmd = Invoke-Both @($mdRoot)
        Assert-True ($rmd.Node.StdOut -ceq $rmd.Python.StdOut) "md-scope: node and python stdout differ"
        Assert-True ($rmd.Node.ExitCode -eq 1) "md-scope: node exit $($rmd.Node.ExitCode), expected 1 (the game/state/ summary leaks)"
        Assert-True ($rmd.Python.ExitCode -eq 1) "md-scope: python exit $($rmd.Python.ExitCode), expected 1"
        $mdReport = Read-Report $rmd.Node.StdOut
        $mdFiles = @($mdReport.Files.Keys | Sort-Object)
        $mdExpected = @('game/state/keep.json', 'game/state/summaries/current.md', 'template.json')
        Assert-True (($mdFiles -join '|') -ceq ($mdExpected -join '|')) "md-scope: scanned files [$($mdFiles -join ', ')], expected [$($mdExpected -join ', ')]"
        $mdSummary = $mdReport.Files['game/state/summaries/current.md']
        Assert-True ($null -ne $mdSummary) "md-scope: missing result for the in-scope summary"
        if ($null -ne $mdSummary) {
            Assert-True ($mdSummary.kind -ceq 'md') "md-scope: kind=$($mdSummary.kind), expected md"
            Assert-True (-not [bool]$mdSummary.ok) "md-scope: in-scope summary ok=$($mdSummary.ok), expected false"
            Assert-True ([string]$mdSummary.leak -ceq 'campaign-arc') "md-scope: leak=$($mdSummary.leak), expected campaign-arc"
            Assert-True ($null -eq $mdSummary.line) "md-scope: line=$($mdSummary.line), expected null (.md gets no parse check)"
        }
    } finally {
        Remove-Item -LiteralPath $mdRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2g: front id/name cross-file comparison ===
    # Sources are the top-level fronts/*.json under the package root; only the structured
    # id and name keys participate. id in a player-visible file (content OR file name) is a
    # hard leak; name is a warning only (a quest title matching a front name is not a
    # violation); prose fields are NOT sources -- they legitimately overlap public material.
    $fRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-front-" + [System.Guid]::NewGuid().ToString('N'))
    $fFronts = Join-Path (Join-Path (Join-Path (Join-Path $fRoot 'game') 'private') 'director') 'fronts'
    $fState = Join-Path (Join-Path $fRoot 'game') 'state'
    New-Item -ItemType Directory -Force -Path $fFronts | Out-Null
    New-Item -ItemType Directory -Force -Path $fState | Out-Null
    Write-Manifest $fRoot
    try {
        Write-Fixtures $fRoot @(
            (New-File 'game/private/director/fronts/quiet-bellringer.json' '{"revision":1,"id":"quiet-bellringer","name":"靜默的搖鐘人","secret":"內應是渡口的老船夫"}'),
            (New-File 'game/private/director/fronts/torn-ledger.json' '{"revision":1,"id":"torn-ledger","name":"撕頁的帳冊"}'),
            (New-File 'game/private/director/fronts/broken.json' '{"revision":1,'),
            (New-File 'game/state/id-in-content.json' '{"revision":1,"note":"見 quiet-bellringer 的安排"}'),
            (New-File 'game/state/quiet-bellringer.json' '{"revision":1,"ok":true}'),
            (New-File 'game/state/id-suffixed.json' '{"revision":1,"scene_id":"quiet-bellringer-opening"}'),
            (New-File 'game/state/id-inside-word.json' '{"revision":1,"note":"torn-ledgers 與 untorn-ledger 都不算"}'),
            (New-File 'game/state/name-in-content.json' '{"revision":1,"quest":"靜默的搖鐘人"}'),
            (New-File 'game/state/靜默的搖鐘人/name-in-path.json' '{"revision":1,"ok":true}'),
            (New-File 'game/state/both-warns.json' '{"revision":1,"quest":"靜默的搖鐘人","note":"存檔在 C:\\Users\\someone"}'),
            (New-File 'game/state/prose-in-content.json' '{"revision":1,"note":"內應是渡口的老船夫"}'),
            (New-File 'game/state/clean.json' '{"revision":1,"ok":true}')
        )
        $rf = Invoke-Both @($fState)
        Assert-True ($rf.Node.StdOut -ceq $rf.Python.StdOut) "front-crossfile: node and python stdout differ"
        Assert-True ($rf.Node.ExitCode -eq 1) "front-crossfile: node exit $($rf.Node.ExitCode), expected 1"
        Assert-True ($rf.Python.ExitCode -eq 1) "front-crossfile: python exit $($rf.Python.ExitCode), expected 1"
        $fReport = Read-Report $rf.Node.StdOut
        $fFiles = $fReport.Files
        $fExpected = @(
            @{ file = 'id-in-content.json'; ok = $false; leak = 'front-id'; warn = '' },
            # File-name hit: the id is the file name, nothing else.
            @{ file = 'quiet-bellringer.json'; ok = $false; leak = 'front-id'; warn = '' },
            # The real leak shape: <front id>-<suffix>. A hyphen must NOT count as a word
            # boundary, or this -- the form F3 actually found in three campaign trees -- passes.
            @{ file = 'id-suffixed.json'; ok = $false; leak = 'front-id'; warn = '' },
            # ...but an id buried inside a longer ASCII word is a false positive: 'torn-ledger'
            # inside 'torn-ledgers' / 'untorn-ledger' must not fire.
            @{ file = 'id-inside-word.json'; ok = $true; leak = $null; warn = '' },
            @{ file = 'name-in-content.json'; ok = $true; leak = $null; warn = 'front-name' },
            # name matched via the PATH, not the content.
            @{ file = '靜默的搖鐘人/name-in-path.json'; ok = $true; leak = $null; warn = 'front-name' },
            # Both warnings on one file: pins the array order too.
            @{ file = 'both-warns.json'; ok = $true; leak = $null; warn = 'front-name,path-like' },
            @{ file = 'prose-in-content.json'; ok = $true; leak = $null; warn = '' },
            @{ file = 'clean.json'; ok = $true; leak = $null; warn = '' }
        )
        Assert-True ($fFiles.Count -eq $fExpected.Count) "front-crossfile: got $($fFiles.Count) file results, expected $($fExpected.Count)"
        foreach ($exp in $fExpected) {
            $o = $fFiles[$exp.file]
            Assert-True ($null -ne $o) "front-crossfile: missing result for $($exp.file)"
            if ($null -ne $o) {
                Assert-True ([bool]$o.ok -eq [bool]$exp.ok) "front-crossfile: $($exp.file) ok=$($o.ok), expected $($exp.ok)"
                $actLeak = if ($null -eq $o.leak) { $null } else { [string]$o.leak }
                Assert-True ($actLeak -eq $exp.leak) "front-crossfile: $($exp.file) leak=$actLeak, expected $($exp.leak)"
                Assert-True ((Format-Warn $o.warn) -ceq $exp.warn) "front-crossfile: $($exp.file) warn=$(Format-Warn $o.warn), expected '$($exp.warn)'"
            }
        }
        # What the tool actually guarantees: the matched string never appears in leak/warn,
        # and a front that exists only in the private directory never appears at all. It does
        # NOT guarantee the id is absent from stdout outright -- a file-name-level hit puts
        # the offending name in `file`, which is what makes the finding actionable. Do not
        # restate this as "the id never reaches stdout"; the line for quiet-bellringer.json
        # disproves that.
        $fLeakValues = @($fFiles.Values | ForEach-Object { [string]$_.leak }) + @($fFiles.Values | ForEach-Object { Format-Warn $_.warn })
        Assert-True (-not ($fLeakValues -join '|').Contains('quiet-bellringer')) "front-crossfile: a leak/warn value echoed the front id"
        Assert-True (-not ($fLeakValues -join '|').Contains('靜默的搖鐘人')) "front-crossfile: a leak/warn value echoed the front name"
        Assert-True (-not $rf.Node.StdOut.Contains('quiet-bellringer 的安排')) "front-crossfile: stdout echoed file content"
        Assert-True (-not $rf.Node.StdOut.Contains('torn-ledger')) "front-crossfile: stdout echoed a front id that only exists in the private directory"
        Assert-True (-not $rf.Node.StdOut.Contains('someone')) "front-crossfile: stdout echoed the matched local path"
        Assert-True ($fReport.Summary.fronts_scanned -eq 3) "front-crossfile: fronts_scanned $($fReport.Summary.fronts_scanned), expected 3"
        Assert-True ($fReport.Summary.fronts_unreadable -eq 1) "front-crossfile: fronts_unreadable $($fReport.Summary.fronts_unreadable), expected 1"
        Assert-True ($fReport.Summary.warned -eq 3) "front-crossfile: summary.warned $($fReport.Summary.warned), expected 3"
    } finally {
        Remove-Item -LiteralPath $fRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2h: path-like environment warnings (A14) ===
    # Warning only: field values should hold game content, not local paths or user names.
    # The look-alike controls pin the precision claim -- a scheme like https:// and a clock
    # reading like 12:30 must not trip the drive-letter pattern.
    $plRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-pathlike-" + [System.Guid]::NewGuid().ToString('N'))
    $plState = Join-Path (Join-Path $plRoot 'game') 'state'
    New-Item -ItemType Directory -Force -Path $plState | Out-Null
    Write-Manifest $plRoot
    try {
        Write-Fixtures $plRoot @(
            (New-File 'game/state/drive.json' '{"note":"存檔在 C:\\Users\\someone\\saves"}'),
            (New-File 'game/state/home.json' '{"note":"存檔在 /home/someone/saves"}'),
            (New-File 'game/state/envvar.json' '{"note":"存檔在 %USERPROFILE% 底下"}'),
            (New-File 'game/state/shellvar.json' '{"note":"存檔在 $HOME/saves"}'),
            (New-File 'game/state/fileurl.json' '{"note":"見 file:///tmp/notes"}'),
            (New-File 'game/state/scheme-ok.json' '{"note":"參考 https://example.com/a 這個連結"}'),
            (New-File 'game/state/clock-ok.json' '{"note":"渡船 12:30 出發，票價 3:1 折算"}')
        )
        $rpl = Invoke-Both @($plState)
        Assert-True ($rpl.Node.StdOut -ceq $rpl.Python.StdOut) "path-like: node and python stdout differ"
        Assert-True ($rpl.Node.ExitCode -eq 0) "path-like: node exit $($rpl.Node.ExitCode), expected 0 (warnings must not fail the run)"
        Assert-True ($rpl.Python.ExitCode -eq 0) "path-like: python exit $($rpl.Python.ExitCode), expected 0"
        $plReport = Read-Report $rpl.Node.StdOut
        $plWarned = @('drive.json', 'home.json', 'envvar.json', 'shellvar.json', 'fileurl.json')
        $plQuiet = @('scheme-ok.json', 'clock-ok.json')
        foreach ($name in $plWarned) {
            $o = $plReport.Files[$name]
            Assert-True ($null -ne $o) "path-like: missing result for $name"
            if ($null -ne $o) {
                Assert-True ((Format-Warn $o.warn) -ceq 'path-like') "path-like: $name warn=$(Format-Warn $o.warn), expected path-like"
                Assert-True ([bool]$o.ok) "path-like: $name ok=$($o.ok), expected true (warning only)"
            }
        }
        foreach ($name in $plQuiet) {
            $o = $plReport.Files[$name]
            Assert-True ($null -ne $o) "path-like: missing result for $name"
            if ($null -ne $o) {
                Assert-True ((Format-Warn $o.warn) -ceq '') "path-like: $name warn=$(Format-Warn $o.warn), expected none (look-alike must not trip)"
            }
        }
        Assert-True ($plReport.Summary.warned -eq $plWarned.Count) "path-like: summary.warned $($plReport.Summary.warned), expected $($plWarned.Count)"
        Assert-True (-not $rpl.Node.StdOut.Contains('someone')) "path-like: stdout echoed the matched local path"
    } finally {
        Remove-Item -LiteralPath $plRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2i: the exemption covers the warnings too ===
    # game/private/, tools/ and example-campaign/ skip all three string checks, not just
    # the leak one: fixture files carry these literals as test data, and the director's own
    # notes legitimately name their own material.
    $xRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-exwarn-" + [System.Guid]::NewGuid().ToString('N'))
    $xFronts = Join-Path (Join-Path (Join-Path (Join-Path $xRoot 'game') 'private') 'director') 'fronts'
    New-Item -ItemType Directory -Force -Path $xFronts | Out-Null
    Write-Manifest $xRoot
    try {
        $xLoaded = '{"note":"靜默的搖鐘人 與 quiet-bellringer 的資料備份在 C:\\Users\\someone\\notes，見 host-log"}'
        Write-Fixtures $xRoot @(
            (New-File 'game/private/director/fronts/quiet-bellringer.json' '{"revision":1,"id":"quiet-bellringer","name":"靜默的搖鐘人"}'),
            (New-File 'game/private/director/notes.json' $xLoaded),
            (New-File 'tools/fixture-copy.json' $xLoaded)
        )
        $rx = Invoke-Both @((Join-Path (Join-Path $xRoot 'game') 'private'))
        Assert-True ($rx.Node.StdOut -ceq $rx.Python.StdOut) "exempt-no-warn: node and python stdout differ"
        Assert-True ($rx.Node.ExitCode -eq 0) "exempt-no-warn: node exit $($rx.Node.ExitCode), expected 0"
        Assert-True ($rx.Python.ExitCode -eq 0) "exempt-no-warn: python exit $($rx.Python.ExitCode), expected 0"
        $xReport = Read-Report $rx.Node.StdOut
        $xNotes = $xReport.Files['director/notes.json']
        Assert-True ($null -ne $xNotes) "exempt-no-warn: missing result for director/notes.json"
        if ($null -ne $xNotes) {
            Assert-True ((Format-Warn $xNotes.warn) -ceq '') "exempt-no-warn: warn=$(Format-Warn $xNotes.warn), expected none"
            Assert-True ($null -eq $xNotes.leak) "exempt-no-warn: leak=$($xNotes.leak), expected null"
        }
        Assert-True ($xReport.Summary.warned -eq 0) "exempt-no-warn: summary.warned $($xReport.Summary.warned), expected 0"
        Assert-True ($xReport.Summary.fronts_scanned -eq 1) "exempt-no-warn: fronts_scanned $($xReport.Summary.fronts_scanned), expected 1"
        # The tools/ arm of the exemption: the shipped fixtures file carries every one of
        # these literals as test data, and the whole-package scan only stays green because
        # of it. Without this assertion, dropping '/tools/' from EXEMPT_SEGMENTS is invisible.
        $rt = Invoke-Both @((Join-Path $xRoot 'tools'))
        Assert-True ($rt.Node.StdOut -ceq $rt.Python.StdOut) "tools-exempt: node and python stdout differ"
        Assert-True ($rt.Node.ExitCode -eq 0) "tools-exempt: node exit $($rt.Node.ExitCode), expected 0"
        Assert-True ($rt.Python.ExitCode -eq 0) "tools-exempt: python exit $($rt.Python.ExitCode), expected 0"
        $tFixture = (Read-Report $rt.Node.StdOut).Files['fixture-copy.json']
        Assert-True ($null -ne $tFixture) "tools-exempt: missing result for fixture-copy.json"
        if ($null -ne $tFixture) {
            Assert-True ([bool]$tFixture.ok) "tools-exempt: ok=$($tFixture.ok), expected true"
            Assert-True ($null -eq $tFixture.leak) "tools-exempt: leak=$($tFixture.leak), expected null"
            Assert-True ((Format-Warn $tFixture.warn) -ceq '') "tools-exempt: warn=$(Format-Warn $tFixture.warn), expected none"
        }
        # Control: the same bytes outside the exempt subtrees must fail on all three checks.
        Write-Fixtures $xRoot @((New-File 'game/state/same-bytes.json' $xLoaded))
        $rxc = Invoke-Both @((Join-Path (Join-Path $xRoot 'game') 'state'))
        Assert-True ($rxc.Node.ExitCode -eq 1) "exempt-control: node exit $($rxc.Node.ExitCode), expected 1"
        Assert-True ($rxc.Node.StdOut -ceq $rxc.Python.StdOut) "exempt-control: node and python stdout differ"
        $xc = (Read-Report $rxc.Node.StdOut).Files['same-bytes.json']
        Assert-True ($null -ne $xc) "exempt-control: missing result for same-bytes.json"
        if ($null -ne $xc) {
            Assert-True ([string]$xc.leak -ceq 'host-log') "exempt-control: leak=$($xc.leak), expected host-log"
            Assert-True ((Format-Warn $xc.warn) -ceq 'front-name,path-like') "exempt-control: warn=$(Format-Warn $xc.warn), expected front-name,path-like"
        }
    } finally {
        Remove-Item -LiteralPath $xRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2j: the six markers are matched against the PATH, not only the content ===
    # PLAYBOOK〈狀態健檢〉ships the claim "a directory named fronts/ or a file called
    # campaign-arc.md is caught too". Every file here is clean inside, so the only thing that
    # can fail them is the path comparison -- delete the relBase half of the marker check and
    # this block goes red while everything else stays green.
    $pmRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-pathmarker-" + [System.Guid]::NewGuid().ToString('N'))
    $pmState = Join-Path (Join-Path $pmRoot 'game') 'state'
    New-Item -ItemType Directory -Force -Path $pmState | Out-Null
    try {
        Write-Manifest $pmRoot
        Write-Fixtures $pmRoot @(
            (New-File 'game/state/fronts/river.json' '{"revision":1,"ok":true}'),
            (New-File 'game/state/summaries/campaign-arc.md' "# 摘要`n一切正常，內文不含任何標記字串。`n"),
            (New-File 'game/state/logs/hlog-0007.jsonl' "{`"id`":1}`n"),
            (New-File 'game/state/plain.json' '{"revision":1,"ok":true}')
        )
        $rpm = Invoke-Both @($pmState)
        Assert-True ($rpm.Node.StdOut -ceq $rpm.Python.StdOut) "path-marker: node and python stdout differ"
        Assert-True ($rpm.Node.ExitCode -eq 1) "path-marker: node exit $($rpm.Node.ExitCode), expected 1"
        Assert-True ($rpm.Python.ExitCode -eq 1) "path-marker: python exit $($rpm.Python.ExitCode), expected 1"
        $pmFiles = (Read-Report $rpm.Node.StdOut).Files
        $pmExpected = @(
            @{ file = 'fronts/river.json'; leak = 'fronts/' },
            @{ file = 'summaries/campaign-arc.md'; leak = 'campaign-arc' },
            @{ file = 'logs/hlog-0007.jsonl'; leak = 'hlog-' }
        )
        foreach ($exp in $pmExpected) {
            $o = $pmFiles[$exp.file]
            Assert-True ($null -ne $o) "path-marker: missing result for $($exp.file)"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "path-marker: $($exp.file) ok=$($o.ok), expected false (clean content, marker is in the path)"
                Assert-True ([string]$o.leak -ceq $exp.leak) "path-marker: $($exp.file) leak=$($o.leak), expected $($exp.leak)"
            }
        }
        $pmPlain = $pmFiles['plain.json']
        Assert-True ($null -ne $pmPlain) "path-marker: missing result for plain.json"
        if ($null -ne $pmPlain) {
            Assert-True ([bool]$pmPlain.ok) "path-marker: plain.json ok=$($pmPlain.ok), expected true (control)"
        }
    } finally {
        Remove-Item -LiteralPath $pmRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2k: non-UTF-8 input is treated identically by both implementations ===
    # Both read with STRICT UTF-8 and keep the BOM. A file that cannot be decoded is not a
    # file that passed its checks, so it is ok:false / leak:null -- never a green light for a
    # check that never ran. Before this round python threw and node substituted U+FFFD, which
    # the new .md path turned into an exit-code split (a Big5 summary: node 0, python 1).
    $encRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-enc-" + [System.Guid]::NewGuid().ToString('N'))
    $encState = Join-Path (Join-Path $encRoot 'game') 'state'
    $encFronts = Join-Path (Join-Path (Join-Path (Join-Path $encRoot 'game') 'private') 'director') 'fronts'
    New-Item -ItemType Directory -Force -Path $encState | Out-Null
    New-Item -ItemType Directory -Force -Path $encFronts | Out-Null
    try {
        Write-Manifest $encRoot
        # 0xE9 alone is not valid UTF-8 (it is latin-1 / Big5 territory).
        $badByte = [byte[]]@(0xE9, 0xE9, 0xE9)
        $mdBytes = [System.Text.Encoding]::UTF8.GetBytes("# 摘要`n") + $badByte + [System.Text.Encoding]::UTF8.GetBytes("`n")
        [System.IO.File]::WriteAllBytes((Join-Path $encState 'big5-summary.md'), $mdBytes)
        $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes('{"note":"') + $badByte + [System.Text.Encoding]::UTF8.GetBytes(' host-log"}')
        [System.IO.File]::WriteAllBytes((Join-Path $encState 'bad-encoding.json'), $jsonBytes)
        $frontBytes = [System.Text.Encoding]::UTF8.GetBytes('{"revision":1,"id":"moji-front","name":"') + $badByte + [System.Text.Encoding]::UTF8.GetBytes('"}')
        [System.IO.File]::WriteAllBytes((Join-Path $encFronts 'moji.json'), $frontBytes)
        Write-Fixtures $encRoot @((New-File 'game/state/mentions-front.json' '{"revision":1,"note":"見 moji-front 的安排"}'))
        $renc = Invoke-Both @($encState)
        Assert-True ($renc.Node.StdOut -ceq $renc.Python.StdOut) "encoding: node and python stdout differ"
        Assert-True ($renc.Node.ExitCode -eq $renc.Python.ExitCode) "encoding: exit codes differ (node $($renc.Node.ExitCode), python $($renc.Python.ExitCode))"
        Assert-True ($renc.Node.ExitCode -eq 1) "encoding: node exit $($renc.Node.ExitCode), expected 1"
        $encFiles = (Read-Report $renc.Node.StdOut).Files
        foreach ($name in @('big5-summary.md', 'bad-encoding.json')) {
            $o = $encFiles[$name]
            Assert-True ($null -ne $o) "encoding: missing result for $name"
            if ($null -ne $o) {
                Assert-True (-not [bool]$o.ok) "encoding: $name ok=$($o.ok), expected false (undecodable is not 'checked and clean')"
                Assert-True ($null -eq $o.leak) "encoding: $name leak=$($o.leak), expected null (no string check ran)"
                Assert-True ((Format-Warn $o.warn) -ceq '') "encoding: $name warn=$(Format-Warn $o.warn), expected none"
            }
        }
        # An undecodable FRONT source must be counted, not silently dropped: whichever way it
        # is counted, both tools must agree, or one of them silently stops detecting that id.
        $encSummary = (Read-Report $renc.Node.StdOut).Summary
        Assert-True ($encSummary.fronts_scanned -eq 1) "encoding: fronts_scanned $($encSummary.fronts_scanned), expected 1"
        Assert-True ($encSummary.fronts_unreadable -eq 1) "encoding: fronts_unreadable $($encSummary.fronts_unreadable), expected 1"
        $encMention = $encFiles['mentions-front.json']
        Assert-True ($null -ne $encMention) "encoding: missing result for mentions-front.json"
        if ($null -ne $encMention) {
            Assert-True ([bool]$encMention.ok) "encoding: mentions-front.json ok=$($encMention.ok), expected true (its front source was unreadable, and fronts_unreadable says so)"
        }
    } finally {
        Remove-Item -LiteralPath $encRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 2l: no package root -> base_found:false, and .md collection is off ===
    # Copying game/state/ somewhere else to scan it is a real thing people do. The .md scope
    # rule is defined relative to the package root, so it silently stops applying -- the
    # summary must say base_found:false rather than presenting an unchecked tree as clean.
    $nbRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-nobase-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $nbRoot | Out-Null
    try {
        Write-Fixtures $nbRoot @(
            (New-File 'summaries/current.md' "# 摘要`n依 campaign-arc 的里程碑推進。`n"),
            (New-File 'keep.json' '{"revision":1}')
        )
        $rnb = Invoke-Both @($nbRoot)
        Assert-True ($rnb.Node.StdOut -ceq $rnb.Python.StdOut) "no-base: node and python stdout differ"
        Assert-True ($rnb.Node.ExitCode -eq 0) "no-base: node exit $($rnb.Node.ExitCode), expected 0"
        Assert-True ($rnb.Python.ExitCode -eq 0) "no-base: python exit $($rnb.Python.ExitCode), expected 0"
        $nbReport = Read-Report $rnb.Node.StdOut
        Assert-True (-not [bool]$nbReport.Summary.base_found) "no-base: summary.base_found $($nbReport.Summary.base_found), expected false"
        $nbFiles = @($nbReport.Files.Keys | Sort-Object)
        Assert-True (($nbFiles -join '|') -ceq 'keep.json') "no-base: scanned files [$($nbFiles -join ', ')], expected [keep.json] (.md collection is off without a package root)"
    } finally {
        Remove-Item -LiteralPath $nbRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 3: single-file mode (file field == basename) ===
    $oneFile = Join-Path $tempCleanState 'valid.json'
    $rs = Invoke-Both @($oneFile)
    Assert-True ($rs.Node.ExitCode -eq 0) "single-file: node exit $($rs.Node.ExitCode), expected 0"
    Assert-True ($rs.Python.ExitCode -eq 0) "single-file: python exit $($rs.Python.ExitCode), expected 0"
    Assert-True ($rs.Node.StdOut -ceq $rs.Python.StdOut) "single-file: node and python stdout differ"
    $sfLine = (($rs.Node.StdOut -split "`n") | Where-Object { $_.Trim() -ne '' })[0]
    $sf = $sfLine | ConvertFrom-Json
    Assert-True ($sf.file -eq 'valid.json') "single-file: file=$($sf.file), expected valid.json"
    Assert-True ($sf.kind -eq 'json') "single-file: kind=$($sf.kind), expected json"
    Assert-True ([bool]$sf.ok -eq $true) "single-file: ok=$($sf.ok), expected true"

    # === Block 3b: single-file mode resolves the exemption base from the file's own dir ===
    # Single-file mode takes a different code path for the base (the file's parent dir, not
    # the scan root). Without this block nothing asserts that path: Block 3 scans a fixture
    # with no markers in a tree with no template.json, so the exemption result cannot change
    # any of its assertions.
    $sfRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("wt-healthcheck-sf-" + [System.Guid]::NewGuid().ToString('N'))
    $sfPkg = Join-Path (Join-Path $sfRoot 'tools') 'pkg'
    $sfPriv = Join-Path (Join-Path (Join-Path $sfPkg 'game') 'private') 'director'
    $sfState = Join-Path (Join-Path $sfPkg 'game') 'state'
    New-Item -ItemType Directory -Force -Path $sfPriv | Out-Null
    New-Item -ItemType Directory -Force -Path $sfState | Out-Null
    Write-Manifest $sfPkg
    try {
        $sfFx = $leakOnlyNonMd[0]
        Write-Fixtures $sfPriv @($sfFx)
        Write-Fixtures $sfState @($sfFx)
        # Exempt: the named file sits under game/private/ relative to the package root.
        $rp1 = Invoke-Both @((Join-Path $sfPriv $sfFx.name))
        Assert-True ($rp1.Node.ExitCode -eq 0) "single-file-exempt: node exit $($rp1.Node.ExitCode), expected 0"
        Assert-True ($rp1.Node.StdOut -ceq $rp1.Python.StdOut) "single-file-exempt: node and python stdout differ"
        $sf1 = (($rp1.Node.StdOut -split "`n") | Where-Object { $_.Trim() -ne '' })[0] | ConvertFrom-Json
        Assert-True ([bool]$sf1.ok) "single-file-exempt: ok=$($sf1.ok), expected true"
        Assert-True ($null -eq $sf1.leak) "single-file-exempt: leak=$($sf1.leak), expected null"
        # Not exempt: same package sits under an ancestor named tools, but the file is in
        # game/state/ relative to the package root -- the ancestor must not exempt it.
        $rp2 = Invoke-Both @((Join-Path $sfState $sfFx.name))
        Assert-True ($rp2.Node.ExitCode -eq 1) "single-file-checked: node exit $($rp2.Node.ExitCode), expected 1"
        Assert-True ($rp2.Node.StdOut -ceq $rp2.Python.StdOut) "single-file-checked: node and python stdout differ"
        $sf2 = (($rp2.Node.StdOut -split "`n") | Where-Object { $_.Trim() -ne '' })[0] | ConvertFrom-Json
        Assert-True (-not [bool]$sf2.ok) "single-file-checked: ok=$($sf2.ok), expected false"
        Assert-True ([string]$sf2.leak -ceq [string]$sfFx.expect_leak) "single-file-checked: leak=$($sf2.leak), expected $($sfFx.expect_leak)"
        # An explicitly named .md is scanned even outside game/state/: the scope rule governs
        # directory collection, an explicit target is an explicit request. HELP and
        # PLAYBOOK〈狀態健檢〉both ship that sentence, so it needs an assertion.
        Write-Fixtures $sfPkg @((New-File 'notes.md' "# 筆記`n提到 campaign-arc 的安排。`n"))
        $rp3 = Invoke-Both @((Join-Path $sfPkg 'notes.md'))
        Assert-True ($rp3.Node.StdOut -ceq $rp3.Python.StdOut) "single-file-md: node and python stdout differ"
        Assert-True ($rp3.Node.ExitCode -eq 1) "single-file-md: node exit $($rp3.Node.ExitCode), expected 1"
        Assert-True ($rp3.Python.ExitCode -eq 1) "single-file-md: python exit $($rp3.Python.ExitCode), expected 1"
        $sf3 = (($rp3.Node.StdOut -split "`n") | Where-Object { $_.Trim() -ne '' })[0] | ConvertFrom-Json
        Assert-True ($sf3.kind -ceq 'md') "single-file-md: kind=$($sf3.kind), expected md"
        Assert-True (-not [bool]$sf3.ok) "single-file-md: ok=$($sf3.ok), expected false"
        Assert-True ([string]$sf3.leak -ceq 'campaign-arc') "single-file-md: leak=$($sf3.leak), expected campaign-arc"
        # ...and the directory walk over the same package still skips it.
        $rp4 = Invoke-Both @($sfPkg)
        Assert-True (-not (Read-Report $rp4.Node.StdOut).Files.ContainsKey('notes.md')) "single-file-md: notes.md must not be collected by the directory walk"
    } finally {
        Remove-Item -LiteralPath $sfRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # === Block 4: missing path -> exit 1 + stderr, byte-identical ===
    $rm = Invoke-Both @((Join-Path $tempRoot 'does-not-exist'))
    Assert-True ($rm.Node.ExitCode -eq 1) "missing-path: node exit $($rm.Node.ExitCode), expected 1"
    Assert-True ($rm.Python.ExitCode -eq 1) "missing-path: python exit $($rm.Python.ExitCode), expected 1"
    Assert-True ($rm.Node.StdErr.Trim() -ne '') "missing-path: node produced no stderr"
    Assert-True ($rm.Node.StdErr -ceq $rm.Python.StdErr) "missing-path: node and python stderr differ"

    # === Block 5: --help -> exit 0 + non-empty stdout ===
    $rh = Invoke-Both @('--help')
    Assert-True ($rh.Node.ExitCode -eq 0) "help: node exit $($rh.Node.ExitCode), expected 0"
    Assert-True ($rh.Python.ExitCode -eq 0) "help: python exit $($rh.Python.ExitCode), expected 0"
    Assert-True ($rh.Node.StdOut.Trim() -ne '') "help: node produced no stdout"
    Assert-True ($rh.Python.StdOut.Trim() -ne '') "help: python produced no stdout"
    # The two HELP texts document the same contract and must not drift. Only the first
    # line (the usage line) legitimately differs -- it names the tool being invoked.
    $nodeHelpBody = ($rh.Node.StdOut -split "`n", 2)[1]
    $pyHelpBody = ($rh.Python.StdOut -split "`n", 2)[1]
    # Non-empty first: on a single-line stdout both bodies would be $null and -ceq would
    # pass vacuously.
    Assert-True (-not [string]::IsNullOrWhiteSpace($nodeHelpBody)) "help: node help body is empty (only one line of stdout?)"
    Assert-True ($nodeHelpBody -ceq $pyHelpBody) "help: node and python help bodies differ beyond the usage line"

    # === Block 6: unknown flag -> exit 1 + stderr, byte-identical ===
    $ru = Invoke-Both @('--bogus')
    Assert-True ($ru.Node.ExitCode -eq 1) "unknown-flag: node exit $($ru.Node.ExitCode), expected 1"
    Assert-True ($ru.Python.ExitCode -eq 1) "unknown-flag: python exit $($ru.Python.ExitCode), expected 1"
    Assert-True ($ru.Node.StdErr.Contains('--bogus')) "unknown-flag: node stderr does not name the bad flag: $($ru.Node.StdErr.TrimEnd())"
    Assert-True ($ru.Node.StdErr -ceq $ru.Python.StdErr) "unknown-flag: node and python stderr differ"

    if ($script:failures.Count -gt 0) {
        $script:failures | ForEach-Object { Write-Host "FAIL $_" }
        throw "Healthcheck contract test failed: $($script:failures.Count) failure(s) across $($fixtures.Count) fixtures + 19 blocks."
    }

    # "identical" here means the UTF-8-decoded stdout/stderr strings compare equal under
    # -ceq, not a raw byte comparison; both tools force UTF-8 and python writes bytes to
    # avoid CRLF translation, so the practical coverage is the same.
    Write-Host "Healthcheck contract test passed: $($fixtures.Count) fixtures + 19 blocks (dir-scan/clean-exit0/private-exempt/tools-ancestor/nested-exempt-name/example-campaign-exempt/empty-dir/md-scope/front-crossfile/path-like/exempt-no-warn/path-marker/encoding/no-base/single-file/single-file-base/missing-path/help/unknown-flag), node == python identical (UTF-8 decoded)."
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tempClean -Recurse -Force -ErrorAction SilentlyContinue
}
