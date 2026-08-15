[CmdletBinding()]
param(
    [string]$PackagePath = 'dist/worldthread-core',
    [string]$OutputDirectory = 'artifacts',
    # Regenerate template-paths.json from the shipped tree instead of only
    # checking it. See the template path manifest section below.
    [switch]$UpdateTemplatePaths
)

$ErrorActionPreference = 'Stop'
$utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

# Decode failures are reported as UTF-8 errors; IO failures surface as themselves.
function Read-Utf8Strict([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    try {
        return $utf8Strict.GetString($bytes)
    } catch [System.Text.DecoderFallbackException] {
        throw "File is not valid UTF-8: $Path"
    }
}

function Assert-File([string]$RelativePath) {
    $path = Join-Path $PackagePath $RelativePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Missing required file: $RelativePath"
    }
}

if (-not (Test-Path -LiteralPath $PackagePath -PathType Container)) {
    throw "Package directory not found: $PackagePath"
}
# .NET file APIs resolve relative paths against the process CWD, which does not
# follow Set-Location; pin the package path to an absolute path up front.
$PackagePath = (Resolve-Path -LiteralPath $PackagePath).Path

$manifestPath = Join-Path $PackagePath 'template.json'
Assert-File 'template.json'
try {
    $manifest = Read-Utf8Strict $manifestPath | ConvertFrom-Json
} catch {
    throw "Unable to parse template.json: $($_.Exception.Message)"
}

$semVer = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
if ([string]::IsNullOrWhiteSpace($manifest.version) -or $manifest.version -notmatch $semVer) {
    throw "template.json version must be SemVer: $($manifest.version)"
}

$expectedName = Split-Path -Leaf (Resolve-Path -LiteralPath $PackagePath)
if ($manifest.name -ne $expectedName) {
    throw "Manifest name ($($manifest.name)) must match package directory ($expectedName)."
}

@(
    'README.md', 'AGENTS.md', 'CLAUDE.md', 'LICENSE', 'template.json', 'template-paths.json',
    'ADDING-RULEBOOKS.md',
    'THIRD-PARTY-NOTICES.md', 'game/session-brief.md', 'extras/README.md',
    'protocol/PLAYBOOK.md', 'protocol/DATA-SCHEMA.md',
    'protocol/RAG-PROTOCOL.md', 'protocol/VOICE-PROTOCOL.md', 'protocol/UPGRADE.md',
    'protocol/adapters/FILE-WORKSPACE.md',
    'game/templates/narrators/gentle-guide.md',
    'game/templates/narrators/balanced-weaver.md',
    'game/templates/narrators/stormkeeper.md',
    'game/templates/narrators/README.md',
    'game/templates/narrators/STYLE-EXTRACTION-TEMPLATE.md',
    'game/templates/starter-state/character.json',
    'game/templates/starter-state/world.json',
    'game/templates/starter-state/logs/events.jsonl',
    'game/templates/starter-state/summaries/current.md',
    'game/reference/scenarios/fog-ferry-opening.md',
    'game/reference/characters/lin-yao.md',
    'game/reference/rules/lightweight-rulings.md',
    'game/reference/setting/fog-ferry.md',
    'game/private/director/fronts/echo-weaver.json',
    'game/private/director/hook-market.md',
    'game/private/director/campaign-arc.md',
    'examples/fog-ferry-first-turn.md',
    'examples/narrator-style-extracted-example.md',
    'tools/dice.mjs',
    'tools/dice.py',
    'tools/dice.fixtures.jsonl',
    'tools/healthcheck.mjs',
    'tools/healthcheck.py',
    'tools/healthcheck.fixtures.jsonl',
    'tools/convert-rulebook-prompt.md',
    'tools/extract-narrator-style-prompt.md'
) | ForEach-Object { Assert-File $_ }

$forbiddenDirectories = @('game/state', 'game/rag', '.git')
foreach ($relativePath in $forbiddenDirectories) {
    if (Test-Path -LiteralPath (Join-Path $PackagePath $relativePath)) {
        throw "Package must not contain: $relativePath"
    }
}

