<#
.SYNOPSIS
    Builds ITToolBox.ps1 from src/*.ps1 (concatenation in file-name order, byte for byte).
.PARAMETER Check
    Do not write: verify that src/ produces exactly the current ITToolBox.ps1 (used by CI).
.EXAMPLE
    ./tools/build.ps1          # rebuild ITToolBox.ps1 after editing src/
    ./tools/build.ps1 -Check   # exit 1 if src/ and ITToolBox.ps1 differ
#>
param(
    [switch]$Check,
    [string]$SrcDir = (Join-Path $PSScriptRoot '..\src'),
    [string]$Target = (Join-Path $PSScriptRoot '..\ITToolBox.ps1')
)
$ErrorActionPreference = 'Stop'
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
