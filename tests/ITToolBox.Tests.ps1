#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
# Pester 5 checks for ITToolBox.ps1. Run:  Invoke-Pester ./tests
# Windows-only parts (winget) are skipped elsewhere; set ITB_CATALOG_CHECK=1 to also verify
# every winget ID of catalog/ITToolBox_SysAdmin_Apps.json with 'winget show --exact'.

BeforeDiscovery {
    $script:OnWindows = ($PSVersionTable.PSVersion.Major -le 5) -or $IsWindows
    $script:HasWinget = $OnWindows -and [bool](Get-Command winget -ErrorAction SilentlyContinue)
    $cat = Join-Path $PSScriptRoot '..\catalog\ITToolBox_SysAdmin_Apps.json'
    $script:WingetIds = @()
    if ($env:ITB_CATALOG_CHECK -eq '1' -and (Test-Path $cat)) {
        $script:WingetIds = @((Get-Content -Raw $cat | ConvertFrom-Json).AppsConfig | Where-Object { $_.Type -eq 'Winget' } | ForEach-Object { @{ Id = $_.ID } })
    }
}

BeforeAll {
    $Root    = Resolve-Path (Join-Path $PSScriptRoot '..')
    $Script  = Join-Path $Root 'ITToolBox.ps1'
    $Text    = [IO.File]::ReadAllText($Script)
    $Bytes   = [IO.File]::ReadAllBytes($Script)
    $Version = [regex]::Match($Text, '(?m)^\$SCRIPT_VERSION\s*=\s*"([^"]+)"').Groups[1].Value
    function Get-Block([string]$Name) { [regex]::Match($Text, "(?s)# <<${Name}_START>>(.*?)# <<${Name}_END>>").Groups[1].Value }
}

Describe 'Static checks' {
    It 'parses without errors' {
        $tok = $null; $err = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$tok, [ref]$err)
        $err.Count | Should -Be 0
    }
    It 'is pure ASCII' {
        @($Bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
    It 'has every data-block marker exactly once' {
        foreach ($n in 'APPSCONFIG', 'CATEGORIES', 'LISTS', 'SYNCCONFIG', 'SCRIPTS', 'WOL', 'AI', 'NETAGENT') {
            ([regex]::Matches($Text, "(?m)^# <<${n}_START>>")).Count | Should -Be 1 -Because "$n start marker"
            ([regex]::Matches($Text, "(?m)^# <<${n}_END>>")).Count | Should -Be 1 -Because "$n end marker"
        }
    }
    It 'is delivered clean (no apps, packs, scripts or WoL devices)' {
        (Get-Block 'APPSCONFIG') | Should -Match '\$AppsConfig = @\(\s*\)'
        (Get-Block 'LISTS')      | Should -Not -Match 'Name\s*='
        (Get-Block 'SCRIPTS')    | Should -Not -Match 'Name\s*='
        (Get-Block 'WOL')        | Should -Not -Match 'Mac\s*='
    }
    It 'has the same version in header, $SCRIPT_VERSION, CHANGELOG and README' {
        $Version | Should -Match '^\d+\.\d+\.\d+$'
        $Text | Should -Match ("(?m)^\s+ITToolBox v" + [regex]::Escape($Version) + '\s*$')
        ([regex]::Match($Text, '(?m)^\s+CHANGELOG v([\d.]+):').Groups[1].Value) | Should -Be $Version
        (Get-Content -Raw (Join-Path $Root 'CHANGELOG.md')) | Should -Match ('CHANGELOG v' + [regex]::Escape($Version) + ':')
        (Get-Content -Raw (Join-Path $Root 'README.md'))    | Should -Match ([regex]::Escape($Version))
    }
    It 'src/ builds ITToolBox.ps1 byte for byte' {
        $parts = @(Get-ChildItem (Join-Path $Root 'src') -Filter '*.ps1' | Sort-Object Name)
        $ms = New-Object IO.MemoryStream
        foreach ($p in $parts) { $b = [IO.File]::ReadAllBytes($p.FullName); $ms.Write($b, 0, $b.Length) }
        $out = $ms.ToArray()
        $out.Length | Should -Be $Bytes.Length
        [Convert]::ToBase64String($out) -eq [Convert]::ToBase64String($Bytes) | Should -BeTrue
    }
}

Describe 'Functional harness (data, sync, AI, progress helpers)' {
    BeforeAll {
        $cut = $Text.IndexOf("# MODULE 16: STARTUP")
        $cut = $Text.LastIndexOf("`n", $Text.LastIndexOf("`n", $cut - 1) - 1) + 1   # back to the "# ====" line
        $h = Join-Path $TestDrive 'ITB-harness.ps1'
        [IO.File]::WriteAllText($h, $Text.Substring(0, $cut) + [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Harness.ps1')))
        $env:ITB_TEST_OUT = Join-Path $TestDrive 'result.json'
        $env:ITB_TEST_CATALOG = Join-Path $Root 'catalog\ITToolBox_SysAdmin_Apps.json'
        $exe = (Get-Process -Id $PID).Path
        $null = & $exe -NoProfile -ExecutionPolicy Bypass -File $h 2>&1
        $Res = Get-Content -Raw $env:ITB_TEST_OUT | ConvertFrom-Json
    }
    It 'runs without exception' { $Res.PSObject.Properties['harness.exception'] | Should -BeNullOrEmpty }
    It '<_>' -ForEach @(
        'catalog.allValid', 'catalog.descriptions', 'save.ok', 'save.parses', 'save.count',
        'save.descriptionRoundTrip', 'export.roundTrip', 'legacy.emptyDescription',
        'sync.noBlankDescription', 'elapsed.format', 'busy.returnsOutput',
        'ai.listAppsByDescription', 'ai.selfTest'
    ) {
        $Res.$_ | Should -BeTrue -Because "$_ ($($Res.'catalog.invalid'))"
    }
}

Describe 'Windows / winget' -Skip:(-not $HasWinget) {
    It 'winget answers' { (& winget --version) | Should -Match '^v\d' }
    if (@($WingetIds).Count -gt 0) {   # Pester rejects -ForEach with an empty list
        It 'catalog winget ID <Id> exists' -ForEach $WingetIds {
            $o = (& winget show --id $Id --exact --accept-source-agreements --disable-interactivity 2>&1 | Out-String)
            $LASTEXITCODE | Should -Be 0 -Because $o
        }
    }
}

Describe 'Extended offline checks (tests/Invoke-Checks.ps1)' {
    BeforeAll {
        $exe = (Get-Process -Id $PID).Path
        $out = @(& $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-Checks.ps1') -Json 2>&1 | ForEach-Object { "$_" })
        $line = @($out | Where-Object { $_.Contains('[{"Name"') })[-1]   # may carry a Clear-Host escape prefix
        $Checks = @(); if ($line) { $Checks = @(($line.Substring($line.IndexOf('[{"Name"')) | ConvertFrom-Json) | ForEach-Object { $_ }) }   # 5.1 returns the array as one object
    }
    It 'produced results' { $Checks.Count | Should -BeGreaterThan 10 }
    It 'all checks pass' {
        $bad = @($Checks | Where-Object { -not $_.Ok } | ForEach-Object { "$($_.Name): $($_.Detail)" })
        $bad | Should -BeNullOrEmpty
    }
}
