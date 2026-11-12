# Functional harness: appended (by ITToolBox.Tests.ps1) to ITToolBox.ps1 cut just before
# "MODULE 16: STARTUP", so every function is defined but the program does not start.
# Writes one JSON object { name = $true/$false or detail } to $env:ITB_TEST_OUT.
$ErrorActionPreference = 'Continue'
function Show-Header { }
$ItbRes = [ordered]@{}
function Ck([string]$n, $v) { $ItbRes[$n] = $v }
try {
    Initialize-Data
    $raw = Get-Content -Raw $env:ITB_TEST_CATALOG | ConvertFrom-Json
    $r = Convert-RawAppList -Raw @($raw.AppsConfig)
    Ck 'catalog.allValid' ($r.Invalid.Count -eq 0 -and $r.Valid.Count -eq @($raw.AppsConfig).Count)
    Ck 'catalog.invalid' (@($r.Invalid) -join ' | ')
    Ck 'catalog.descriptions' (@($r.Valid | Where-Object { $_.Description }).Count -eq $r.Valid.Count)

    $t = $r.Valid[0]; $t.Description = "It's a test with 'quotes' and `$var and `$(cmd)"
    $script:AppsConfig = @($r.Valid)
    Ck 'save.ok' ([bool](Save-AppsToScript))
    $tk = $null; $er = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$tk, [ref]$er)
    Ck 'save.parses' ($er.Count -eq 0)
    $blk = [regex]::Match([IO.File]::ReadAllText($PSCommandPath), '(?s)# <<APPSCONFIG_START>>(.*?)# <<APPSCONFIG_END>>').Groups[1].Value
    $AppsConfig = $null; Invoke-Expression $blk
    $back = @($AppsConfig | ForEach-Object { ConvertTo-CanonicalApp $_ })
    Ck 'save.count' ($back.Count -eq $r.Valid.Count)
    Ck 'save.descriptionRoundTrip' (($back | Where-Object { $_.ID -eq $t.ID }).Description -ceq $t.Description)

    $exp = New-DataExportObject -Sections @('Apps')
    $j = ConvertTo-Json -InputObject $exp -Depth 8
    $re = Convert-RawAppList -Raw @(($j | ConvertFrom-Json).AppsConfig)
    Ck 'export.roundTrip' ($re.Valid.Count -eq $r.Valid.Count -and @($re.Valid | Where-Object { $_.Description }).Count -eq $r.Valid.Count)

    $lg = ConvertTo-CanonicalApp ([pscustomobject]@{ Name = 'X'; ID = 'A.B'; Type = 'Winget'; Category = 'C' })
    Ck 'legacy.emptyDescription' ($lg.Description -eq '')
    $l1 = Copy-App $t; $r1 = Copy-App $t; $r1.Description = ''
    Ck 'sync.noBlankDescription' (@(Get-AppDiff -Local $l1 -Remote $r1).Count -eq 0)

    Ck 'elapsed.format' ((Format-Elapsed 8) -eq '8s' -and (Format-Elapsed 125) -eq '2m 05s')
    $o = @(Invoke-Busy -Label 'test' -Script { param($x) "v=$x" } -ArgumentList @(7))
    Ck 'busy.returnsOutput' (($o -join '') -eq 'v=7')

    AI-BuildActions
    $o = & $script:AI_Actions['list_apps'].do ([ordered]@{ query = 'bandwidth' }) $null
    Ck 'ai.listAppsByDescription' ([bool]($o -match 'iPerf3'))
    Ck 'ai.selfTest' ([bool](AI-SelfTest))
} catch {
    Ck 'harness.exception' ("$($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)")
}
$ItbRes | ConvertTo-Json -Depth 4 | Set-Content -Path $env:ITB_TEST_OUT -Encoding UTF8
