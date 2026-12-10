<#
.SYNOPSIS
    Offline checks of ITToolBox.ps1 (no network, no changes to this PC except a temp folder).
.DESCRIPTION
    Loads every function of ITToolBox.ps1 (everything before MODULE 16: STARTUP) and checks
    parsing, ASCII, clean data blocks, the data layer, catalogs, GitHub resolution (mocked),
    winget export import, history, inventory, the AI self-test and, on Windows, the parts that
    need Windows (registry, Task Scheduler, winget when present).
    Prints one line per check ("[OK] name" / "[FAIL] name | detail") or JSON with -Json.
    Exit code = number of failures. Works on Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    pwsh tests/Invoke-Checks.ps1
    powershell -File tests\Invoke-Checks.ps1 -Json
#>
param([string]$Script = (Join-Path $PSScriptRoot '..\ITToolBox.ps1'), [switch]$Json)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$script:Results = New-Object System.Collections.ArrayList
function Check([string]$Name, [scriptblock]$Test) {
    $ok = $false; $detail = ''
    try { $r = & $Test; if ($r -is [array]) { $r = $r[-1] }; $ok = [bool]$r } catch { $detail = $_.Exception.Message }
    [void]$script:Results.Add([pscustomobject]@{ Name = $Name; Ok = $ok; Detail = $detail })
}
$isWin = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
$path = (Resolve-Path $Script).Path
$text = [System.IO.File]::ReadAllText($path)

# ---- whole-file checks -------------------------------------------------------------------
Check 'script parses without errors' { $t = $null; $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$t, [ref]$e); @($e).Count -eq 0 }
Check 'script is pure ASCII' { (-not [regex]::IsMatch($text, '[^\x00-\x7F]')) -and (@([IO.File]::ReadAllBytes($path) | Where-Object { $_ -gt 127 }).Count -eq 0) }
Check 'delivered clean (no apps / packs / scripts / WoL data)' {
    $a = [regex]::Match($text, '(?s)# <<APPSCONFIG_START>>(.*?)# <<APPSCONFIG_END>>').Groups[1].Value
    $l = [regex]::Match($text, '(?s)# <<LISTS_START>>(.*?)# <<LISTS_END>>').Groups[1].Value
    $w = [regex]::Match($text, '(?s)# <<WOL_START>>(.*?)# <<WOL_END>>').Groups[1].Value
    ($a -notmatch '@\{Name=') -and ($l -notmatch '@\{Name=') -and ($w -notmatch '@\{Name=')
}
Check 'version in header matches $SCRIPT_VERSION' {
    $v = [regex]::Match($text, '\$SCRIPT_VERSION\s*=\s*"([\d.]+)"').Groups[1].Value
    $v -and $text.Contains("ITToolBox v$v") -and $text.Contains("CHANGELOG v${v}:")
}
Check 'src/ builds ITToolBox.ps1 exactly' {
    $src = Join-Path (Split-Path $path) 'src'
    if (-not (Test-Path $src)) { return $true }
    $sb = New-Object System.Text.StringBuilder
    foreach ($f in @(Get-ChildItem $src -Filter '*.ps1' | Sort-Object Name)) { [void]$sb.Append([System.IO.File]::ReadAllText($f.FullName)) }
    $sb.ToString() -ceq $text
}

# ---- load the functions --------------------------------------------------------------------
$cut = [regex]::Match($text, '(?m)^# =+\r?\n# MODULE 16: STARTUP')
$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('itb_checks_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpDir | Out-Null
$lib = Join-Path $tmpDir 'ITToolBox_lib.ps1'
[System.IO.File]::WriteAllText($lib, ($text.Substring(0, $cut.Index) -replace '(?m)^#Requires -RunAsAdministrator', ''), (New-Object System.Text.UTF8Encoding($false)))
. $lib
# NetAgent module (loaded on demand by the script; here straight from the repo copy, same scope)
$modPath = Join-Path (Join-Path (Split-Path $path) 'modules') 'ITToolBox.NetAgent.ps1'
$modText = if (Test-Path -LiteralPath $modPath) { [System.IO.File]::ReadAllText($modPath) } else { '' }
if ($modText) { . $modPath; $script:NA_Loaded = $true; $script:NA_ModulePath = $modPath; $text += "`n" + $modText }
function Show-Header { }
function Wait-KeyPress { }
function Get-ItbRoot { return (Join-Path $tmpDir 'data') }
Initialize-WolData
Initialize-Data

# ---- data layer ---------------------------------------------------------------------------------
$good = 'a' * 64
Check 'SHA-256 normalisation' { (ConvertTo-Sha256Text ('SHA256: ' + ('AB' * 32))) -eq ('ab' * 32) }
Check 'invalid SHA-256 rejected' { (Test-AppEntry (ConvertTo-CanonicalApp ([pscustomobject]@{ Name = 'x'; ID = 'https://h/x.msi'; Type = 'Download'; Category = 'C'; Sha256 = 'zz' }))) -match 'SHA-256' }
$app = ConvertTo-CanonicalApp ([pscustomobject]@{ Name = "It's"; ID = 'https://h/x.msi'; Type = 'Download'; Category = 'C'; Params = '/qn'; Sha256 = $good; UninstallMatch = "Foo's*"; Description = 'Desc with $var and `tick'; Prereq = [pscustomobject]@{ Type = 'Download'; ID = 'https://h/p.exe'; Params = '/S'; Sha256 = ('b' * 64) } })
Check 'valid Download app with SHA-256 / uninstall match / prerequisite hash' { $null -eq (Test-AppEntry $app) }
Check 'script literal round trip (all fields, quotes, $)' {
    $b = ConvertTo-CanonicalApp (Invoke-Expression (ConvertTo-AppLiteral $app))
    $b.Name -ceq $app.Name -and $b.Sha256 -eq $good -and $b.UninstallMatch -ceq "Foo's*" -and $b.Description -ceq $app.Description -and $b.Prereq.Sha256 -eq ('b' * 64)
}
Check 'JSON export / import round trip' {
    $b = ConvertTo-CanonicalApp ((ConvertTo-Json (ConvertTo-ExportApp $app) -Depth 5) | ConvertFrom-Json)
    $b.Sha256 -eq $good -and $b.Prereq.Sha256 -eq ('b' * 64) -and $b.Description -ceq $app.Description
}
Check 'legacy app (no new fields) loads' { $l = ConvertTo-CanonicalApp ([pscustomobject]@{ Nombre = 'X'; ID = 'A.B'; Tipo = 'Winget'; Categoria = 'C' }); $l.Name -eq 'X' -and $l.Description -eq '' -and $null -eq (Test-AppEntry $l) }
Check 'sync: catalog without description / hash keeps local values' { $l = Copy-App $app; $r = Copy-App $app; $r.Description = ''; $r.Sha256 = ''; @(Get-AppDiff -Local $l -Remote $r).Count -eq 0 }
Check 'sync: hash change detected' { $l = Copy-App $app; $r = Copy-App $app; $r.Sha256 = ('c' * 64); (Get-AppDiff -Local $l -Remote $r) -contains 'SHA-256' }
Check 'GitHub source validation' { ($null -eq (Test-InstallTarget -Type GitHub -ID 'owner/repo|*x64.msi')) -and [bool](Test-InstallTarget -Type GitHub -ID 'no repo') }
Check 'MSStore apps pinned to msstore source' { ((Get-WingetSourceArgs -Type MSStore) -join ' ') -eq '--source msstore' -and @(Get-WingetSourceArgs -Type Winget).Count -eq 0 }

# ---- catalogs ---------------------------------------------------------------------------------------
$catFile = Join-Path (Split-Path $path) 'catalog\ITToolBox_SysAdmin_Apps.json'
if (Test-Path $catFile) {
    Check 'bundled catalog: every app valid' { $c = ConvertFrom-CatalogObject -Json (Get-Content -Raw $catFile | ConvertFrom-Json); $c.Ok -and @($c.Invalid).Count -eq 0 -and @($c.Apps).Count -gt 50 }
}
Check 'winget export JSON imported as apps + pack' {
    $we = '{"CreationDate":"2026-11-12T10:00:00","Sources":[{"Packages":[{"PackageIdentifier":"Git.Git"},{"PackageIdentifier":"9NBLGGH4NNS1"}],"SourceDetails":{"Name":"winget"}}]}' | ConvertFrom-Json
    $c = ConvertFrom-CatalogObject -Json $we
    $c.Ok -and @($c.Apps).Count -eq 2 -and $c.Lists[0].Name -eq 'winget export 2026-11-12' -and @($c.Apps | Where-Object { $_.Type -eq 'MSStore' }).Count -eq 1
}
Check 'GitHub latest release resolution (mocked API)' {
    $mockJson = '{"tag_name":"1.0","assets":[{"name":"t-1.0-arm64.msi","browser_download_url":"https://x/a.msi"},{"name":"t-1.0-x64.msi","browser_download_url":"https://x/b.msi","digest":"sha256:' + ('A' * 64) + '"}]}'
    function Get-RemoteBytes { param($Url, $MaxBytes, $TimeoutSec) return , ([System.Text.Encoding]::UTF8.GetBytes($mockJson)) }
    $g = Resolve-GitHubAsset -Spec 'o/t'
    $g.Name -eq 't-1.0-x64.msi' -and $g.Sha256 -eq ('a' * 64) -and $g.Tag -eq '1.0'
}

# ---- history / helpers ---------------------------------------------------------------------------
Check 'history write / read / CSV' {
    Write-ItbHistory -Action 'Install' -App @{ Name = 'T'; ID = 'T.T'; Type = 'Winget' } -Result 'OK' -Code 0
    Write-ItbHistory -Action 'Uninstall' -App @{ Name = 'T'; ID = 'T.T'; Type = 'Winget' } -Result 'FAILED' -Code 1603
    $h = @(Get-ItbHistory)
    $csv = Export-ItbHistoryCsv
    $h.Count -eq 2 -and $h[1].Code -eq '1603' -and @(Import-Csv $csv).Count -eq 2 -and @(Get-ItbHistory -Filter 'failed').Count -eq 1
}
Check 'exit code classification' { (Get-ExitResult 0) -eq 'OK' -and (Get-ExitResult 3010) -eq 'OK' -and (Get-ExitResult -1978335189) -eq 'NO CHANGE' -and (Get-ExitResult 1603) -eq 'FAILED' }
Check 'computer list parsing' { ((@(ConvertTo-ComputerList 'pc1, pc2;pc3  pc1 bad/name')) -join ',') -eq 'pc1,pc2,pc3' }
Check 'inventory report files (CSV + HTML)' {
    $rows = @([pscustomobject]@{ Category = 'C'; Name = 'A&B <x>'; ID = 'A.B'; Type = 'Winget'; Installed = 'Yes'; Version = '1.0'; Update = 'Available' })
    $r = Export-AppInventory -Rows $rows -Folder $tmpDir
    (Test-Path $r.Csv) -and ((Get-Content -Raw $r.Html) -match 'A&amp;B &lt;x&gt;') -and $r.Updates -eq 1
}
Check 'Format-Elapsed' { (Format-Elapsed 8.4) -eq '8s' -and (Format-Elapsed 125) -eq '2m 05s' }

# ---- AI ---------------------------------------------------------------------------------------------
Check 'AI self-test' { $o = (AI-SelfTest *>&1 | Out-String); $o -notmatch '\[FAIL\]' }
Check 'AI actions present (descriptions, history, deploy)' {
    AI-BuildActions
    @('list_apps', 'app_info', 'add_app', 'edit_app', 'show_history', 'inventory_report', 'schedule_task', 'deploy_apps') | ForEach-Object { $script:AI_Actions.Contains($_) } | Where-Object { -not $_ } | Measure-Object | ForEach-Object { $_.Count -eq 0 }
}

# ---- remote PCs: agent / orchestrator (module 9c) -------------------------------------------------------
Check 'fleet: CIDR / IP / name targets' {
    $a = @(ConvertTo-FleetTargets '10.0.0.0/30 srv01, 10.0.0.9')
    $b = @(ConvertTo-FleetTargets '10.0.0.0/24'); $c = @(ConvertTo-FleetTargets '10.0.0.0/16 bad/name')
    ($a -join ',') -eq '10.0.0.1,10.0.0.2,srv01,10.0.0.9' -and $b.Count -eq 254 -and $b[0] -eq '10.0.0.1' -and $b[-1] -eq '10.0.0.254' -and $c.Count -eq 0
}
Check 'fleet: known PCs add / dedupe / remove / invalid name' {
    Add-FleetPc 'srv-a'; Add-FleetPc 'SRV-A'; Add-FleetPc '10.1.2.3'
    $n = @(Get-FleetPcs).Count; $bad = $false; try { Add-FleetPc 'bad name!' } catch { $bad = $true }
    Remove-FleetPc -Names @('srv-a', '10.1.2.3')
    $n -eq 2 -and $bad -and @(Get-FleetPcs).Count -eq 0
}
Check 'fleet: WinRM hints' { (Get-WinrmHint 'Access is denied') -match 'password' -and (Get-WinrmHint 'The WinRM client cannot process the request ... TrustedHosts') -match 'TrustedHosts' -and (Get-WinrmHint 'xyz') -eq '' }
Check 'fleet: agent beacon answers discovery (UDP round trip, group filter, save)' {
    $port = 47000 + (Get-Random -Maximum 900)
    $ad = Join-Path $tmpDir 'agent'; New-Item -ItemType Directory -Path $ad -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $ad 'agent.json'), '{"Group":"lab","AllowFrom":"LocalSubnet"}')
    $env:ITB_AGENT_PORT = "$port"; $env:ITB_AGENT_DIR = $ad; $env:ITB_AGENT_MAX = '90'
    $exe = (Get-Process -Id $PID).Path
    $sp = @{ FilePath = $exe; ArgumentList = @('-NoProfile', '-Command', ". '$lib'; [void](Invoke-ItbAgentMain)"); PassThru = $true; RedirectStandardOutput = (Join-Path $tmpDir 'agent.out'); RedirectStandardError = (Join-Path $tmpDir 'agent.err') }
    if ($isWin) { $sp.WindowStyle = 'Hidden' }
    $proc = Start-Process @sp
    try {
        $hit = @(); $t0 = Get-Date
        while (-not $hit.Count -and ((Get-Date) - $t0).TotalSeconds -lt 60) { $hit = @(Find-ItbPcs -Group 'lab' -Port $port -NoBroadcast -Extra @('127.0.0.1') -Seconds 1 -NoSave) }
        $other = @(Find-ItbPcs -Group 'other' -Port $port -NoBroadcast -Extra @('127.0.0.1') -Seconds 1 -NoSave)
        $none = @(Find-ItbPcs -Group '' -Port $port -NoBroadcast -Extra @('127.0.0.1') -Seconds 1 -NoSave)
        $saved = @(Find-ItbPcs -Group 'lab' -Port $port -NoBroadcast -Extra @('127.0.0.1') -Seconds 1)
        $inFleet = @(Get-FleetPcs).Count
        Remove-FleetPc -Names @($saved | ForEach-Object { $_.Name })
        $ok = $hit.Count -eq 1 -and $hit[0].Version -eq $SCRIPT_VERSION -and $hit[0].Group -eq 'lab' -and $hit[0].Name -eq [Environment]::MachineName -and $other.Count -eq 0 -and $none.Count -eq 0 -and $saved.Count -eq 1 -and $inFleet -eq 1
        if (-not $ok) {
            $o = ''; foreach ($f in 'agent.out', 'agent.err') { $fp = Join-Path $tmpDir $f; if (Test-Path $fp) { $o += " $f=" + ((Get-Content -Raw $fp) -replace '\s+', ' ') } }
            $lg = Join-Path $ad 'agent.log'; if (Test-Path $lg) { $o += ' log=' + ((Get-Content -Raw $lg) -replace '\s+', ' ') }
            throw ("hit={0} other={1} none={2} saved={3} fleet={4} exited={5}{6}" -f $hit.Count, $other.Count, $none.Count, $saved.Count, $inFleet, $proc.HasExited, $o)
        }
        $ok
    } finally {
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        Remove-Item Env:ITB_AGENT_PORT, Env:ITB_AGENT_DIR, Env:ITB_AGENT_MAX -ErrorAction SilentlyContinue
    }
}
Check 'fleet: agent needs Administrator / ps1 file' { if ($isWin) { $true } else { $r = $false; try { [void](Enable-ItbAgent) } catch { $r = ("$($_.Exception.Message)" -match 'Administrator') }; $r } }
Check 'fleet: Web UI operations and AI actions exist' {
    UI-BuildOps
    $ops = @('fleet.list', 'fleet.discover', 'fleet.add', 'fleet.forget', 'fleet.test', 'agent.enable', 'agent.disable', 'remote.deploy', 'role.set', 'fleet.wol', 'fleet.wake', 'fleet.power', 'fleet.send', 'fleet.update', 'fleet.get', 'fleet.inventory', 'fleet.agents', 'fleet.interval', 'cred.save', 'cred.delete', 'rfs.list', 'rfs.read', 'rfs.act', 'rfs.get', 'local.list') | Where-Object { -not $script:UI_Ops.ContainsKey($_) }
    AI-BuildActions
    $ai = @('discover_pcs', 'agent_mode', 'deploy_apps', 'remote_power', 'orchestrator_mode', 'pcs_to_wol', 'send_files', 'list_credentials', 'remote_files', 'remote_inventory', 'remote_update', 'remote_check_interval') | Where-Object { -not $script:AI_Actions.Contains($_) }
    @($ops).Count -eq 0 -and @($ai).Count -eq 0 -and ($text -match "id: 'remote'") -and ($text -match 'PAGES\.remote') -and $text.Contains('Show-FleetMenu')
}