$forbiddenExtensions = @('.wav', '.mp3', '.m4a', '.webm', '.pem', '.key', '.pfx', '.p12')
$forbiddenNames = @('.env', 'id_rsa', 'id_ed25519', 'credentials.json')
$textExtensions = @('.md', '.json', '.jsonl', '.txt', '.mjs', '.py')
$files = Get-ChildItem -LiteralPath $PackagePath -Recurse -File
foreach ($file in $files) {
    if ($file.Extension.ToLowerInvariant() -in $textExtensions -or $file.Name -eq 'LICENSE') {
        [void](Read-Utf8Strict $file.FullName)
    }
    if ($file.Extension.ToLowerInvariant() -in $forbiddenExtensions -or $file.Name -in $forbiddenNames) {
        throw "Package contains a non-distributable file: $($file.FullName)"
    }
}

foreach ($jsonFile in $files | Where-Object Extension -eq '.json') {
    try {
        Read-Utf8Strict $jsonFile.FullName | ConvertFrom-Json | Out-Null
    } catch {
        throw "Unable to parse JSON: $($jsonFile.FullName); $($_.Exception.Message)"
    }
}

# Shipped sample fronts: `id` must equal the file name stem.
#
# SCOPE -- this is a PACKAGING self-check over material this repo ships, NOT a protocol
# requirement on player data. Whether protocol/DATA-SCHEMA.md should require
# filename == id for every front is a separate, still-undecided question
# (handoff HANDOFF-007, question 3). Do not cite this assertion as that decision.
#
# WHY it exists: a half-finished rename of the sample front (file renamed but the inner
# `id` left behind, or vice versa) otherwise passes every check green -- Assert-File only
# proves the path exists, JSON parsing only proves it is well formed, and the healthcheck
# leak markers never contain a front id. Verified: reverting only the `id` used to leave
# the whole suite green.
$frontsDir = Join-Path $PackagePath 'game/private/director/fronts'
if (-not (Test-Path -LiteralPath $frontsDir -PathType Container)) {
    # Hard failure rather than a silent skip: a guard that can be disabled by moving the
    # directory is not a guard. If the sample fronts move (A10 relocates the sample
    # director material), update this path in the same change as the required-file list.
    throw "Sample fronts directory not found: game/private/director/fronts"
}
$frontFiles = @(Get-ChildItem -LiteralPath $frontsDir -File -Filter '*.json')
if ($frontFiles.Count -eq 0) {
    throw "Sample fronts directory contains no .json front: game/private/director/fronts"
}
foreach ($front in $frontFiles) {
    $frontJson = Read-Utf8Strict $front.FullName | ConvertFrom-Json
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($front.Name)
    if (-not $frontJson.PSObject.Properties.Name.Contains('id')) {
        throw "Sample front is missing the required 'id' key: $($front.Name)"
    }
    if ([string]$frontJson.id -cne $stem) {
        throw "Sample front id must equal its file name stem: $($front.Name) declares id '$($frontJson.id)'"
    }
}

# Template path manifest -- see protocol/UPGRADE.md.
#
# `template-paths.json` tells an upgrading host AI which shipped paths are template
# body (safe to overwrite) and which belong to the player's campaign (never touch).
# `template_paths` is DERIVED from the shipped tree, never hand-copied: a
# hand-maintained list of this length drifts, and a drifted list either strands a
# stale protocol file or -- far worse -- overwrites the player's data. Run with
# -UpdateTemplatePaths to regenerate after adding or removing a shipped file.
#
# `retired_paths` is the one field that cannot be derived (nothing in an extracted
# package knows what a previous version shipped), so it IS hand-written -- the sole
# exception to "never hand-edit this file", recorded in AGENTS.md under Verification.
# There is no mechanical check that a deletion was registered; forgetting one strands
# a stale file, which is the benign direction.
#
# Classification: everything matching `never_touch` is the player's, except what
# `template_exceptions` carves back out; everything else is template body.
#
# ORDER MATTERS below: every guard that can reject the tree runs BEFORE the
# -UpdateTemplatePaths writer, so a rejected run never leaves a regenerated manifest
# on disk. An earlier revision wrote first and checked after, which meant a failing
# run could leave behind a manifest listing the player's own files as overwritable.
function Test-RelativePathPrefix([string]$Relative, [string[]]$Prefixes) {
    foreach ($prefix in $Prefixes) {
        if ($prefix.EndsWith('/')) {
            if ($Relative.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $true }
        } elseif ($Relative -ceq $prefix) {
            return $true
        }
    }
    return $false
}

