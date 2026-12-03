<#
.SYNOPSIS
    Builds ITToolBox.ps1 from src/*.ps1 (concatenation in file-name order, byte for byte) and the
    NetAgent module modules/ITToolBox.NetAgent.ps1 from modules/netagent/*.ps1. The SHA-256 of the
    module is written into src/ ($script:NA_ModuleSha256) before ITToolBox.ps1 is joined.
.PARAMETER Check
    Do not write: verify that src/ and modules/netagent/ produce exactly the current ITToolBox.ps1
    and module, and that the checksum in src/ is the module's.
.EXAMPLE
    ./tools/build.ps1          # rebuild ITToolBox.ps1 after editing src/
    ./tools/build.ps1 -Check   # exit 1 if src/ and ITToolBox.ps1 differ
#>
param(
    [switch]$Check,
    [string]$SrcDir = (Join-Path $PSScriptRoot '..\src'),
    [string]$Target = (Join-Path $PSScriptRoot '..\ITToolBox.ps1'),
    [string]$ModSrcDir = (Join-Path $PSScriptRoot '..\modules\netagent'),
    [string]$ModTarget = (Join-Path $PSScriptRoot '..\modules\ITToolBox.NetAgent.ps1')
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
if ($Check) {
    if (-not $naTxt.Contains($shaLine)) { Write-Host "The NetAgent checksum in src/ is not the module's ($sha): run tools/build.ps1."; exit 1 }
    if (-not (Test-Same $mod $ModTarget)) { Write-Host "modules/netagent/ does not build $ModTarget exactly: run tools/build.ps1."; exit 1 }
} else {
    $new = [regex]::Replace($naTxt, $shaRx, $shaLine.Replace('$', '$$'))
    if ($new -ne $naTxt) { [IO.File]::WriteAllBytes($naSrc[0].FullName, [Text.Encoding]::ASCII.GetBytes($new)) }
    [IO.File]::WriteAllBytes($ModTarget, $mod)
    Write-Host ("Built {0} ({1} bytes, SHA-256 {2})" -f $ModTarget, $mod.Length, $sha)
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
    Write-Host ("OK: {0} src files build ITToolBox.ps1 exactly ({1} bytes)" -f $parts.Count, $out.Length)
    exit 0
}
[IO.File]::WriteAllBytes($Target, $out)
Write-Host ("Built {0} from {1} files ({2} bytes)" -f $Target, $parts.Count, $out.Length)
