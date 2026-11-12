<#
.SYNOPSIS
    Splits ITToolBox.ps1 into src/NN-<module>.ps1 (one file per "# MODULE" section).
.DESCRIPTION
    The released artifact is still the single self-contained ITToolBox.ps1 (it rewrites its own
    data blocks, so it must stay one file). src/ is the reviewable, diff-friendly view of it:
    tools/build.ps1 joins src/*.ps1 back, byte for byte. Run this after changing ITToolBox.ps1;
    run build.ps1 after changing src/. CI checks that both agree (build.ps1 -Check).
.EXAMPLE
    ./tools/split.ps1
#>
param(
    [string]$Source = (Join-Path $PSScriptRoot '..\ITToolBox.ps1'),
    [string]$OutDir = (Join-Path $PSScriptRoot '..\src')
)
$ErrorActionPreference = 'Stop'
$bytes = [IO.File]::ReadAllBytes((Resolve-Path $Source))
$text  = [Text.Encoding]::GetEncoding(28591).GetString($bytes)   # Latin-1: 1 byte = 1 char, lossless
$lines = [regex]::Split($text, '(?<=\n)')                         # keeps every line ending
if ($lines[-1] -eq '') { $lines = $lines[0..($lines.Count - 2)] }

# A section starts at the "# ====" separator just above each "# MODULE <id>:" header.
$starts = @(0); $names = @('header')
for ($i = 1; $i -lt $lines.Count; $i++) {
    if ($lines[$i - 1] -match '^# =+\s*$' -and $lines[$i] -match '^# MODULE ([0-9]+[a-z]?):\s*(.*)$') {
        $id = $Matches[1]; $title = $Matches[2]
        $slug = ($title -replace '\(.*?\)', '' -replace '[^A-Za-z0-9]+', '-').Trim('-').ToLowerInvariant()
        if ($slug.Length -gt 40) { $slug = $slug.Substring(0, 40).Trim('-') }
        $starts += ($i - 1); $names += ("module-{0}-{1}" -f $id, $slug)
    }
}
if (Test-Path $OutDir) { Get-ChildItem $OutDir -Filter '*.ps1' | Remove-Item -Force }
else { [void](New-Item -ItemType Directory -Path $OutDir) }
$latin = [Text.Encoding]::GetEncoding(28591)
for ($k = 0; $k -lt $starts.Count; $k++) {
    $from = $starts[$k]; $to = $(if ($k + 1 -lt $starts.Count) { $starts[$k + 1] - 1 } else { $lines.Count - 1 })
    $file = Join-Path $OutDir ("{0:00}-{1}.ps1" -f $k, $names[$k])
    [IO.File]::WriteAllBytes($file, $latin.GetBytes(($lines[$from..$to] -join '')))
}
Write-Host ("Split {0} lines into {1} files in {2}" -f $lines.Count, $starts.Count, (Resolve-Path $OutDir))