$templatePathsRelative = 'template-paths.json'
$templatePathsFile = Join-Path $PackagePath $templatePathsRelative
# No dedicated parse guard here: the JSON loop above already parsed every .json in
# the package, so a malformed manifest has thrown before reaching this line.
$templatePathsDoc = Read-Utf8Strict $templatePathsFile | ConvertFrom-Json

# A host AI follows these strings literally against its own file system, and the
# manifest writer below emits them into JSON without escaping. Both rely on every
# string being a plain relative path.
$plainRelativePath = '^[A-Za-z0-9][A-Za-z0-9._/-]*$'
function Assert-PlainRelativePath([string]$Value, [string]$Label) {
    if ($Value -notmatch $plainRelativePath -or $Value -match '(^|/)\.\.(/|$)') {
        throw "${Label} is not a plain relative path: $Value"
    }
}

$neverTouch = @($templatePathsDoc.never_touch)
$templateExceptions = @($templatePathsDoc.template_exceptions)
if ($neverTouch.Count -eq 0) {
    throw "$templatePathsRelative must declare a non-empty never_touch list."
}
foreach ($prefix in $neverTouch) { Assert-PlainRelativePath ([string]$prefix) 'never_touch entry' }
foreach ($prefix in $templateExceptions) { Assert-PlainRelativePath ([string]$prefix) 'template_exceptions entry' }

