<#
.SYNOPSIS
    Builds ITToolBox.ps1 from src/*.ps1 (concatenation in file-name order, byte for byte) and the
    NetAgent module modules/ITToolBox.NetAgent.ps1 from modules/netagent/*.ps1. The SHA-256 of the
    module is written into src/ ($script:NA_ModuleSha256), with the checksums of the module in every
    version tag of the repository ($script:NA_ModuleHashes, read with git) and next to the module
    (modules/ITToolBox.NetAgent.ps1.sha256, published with the tag for newer ITToolBox versions).
    The language packs i18n/<lang>.json are validated (JSON, ASCII) and their SHA-256 is written into
    src/ ($script:I18N_PackSha): the script only accepts the pack of its own version tag if it matches.
.PARAMETER Check
    Do not write: verify that src/ and modules/netagent/ produce exactly the current ITToolBox.ps1
    and module, and that the checksums in src/ are the module's and the packs'.
.EXAMPLE
    ./tools/build.ps1          # rebuild ITToolBox.ps1 after editing src/
    ./tools/build.ps1 -Check   # exit 1 if src/ and ITToolBox.ps1 differ
#>
param(
    [switch]$Check,
    [string]$SrcDir = (Join-Path $PSScriptRoot '..\src'),
    [string]$Target = (Join-Path $PSScriptRoot '..\ITToolBox.ps1'),
    [string]$ModSrcDir = (Join-Path $PSScriptRoot '..\modules\netagent'),
    [string]$ModTarget = (Join-Path $PSScriptRoot '..\modules\ITToolBox.NetAgent.ps1'),
    [string]$PackDir = (Join-Path $PSScriptRoot '..\i18n')
)
$ErrorActionPreference = 'Stop'
function Join-Parts([string]$Dir, [string]$What) {
    $ps = @(Get-ChildItem (Resolve-Path $Dir) -Filter '*.ps1' | Sort-Object Name)
    if ($ps.Count -eq 0) { throw "No $What files" }
    $m = New-Object IO.MemoryStream
    foreach ($p in $ps) { $b = [IO.File]::ReadAllBytes($p.FullName); $m.Write($b, 0, $b.Length) }
    return , $m.ToArray()
}
function Test-Parse([byte[]]$Bytes, [string]$What) {
    $t = [IO.Path]::GetTempFileName() + '.ps1'
    [IO.File]::WriteAllBytes($t, $Bytes)
    $k = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($t, [ref]$k, [ref]$e)
    Remove-Item $t -Force
    if ($e.Count -gt 0) { $e | Select-Object -First 5 | ForEach-Object { Write-Host "  line $($_.Extent.StartLineNumber): $($_.Message)" }; throw "$What has $($e.Count) parse error(s)" }
    if (@($Bytes | Where-Object { $_ -gt 127 }).Count -gt 0) { throw "$What is not pure ASCII" }
}
function Test-Same([byte[]]$A, [string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $c = [IO.File]::ReadAllBytes((Resolve-Path $Path))
    if ($c.Length -ne $A.Length) { return $false }
    for ($i = 0; $i -lt $c.Length; $i++) { if ($c[$i] -ne $A[$i]) { return $false } }
    return $true
}

# 1) NetAgent module and its checksum in src/
$mod = Join-Parts $ModSrcDir 'modules/netagent/*.ps1'
Test-Parse $mod 'NetAgent module'
$sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($mod)).Replace('-', '')
$shaRx = "(?m)^\`$script:NA_ModuleSha256 = '[0-9A-F]*'"
$shaLine = "`$script:NA_ModuleSha256 = '$sha'"
$naSrc = @(Get-ChildItem (Resolve-Path $SrcDir) -Filter '*.ps1' | Where-Object { [IO.File]::ReadAllText($_.FullName) -match $shaRx })
if ($naSrc.Count -ne 1) { throw "Expected exactly one src file with `$script:NA_ModuleSha256 (found $($naSrc.Count))" }
$naTxt = [IO.File]::ReadAllText($naSrc[0].FullName, [Text.Encoding]::ASCII)
# Checksums of the module in the version tags (git), plus this version
$ver = [regex]::Match([IO.File]::ReadAllText((@(Get-ChildItem (Resolve-Path $SrcDir) -Filter '*.ps1' | Where-Object { [IO.File]::ReadAllText($_.FullName) -match '(?m)^\$SCRIPT_VERSION\s*=' })[0]).FullName), '(?m)^\$SCRIPT_VERSION\s*=\s*"([\d.]+)"').Groups[1].Value
$hashes = @{}; $hashes["v$ver"] = $sha
$repo = Split-Path -Parent (Resolve-Path $SrcDir)
function Get-GitBlob([string]$Spec) {
    $pi = New-Object Diagnostics.ProcessStartInfo 'git'
    $pi.Arguments = "-C `"$repo`" cat-file blob $Spec"; $pi.RedirectStandardOutput = $true; $pi.RedirectStandardError = $true; $pi.UseShellExecute = $false
    $pr = [Diagnostics.Process]::Start($pi); $ms2 = New-Object IO.MemoryStream; $pr.StandardOutput.BaseStream.CopyTo($ms2); $pr.WaitForExit()
    if ($pr.ExitCode -ne 0) { return $null }; return , $ms2.ToArray()
}
$gitTags = @()
try { $gitTags = @(& git -C $repo tag --list 'v*' 2>$null | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' }) } catch { }
foreach ($t in $gitTags) {
    if ($hashes.ContainsKey($t)) { continue }
    $b = Get-GitBlob "${t}:modules/ITToolBox.NetAgent.ps1"
    if ($b) { $hashes[$t] = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($b)).Replace('-', '') }
}
$hRx = "(?m)^\`$script:NA_ModuleHashes = \[ordered\]@\{[^\r\n]*\}"
$hLine = '$script:NA_ModuleHashes = [ordered]@{ ' + ((@($hashes.Keys | Sort-Object { [version]$_.Substring(1) } -Descending) | ForEach-Object { "'$_' = '$($hashes[$_])'" }) -join '; ') + ' }'
$shaFile = "$ModTarget.sha256"
$shaText = "$sha  ITToolBox.NetAgent.ps1`n"
if ($Check) {
    if (-not $naTxt.Contains($shaLine)) { Write-Host "The NetAgent checksum in src/ is not the module's ($sha): run tools/build.ps1."; exit 1 }
    if (-not (Test-Same $mod $ModTarget)) { Write-Host "modules/netagent/ does not build $ModTarget exactly: run tools/build.ps1."; exit 1 }
    if (-not (Test-Path -LiteralPath $shaFile) -or [IO.File]::ReadAllText($shaFile) -ne $shaText) { Write-Host "$shaFile is not the module's checksum: run tools/build.ps1."; exit 1 }
    $cur = [regex]::Match($naTxt, $hRx).Value
    foreach ($k in $hashes.Keys) { if (-not $cur.Contains("'$k' = '$($hashes[$k])'")) { Write-Host "The NetAgent checksum list in src/ lacks or differs for $($k): run tools/build.ps1."; exit 1 } }
} else {
    if (-not [regex]::IsMatch($naTxt, $hRx)) { throw 'No $script:NA_ModuleHashes line in src/' }
    $new = [regex]::Replace($naTxt, $shaRx, $shaLine.Replace('$', '$$'))
    $new = [regex]::Replace($new, $hRx, $hLine.Replace('$', '$$'))
    if ($new -ne $naTxt) { [IO.File]::WriteAllBytes($naSrc[0].FullName, [Text.Encoding]::ASCII.GetBytes($new)) }
    [IO.File]::WriteAllBytes($ModTarget, $mod)
    [IO.File]::WriteAllBytes($shaFile, [Text.Encoding]::ASCII.GetBytes($shaText))
    Write-Host ("Built {0} ({1} bytes, SHA-256 {2})" -f $ModTarget, $mod.Length, $sha)
}

# 1b) Language packs (i18n/<lang>.json): valid JSON, pure ASCII, checksum pinned in src/
$packSha = [ordered]@{}
foreach ($pf in @(Get-ChildItem (Resolve-Path $PackDir) -Filter '*.json' | Sort-Object Name)) {
    $pb = [IO.File]::ReadAllBytes($pf.FullName)
    if (@($pb | Where-Object { $_ -gt 127 }).Count -gt 0) { throw "$($pf.Name) is not pure ASCII (use \u escapes)" }
    $pj = [Text.Encoding]::ASCII.GetString($pb) | ConvertFrom-Json
    $isMod = $pf.BaseName.Contains('.')   # <lang>.<module>.json: module texts only, no web dictionary
    if ([string]$pj.language -ne $pf.BaseName.Split('.')[0] -or $null -eq $pj.text -or (-not $isMod -and $null -eq $pj.web)) { throw "$($pf.Name) must have language = '$($pf.BaseName.Split('.')[0])', text$(if (-not $isMod) { ' and web' })" }
    $packSha[$pf.BaseName] = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($pb)).Replace('-', '')
}
$pkRx = "(?m)^\`$script:I18N_PackSha\s*= \[ordered\]@\{[^\r\n]*\}"
$pkLine = '$script:I18N_PackSha  = [ordered]@{ ' + ((@($packSha.Keys) | ForEach-Object { "'$_' = '$($packSha[$_])'" }) -join '; ') + ' }'
$pkSrc = @(Get-ChildItem (Resolve-Path $SrcDir) -Filter '*.ps1' | Where-Object { [IO.File]::ReadAllText($_.FullName) -match $pkRx })
if ($pkSrc.Count -ne 1) { throw "Expected exactly one src file with `$script:I18N_PackSha (found $($pkSrc.Count))" }
$pkTxt = [IO.File]::ReadAllText($pkSrc[0].FullName, [Text.Encoding]::ASCII)
if ($Check) {
    if (-not $pkTxt.Contains($pkLine)) { Write-Host "The language pack checksums in src/ are not the packs' in i18n/: run tools/build.ps1."; exit 1 }
} else {
    $pkNew = [regex]::Replace($pkTxt, $pkRx, $pkLine.Replace('$', '$$'))
    if ($pkNew -ne $pkTxt) { [IO.File]::WriteAllBytes($pkSrc[0].FullName, [Text.Encoding]::ASCII.GetBytes($pkNew)) }
    Write-Host ("Language packs: {0}" -f (($packSha.Keys | ForEach-Object { "$_ ($($packSha[$_].Substring(0, 12)))" }) -join ', '))
}

# 2) ITToolBox.ps1
$parts = @(Get-ChildItem (Resolve-Path $SrcDir) -Filter '*.ps1' | Sort-Object Name)
if ($parts.Count -eq 0) { throw "No src/*.ps1 files" }
$ms = New-Object IO.MemoryStream
foreach ($p in $parts) { $b = [IO.File]::ReadAllBytes($p.FullName); $ms.Write($b, 0, $b.Length) }
$out = $ms.ToArray()

# The result must parse before it is accepted
$tmp = [IO.Path]::GetTempFileName() + '.ps1'
[IO.File]::WriteAllBytes($tmp, $out)
$tok = $null; $err = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tok, [ref]$err)
Remove-Item $tmp -Force
if ($err.Count -gt 0) { $err | Select-Object -First 5 | ForEach-Object { Write-Host "  line $($_.Extent.StartLineNumber): $($_.Message)" }; throw "Built script has $($err.Count) parse error(s)" }

if ($Check) {
    $cur = [IO.File]::ReadAllBytes((Resolve-Path $Target))
    $same = ($cur.Length -eq $out.Length)
    if ($same) { for ($i = 0; $i -lt $cur.Length; $i++) { if ($cur[$i] -ne $out[$i]) { $same = $false; break } } }
    if (-not $same) { Write-Host "src/ does not build ITToolBox.ps1 exactly: run tools/split.ps1 (or tools/build.ps1) and commit."; exit 1 }
    $sf = "$Target.sha256"; $want = ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($out)).Replace('-', '')) + "  ITToolBox.ps1`n"
    if (-not (Test-Path -LiteralPath $sf) -or [IO.File]::ReadAllText($sf) -ne $want) { Write-Host "$sf is not the checksum of ITToolBox.ps1: run tools/build.ps1."; exit 1 }
    Write-Host ("OK: {0} src files build ITToolBox.ps1 exactly ({1} bytes)" -f $parts.Count, $out.Length)
    exit 0
}
[IO.File]::WriteAllBytes($Target, $out)
# published next to the script: "Update ITToolBox" checks the download against it
[IO.File]::WriteAllText("$Target.sha256", ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($out)).Replace('-', '')) + "  ITToolBox.ps1`n", [Text.Encoding]::ASCII)
Write-Host ("Built {0} from {1} files ({2} bytes)" -f $Target, $parts.Count, $out.Length)