Check 'remote box: Orchestrator and Agent are mutually exclusive' {
    $rf = Get-ItbRoleFile; $bak = $null; if (Test-Path -LiteralPath $rf) { $bak = [IO.File]::ReadAllText($rf) }
    $ad = Join-Path ([IO.Path]::GetTempPath()) ('itb_role_' + [Guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $ad | Out-Null
    $env:ITB_AGENT_DIR = $ad
    try {
        $r1 = (Set-ItbOrchestrator $true) -eq $null -and (Get-ItbRole) -eq 'Orchestrator'
        $r2 = $false; try { [void](Enable-ItbAgent) } catch { $r2 = ("$($_.Exception.Message)" -match 'Orchestrator') }
        $r3 = (Set-ItbOrchestrator $false) -eq $null -and (Get-ItbRole) -eq 'None'
        [IO.File]::WriteAllText((Join-Path $ad 'agent.json'), '{"Enabled":"2026-01-01 00:00:00","Group":"","AllowFrom":"LocalSubnet"}')
        $r4 = (Get-ItbRole) -eq 'Agent' -and ("$(Set-ItbOrchestrator $true)" -match 'Agent') -and (Get-ItbRole) -eq 'Agent'
        $r5 = $false; try { Assert-ItbOrchestrator } catch { $r5 = ("$($_.Exception.Message)" -match 'Agent') }
        $r1 -and $r2 -and $r3 -and $r4 -and $r5
    } finally {
        Remove-Item Env:ITB_AGENT_DIR -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $ad -Recurse -Force -ErrorAction SilentlyContinue
        if ($null -ne $bak) { [IO.File]::WriteAllText($rf, $bak) } else { Remove-Item -LiteralPath $rf -Force -ErrorAction SilentlyContinue }
    }
}
Check 'remote box: power arguments and delays' {
    $a = Get-FleetPowerArgs -Action Restart -DelaySec 90 -Message 'Maintenance now'
    $b = Get-FleetPowerArgs -Action Shutdown -Force
    $c = Get-FleetPowerArgs -Action Cancel
    ($a -join '|') -eq '/r|/t|90|/c|Maintenance now' -and ($b -join '|') -eq '/s|/t|0|/f' -and ($c -join '|') -eq '/a' -and
    (ConvertTo-DelaySeconds '30m') -eq 1800 -and (ConvertTo-DelaySeconds '2h') -eq 7200 -and (ConvertTo-DelaySeconds '45') -eq 45 -and (ConvertTo-DelaySeconds 'abc') -eq -1 -and (ConvertTo-DelaySeconds '31d') -eq -1 -and
    ((ConvertTo-DelaySeconds '22:30') -gt 0) -and ((ConvertTo-DelaySeconds '22:30') -le 86400)
}
Check 'remote box: Invoke-FleetPower / scripts go through the WinRM job (mocked)' {
    $script:cap = $null
    function Invoke-FleetJob { param($Computers, $Sb, $Arg, $Activity, $Label, $Credential) $script:cap = @{ Pcs = @($Computers); Arg = @($Arg); Label = $Label }; return @([pscustomobject]@{ Computer = 'PC1'; Name = $Label; ID = ''; Code = 0; Detail = 'ok' }) }
    $rows = @(Invoke-FleetPower -Computers @('PC1', 'PC2') -Action Restart -DelaySec 1800 -Message 'x')
    $ok1 = $rows.Count -eq 1 -and $script:cap.Pcs.Count -eq 2 -and (@($script:cap.Arg[0]) -join '|') -eq '/r|/t|1800|/c|x' -and $script:cap.Arg[1] -eq 'Restart' -and $script:cap.Label -match 'Scheduled restart'
    $rows2 = @(Invoke-RemoteScripts -Computers @('PC1') -Scripts @(@{ Name = 'hello'; Engine = 'Any'; Source = 'Embedded'; Code = 'Write-Output 1'; Params = '-A 1' }))
    $it = @($script:cap.Arg[0])[0]
    $ok2 = $rows2.Count -eq 1 -and $it.Name -eq 'hello' -and $it.Engine -eq '5.1' -and $it.Code -eq 'Write-Output 1' -and @($it.Args).Count -eq 2
    $ok1 -and $ok2
}
Check 'remote box: beacon carries MAC / broadcast, WoL import and wake' {
    $nic = & $script:ItbNicSb; $info = Get-ItbBeaconInfo
    $okNic = ($info.Contains('Mac') -and $info.Contains('Bcast')) -and ((-not $nic.Mac) -or ($nic.Mac -match '^([0-9A-F]{2}:){5}[0-9A-F]{2}$'))
    $ff = Get-FleetFile; $bak = $null; if (Test-Path -LiteralPath $ff) { $bak = [IO.File]::ReadAllText($ff) }
    $oldW = $script:WolDevices; $script:WolDevices = @()
    function Save-WolToScript { return $true }
    function Send-WolPacket { param($Mac, $Broadcast, $Port, $Repeat) $script:wk = "$Mac|$Broadcast"; return @{ Sent = 2; Routes = 1 } }
    try {
        Save-FleetPcs @([pscustomobject]@{ Name = 'RBPC1'; Target = 'RBPC1'; Ip = '10.9.9.5'; Version = '4.18.0'; OS = ''; WinRM = $true; Group = ''; LastSeen = ''; Manual = $false; Mac = 'aa-bb-cc-dd-ee-01'; Bcast = '10.9.9.255' })
        $pc = @(Get-FleetPcs)[0]
        $e = Add-FleetPcToWol -Name 'RBPC1'
        $w = Get-WolDevice 'RBPC1'
        $wk = @(Invoke-FleetWake -Names @('RBPC1', 'NOPE'))
        $okW = ($null -eq $e) -and $w -and $w.MAC -eq 'AA:BB:CC:DD:EE:01' -and $pc.Mac -eq 'AA:BB:CC:DD:EE:01' -and $pc.Bcast -eq '10.9.9.255'
        $okK = $wk.Count -eq 2 -and $wk[0].Sent -eq 2 -and $script:wk -eq 'AA:BB:CC:DD:EE:01|10.9.9.255' -and $wk[1].Sent -eq 0
        if (-not ($okNic -and $okW -and $okK)) { throw ("nic={0} w={1} k={2} e={3} mac={4} wk={5}" -f $okNic, $okW, $okK, $e, $pc.Mac, ($wk | ConvertTo-Json -Compress)) }
        $true
    } finally {
        $script:WolDevices = $oldW
        if ($null -ne $bak) { [IO.File]::WriteAllText($ff, $bak) } else { Remove-Item -LiteralPath $ff -Force -ErrorAction SilentlyContinue }
    }
}

Check 'remote box: Wake on LAN and Remote Box share one list (add / edit / delete both ways)' {
    $ff = Get-FleetFile; $lf = Get-FleetWolLinkFile
    $bak = $null; if (Test-Path -LiteralPath $ff) { $bak = [IO.File]::ReadAllText($ff) }; $bakL = $null; if (Test-Path -LiteralPath $lf) { $bakL = [IO.File]::ReadAllText($lf) }
    $oldW = $script:WolDevices; $oldP = $script:WolPacks; $script:WolDevices = @(); $script:WolPacks = @()
    Remove-Item -LiteralPath $ff, $lf -Force -ErrorAction SilentlyContinue
    function Save-WolToScript { Sync-FleetWol; return $true }
    function Get-ItbRole { return 'Orchestrator' }
    $mk = { param($n, $mac, $ip) [pscustomobject]@{ Name = $n; Target = $n; Ip = $ip; Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = $mac; Bcast = '' } }
    try {
        # WoL -> Remote Box
        $e = Add-WolDevice -Name 'WOLPC1' -Mac 'AA:BB:CC:00:00:01' -IP '10.1.1.11'; [void](Save-WolToScript)
        $a1 = @(Get-FleetPcs | Where-Object { $_.Name -eq 'WOLPC1' }).Count -eq 1 -and (@(Get-FleetPcs | Where-Object { $_.Name -eq 'WOLPC1' })[0].Mac -eq 'AA:BB:CC:00:00:01')
        # Remote Box (with MAC) -> WoL, PC without MAC stays only in Remote Box
        Save-FleetPcs (@(Get-FleetPcs) + @(& $mk 'RBPC9' 'aa-bb-cc-00-00-09' '10.1.1.19') + @(& $mk 'NOMAC' '' '10.1.1.20'))
        $a2 = [bool](Get-WolDevice 'RBPC9') -and -not (Get-WolDevice 'NOMAC') -and [bool](@(Get-FleetPcs | Where-Object { $_.Name -eq 'NOMAC' }))
        # delete in Remote Box -> gone from WoL
        Remove-FleetPc -Names @('RBPC9')
        $a3 = -not (Get-WolDevice 'RBPC9') -and -not (@(Get-FleetPcs | Where-Object { $_.Name -eq 'RBPC9' }))
        # delete in WoL -> gone from Remote Box
        $script:WolDevices = @($script:WolDevices | Where-Object { $_.Name -ne 'WOLPC1' }); [void](Save-WolToScript)
        $a4 = -not (@(Get-FleetPcs | Where-Object { $_.Name -eq 'WOLPC1' })) -and [bool](@(Get-FleetPcs | Where-Object { $_.Name -eq 'NOMAC' }))
        if (-not ($a1 -and $a2 -and $a3 -and $a4)) { throw "a1=$a1 a2=$a2 a3=$a3 a4=$a4" }
        $true
    } finally {
        $script:WolDevices = $oldW; $script:WolPacks = $oldP
        if ($null -ne $bak) { [IO.File]::WriteAllText($ff, $bak) } else { Remove-Item -LiteralPath $ff -Force -ErrorAction SilentlyContinue }
        if ($null -ne $bakL) { [IO.File]::WriteAllText($lf, $bakL) } else { Remove-Item -LiteralPath $lf -Force -ErrorAction SilentlyContinue }
    }
}

Check 'remote box: installed apps check (catalog vs remote PCs, job mocked)' {
    $oldA = $script:AppsConfig
    $script:AppsConfig = @(@{ Name = 'AppOne'; ID = 'Vendor.One'; Type = 'Winget'; Category = 'Tools'; UninstallMatch = '' }, @{ Name = 'AppTwo'; ID = 'Vendor.Two'; Type = 'Exe'; Category = 'Tools'; UninstallMatch = '' })
    function Initialize-FleetClient { param($Targets) }
    function Invoke-FleetJob { param($Computers, $Sb, $Arg, $Activity, $Label, $Credential)
        $script:invArg = @($Arg[0])
        @(foreach ($c in $Computers) {
            if ($c -eq 'BADPC') { [pscustomobject]@{ Computer = $c; Name = $Label; ID = ''; Code = $null; Detail = 'Access is denied' } }
            else { [pscustomobject]@{ Computer = $c; Name = 'AppOne'; ID = 'Vendor.One'; Code = 0; Detail = '1.2.3 registry' }; [pscustomobject]@{ Computer = $c; Name = 'AppTwo'; ID = 'Vendor.Two'; Code = 1; Detail = 'not installed' } }
        })
    }
    try {
        $rows = @(Invoke-FleetInventory -Computers @('PCA', 'BADPC'))
        $a = @($rows | Where-Object { $_.Computer -eq 'PCA' })
        $bad = @($rows | Where-Object { $_.Computer -eq 'BADPC' })
        $okSb = $script:RemoteInventorySb -is [scriptblock]
        $okSb -and $script:invArg.Count -eq 2 -and $script:invArg[0].Name -eq 'AppOne' -and $a.Count -eq 2 -and $a[0].Installed -eq 'Yes' -and $a[0].Version -eq '1.2.3 registry' -and $a[0].Category -eq 'Tools' -and $a[1].Installed -eq 'No' -and $bad.Count -eq 1 -and $bad[0].Installed -eq '?' -and $bad[0].Detail -match 'denied'
    } finally { $script:AppsConfig = $oldA }
}

Check 'remote box: agent presence probe (unicast, only the PCs asked for)' {
    $ff = Get-FleetFile; $bak = $null; if (Test-Path -LiteralPath $ff) { $bak = [IO.File]::ReadAllText($ff) }
    function Sync-FleetWol { }
    function Find-ItbPcs { param($Group, $Seconds, $Port, $Extra, [switch]$NoBroadcast, [switch]$NoSave) $script:probe = @($Extra) -join ','; if ($NoBroadcast -and (@($Extra) -contains '10.2.2.2')) { return @([pscustomobject]@{ Name = 'AGENTPC' }) } else { return @() } }
    try {
        Save-FleetPcs @(
            [pscustomobject]@{ Name = 'AGENTPC'; Target = 'AGENTPC'; Ip = '10.2.2.2'; Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = ''; Bcast = '' },
            [pscustomobject]@{ Name = 'WOLONLY'; Target = 'WOLONLY'; Ip = '10.2.2.3'; Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = ''; Bcast = '' },
            [pscustomobject]@{ Name = 'KNOWN'; Target = 'KNOWN'; Ip = '10.2.2.4'; Version = '4.23.1'; OS = ''; WinRM = $true; Group = ''; LastSeen = ''; Manual = $false; Mac = ''; Bcast = '' })
        $up = @(Test-FleetAgents -Seconds 1)
        $p1 = $script:probe
        $up2 = @(Test-FleetAgents -OnlyNoAgent -Seconds 1)
        $p2 = $script:probe
        $up3 = @(Test-FleetAgents -Names @('KNOWN') -Seconds 1)
        $up.Count -eq 1 -and $up[0] -eq 'AGENTPC' -and $p1 -eq '10.2.2.2,10.2.2.3,10.2.2.4' -and $p2 -eq '10.2.2.2,10.2.2.3' -and $up3.Count -eq 0 -and $script:probe -eq '10.2.2.4'
    } finally { if ($null -ne $bak) { [IO.File]::WriteAllText($ff, $bak) } else { Remove-Item -LiteralPath $ff -Force -ErrorAction SilentlyContinue } }
}

Check 'remote box: agent check interval (default 10 s, 3-600 accepted, saved)' {
    $f = Join-Path (Get-ItbSubDir 'fleet') 'settings.json'; $bak = $null; if (Test-Path -LiteralPath $f) { $bak = [IO.File]::ReadAllText($f) }
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    try {
        $d = Get-FleetCheckSec
        $e1 = Set-FleetCheckSec 5; $v5 = Get-FleetCheckSec
        $e2 = Set-FleetCheckSec '20'; $v20 = Get-FleetCheckSec
        $e3 = Set-FleetCheckSec 45; $v45 = Get-FleetCheckSec
        $bad = @((Set-FleetCheckSec 2), (Set-FleetCheckSec 601), (Set-FleetCheckSec 'x'), (Set-FleetCheckSec '')); $vk = Get-FleetCheckSec
        $d -eq 10 -and -not $e1 -and $v5 -eq 5 -and -not $e2 -and $v20 -eq 20 -and -not $e3 -and $v45 -eq 45 -and @($bad | Where-Object { $_ }).Count -eq 4 -and $vk -eq 45
    } finally { if ($null -ne $bak) { [IO.File]::WriteAllText($f, $bak) } else { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
}

Check 'remote box: get files from several PCs (chunks, per-PC sub folders, missing path reported)' {
    $rem = Join-Path ([IO.Path]::GetTempPath()) ('itb_r_' + [Guid]::NewGuid().ToString('N')); $loc = Join-Path ([IO.Path]::GetTempPath()) ('itb_l_' + [Guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path (Join-Path $rem 'sub') -Force)
    $rnd = New-Object byte[] (1048576 + 33); (New-Object Random 3).NextBytes($rnd)
    [IO.File]::WriteAllBytes((Join-Path $rem 'big.bin'), $rnd); [IO.File]::WriteAllText((Join-Path $rem 'sub\a.txt'), 'hello')
    function Test-FleetDestPath { param($p) return $true }
    function Initialize-FleetClient { param($Targets) }
    function New-PSSession { param($ComputerName, $ErrorAction, $Credential) if ($ComputerName -eq 'BAD') { throw 'Access is denied' }; return "s-$ComputerName" }
    function Invoke-Command { param($Session, $ScriptBlock, $ArgumentList, $ErrorAction) $ia = @($ArgumentList); & $ScriptBlock @ia }
    function Remove-PSSession { param($Session, $ErrorAction) }
    function Show-Progress { param($Activity, $Status, $Percent, $Id) }
    try {
        $rows = @(Receive-FleetFiles -Computers @('PCA', 'PCB', 'BAD') -RemotePaths @($rem, (Join-Path $rem 'nope.txt')) -LocalDir $loc)
        $dn = Split-Path $rem -Leaf
        $okA = (Get-FileHash (Join-Path $rem 'big.bin')).Hash -eq (Get-FileHash (Join-Path $loc "PCA\$dn\big.bin")).Hash
        $okB = [IO.File]::ReadAllText((Join-Path $loc "PCB\$dn\sub\a.txt")) -eq 'hello'
        $a = @($rows | Where-Object { $_.Computer -eq 'PCA' })[0]; $bad = @($rows | Where-Object { $_.Computer -eq 'BAD' })[0]
        $okA -and $okB -and $rows.Count -eq 3 -and $a.Code -eq 0 -and $a.Detail -match 'nope.txt' -and $null -eq $bad.Code -and $bad.Detail -match 'denied'
    } finally { Remove-Item -LiteralPath $rem, $loc -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'agent start screen: [O] turns agent mode off and does not switch it on again' {
    $script:on = $false; $script:en = 0; $script:dis = @(); $script:ans = New-Object System.Collections.Queue; foreach ($q in 'O', 'YES', 'Y') { $script:ans.Enqueue($q) }
    function Show-Header { }; function Show-PageTitle { param($t) }; function Show-Message { param($m, $k) }; function Wait-KeyPress { }; function Start-Sleep { param($Seconds) }
    function Read-Host { param($Prompt) if ($script:ans.Count -gt 0) { return $script:ans.Dequeue() } else { return 'Q' } }
    function Get-ItbAgentConfig { return [pscustomobject]@{ Group = ''; AllowFrom = 'LocalSubnet' } }
    function Get-CimInstance { param($ClassName, $ErrorAction) return [pscustomobject]@{ PartOfDomain = $true } }
    function Get-ItbAgentStatus { return [pscustomobject]@{ Task = $(if ($script:on) { 'Running' } else { 'Not installed' }); Running = $script:on; WinRM = $script:on; Firewall = $script:on; Script = $script:on; Listening = $script:on; Group = ''; AllowFrom = 'LocalSubnet'; Admin = $true; Version = '' } }
    function Enable-ItbAgent { param($Group, $AllowFrom, [switch]$Workgroup) $script:on = $true; $script:en++ }
    function Disable-ItbAgent { param([switch]$DisableRemoting) $script:on = $false; $script:dis += "rm=$([bool]$DisableRemoting)" }
    $r = Show-ItbAgentMode
    $r -eq 'menu' -and $script:en -eq 1 -and $script:on -eq $false -and ($script:dis -join ',') -eq 'rm=True'
}

Check 'netagent module: built, ASCII, parses, checksum built into the script' {
    if (-not $modText) { throw 'modules/ITToolBox.NetAgent.ps1 not found' }
    $t = $null; $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($modPath, [ref]$t, [ref]$e)
    $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($modPath))).Replace('-', '')
    $main = [System.IO.File]::ReadAllText($path)
    (@($e).Count -eq 0) -and (@([IO.File]::ReadAllBytes($modPath) | Where-Object { $_ -gt 127 }).Count -eq 0) -and $main.Contains("`$script:NA_ModuleSha256 = '$sha'") -and
    ($main -notmatch '(?m)^function NA-Dispatch\b') -and ($modText -match '(?m)^function NA-Dispatch\b') -and $main.Contains('/$Tag/modules/') -and $main.Contains('$script:NA_ModuleHashes = [ordered]@{ ''v')
}
Check 'netagent module: on-demand loader (local copy, cache, mocked download, bad checksum refused)' {
    $exe = (Get-Process -Id $PID).Path
    $d = Join-Path $tmpDir 'naload'; New-Item -ItemType Directory -Path $d -Force | Out-Null
    $child = Join-Path $d 'child.ps1'
    $body = @'
param($Lib, $Mod, $Mode, $Root)
$ErrorActionPreference = 'Continue'
. $Lib
function Get-ItbRoot { return $Root }
function Show-Message { param($m, $t) }
$ScriptPath = Join-Path $Root 'ITToolBox.ps1'
if ($Mode -eq 'local') { New-Item -ItemType Directory -Path (Join-Path $Root 'modules') -Force | Out-Null; Copy-Item $Mod (Join-Path $Root 'modules\ITToolBox.NetAgent.ps1') }
$script:IwrSrc = $(if ($Mode -eq 'bad') { $b = Join-Path $Root 'bad.ps1'; [IO.File]::WriteAllText($b, ([IO.File]::ReadAllText($Mod) + "`n# tampered`n")); $b } else { $Mod })
function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction) $script:IwrUri = $Uri; Copy-Item -LiteralPath $script:IwrSrc -Destination $OutFile }
function Probe { return [bool](Get-Command NA-WebCatalog -CommandType Function -ErrorAction SilentlyContinue) }
$ok = Use-NetAgent -Quiet
$cache = Get-NetAgentModuleCache
"RESULT=" + (@($ok, (Probe), [bool]$script:IwrUri, (Test-Path -LiteralPath $cache), ($script:IwrUri -like "*/v$SCRIPT_VERSION/modules/ITToolBox.NetAgent.ps1"), ($script:NA_LoadError -match 'integrity')) -join ',')
'@
    [IO.File]::WriteAllText($child, $body)
    $r = @{}
    foreach ($m in 'local', 'download', 'bad') {
        $root = Join-Path $d $m; New-Item -ItemType Directory -Path $root -Force | Out-Null
        $o = & $exe -NoProfile -NonInteractive -File $child -Lib $lib -Mod $modPath -Mode $m -Root $root 2>&1 | Out-String
        $r[$m] = [regex]::Match($o, 'RESULT=(\S+)').Groups[1].Value
    }
    # ok, functions in script scope, download used, cache written, tag URL, integrity error
    if ($r.local -ne 'True,True,False,False,False,False') { throw "local: $($r.local)" }
    if ($r.download -ne 'True,True,True,True,True,False') { throw "download: $($r.download)" }
    if ($r.bad -ne 'False,False,True,False,True,True') { throw "bad checksum: $($r.bad)" }
    $true
}
Check 'netagent module versions: last 3 tags, newer tag with published checksum, fallback, API, preference' {
    $exe = (Get-Process -Id $PID).Path
    $d = Join-Path $tmpDir 'naver'; New-Item -ItemType Directory -Path $d -Force | Out-Null
    $child = Join-Path $d 'child.ps1'
    $body = @'
param($Lib, $Mod, $Mode, $Root)
$ErrorActionPreference = 'Continue'
. $Lib
function Get-ItbRoot { return $Root }
function Show-Message { param($m, $t) }
function NA-SaveState { }
$ScriptPath = Join-Path $Root 'ITToolBox.ps1'
$script:Src = $Mod; $script:Fail99 = $false
if ($Mode -eq 'api') { $script:Src = Join-Path $Root 'api.ps1'; [IO.File]::WriteAllText($script:Src, ([IO.File]::ReadAllText($Mod) -replace '(?m)^\$script:NA_ModuleApi = 1', '$script:NA_ModuleApi = 99')) }
$script:PubSha = Get-NetAgentModuleSha $script:Src
if ($Mode -eq 'unknownbad') { $script:PubSha = ('0' * 64) }
if ($Mode -eq 'fallback') { $script:Fail99 = $true }
function Invoke-RestMethod { param($Uri, $Headers, $TimeoutSec, $ErrorAction) return @('v4.33.2', "v$SCRIPT_VERSION", 'v9.9.9', 'v4.99.0', 'junk', 'v4.34.0') | ForEach-Object { [pscustomobject]@{ name = $_ } } }
function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction)
    if ($script:Fail99 -and $Uri -like '*/v9.9.9/*') { throw '404 Not Found' }
    if ($script:Fail99 -and $Uri -like '*/v4.99.0/*') { throw '404 Not Found' }
    if ($Uri -like '*.sha256') { [IO.File]::WriteAllText($OutFile, "$($script:PubSha)  ITToolBox.NetAgent.ps1`n") } else { Copy-Item -LiteralPath $script:Src -Destination $OutFile } }
$r = ''
switch ($Mode) {
    'tags' { $t = @(Get-NetAgentTags -Max 3 -Refresh); $r = (($t | ForEach-Object { $_.Tag + ':' + [int]$_.Latest + [int]$_.Known + [int]$_.Own }) -join ',') }
    'unknown' { $ok = Use-NetAgent -Quiet -Version 'v9.9.9'; $r = "$ok,$($script:NA_ModuleTag),$($script:NA_ModuleTrust)" }
    'unknownbad' { $ok = Use-NetAgent -Quiet -Version 'v9.9.9'; $r = "$ok,$([bool]($script:NA_LoadError -match 'integrity'))" }
    'fallback' { $ok = Use-NetAgent -Quiet -Refresh; $r = "$ok,$($script:NA_ModuleTag),$(Get-NetAgentLastTag)" }
    'api' { $ok = Use-NetAgent -Quiet -Version 'v9.9.9'; $r = "$ok,$([bool]($script:NA_LoadError -match 'API 99'))" }
    'pref' { NA-LoadState; $script:NA_State.Config.ModuleVersion = 'v9.9.9'; $ok = Use-NetAgent -Quiet; $r = "$ok,$($script:NA_ModuleTag)" }
}
"RESULT=$r"
'@
    [IO.File]::WriteAllText($child, $body)
    $v = "v$([regex]::Match($text, '\$SCRIPT_VERSION\s*=\s*"([\d.]+)"').Groups[1].Value)"
    $exp = [ordered]@{
        tags = $(if ([version]$v.Substring(1) -lt [version]'4.99.0') { "v9.9.9:100,v4.99.0:000,$($v):011" } else { "v9.9.9:100,$($v):011,v4.99.0:000" })
        unknown = 'True,v9.9.9,checksum published with the tag'
        unknownbad = 'False,True'
        fallback = "True,$v,$v"
        api = 'False,True'
        pref = 'True,v9.9.9'
    }
    foreach ($m in @($exp.Keys)) {
        $root = Join-Path $d $m; New-Item -ItemType Directory -Path $root -Force | Out-Null
        $o = & $exe -NoProfile -NonInteractive -File $child -Lib $lib -Mod $modPath -Mode $m -Root $root 2>&1 | Out-String
        $got = [regex]::Match($o, 'RESULT=(.*)').Groups[1].Value.Trim()
        if ($null -ne $exp[$m] -and $got -ne $exp[$m]) { throw "$($m): got '$got', expected '$($exp[$m])'" }
    }
    $true
}
Check 'netagent wifi panel: connected AP, same-SSID BSSIDs, security level' {
    $mk = { param($b, $ap, $band, $ch, $pct, $conn, $ssid) [ordered]@{ is_connected = $conn; ssid = $ssid; bssid = $b; ap = $ap; band = $band; channel = $ch; frequency_mhz = 5180; signal_pct = $pct; signal_dbm_approx = [int]($pct / 2 - 100); standard = '802.11ax'; security = 'WPA3-Personal'; vendor = $null; virtual_mac = $null; channel_util = $null; clients = $null } }
    $aps = @((& $mk 'AA:BB:CC:00:00:01' 'AP1' '5 GHz' 36 80 '*' 'Corp'), (& $mk 'AA:BB:CC:00:00:02' 'AP2' '5 GHz' 44 40 '' 'Corp'), (& $mk 'DD:EE:FF:00:00:09' 'AP3' '2.4 GHz' 6 70 '' 'Vecino'))
    $c = [ordered]@{ ssid = 'Corp'; ap_bssid = 'aa:bb:cc:00:00:01'; band = '5 GHz'; channel = 36; frequency_mhz = 5180; signal_pct = 80; signal_dbm_approx = -60; standard = '802.11ax'; authentication = 'WPA3-Personal'; cipher = 'CCMP'; rx_rate_mbps = 866; tx_rate_mbps = 780; profile = 'Corp'; interface = 'Wi-Fi'; adapter_mac = '11:22:33:44:55:66'; ap_vendor = 'Acme'; virtual_mac = $null
        generation = (NA-WifiGen '802.11ax' '5 GHz'); quality = (NA-SigQual 80); ap = 'AP1'; bssids_same_ssid = 2; aps_same_ssid = 2; cochannel_aps = 0 }
    $lines = @(NA-Render ([ordered]@{ connected = $c; access_points = $aps; notes = @() }))
    $txt = ($lines | ForEach-Object { if ($_ -is [string]) { $_ } else { ($_.Segs | ForEach-Object { $_.T }) -join '' } }) -join "`n"
    $open = (NA-SecLevel 'Open' 'None').Color; $w3 = (NA-SecLevel 'WPA3-Personal' 'CCMP').Color; $tk = (NA-SecLevel 'WPA2-Personal' 'TKIP').Color
    $txt -match 'AA:BB:CC:00:00:01' -and $txt -match 'CONNECTED' -and $txt -match 'Wi-Fi 6 \(802.11ax\)' -and $txt -match "SAME SSID 'Corp'" -and $txt -match 'OTHER VISIBLE NETWORKS' -and $txt -match '-40%' -and $txt -match 'Very good \(WPA3\)' -and $open -eq 'Red' -and $w3 -eq 'Green' -and $tk -eq 'Yellow' -and (NA-WifiGen '802.11ax' '6 GHz') -match '6E' -and $text.Contains("NA-Dispatch 'wifi_info' @{}")
}

Check 'netagent without AI: presets, guided prompts, web catalog, no-AI entry' {
    function NA-SaveState { }
    $script:NA_State = NA-NewState; NA-LoadActions
    $b = @(NA-AllPresets).Count
    $n = NA-PresetSave 'Mi ping' 'ping_host' ([ordered]@{ host = '1.1.1.1' })
    $n2 = NA-PresetSave 'Mi ping' 'ping_host' ([ordered]@{ host = '9.9.9.9' })
    $mine = @(NA-AllPresets | Where-Object { $_['name'] -eq 'Mi ping' })
    $ok1 = ($b -ge 5) -and ($mine.Count -eq 1) -and ($mine[0]['args']['host'] -eq '9.9.9.9')
    $bad = $false; try { [void](NA-PresetSave 'x' 'no_existe' @{}) } catch { $bad = $true }
    NA-PresetDelete 'Mi ping'
    $gone = (@(NA-AllPresets | Where-Object { $_['name'] -eq 'Mi ping' }).Count -eq 0)
    $script:tQ = New-Object System.Collections.Queue; foreach ($x in '', '1.1.1.1') { $script:tQ.Enqueue($x) }
    function Read-Host { param($p) return $script:tQ.Dequeue() }
    $av = NA-QuickArgs $script:NA_Actions['ping_host']
    $ok2 = ($av['host'] -eq '1.1.1.1') -and ($script:tQ.Count -eq 0)
    $cat = NA-WebCatalog
    $wf = @($cat.actions | Where-Object { $_.name -eq 'wifi_info' })[0]
    $ok3 = ($cat.actions.Count -ge 30) -and ($wf.group -eq 'Wi-Fi') -and ($cat.presets.Count -ge 5)
    $ok4 = $text.Contains('[switch]$NoAI') -and $text.Contains('Invoke-NetAgent -NoAI') -and $text.Contains("'quick', 'menu'") -and $text.Contains("UI-Op 'netagent.run'") -and $text.Contains("UI-Op 'netagent.preset'") -and $text.Contains('Presets = @(@($na.Presets)')
    $ok1 -and $bad -and $gone -and $ok2 -and $ok3 -and $ok4
}

Check 'ai mode: netagent_run / netagent_list / call_function bridge' {
    function NA-SaveState { }
    $script:NA_State = NA-NewState; NA-LoadActions
    AI-BuildActions
    $d = $script:AI_Actions
    $have = $d.Contains('netagent_list') -and $d.Contains('netagent_run') -and $d.Contains('call_function')
    $l = & $d['netagent_list'].do @{ filter = 'wifi' } $null
    $p1 = & $d['netagent_run'].plan @{ action = 'wifi_info' }
    $p2 = & $d['netagent_run'].plan @{ action = 'ping_host' }
    $p3 = & $d['netagent_run'].plan @{ action = 'nope' }
    $p4 = & $d['netagent_run'].plan @{ preset = 'Ping 8.8.8.8' }
    $ScriptPath = $path
    $c1 = & $d['call_function'].plan @{ function = 'NA-WifiGen'; args = @('scan=true') }
    $c2 = & $d['call_function'].plan @{ function = 'Get-ChildItem' }
    $c3 = & $d['call_function'].plan @{ function = 'x; calc' }
    $have -and ([string]$l -match 'wifi_info') -and $p1.Risk -eq 'safe' -and @($p2.Needs).Count -eq 1 -and $p3.Error -and $p4.Ctx.Args['host'] -eq '8.8.8.8' -and $c1.Ctx.Name -eq 'NA-WifiGen' -and $c1.Ctx.Splat['scan'] -eq $true -and $c2.Error -and $c3.Error -and $d['call_function'].risk -eq 'danger'
}

Check 'netagent i18n: English module texts, Spanish through the es-ES pack' {
    function NA-SaveState { }
    $script:NA_State = NA-NewState; NA-LoadActions
    $oldActive = $script:AI_TrActive; $oldLang = $script:AI_Lang
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_na_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path (Join-Path $tmp 'packs'))
    foreach ($pn in 'es-ES', 'es-ES.netagent') { Copy-Item -LiteralPath (Join-Path (Join-Path (Split-Path -Parent $path) 'i18n') "$pn.json") -Destination (Join-Path (Join-Path $tmp 'packs') (Split-Path -Leaf (AI-PackCache $pn))) }
    function Get-ItbRoot { return $tmp }
    try {
        $d = NA-DescOf $script:NA_Actions['ipconfig_all']
        $en1 = ($d -like "Shows this PC's full IP configuration*") -and (@(NA-BuiltinPresets | Where-Object { $_['name'] -eq 'My public IPs' }).Count -eq 1)
        AI-TrLoad 'es-ES' -LocalOnly; $script:AI_TrActive = $true
        $es1 = (AI-Tr $d) -like 'Muestra la configuracion IP completa*'
        $es2 = (AI-Tr 'Selected interface: Wi-Fi (10.0.0.5). Network actions will use only this interface.') -eq 'Interfaz seleccionada: Wi-Fi (10.0.0.5). Las acciones de red usaran solo esta interfaz.'
        $es3 = ((AI-Tr 'My public IPs') -eq 'Mis IPs publicas') -and ((AI-Tr 'Band') -eq 'Banda') -and ((AI-Tr 'CONNECTED NOW') -eq 'CONECTADO AHORA')
        AI-TrLoad 'en-US'
        $en2 = ((AI-Tr 'My public IPs') -eq 'My public IPs') -and $script:AI_TrExact.Count -eq 0 -and $script:AI_TrTpl.Count -eq 0
        $en1 -and $es1 -and $es2 -and $es3 -and $en2
    } finally { AI-TrLoad $oldLang -LocalOnly; $script:AI_TrActive = $oldActive; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'update channels: stable = newest tag with a Release, development = newer tag without one' {
    $oldTags = $script:NA_TagList
    function Get-NetAgentTags { param($Max, [switch]$Refresh) @(foreach ($t in 'v99.0.2', 'v99.0.1', 'v99.0.0') { [pscustomobject]@{ Tag = $t; Latest = ($t -eq 'v99.0.2'); Known = $false; Own = $false } }) }
    try {
        function Get-ItbReleaseTags { return @('v99.0.1', 'v99.0.0') }
        $a = Get-ItbLatestVersion
        function Get-ItbReleaseTags { return $null }
        $b = Get-ItbLatestVersion
        function Get-ItbReleaseTags { return @('v99.0.2') }
        $c = Get-ItbLatestVersion
        ($a.Tag -eq 'v99.0.1' -and $a.Newer -and $a.DevTag -eq 'v99.0.2' -and $a.DevNewer -and $a.Verified) -and
        ($b.Tag -eq 'v99.0.2' -and -not $b.DevTag -and -not $b.Verified) -and
        ($c.Tag -eq 'v99.0.2' -and -not $c.DevTag)
    } finally { $script:NA_TagList = $oldTags }
}

Check 'every console menu renders, rejects a wrong key and goes back (V / 0 / Q) without errors' {
    $bad = @()
    $menus = @(Get-Command -CommandType Function -Name 'Show-*Menu*' | Where-Object { $_.ScriptBlock.File -eq $lib -and @($_.Parameters.Values | Where-Object { $_.Attributes.Mandatory }).Count -eq 0 } | Where-Object { $_.Name -notmatch 'Fleet|Agent|Orchestrat|^Show-MainMenu$' } | Sort-Object Name)   # these query WinRM/services/network
    foreach ($m in $menus) {
        foreach ($back in 'V', '0', 'Q', 'B') {
            if ($env:ITB_CHECK_VERBOSE) { Write-Host "   menu $($m.Name) [$back]" }
            $script:__calls = 0; $script:__back = $back
            function Read-Host { param($Prompt, [switch]$AsSecureString) $script:__calls++; if ($script:__calls -gt 40) { throw 'menu does not go back' }; if ($script:__calls -eq 1) { return 'zz-wrong' }; return $script:__back }
            function AI-Confirm { param($q) return $false }
            function Start-Sleep { param($Seconds, $Milliseconds) }
            function Wait-KeyPress { }
            try { $o = (& $m.Name *>&1 | Out-String); if (-not $o.Trim()) { $bad += "$($m.Name): no output" } }
            catch { if ($_.FullyQualifiedErrorId -notmatch 'ParameterArgumentValidationError|ParameterBinding' -and "$($_.Exception.Message)" -notmatch 'cannot be run|requires|not supported|administrator|Orchestrator|does not go back|empty string|null or empty') { $bad += "$($m.Name)/$back : $($_.Exception.Message.Split([char]10)[0])" } }
            Remove-Item function:Read-Host, function:AI-Confirm, function:Start-Sleep, function:Wait-KeyPress -ErrorAction SilentlyContinue
            if ($script:__calls -lt 41 -and $script:__calls -ge 1) { break }
        }
    }
    if ($bad.Count) { throw (($bad | Select-Object -First 6) -join ' ; ') }
    $menus.Count -gt 20
}

Check 'netagent module self-test (parsers, regexes, English commands)' {
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { return $true }   # it runs powershell.exe: checked on the Windows test VM
    $o = (NA-SelfTest *>&1 | Out-String)
    if (($o -match '\[FAIL\]') -or ($o -notmatch 'Self-test: ALL OK')) { throw (($o -split "`n" | Where-Object { $_ -match 'FAIL|Self-test' }) -join ' / ') }
    $true
}

Check 'vocab: the source understands English only; Spanish words come from the pack' {
    $oldActive = $script:AI_TrActive; $oldLang = $script:AI_Lang
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_vc_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path (Join-Path $tmp 'packs'))
    foreach ($pn in 'es-ES', 'es-ES.netagent') { Copy-Item -LiteralPath (Join-Path (Join-Path (Split-Path -Parent $path) 'i18n') "$pn.json") -Destination (Join-Path (Join-Path $tmp 'packs') (Split-Path -Leaf "$pn-$($script:SCRIPT_VERSION).json")) }
    function Get-ItbRoot { return $tmp }
    try {
        AI-TrLoad 'en-US'
        $en = (AI-IsYes 'y') -and -not (AI-IsYes 'si') -and (AI-IsNone 'none') -and -not (AI-IsNone 'ninguno') -and ((AI-NormYes 'Go? (y/N)' 'si') -eq 'si') -and ('close the program' -match (NA-Re 'Exit')) -and -not ('cierra el programa' -match (NA-Re 'Exit'))
        $selEn = @(AI-SelectTools 'descarga algo')
        AI-TrLoad 'es-ES' -LocalOnly
        $es = (AI-IsYes 'si') -and (AI-IsNone 'ninguno') -and ((AI-NormYes 'Go? (y/N)' 'si') -eq 'y') -and ((AI-NormYes 'Name?' 'si') -eq 'si') -and ('cierra el programa' -match (NA-Re 'Exit')) -and ('close the program' -match (NA-Re 'Exit'))
        $selEs = @(AI-SelectTools 'descarga algo')
        $tools = $selEs.Count -gt $selEn.Count
        AI-TrLoad 'en-US'
        $en -and $es -and $tools
    } finally { AI-TrLoad $oldLang -LocalOnly; $script:AI_TrActive = $oldActive; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'language packs: pinned checksum, local copy, verified download, English loads nothing' {
    $repoPack = Join-Path (Join-Path (Split-Path -Parent $path) 'i18n') 'es-ES.json'
    $pinned = ([string]$script:I18N_PackSha['es-ES']) -eq (AI-PackSha $repoPack)
    $pj = [IO.File]::ReadAllText($repoPack) | ConvertFrom-Json
    $shape = ($pj.language -eq 'es-ES') -and @($pj.text).Count -gt 1900 -and @($pj.web).Count -gt 700 -and (@($pj.text)[0].Count -eq 2)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_pk_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $tmp)
    $oldPath = $ScriptPath
    try {
        function Get-ItbRoot { return $tmp }
        $ScriptPath = Join-Path $tmp 'ITToolBox.ps1'
        $script:AI_PackFail = @{}
        $none = ((AI-PackPath -Lang 'es-ES' -LocalOnly) -eq '') -and ((AI-PackPath -Lang 'en-US') -eq '') -and -not (AI-PackHas 'en-US')
        $script:PK_Uri = ''; $script:PK_Src = $repoPack
        function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction) $script:PK_Uri = [string]$Uri; Copy-Item -LiteralPath $script:PK_Src -Destination $OutFile -Force }
        $got = AI-PackPath -Lang 'es-ES'
        $dl = $got -and (Test-Path -LiteralPath $got) -and ($script:PK_Uri -eq "https://raw.githubusercontent.com/dasehe/ittoolbox/v$SCRIPT_VERSION/i18n/es-ES.json")
        $script:PK_Uri = ''
        $again = ((AI-PackPath -Lang 'es-ES') -eq $got) -and ($script:PK_Uri -eq '')
        $wj = AI-PackWebJson 'es-ES'
        $web = $wj -and ((ConvertFrom-Json $wj).Count -gt 700)
        # tampered pack: rejected, nothing cached, English
        Remove-Item -LiteralPath $got -Force
        $bad = Join-Path $tmp 'bad.json'; [IO.File]::WriteAllText($bad, ([IO.File]::ReadAllText($repoPack) + ' '))
        $script:PK_Src = $bad; $script:AI_PackFail = @{}
        $rej = ((AI-PackPath -Lang 'es-ES') -eq '') -and -not (Test-Path -LiteralPath $got) -and $script:AI_PackFail.ContainsKey('es-ES')
        $pinned -and $shape -and $none -and $dl -and $again -and $web -and $rej
    } finally { $ScriptPath = $oldPath; $script:AI_PackFail = @{}; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'netagent texts are a separate pack: not in the main pack, only for a non-English program, English + warning when it cannot be had' {
    $dir = Join-Path (Split-Path -Parent $path) 'i18n'
    $main = [IO.File]::ReadAllText((Join-Path $dir 'es-ES.json')) | ConvertFrom-Json
    $mod = [IO.File]::ReadAllText((Join-Path $dir 'es-ES.netagent.json')) | ConvertFrom-Json
    $split = (@($mod.text).Count -gt 300) -and ($null -eq $mod.web) -and -not (@($main.text | Where-Object { $_[0] -eq 'Ping sweep of a network' }).Count) -and (@($mod.text | Where-Object { $_[0] -eq 'Ping sweep of a network' }).Count -eq 1)
    $pinned = ([string]$script:I18N_PackSha['es-ES.netagent']) -eq (AI-PackSha (Join-Path $dir 'es-ES.netagent.json'))
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_nm_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $tmp)
    $oldPath = $ScriptPath; $oldEx = $script:AI_TrExact; $oldTp = $script:AI_TrTpl; $oldAct = $script:AI_TrActive
    try {
        function Get-ItbRoot { return $tmp }
        $ScriptPath = Join-Path $tmp 'x.ps1'
        function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction) throw 'offline' }
        $script:AI_PackFail = @{}; $script:AI_TrExact = @{}; $script:AI_TrTpl = @()
        $eng = -not (AI-TrLoadModule -Name 'netagent' -Lang 'en-US')
        $fail = -not (AI-TrLoadModule -Name 'netagent' -Lang 'es-ES') -and $script:AI_TrExact.Count -eq 0 -and $script:AI_PackFail.ContainsKey('es-ES.netagent')
        $split -and $pinned -and $eng -and $fail
    } finally { $ScriptPath = $oldPath; $script:AI_PackFail = @{}; $script:AI_TrExact = $oldEx; $script:AI_TrTpl = $oldTp; $script:AI_TrActive = $oldAct; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'update ITToolBox: verified download, data sections kept, backup, bad checksum / agent refused' {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_up_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $tmp)
    $oldPath = $ScriptPath; $oldVer = $SCRIPT_VERSION
    try {
        $script:UP_Root = Join-Path $tmp 'data'
        function Get-ItbRoot { return $script:UP_Root }
        $new = [IO.File]::ReadAllText($path)                       # the "published" script (clean)
        $cur = Join-Path $tmp 'ITToolBox.ps1'
        $marker = '# my-own-app-marker-' + [Guid]::NewGuid().ToString('N')
        $old = $new -replace '(?m)^(\$AppsConfig = @\()', ("`$1`n" + $marker)
        [IO.File]::WriteAllText($cur, $old, (New-Object Text.UTF8Encoding($true)))
        $ScriptPath = $cur
        $SCRIPT_VERSION = '0.0.1'
        $script:UP_Src = $path; $script:UP_Bad = $false
        function Invoke-WebRequest { param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction)
            if ("$Uri" -like '*.sha256') { $h = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($script:UP_Src))).Replace('-', ''); if ($script:UP_Bad) { $h = '0' * 64 }; [IO.File]::WriteAllText($OutFile, "$h  ITToolBox.ps1`n") }
            else { Copy-Item -LiteralPath $script:UP_Src -Destination $OutFile -Force } }
        $tag = 'v' + [regex]::Match($new, '(?m)^\$SCRIPT_VERSION\s*=\s*"([\d.]+)"').Groups[1].Value
        $script:UP_Bad = $true
        $bad = $false; try { [void](Update-ItbSelf -Tag $tag -Base 'http://x') } catch { $bad = "$($_.Exception.Message)" -match 'integrity' }
        $untouched = ([IO.File]::ReadAllText($cur)) -ceq $old
        $script:UP_Bad = $false
        $r = Update-ItbSelf -Tag $tag -Base 'http://x'
        $after = [IO.File]::ReadAllText($cur)
        $ok = $r.Updated -and $after.Contains($marker) -and $after.Contains('$SCRIPT_VERSION    = "' + $tag.TrimStart('v') + '"') -and (Test-Path -LiteralPath $r.Backup) -and (([IO.File]::ReadAllText($r.Backup)) -ceq $old) -and -not (Test-Path -LiteralPath "$cur.new")
        $tk = $null; $er = $null; [void][Management.Automation.Language.Parser]::ParseInput($after, [ref]$tk, [ref]$er)
        $merged = Merge-ItbConfig -NewText $new -OldText $old
        $mrg = $merged.Sections -ge 8 -and $merged.Text.Contains($marker)
        $res = $bad -and $untouched -and $ok -and (-not $er -or @($er).Count -eq 0) -and $mrg
        if (-not $res) { throw "bad=$bad untouched=$untouched ok=$ok updated=$($r.Updated) mrg=$mrg sections=$($merged.Sections)" }
        $res
    } finally { $ScriptPath = $oldPath; $SCRIPT_VERSION = $oldVer; Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'language switch: es-ES installs the output hooks, en-US removes them (no hooks in English)' {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_sw_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path (Join-Path $tmp 'packs'))
    Copy-Item -LiteralPath (Join-Path (Join-Path (Split-Path -Parent $path) 'i18n') 'es-ES.json') -Destination (Join-Path (Join-Path $tmp 'packs') (Split-Path -Leaf (AI-PackCache 'es-ES')))
    function Get-ItbRoot { return $tmp }
    $oldState = $script:AI_State; $oldActive = $script:AI_TrActive; $oldLang = $script:AI_Lang
    try {
        $script:AI_State = AI-NewState
        $r1 = AI-SetLanguage 'es' -LocalOnly
        $es = $r1 -and $script:AI_State.Lang -eq 'es-ES' -and $script:AI_TrActive -and (Test-Path 'function:global:Write-Host') -and ((AI-Tr 'Cancelled by the user') -ne 'Cancelled by the user')
        $r2 = AI-SetLanguage 'English' -LocalOnly
        $en = $r2 -and $script:AI_State.Lang -eq 'en-US' -and -not $script:AI_TrActive -and -not (Test-Path 'function:global:Write-Host') -and -not (Test-Path 'function:global:Read-Host') -and $script:AI_TrExact.Count -eq 0
        $es -and $en
    } finally {
        if (Test-Path 'function:global:Write-Host') { Remove-Item 'function:Write-Host' -Force -ErrorAction SilentlyContinue }
        if (Test-Path 'function:global:Read-Host') { Remove-Item 'function:Read-Host' -Force -ErrorAction SilentlyContinue }
        $script:AI_State = $oldState; $script:AI_TrActive = $oldActive; $script:AI_Lang = $oldLang
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Check 'netagent advanced: edit, duplicate, delete, reset, titles, export-ready, AI description' {
    function NA-SaveState { }
    $script:NA_State = NA-NewState; NA-LoadActions
    $ti = (NA-TitleOf $script:NA_Actions['wifi_info']) -eq 'Wi-Fi: connected AP, BSSID and signal'
    $sorted = @(NA-SortedActions); $ok0 = $sorted.Count -ge 30 -and ((NA-GroupOf $sorted[0]['name']) -eq 'Local network')
    # new custom action without description: placeholders become parameters; the AI sees what it runs
    $n = NA-ActionSave ([ordered]@{ name = 'mi_ping'; title = 'Mi ping'; description = ''; risk = 'safe'; shell = 'cmd'; command = 'ping -n 2 {host}'; timeout = '30'; params = '' }) ''
    $c = $script:NA_Actions['mi_ping']
    $ok1 = ($n -eq 'mi_ping') -and $c['parameters']['properties'].Contains('host') -and ((NA-DescOf $c) -like 'Runs (cmd): ping -n 2 {host}*') -and ((NA-KindOf 'mi_ping') -eq 'custom')
    # edit a built-in: stored as modified copy, same name; rename refused
    [void](NA-ActionSave ([ordered]@{ name = 'ping_host'; title = 'Ping rapido'; description = 'x'; risk = 'safe'; shell = 'cmd'; command = 'ping -n 1 {host}'; timeout = '20'; params = $null }) 'ping_host')
    $ok2 = ((NA-KindOf 'ping_host') -eq 'modified') -and ((NA-TitleOf $script:NA_Actions['ping_host']) -eq 'Ping rapido') -and ($script:NA_Actions['ping_host']['command'] -eq 'ping -n 1 {host}')
    $ren = $false; try { [void](NA-ActionSave ([ordered]@{ name = 'otro' }) 'ping_host') } catch { $ren = $true }
    NA-ActionReset 'ping_host'
    $ok3 = $ren -and ((NA-KindOf 'ping_host') -eq 'default') -and ($script:NA_Actions['ping_host']['command'] -ne 'ping -n 1 {host}')
    # duplicate a built-in command action, edit the copy, delete it
    NA-ActionDuplicate 'traceroute' 'mi_trace'
    $d = $script:NA_Actions['mi_trace']
    $ok4 = ($d['title'] -eq 'Trace the route to a host (copy)') -and ($d['command'] -eq $script:NA_Actions['traceroute']['command'])
    $dup = $false; try { NA-ActionDuplicate 'traceroute' 'mi_trace' } catch { $dup = $true }
    NA-RemoveAction 'mi_trace'; NA-RemoveAction 'flush_dns'
    $ok5 = $dup -and -not $script:NA_Actions.Contains('mi_trace') -and -not $script:NA_Actions.Contains('flush_dns') -and (@($script:NA_State.Deleted) -contains 'flush_dns')
    NA-RestoreDeleted
    $ok6 = $script:NA_Actions.Contains('flush_dns')
    # params text round trip + catalog fields for the web editor
    $pt = NA-ParamsToText $script:NA_Actions['mi_ping']; $pp = NA-ParamsFromText $pt
    $cat = NA-WebCatalog; $wc = @($cat.actions | Where-Object { $_.name -eq 'mi_ping' })[0]
    $ok7 = $pp.props.Contains('host') -and $wc.kind -eq 'custom' -and $wc.command -like 'ping -n 2*' -and @($script:NA_State.Custom).Count -ge 1
    $ok8 = $text.Contains("UI-Op 'netagent.action'") -and $text.Contains('A.naPresetSave') -and $text.Contains("'Start NetAgent'") -and $text.Contains('"4" { NA-LoadState; NA-LoadActions; NA-AdvMenu }')
    $ti -and $ok0 -and $ok1 -and $ok2 -and $ok3 -and $ok4 -and $ok5 -and $ok6 -and $ok7 -and $ok8
}

Check 'web ui: selection bars are shown once at the top in every page' {
    $text.Contains('function syncBulk()') -and $text.Contains('id = ''bulkTop''') -and $text.Contains('#bulkTop .bulk{position:sticky;top:8px') -and $text.Contains('  syncBulk();') -and -not $text.Contains('topBulk')
}

Check 'web ui: hide-window feature removed (no P/Invoke window code, no heartbeat worker)' {
    -not $text.Contains('ItbWin2') -and -not $text.Contains('DllImport("user32.dll")') -and -not $text.Contains("UI-Op 'ui.hidewin'") -and -not $text.Contains('id="hideBox"') -and -not $text.Contains('worker-src blob:') -and -not $text.Contains('new Worker(')
}

Check 'remote box: per-PC default credential, export without passwords, import merge, reach test' {
    $tFlPcs = @([pscustomobject]@{ Name = 'PC01'; Target = '10.0.0.5'; Ip = '10.0.0.5'; Version = '4.29.0'; OS = ''; WinRM = $true; Group = 'A'; LastSeen = ''; Manual = $false; Mac = 'AA-BB-CC-DD-EE-01'; Bcast = ''; Cred = 'adm2' },
        [pscustomobject]@{ Name = 'PC02'; Target = 'PC02'; Ip = ''; Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = ''; Bcast = ''; Cred = '' })
    $tFlCreds = @([pscustomobject]@{ Name = 'adm1'; User = 'D\a1'; Secret = 'SECRETX'; Pcs = @('*'); Note = '' }, [pscustomobject]@{ Name = 'adm2'; User = 'D\a2'; Secret = 'SECRETY'; Pcs = @('PC01'); Note = 'n' })
    function Get-FleetPcs { return $tFlPcs }
    function Get-FleetCreds { return $tFlCreds }
    function Get-FleetCredential { param($Name) return [pscustomobject]@{ UserName = ($tFlCreds | Where-Object { $_.Name -ieq $Name }).User } }
    $a1 = (Resolve-FleetAuthFor -Computer 'PC01' -Auth 'auto').UserName      # PC default wins over '*'
    $a2 = (Resolve-FleetAuthFor -Computer '10.0.0.5' -Auth 'auto').UserName   # by IP too
    $a3 = (Resolve-FleetAuthFor -Computer 'PC02' -Auth 'auto').UserName      # falls back to the shared '*' login
    $j = (New-DataExportObject -Sections @('Remote')) | ConvertTo-Json -Depth 8
    $noSecret = ($j -notmatch 'SECRET') -and ($j -match 'RemotePcs') -and ($j -match 'RemoteCreds') -and ($j -match 'adm2')
    $o = $j | ConvertFrom-Json
    $script:cred_have = @(Get-FleetCreds)
    $m = Merge-FleetImport -Pcs @($o.RemotePcs + [pscustomobject]@{ Name = 'NEW1'; Ip = '10.0.0.9' }) -Creds @($o.RemoteCreds + [pscustomobject]@{ Name = 'adm3'; User = 'D\a3' }) -WhatIfOnly
    $okMerge = ($m.Ok -and $m.NewPcs -eq 1 -and $m.NewCreds -eq 1 -and $m.OldCreds -eq 2)
    $cnt = (Get-DataCounts).Remote
    # reach test: nothing listens on the TEST-NET address; a local listener counts as reachable
    $lst = $null; $port = 0
    try { $lst = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 5985); $lst.Start(); $port = 5985 } catch { }
    $tFlPcs = @([pscustomobject]@{ Name = 'LOC'; Target = '127.0.0.1'; Ip = '127.0.0.1' }, [pscustomobject]@{ Name = 'GONE'; Target = '192.0.2.77'; Ip = '192.0.2.77' })
    $up = @(Test-FleetReach -TimeoutMs 700)
    if ($lst) { $lst.Stop() }
    $okReach = ($up -notcontains 'GONE') -and (($up -contains 'LOC') -or $port -eq 0)
    ($a1 -eq 'D\a2') -and ($a2 -eq 'D\a2') -and ($a3 -eq 'D\a1') -and $noSecret -and $okMerge -and ($cnt -eq 4) -and $okReach
}

Check 'scheduled tasks: SYSTEM option wired (console, web, AI) and Remote section in export order' {
    $text.Contains('if ($RunAs -eq ''System'' -or $isSystem) { $pr = New-ScheduledTaskPrincipal -UserId ''SYSTEM''') -and $text.Contains('-RunAs $ra -Pcs $wp;') -and $text.Contains('runas: v.runas') -and $text.Contains('-RunAs $ctx.RunAs') -and ($script:DataSectionOrder -contains 'Remote')
}

Check 'agent start screen: [S] stops the service without restarting it, [T] starts it' {
    $script:on = $true; $script:stp = 0; $script:sta = 0; $script:en = 0; $script:dis = 0; $script:ans = New-Object System.Collections.Queue; foreach ($q in 'S', 'R', 'T', 'Q') { $script:ans.Enqueue($q) }
    function Show-Header { }; function Show-PageTitle { param($t) }; function Show-Message { param($m, $k) }; function Wait-KeyPress { }; function Start-Sleep { param($Seconds) }
    function Read-Host { param($Prompt) if ($script:ans.Count -gt 0) { return $script:ans.Dequeue() } else { return 'Q' } }
    function Get-ItbAgentConfig { return [pscustomobject]@{ Group = ''; AllowFrom = 'LocalSubnet' } }
    function Get-CimInstance { param($ClassName, $ErrorAction) return [pscustomobject]@{ PartOfDomain = $true } }
    function Get-ItbAgentStatus { return [pscustomobject]@{ Task = 'Ready'; Running = $script:on; WinRM = $true; Firewall = $true; Script = $true; Listening = $script:on; Group = ''; AllowFrom = 'LocalSubnet'; Admin = $true; Version = '' } }
    function Enable-ItbAgent { param($Group, $AllowFrom, [switch]$Workgroup) $script:en++ }
    function Disable-ItbAgent { param([switch]$DisableRemoting) $script:dis++ }
    function Stop-ItbAgentService { $script:on = $false; $script:stp++ }
    function Start-ItbAgentService { $script:on = $true; $script:sta++ }
    $r = Show-ItbAgentMode
    $r -eq 'quit' -and $script:stp -eq 1 -and $script:sta -eq 1 -and $script:en -eq 0 -and $script:dis -eq 0 -and $script:on
}

Check 'close-window cleanup: HTTP server guard follows Keep-running, orphan owner, wiring' {
    $okWire = $text.Contains('SetConsoleCtrlHandler') -and $text.Contains('Register-ItbChild -ProcId $op.Id') -and $text.Contains('Sync-HttpSrvGuard -KeepAlive ([bool]$C.KeepAlive)') -and $text.Contains('Owner = [int]$PID') -and $text.Contains("UI-Op 'agent.stop'") -and $text.Contains('A.agentStop')
    $okLinux = $true
    if (-not $isWin) { Initialize-ItbExitGuard; Register-ItbChild -ProcId 999999; Unregister-ItbChild -ProcId 999999; $okLinux = -not ('ItbExitGuard' -as [type]) }
    $okWire -and $okLinux
}

Check 'remote box: send files (destination check, WinRM session mocked)' {
    $okD = (Test-FleetDestPath 'C:\Temp\ITB') -and (Test-FleetDestPath '\\srv\share\x') -and -not (Test-FleetDestPath 'Temp\x') -and -not (Test-FleetDestPath 'C:\a|b')
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_send_' + [Guid]::NewGuid().ToString('N') + '.txt'); [IO.File]::WriteAllText($tmp, 'hello')
    $script:calls = @()
    function Initialize-FleetClient { param($Targets) }
    function New-PSSession { param($ComputerName, $ErrorAction, $Credential) if ($ComputerName -eq 'BAD') { throw 'Access is denied' }; $script:calls += "S:$ComputerName"; return 'sess' }
    function Invoke-Command { param($Session, $ScriptBlock, $ArgumentList, $ErrorAction) if ($ScriptBlock -eq $script:RemoteChunkWriteSb) { $script:calls += "W:$($ArgumentList[0])" } else { $script:calls += "D:$ArgumentList" } }
    function Remove-PSSession { param($Session, $ErrorAction) }
    try {
        $rows = @(Send-FleetFiles -Computers @('PCA', 'BAD') -Paths @($tmp, (Join-Path $tmp 'nope')) -Dest 'C:\Temp\ITB\')
        $none = @(Send-FleetFiles -Computers @('PCA') -Paths @($tmp) -Dest 'relative')
        $okD -and $rows.Count -eq 2 -and $rows[0].Code -eq 0 -and $null -eq $rows[1].Code -and $rows[1].Detail -match 'denied' -and ($script:calls -contains 'S:PCA') -and ($script:calls -contains ('W:C:\Temp\ITB\' + (Split-Path $tmp -Leaf))) -and $none.Count -eq 0
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

Check 'remote update: clean copy has no user data and equals the delivered script' {
    $orig = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $setSec = { param($t, $n, $b) $m1 = [regex]::Match($t, "(?m)^# <<${n}_START>>"); $m2 = [regex]::Match($t, "(?m)^# <<${n}_END>>"); $i1 = $m1.Index + $m1.Length; $lead = [regex]::Match($t.Substring($i1, $m2.Index - $i1), '^(\r?\n)+').Value; $t.Substring(0, $i1) + $lead + $b + "`n" + $t.Substring($m2.Index) }
    $dirty = & $setSec $orig 'APPSCONFIG' "`$AppsConfig = @(`n@{ Name = 'SECRETAPP'; ID = 'x'; Type = 'Winget'; Category = 'c' }`n)"
    $dirty = & $setSec $dirty 'NETAGENT' "`$script:NA_StateJson = @'`n{`"k`":`"SECRETKEY`"}`n'@"
    $dirty = & $setSec $dirty 'AI' "`$script:AI_StateJson = @'`n{`"k`":`"SECRETAI`"}`n'@"
    $tmpS = Join-Path ([IO.Path]::GetTempPath()) ('itb_dirty_' + [Guid]::NewGuid().ToString('N') + '.ps1'); [IO.File]::WriteAllText($tmpS, $dirty)
    $keep = $ScriptPath; $ScriptPath = $tmpS
    try { $c = Get-ItbCleanScriptText; $pk = New-ItbUpdatePackage } finally { $ScriptPath = $keep; Remove-Item -LiteralPath $tmpS -Force -ErrorAction SilentlyContinue }
    $okPk = (Test-Path -LiteralPath $pk.Path) -and $pk.Sha -match '^[0-9A-F]{64}$' -and $pk.Version -eq $SCRIPT_VERSION
    Remove-Item -LiteralPath $pk.Path -Force -ErrorAction SilentlyContinue
    $dirty.Contains('SECRETAPP') -and -not $c.Contains('SECRETAPP') -and -not $c.Contains('SECRETKEY') -and -not $c.Contains('SECRETAI') -and ($c -replace "`r`n", "`n") -eq ($orig -replace "`r`n", "`n") -and $okPk
}

Check 'remote update: orchestrator side (same version skipped, newer refused, WinRM mocked) + agent side guards' {
    $script:calls = @(); $script:upArgs = $null
    $olds = "$SCRIPT_VERSION"; $oldV = '0.0.1'; $newV = '99.0.0'
    function Get-FleetPcs { @([pscustomobject]@{ Name = 'OLD'; Target = 'OLD'; Version = $oldV }, [pscustomobject]@{ Name = 'SAME'; Target = 'SAME'; Version = $olds }, [pscustomobject]@{ Name = 'NEW'; Target = 'NEW'; Version = $newV }, [pscustomobject]@{ Name = 'BAD'; Target = 'BAD'; Version = $oldV }) }
    function Initialize-FleetClient { param($Targets) }
    function Test-FleetAgents { param($Names, $Seconds) @() }
    function New-PSSession { param($ComputerName, $ErrorAction, $Credential) if ($ComputerName -eq 'BAD') { throw 'Access is denied' }; $script:calls += "S:$ComputerName"; return 'sess' }
    function Remove-PSSession { param($Session, $ErrorAction) }
    function Invoke-Command { param($Session, $ScriptBlock, $ArgumentList, $ErrorAction)
        if ($ScriptBlock -eq $script:RemoteAgentDirSb) { return 'C:\ProgramData\ITToolBox\Agent' }
        if ($ScriptBlock -eq $script:RemoteChunkWriteSb) { $script:calls += "W:$($ArgumentList[0])"; return }
        if ($ScriptBlock -eq $script:RemoteAgentUpdateSb) { $script:upArgs = @($ArgumentList); return [pscustomobject]@{ Code = 0; Detail = 'updated' } }
    }
    $rows = @(Update-FleetAgents -Computers @('OLD', 'SAME', 'NEW', 'BAD'))
    $forced = @(Update-FleetAgents -Computers @('NEW') -Force)
    $rO = $rows | Where-Object Computer -eq 'OLD'; $rS = $rows | Where-Object Computer -eq 'SAME'; $rN = $rows | Where-Object Computer -eq 'NEW'; $rB = $rows | Where-Object Computer -eq 'BAD'
    $okOrch = $rO.Code -eq 0 -and $rS.Detail -match 'skipped' -and $rN.Code -eq 1 -and $rN.Detail -match 'NEWER' -and $rB.Code -eq 1 -and $rB.Detail -match 'denied' -and ($script:calls -contains 'W:C:\ProgramData\ITToolBox\Agent\update\ITToolBox.ps1') -and $script:upArgs[1] -match '^[0-9A-F]{64}$' -and $script:upArgs[2] -eq $SCRIPT_VERSION -and $forced[0].Code -eq 0
    # agent side: refuses before touching anything
    $d = Join-Path ([IO.Path]::GetTempPath()) ('itb_ag_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path (Join-Path $d 'update') -Force)
    try {
        $r1 = & $script:RemoteAgentUpdateSb $d ('0' * 64) '9.9.9' 't' '\'
        [IO.File]::WriteAllText((Join-Path $d 'ITToolBox.ps1'), '# old')
        $r2 = & $script:RemoteAgentUpdateSb $d ('0' * 64) '9.9.9' 't' '\'
        [IO.File]::WriteAllText((Join-Path $d 'update\ITToolBox.ps1'), 'x')
        $r3 = & $script:RemoteAgentUpdateSb $d ('0' * 64) '9.9.9' 't' '\'
        $same = [IO.File]::ReadAllText((Join-Path $d 'ITToolBox.ps1')) -eq '# old'
    } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    $okAgent = $r1.Code -eq 1 -and $r1.Detail -match 'not installed' -and $r2.Detail -match 'did not arrive' -and $r3.Detail -match 'Checksum' -and $same
    $okWire = $text.Contains("UI-Op 'fleet.update'") -and $text.Contains("AI-Def 'remote_update'") -and $text.Contains("A.fleetUpdate = function") -and $text.Contains("'U' {") -and $text.Contains('Export-ScheduledTask -TaskName $TaskName') -and $text.Contains("ITB_AGENT_MAX")
    $okOrch -and $okAgent -and $okWire -and (Test-FleetOutdated '0.0.1') -and -not (Test-FleetOutdated "$SCRIPT_VERSION") -and -not (Test-FleetOutdated 'zz')
}

Check 'remote box: manual credential (typed in the web action) resolves without saved credentials' {
    $u = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('PC1\admin')); $pw = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('p@ss:word'))
    $c = Resolve-FleetAuthFor -Computer 'PC1' -Auth "manual:${u}:${pw}"
    $bad = $false; try { [void](Resolve-FleetAuthFor -Computer 'PC1' -Auth 'manual::') } catch { $bad = $true }
    $c.UserName -eq 'PC1\admin' -and $c.GetNetworkCredential().Password -eq 'p@ss:word' -and $bad -and $text.Contains('function authOf(v)') -and $text.Contains('value="manual"') -and -not $text.Contains('auth: v.auth')
}

Check 'scheduled Wake on LAN task: only for an Orchestrator, MACs stored, headless run sends packets' {
    $script:orch = $false; $script:sent = @()
    function Test-ItbOrchestrator { $script:orch }
    function Get-FleetPcs { @([pscustomobject]@{ Name = 'PC1'; Mac = 'AA-BB-CC-DD-EE-01'; Bcast = '192.168.1.255' }, [pscustomobject]@{ Name = 'PC2'; Mac = ''; Bcast = '' }) }
    function Get-WolDevice { param($n) if ($n -eq 'PC2') { [pscustomobject]@{ MAC = '11:22:33:44:55:66'; Broadcast = '' } } }
    function Send-WolPacket { param($Mac, $Broadcast) $script:sent += "$Mac|$Broadcast"; [pscustomobject]@{ Sent = 1 } }
    function Start-Transcript { param($LiteralPath, [switch]$Force) }
    function Stop-Transcript { }
    $off = $false; try { [void](Get-ItbWakeList) } catch { $off = $_.Exception.Message -match 'Orchestrator' }
    $script:orch = $true
    $l = Get-ItbWakeList
    $one = Get-ItbWakeList -Pcs @('PC1')
    $miss = $false; try { [void](Get-ItbWakeList -Pcs @('NOPE')) } catch { $miss = $_.Exception.Message -match 'MAC unknown' }
    $rc = Invoke-ItbRunTask -Kind 'Wake' -WakeList $l
    $off -and $l -match 'PC1=AA:BB:CC:DD:EE:01@192.168.1.255' -and $l -match 'PC2=' -and $one -notmatch 'PC2' -and $miss -and $rc -eq 0 -and $script:sent.Count -eq 2 -and $text.Contains("'-wakelist'") -and $script:ItbTaskKinds.Contains('Wake')
}

Check 'perf: web state category counts and risk tags give the same results' {
    $keep = $script:AppsConfig
    try {
        $script:AppsConfig = @(@{ Name = 'a'; ID = 'x.a'; Type = 'Winget'; Category = 'C1' }, @{ Name = 'b'; ID = 'http://h/b.exe'; Type = 'Download'; Category = 'C1'; Prereq = @{ Type = 'Script'; ID = 'https://h/p.ps1' } }, @{ Name = 'c'; ID = 'o/r'; Type = 'GitHub'; Category = 'C2' })
        $st = UI-BuildState
        $c1 = @($st.categories | Where-Object { $_.Name -eq 'C1' })[0].Count; $c2 = @($st.categories | Where-Object { $_.Name -eq 'C2' })[0].Count
        $c1 -eq 2 -and $c2 -eq 1 -and (Get-AppRiskTag $script:AppsConfig[0]) -eq '' -and (Get-AppRiskTag $script:AppsConfig[1]) -eq 'SCRIPT DL HTTP' -and (Get-AppRiskTag $script:AppsConfig[2]) -eq 'DL'
    } finally { $script:AppsConfig = $keep }
}

Check 'web UI: client JavaScript has no syntax errors (node --check)' {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return $true }
    $m = [regex]::Match($text, '(?s)\n<script>\r?\n(.*?)\r?\n</script>')
    if (-not $m.Success) { throw 'script block not found' }
    $js = Join-Path ([IO.Path]::GetTempPath()) ('itb_ui_' + [Guid]::NewGuid().ToString('N') + '.js')
    try { [IO.File]::WriteAllText($js, $m.Groups[1].Value); $o = & node --check $js 2>&1; if ($LASTEXITCODE -ne 0) { throw (($o | Out-String).Trim().Split("`n")[0..3] -join ' ') }; $true } finally { Remove-Item -LiteralPath $js -Force -ErrorAction SilentlyContinue }
}

Check 'remote box: chunked transfer, no size limit, overall + per-file progress' {
    $src = Join-Path ([IO.Path]::GetTempPath()) ('itb_x_' + [Guid]::NewGuid().ToString('N')); $dst = Join-Path ([IO.Path]::GetTempPath()) ('itb_y_' + [Guid]::NewGuid().ToString('N')); $back = Join-Path ([IO.Path]::GetTempPath()) ('itb_z_' + [Guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $src, $dst, $back)
    $rnd = New-Object byte[] (2621440 + 17); (New-Object Random 7).NextBytes($rnd)
    [IO.File]::WriteAllBytes((Join-Path $src 'big.bin'), $rnd); [IO.File]::WriteAllBytes((Join-Path $src 'empty.bin'), [byte[]]@()); [IO.File]::WriteAllBytes((Join-Path $src 'small.bin'), [byte[]](1..100))
    $script:prog = @()
    function Invoke-Command { param($Session, $ScriptBlock, $ArgumentList, $ErrorAction) & $ScriptBlock @ArgumentList }
    function Join-RemotePath { param($Dir, $Name) return (Join-Path $Dir $Name) }
    function Show-Progress { param($Activity, $Status, $Percent, $Id) $script:prog += "$Id|$Percent" }
    try {
        $items = @(Get-LocalTransferTree -Paths @((Join-Path $src 'big.bin'), (Join-Path $src 'empty.bin'), (Join-Path $src 'small.bin')))
        $tot = [int64](($items | Measure-Object Size -Sum).Sum)
        $st = @{ Done = [int64]0; Total = $tot; FileNo = 0; FileCnt = 3; T0 = [datetime]::UtcNow }
        Copy-ItemsToRemote -Session 's' -Items $items -Dest $dst -St $st -Label 'PC1'
        $same = @('big.bin', 'empty.bin', 'small.bin') | ForEach-Object { (Get-FileHash (Join-Path $src $_)).Hash -eq (Get-FileHash (Join-Path $dst $_)).Hash }
        $tree = @(& $script:RemoteTreeSb $dst); $files = @($tree | Where-Object { -not $_.IsDir })
        $st2 = @{ Done = [int64]0; Total = $tot; FileNo = 0; FileCnt = 3; T0 = [datetime]::UtcNow }
        Copy-ItemsFromRemote -Session 's' -Items $tree -LocalDir $back -St $st2 -Label 'PC1'
        $dn = Split-Path $dst -Leaf
        $same2 = @('big.bin', 'empty.bin', 'small.bin') | ForEach-Object { (Get-FileHash (Join-Path $src $_)).Hash -eq (Get-FileHash (Join-Path (Join-Path $back $dn) $_)).Hash }
        $overall = @($script:prog | Where-Object { $_ -like '6|*' }); $perfile = @($script:prog | Where-Object { $_ -like '7|*' })
        (@($same) -notcontains $false) -and (@($same2) -notcontains $false) -and $st.Done -eq $tot -and $st.FileNo -eq 3 -and $st2.Done -eq $tot -and $files.Count -eq 3 -and $overall.Count -ge 4 -and $perfile.Count -ge 4 -and ($overall[-1] -eq '6|100') -and ($perfile | Where-Object { $_ -eq '7|100' })
    } finally { Remove-Item -LiteralPath $src, $dst, $back -Recurse -Force -ErrorAction SilentlyContinue }
}

Check 'remote box: credential manager (store, assignment, per-PC resolution)' {
    $cf = Get-FleetCredFile; $bak = $null; if (Test-Path -LiteralPath $cf) { $bak = [IO.File]::ReadAllText($cf) }
    function Protect-FleetSecret { param($Secret) return 'ENC:' + [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)) }
    function Unprotect-FleetSecret { param($Text) return (ConvertTo-SecureString -String ($Text -replace '^ENC:', '') -AsPlainText -Force) }
    function Write-ItbHistory { param($Action, $Result, $Target, $Detail) }
    try {
        Remove-Item -LiteralPath $cf -Force -ErrorAction SilentlyContinue
        $pw = ConvertTo-SecureString 'S3cret!' -AsPlainText -Force
        $e1 = Set-FleetCred -Name 'Dom Admin' -User 'CORP\adm' -Password $pw -Pcs @('PC1', 'pc2')
        $e2 = Set-FleetCred -Name 'Local' -User '.\admin' -Password $pw -Pcs @('*')
        $bad1 = Set-FleetCred -Name 'ask' -User 'x\y' -Password $pw; $bad2 = Set-FleetCred -Name 'New' -User 'x\y' -Password $null
        $e3 = Set-FleetCred -Name 'dom admin' -User 'CORP\adm2' -Password $null -Pcs @('PC1')
        $all = @(Get-FleetCreds); $raw = [IO.File]::ReadAllText($cf)
        $c = Get-FleetCredential 'Dom Admin'
        $okStore = $null -eq $e1 -and $null -eq $e2 -and $bad1 -and $bad2 -and $null -eq $e3 -and $all.Count -eq 2 -and ($all | Where-Object Name -eq 'Dom Admin').User -eq 'CORP\adm2' -and $c.UserName -eq 'CORP\adm2' -and $c.GetNetworkCredential().Password -eq 'S3cret!' -and $raw -match 'ENC:'
        $r1 = (Resolve-FleetAuthFor -Computer 'PC1' -Auth 'auto').UserName; $r2 = (Resolve-FleetAuthFor -Computer 'OTHER' -Auth 'auto').UserName
        $r3 = $null -eq (Resolve-FleetAuthFor -Computer 'PC1' -Auth 'current'); $r4 = (Resolve-FleetAuthFor -Computer 'PC1' -Auth 'Local').UserName
        $r5 = $false; try { [void](Resolve-FleetAuthFor -Computer 'PC1' -Auth 'nope') } catch { $r5 = $true }
        $g = @(Split-FleetAuth -Computers @('PC1', 'PC9', 'PC1b') -Auth 'auto')
        $script:got = @(); function Fake-Cmd { param($Computers, $Credential, $Auth) $script:got += "$(@($Computers) -join ',')|$($Credential.UserName)"; return @([pscustomobject]@{ Computer = 'x'; Code = 0 }) }
        $rows = @(Invoke-FleetAuthSplit -Cmd 'Fake-Cmd' -Params @{ Computers = @('PC1', 'PC9'); Auth = 'auto' } -Auth 'auto')
        Remove-FleetCred -Names @('Local')
        if (-not $okStore) { throw ("e1=$e1 e2=$e2 bad1=$bad1 bad2=$bad2 e3=$e3 n=$($all.Count) u=$(($all | Where-Object Name -eq 'Dom Admin').User) c=$($c.UserName) pw=$($c.GetNetworkCredential().Password) raw=$raw") }
        $okStore -and $r1 -eq 'CORP\adm2' -and $r2 -eq '.\admin' -and $r3 -and $r4 -eq '.\admin' -and $r5 -and $g.Count -eq 2 -and $rows.Count -eq 2 -and ($script:got -contains 'PC1|CORP\adm2') -and ($script:got -contains 'PC9|.\admin') -and @(Get-FleetCreds).Count -eq 1
    } finally { if ($null -ne $bak) { [IO.File]::WriteAllText($cf, $bak) } else { Remove-Item -LiteralPath $cf -Force -ErrorAction SilentlyContinue } }
}
Check 'remote box: file explorer operations (remote block run locally)' {
    $d = Join-Path ([IO.Path]::GetTempPath()) ('itb_fs_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $d)
    try {
        $fs = $script:RemoteFsSb
        $a = & $fs 'Mkdir' $d 'sub'; $b = & $fs 'NewFile' $d 'a.txt'; $b2 = & $fs 'NewFile' $d 'a.txt'; $bad = & $fs 'Mkdir' $d '..\x'
        $w = & $fs 'WriteText' (Join-Path $d 'a.txt') "hello`nworld"; $rd = & $fs 'ReadText' (Join-Path $d 'a.txt') ''
        $rn = & $fs 'Rename' (Join-Path $d 'a.txt') 'b.txt'; $l = & $fs 'List' $d ''
        $dl = & $fs 'Delete' (Join-Path $d 'sub') ''; $l2 = & $fs 'List' $d ''; $root = & $fs 'Delete' ([IO.Path]::GetPathRoot($d)) ''
        $a.Ok -and $b.Ok -and -not $b2.Ok -and -not $bad.Ok -and $w.Ok -and $rd.Text -eq "hello`nworld" -and $rn.Ok -and @($l.Items).Count -eq 2 -and $l.Items[0].IsDir -and $dl.Ok -and @($l2.Items).Count -eq 1 -and $l2.Items[0].Name -eq 'b.txt' -and -not $root.Ok
    } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'remote box: Invoke-FleetFs validates paths and goes through WinRM (mocked)' {
    $script:cap = $null
    function Initialize-FleetClient { param($Targets) }
    function Write-ItbHistory { param($Action, $Result, $Target, $Detail) }
    function Invoke-Command { param($ComputerName, $ScriptBlock, $ArgumentList, $ErrorAction, $Credential) $script:cap = @{ Pc = $ComputerName; Args = @($ArgumentList) }; return [pscustomobject]@{ Ok = $true; Detail = 'x'; Items = @() } }
    $r = Invoke-FleetFs -Computer 'PC1' -Op Rename -Path 'C:\Temp\a.txt' -Arg 'b.txt'
    $e = $false; try { [void](Invoke-FleetFs -Computer 'PC1' -Op Delete -Path 'relative\x') } catch { $e = $true }
    $e2 = $false; try { [void](Invoke-FleetFs -Computer 'PC1' -Op Delete -Path '') } catch { $e2 = $true }
    $r.Ok -and $script:cap.Pc -eq 'PC1' -and ($script:cap.Args -join '|') -eq 'Rename|C:\Temp\a.txt|b.txt' -and $e -and $e2 -and ((Get-RemoteParent 'C:\a\b') -eq 'C:\a') -and ((Get-RemoteParent 'C:\a') -eq 'C:\') -and ((Get-RemoteParent 'C:\') -eq '')
}
Check 'web ui: local file picker listing' {
    $d = Join-Path ([IO.Path]::GetTempPath()) ('itb_pk_' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path (Join-Path $d 'sub')); [IO.File]::WriteAllText((Join-Path $d 'f.txt'), 'x')
    try {
        $r = Get-ItbLocalList $d; $root = Get-ItbLocalList ''; $bad = $false; try { [void](Get-ItbLocalList (Join-Path $d 'nope')) } catch { $bad = $true }
        @($r.Items).Count -eq 2 -and $r.Items[0].IsDir -and $r.Items[1].Name -eq 'f.txt' -and $r.Parent -and @($root.Items).Count -ge 1 -and $bad
    } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}
Check 'start mode: Agent Mode wired (selector, setting, web, dispatch)' {
    $text.Contains("'4' { `$script:ItbAgentStart = `$true; return }") -and $text.Contains("'Classic', 'AI', 'UI', 'Agent') -notcontains") -and $text.Contains("'AI', 'Classic', 'UI', 'Agent') | Where-Object") -and $text.Contains('Show-ItbAgentMode') -and $text.Contains("['Agent', t('Agent Mode (receive orders)')]")
}

# ---- Windows only ------------------------------------------------------------------------------------
if ($isWin) {
    Check '[Windows] registry lookup works' { $r = Get-RegistryInstalled -Name 'zzzz-not-installed-zzzz'; -not $r.Installed }
    Check '[Windows] Task Scheduler: register / list / remove a task' {
        $ScriptPath = $lib
        $n = Register-ItbTask -Kind Inventory -Every Daily -At '03:17'
        $found = @(Get-ItbTasks | Where-Object { $_.Name -eq $n }).Count -eq 1
        Unregister-ItbTask $n
        $found -and @(Get-ItbTasks | Where-Object { $_.Name -eq $n }).Count -eq 0
    }
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Check '[Windows] winget: exact ID verified (Git.Git)' { [bool](Test-WingetId -Id 'Git.Git') }
        Check '[Windows] winget: description read from winget show' { [bool](Get-WingetDescription -Id 'Git.Git') }
        Check '[Windows] winget: unknown ID rejected' { -not (Test-WingetId -Id 'Zz.NotAPackage.Zz') }
    }
}

# ---- output ------------------------------------------------------------------------------------------
Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
$fails = @($script:Results | Where-Object { -not $_.Ok }).Count
if ($Json) { ConvertTo-Json -InputObject @($script:Results) -Depth 3 -Compress }
else {
    foreach ($r in $script:Results) { if ($r.Ok) { Write-Host "[OK]   $($r.Name)" -ForegroundColor Green } else { Write-Host "[FAIL] $($r.Name) | $($r.Detail)" -ForegroundColor Red } }
    Write-Host ("{0} check(s), {1} failure(s) - PowerShell {2}" -f $script:Results.Count, $fails, $PSVersionTable.PSVersion)
}
exit $fails