# Relative, forward-slash paths of everything the package actually ships.
$shippedPaths = @($files | ForEach-Object {
    ($_.FullName.Substring($PackagePath.Length).TrimStart('\', '/')) -replace '\\', '/'
})

# First guard, deliberately: an upgrade unpacks a second copy of the package next to
# the campaign folder, and packaging from a tree where one was dropped inside would
# ship the template twice and hand the host two competing copies of every protocol
# file. Any nested copy also drags unlisted paths in, so the manifest comparison
# below would otherwise fire first and send the developer off to regenerate -- which
# would bake the nested copy into the manifest instead of reporting it.
foreach ($directory in Get-ChildItem -LiteralPath $PackagePath -Recurse -Directory) {
    if (Test-Path -LiteralPath (Join-Path $directory.FullName 'template.json') -PathType Leaf) {
        $nested = ($directory.FullName.Substring($PackagePath.Length).TrimStart('\', '/')) -replace '\\', '/'
        throw "Package must not contain a nested package (template.json found in: $nested)"
    }
}

$expectedTemplatePaths = [System.Collections.Generic.List[string]]::new()
$shippedUserDomain = [System.Collections.Generic.List[string]]::new()
foreach ($relative in $shippedPaths) {
    if ((Test-RelativePathPrefix $relative $neverTouch) -and
        -not (Test-RelativePathPrefix $relative $templateExceptions)) {
        $shippedUserDomain.Add($relative)
    } else {
        $expectedTemplatePaths.Add($relative)
    }
}
# Ordinal, not Sort-Object: Sort-Object compares using the current culture, so the
# committed order would depend on whose machine produced it (zh-TW here, invariant
# in CI) and CI would go red on a file nobody touched.
$expectedTemplatePaths.Sort([System.StringComparer]::Ordinal)
$shippedUserDomain.Sort([System.StringComparer]::Ordinal)
$expectedTemplatePathArray = $expectedTemplatePaths.ToArray()

# Shipped paths come from Get-ChildItem, so the traversal half of this check cannot
# fire here -- it is the character class that does the work (spaces, CJK file names).
# Traversal is a live risk only for the hand-written retired_paths below.
foreach ($relative in $expectedTemplatePathArray) {
    Assert-PlainRelativePath $relative 'Shipped path'
}

# The shipped files that sit in the player's half of the tree. Hard-coded on
# purpose: this list is the last thing standing between the upgrade mechanism and
# a player's edited copy of a shipped file, and no derived check can notice that a
# newly shipped file is one players are told to edit. A new file landing here stops
# the build until someone decides -- consciously -- which half it belongs to.
# A10 (HANDOFF-103) relocates the sample campaign out of `game/`; it must update
# this list in the same change as the required-file list above.
$expectedShippedUserDomain = @(
    'game/private/director/campaign-arc.md',
    'game/private/director/fronts/echo-weaver.json',
    'game/private/director/hook-market.md',
    'game/reference/characters/lin-yao.md',
    'game/reference/rules/lightweight-rulings.md',
    'game/reference/scenarios/fog-ferry-opening.md',
    'game/reference/setting/fog-ferry.md',
    'game/session-brief.md'
)
if (($shippedUserDomain.ToArray() -join "`n") -cne ($expectedShippedUserDomain -join "`n")) {
    throw ("Shipped files in the player's half of the tree changed. Expected: " +
        ($expectedShippedUserDomain -join ', ') + '. Found: ' + ($shippedUserDomain.ToArray() -join ', ') +
        '. Decide whether each new file is template body or player material, then update this list.')
}

$retiredEntries = @($templatePathsDoc.retired_paths)
foreach ($retired in $retiredEntries) {
    $retiredPath = [string]$retired.path
    $retiredIn = [string]$retired.removed_in
    if ([string]::IsNullOrWhiteSpace($retiredPath) -or [string]::IsNullOrWhiteSpace($retiredIn)) {
        throw "$templatePathsRelative retired_paths entries need both 'path' and 'removed_in'."
    }
    Assert-PlainRelativePath $retiredPath 'Retired path'
    if ($retiredIn -notmatch $semVer) {
        throw "Retired path removed_in must be SemVer: $retiredPath declares '$retiredIn'"
    }
    # A path listed as retired but still shipped would have the host delete a file
    # the same run just copied in.
    if ($shippedPaths -ccontains $retiredPath) {
        throw "Retired path is still shipped: $retiredPath"
    }
    # Retirement is the one deleting step of an upgrade. It is barred from the whole
    # of never_touch INCLUDING the template_exceptions carve-out: `game/templates/`
    # is template body, but it is also where players are told to save their own
    # narrator styles, and no list can tell one from the other on the player's disk.
    # Retiring a file there is therefore unsupported -- a withdrawn template file
    # simply stays behind, which is the harmless direction.
    if (Test-RelativePathPrefix $retiredPath $neverTouch) {
        throw ("Retired path falls inside never_touch and would delete from the player's folder: " +
            "$retiredPath (this bar covers template_exceptions too -- a withdrawn file there stays behind instead)")
    }
}

if ($UpdateTemplatePaths) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "schema_version": 1,')
    $lines.Add('  "never_touch": [')
    for ($i = 0; $i -lt $neverTouch.Count; $i++) {
        $comma = if ($i -lt $neverTouch.Count - 1) { ',' } else { '' }
        $lines.Add("    `"$($neverTouch[$i])`"$comma")
    }
    $lines.Add('  ],')
    $lines.Add('  "template_exceptions": [')
    for ($i = 0; $i -lt $templateExceptions.Count; $i++) {
        $comma = if ($i -lt $templateExceptions.Count - 1) { ',' } else { '' }
        $lines.Add("    `"$($templateExceptions[$i])`"$comma")
    }
    $lines.Add('  ],')
    $lines.Add('  "template_paths": [')
    for ($i = 0; $i -lt $expectedTemplatePathArray.Count; $i++) {
        $comma = if ($i -lt $expectedTemplatePathArray.Count - 1) { ',' } else { '' }
        $lines.Add("    `"$($expectedTemplatePathArray[$i])`"$comma")
    }
    $lines.Add('  ],')
    if ($retiredEntries.Count -eq 0) {
        $lines.Add('  "retired_paths": []')
    } else {
        $lines.Add('  "retired_paths": [')
        for ($i = 0; $i -lt $retiredEntries.Count; $i++) {
            $comma = if ($i -lt $retiredEntries.Count - 1) { ',' } else { '' }
            $lines.Add("    { `"path`": `"$([string]$retiredEntries[$i].path)`", `"removed_in`": `"$([string]$retiredEntries[$i].removed_in)`" }$comma")
        }
        $lines.Add('  ]')
    }
    $lines.Add('}')
    # LF and no BOM, so the file reads identically whichever PowerShell wrote it.
    [System.IO.File]::WriteAllText($templatePathsFile, ($lines -join "`n") + "`n", $utf8Strict)
    Write-Host "Regenerated: $templatePathsRelative ($($expectedTemplatePathArray.Count) template paths)"
    $templatePathsDoc = Read-Utf8Strict $templatePathsFile | ConvertFrom-Json
}

$declaredTemplatePaths = @($templatePathsDoc.template_paths)
$missingFromManifest = @($expectedTemplatePathArray | Where-Object { $declaredTemplatePaths -cnotcontains $_ })
$notShipped = @($declaredTemplatePaths | Where-Object { $expectedTemplatePathArray -cnotcontains $_ })
if ($missingFromManifest.Count -gt 0 -or $notShipped.Count -gt 0) {
    $detail = ''
    if ($missingFromManifest.Count -gt 0) { $detail += " Missing: $($missingFromManifest -join ', ')." }
    if ($notShipped.Count -gt 0) { $detail += " Not shipped: $($notShipped -join ', ')." }
    throw ("$templatePathsRelative does not match the shipped tree.$detail Run " +
        './scripts/verify-package.ps1 -UpdateTemplatePaths to regenerate; if a path disappeared, ' +
        'add it to retired_paths by hand in the same change.')
}
if (($declaredTemplatePaths -join "`n") -cne ($expectedTemplatePathArray -join "`n")) {
    throw "$templatePathsRelative lists the right paths in the wrong order. Run ./scripts/verify-package.ps1 -UpdateTemplatePaths to regenerate."
}

# Check local relative Markdown links. Web, mail, and anchor links are excluded.
foreach ($markdownFile in $files | Where-Object Extension -eq '.md') {
    $content = Read-Utf8Strict $markdownFile.FullName
    foreach ($match in [regex]::Matches($content, '\]\(([^)]+)\)')) {
        $target = $match.Groups[1].Value.Trim()
        if ($target -match '^(https?://|mailto:|#)' -or $target -match '^<') { continue }
        $targetPath = ($target -split '#', 2)[0]
        if ([string]::IsNullOrWhiteSpace($targetPath)) { continue }
        $resolvedTarget = Join-Path $markdownFile.DirectoryName $targetPath
        if (-not (Test-Path -LiteralPath $resolvedTarget)) {
            throw "Markdown link target does not exist: $($markdownFile.FullName) -> $target"
        }
    }
}

New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$zipPath = Join-Path $OutputDirectory "$expectedName-v$($manifest.version).zip"
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
Compress-Archive -Path $PackagePath -DestinationPath $zipPath -CompressionLevel Optimal

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $zipPath))
try {
    $prefix = "$expectedName/"
    foreach ($entry in $archive.Entries) {
        $entryName = $entry.FullName -replace '\\', '/'
        if (-not $entryName.StartsWith($prefix)) {
            throw "ZIP must have one root directory named ${expectedName}: $entryName"
        }
        if ($entryName -match '(^|/)(\.git|game/state|game/rag)(/|$)' -or $entryName -match '\.(wav|mp3|m4a|webm)$') {
            throw "ZIP contains forbidden content: $entryName"
        }
    }
} finally {
    $archive.Dispose()
}

Write-Host "Validation passed: $expectedName v$($manifest.version)"
Write-Host "Package created: $zipPath"
