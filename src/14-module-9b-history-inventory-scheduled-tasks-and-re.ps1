# ============================================================================
# MODULE 9b: HISTORY, INVENTORY, SCHEDULED TASKS AND REMOTE DEPLOYMENT (v4.15.0)
#
# Write-ItbHistory / Get-ItbHistory   -> every install / uninstall / update is appended to
#                                        %LOCALAPPDATA%\ITToolBox\logs\history.jsonl
#                                        (date, user, computer, action, app, result, code)
# Get-AppInventory / Export-AppInventory -> installed or not, installed and available version
#                                        of every catalog app; CSV + HTML report
# Register-ItbTask / Get-ItbTasks / Invoke-ItbRunTask -> Windows Task Scheduler jobs that
#                                        start this script with -RunTask UpgradeAll | Sync |
#                                        Inventory (headless, log + history)
# Invoke-RemoteDeploy                 -> install / uninstall catalog apps on other PCs over
#                                        WinRM (PowerShell remoting), one result per PC and app
# ============================================================================

function Get-ItbRoot { return (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ITToolBox') }
function Get-ItbSubDir {
    param([string]$Name)
    $d = Join-Path (Get-ItbRoot) $Name
    if (-not (Test-Path -LiteralPath $d)) { try { New-Item -ItemType Directory -Path $d -Force | Out-Null } catch { } }
    return $d
}
function Get-HistoryFile { return (Join-Path (Get-ItbSubDir 'logs') 'history.jsonl') }

# Appends one entry. Never throws (history must not break an install). Rotates at 5 MB.
function Write-ItbHistory {
    param([string]$Action, [object]$App = $null, [string]$Result = '', [object]$Code = $null, [string]$Detail = '', [string]$Target = '')
    try {
        $f = Get-HistoryFile
        if ((Test-Path -LiteralPath $f) -and (Get-Item -LiteralPath $f).Length -gt 5MB) {
            Move-Item -LiteralPath $f -Destination ($f -replace '\.jsonl$', '.1.jsonl') -Force
        }
        $o = [ordered]@{
            Date     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            User     = "$env:USERDOMAIN\$env:USERNAME"
            Computer = $(if ($Target) { $Target } else { "$env:COMPUTERNAME" })
            Action   = $Action
            Name     = $(if ($App) { "$($App.Name)" } else { '' })
            ID       = $(if ($App) { "$($App.ID)" } else { '' })
            Type     = $(if ($App) { "$($App.Type)" } else { '' })
            Result   = $Result
            Code     = $(if ($null -ne $Code) { "$Code" } else { '' })
            Detail   = (ConvertTo-SafeText $Detail 300)
            Source   = $(if ($script:ItbRunTask) { "task:$($script:ItbRunTask)" } elseif ($script:UI_JobActive -or $script:UI_IsWorker) { 'web' } elseif ($script:AI_InAction) { 'ai' } else { 'console' })
        }
        $line = ConvertTo-Json -InputObject $o -Compress
        [System.IO.File]::AppendAllText($f, $line + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# Result word for a winget / installer exit code.
function Get-ExitResult {
    param([object]$Code)
    if ($null -eq $Code) { return 'UNKNOWN' }
    $c = [int64]$Code
    if (@(0, 3010, 1641) -contains $c) { return 'OK' }
    if ($c -eq -1978335189 -or $c -eq -1978335135) { return 'NO CHANGE' }
    return 'FAILED'
}

function Get-ItbHistory {
    param([int]$Last = 500, [string]$Filter = '')
    $f = Get-HistoryFile
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    $lines = @(Get-Content -LiteralPath $f -Tail ([Math]::Max($Last * 3, 300)) -Encoding UTF8 -ErrorAction SilentlyContinue)
    $out = @()
    foreach ($l in $lines) { if ($l.Trim()) { try { $out += ($l | ConvertFrom-Json) } catch { } } }
    if ($Filter) { $q = $Filter.ToLowerInvariant(); $out = @($out | Where-Object { ("$($_.Action) $($_.Name) $($_.ID) $($_.Result) $($_.Computer) $($_.Date)").ToLowerInvariant().Contains($q) }) }
    if ($out.Count -gt $Last) { $out = @($out[($out.Count - $Last)..($out.Count - 1)]) }
    return $out
}

function Export-ItbHistoryCsv {
    param([string]$Path = '')
    if (-not $Path) { $Path = Join-Path (Get-ItbSubDir 'reports') ("ITToolBox_History_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss')) }
    $rows = @(Get-ItbHistory -Last 100000)
    $rows | Select-Object Date, Computer, User, Source, Action, Name, ID, Type, Result, Code, Detail |
        Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
    return $Path
}

function Show-HistoryMenu {
    $filter = ''
    do {
        Show-Header
        Show-PageTitle "HISTORY (installs, uninstalls, updates)"
        $rows = @(Get-ItbHistory -Last 40 -Filter $filter)
        Write-Host " File: $(Get-HistoryFile)" -ForegroundColor DarkGray
        if ($filter) { Write-Host " Filter: $filter" -ForegroundColor Cyan }
        Write-Host ""
        if ($rows.Count -eq 0) { Write-Host " (no entries)" -ForegroundColor DarkGray }
        foreach ($r in $rows) {
            $col = switch ($r.Result) { 'OK' { 'Green' } 'NO CHANGE' { 'Gray' } 'FAILED' { 'Red' } default { 'Yellow' } }
            Write-Host (" {0}  {1,-10} {2,-9} {3}{4}" -f $r.Date, $r.Action, $r.Result, $r.Name, $(if ($r.Computer -ne $env:COMPUTERNAME) { "  @" + $r.Computer } else { '' })) -ForegroundColor $col
        }
        Show-PageFooter "[F] Filter (text)`n[E] Export everything to CSV`n[C] Clear the history (YES)`n[V] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            "F" { $filter = (Read-Host " Text to filter (ENTER = no filter)").Trim() }
            "E" { $p = Export-ItbHistoryCsv; Show-Message "Exported: $p" "Success"; Wait-KeyPress }
            "C" { if ((Read-Host " Type YES to delete the history").Trim().ToUpper() -eq 'YES') { Remove-Item -LiteralPath (Get-HistoryFile) -Force -ErrorAction SilentlyContinue; Show-Message "History cleared." "Success"; Wait-KeyPress } }
            "V" { return }
        }
    } while ($true)
}

# ---- inventory --------------------------------------------------------------------------
# Installed winget packages with versions: 'winget export --include-versions' is machine
# readable (no table parsing); available versions come from the pending-upgrades list.
function Get-WingetInstalledMap {
    $map = @{}
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $map }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ittoolbox_inv_{0}.json" -f ([System.IO.Path]::GetRandomFileName() -replace '\.', ''))
    try {
        [void](Invoke-Busy -Label 'Reading installed apps (winget export)' -Script { param($f) & winget export -o $f --include-versions --accept-source-agreements --disable-interactivity 2>&1 | Out-String } -ArgumentList @($tmp))
        if (Test-Path -LiteralPath $tmp) {
            $j = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($s in @($j.Sources)) { foreach ($p in @($s.Packages)) { if ($p.PackageIdentifier) { $map["$($p.PackageIdentifier)".ToLowerInvariant()] = "$($p.Version)" } } }
        }
    } catch { } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    return $map
}

function Get-RegistryInstalled {
    param([string]$Name, [string]$Match = '')
    $rp = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $all = @(Get-ItemProperty $rp -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName })
    if ($Match -match '^\{[0-9A-Fa-f\-]{36}\}$') { $e = @($all | Where-Object { $_.PSChildName -eq $Match }) | Select-Object -First 1 }
    elseif ($Match) { $e = @($all | Where-Object { $_.DisplayName -like $Match }) | Select-Object -First 1 }
    else { $e = @($all | Where-Object { $_.DisplayName -like "*$Name*" }) | Select-Object -First 1 }
    if ($e) { return @{ Installed = $true; Version = "$($e.DisplayVersion)" } }
    return @{ Installed = $false; Version = '' }
}

function Get-AppInventory {
    param([object[]]$Apps = $null)
    if ($null -eq $Apps) { $Apps = @($script:AppsConfig) }
    $list = @($Apps | Sort-Object Category, Name)
    Show-Progress -Activity 'Inventory' -Status 'Reading installed apps' -Percent 5 -Id 3
    $inst = Get-WingetInstalledMap
    Show-Progress -Activity 'Inventory' -Status 'Reading available updates' -Percent 35 -Id 3
    $upd = @{}
    if (@($list | Where-Object { $_.Type -eq 'Winget' -or $_.Type -eq 'MSStore' }).Count -gt 0 -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        foreach ($u in @(Get-PendingWingetUpgrades)) { $upd["$($u.Id)".ToLowerInvariant()] = $true }
    }
    $rows = @(); $i = 0
    foreach ($a in $list) {
        $i++
        Show-Progress -Activity 'Inventory' -Status ("{0}/{1}: {2}" -f $i, $list.Count, $a.Name) -Percent (40 + [int]($i * 60 / [Math]::Max(1, $list.Count))) -Id 3
        $k = "$($a.ID)".ToLowerInvariant(); $ok = $false; $ver = ''
        if ($a.Type -eq 'Winget' -or $a.Type -eq 'MSStore') {
            if ($inst.ContainsKey($k)) { $ok = $true; $ver = $inst[$k] }
        } else {
            $r = Get-RegistryInstalled -Name $a.Name -Match "$($a.UninstallMatch)"
            $ok = $r.Installed; $ver = $r.Version
        }
        $rows += [pscustomobject][ordered]@{
            Category = "$($a.Category)"; Name = "$($a.Name)"; ID = "$($a.ID)"; Type = "$($a.Type)"
            Installed = $(if ($ok) { 'Yes' } else { 'No' }); Version = $ver
            Update = $(if ($ok -and $upd.ContainsKey($k)) { 'Available' } else { '' })
        }
    }
    Complete-Progress -Id 3
    return $rows
}

function ConvertTo-HtmlText { param([object]$s) return [System.Net.WebUtility]::HtmlEncode("$s") }

# Writes CSV + HTML. Returns @{ Csv; Html; Total; Installed; Updates }.
function Export-AppInventory {
    param([object[]]$Rows, [string]$Folder = '')
    if (-not $Folder) { $Folder = Get-ItbSubDir 'reports' }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $base = Join-Path $Folder ("ITToolBox_Inventory_{0}_{1}" -f $env:COMPUTERNAME, $stamp)
    $csv = "$base.csv"; $html = "$base.html"
    $Rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    $n = @($Rows).Count; $ni = @($Rows | Where-Object { $_.Installed -eq 'Yes' }).Count; $nu = @($Rows | Where-Object { $_.Update }).Count
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<!doctype html><html><head><meta charset="utf-8"><title>ITToolBox inventory ' + (ConvertTo-HtmlText $env:COMPUTERNAME) + '</title><style>body{font:14px Segoe UI,Arial,sans-serif;margin:24px;color:#1b2430}h1{font-size:20px;margin:0 0 4px}p{color:#5b6775;margin:0 0 16px}table{border-collapse:collapse;width:100%}th,td{padding:6px 10px;border-bottom:1px solid #e3e8ee;text-align:left}th{background:#f3f6f9;font-weight:600}tr.no td{color:#8a96a3}.up{color:#b45309;font-weight:600}.y{color:#15803d;font-weight:600}td.m{font-family:Consolas,monospace;font-size:12.5px}</style></head><body>')
    [void]$sb.Append('<h1>ITToolBox inventory - ' + (ConvertTo-HtmlText $env:COMPUTERNAME) + '</h1><p>' + (Get-Date -Format 'yyyy-MM-dd HH:mm') + ' &middot; ' + $n + ' catalog apps &middot; ' + $ni + ' installed &middot; ' + $nu + ' with updates &middot; ITToolBox v' + $SCRIPT_VERSION + '</p>')
    [void]$sb.Append('<table><thead><tr><th>Category</th><th>Name</th><th>ID</th><th>Type</th><th>Installed</th><th>Version</th><th>Update</th></tr></thead><tbody>')
    foreach ($r in $Rows) {
        [void]$sb.Append('<tr class="' + $(if ($r.Installed -eq 'Yes') { 'yes' } else { 'no' }) + '"><td>' + (ConvertTo-HtmlText $r.Category) + '</td><td>' + (ConvertTo-HtmlText $r.Name) + '</td><td class="m">' + (ConvertTo-HtmlText $r.ID) + '</td><td>' + (ConvertTo-HtmlText $r.Type) + '</td><td' + $(if ($r.Installed -eq 'Yes') { ' class="y"' } else { '' }) + '>' + (ConvertTo-HtmlText $r.Installed) + '</td><td class="m">' + (ConvertTo-HtmlText $r.Version) + '</td><td class="up">' + (ConvertTo-HtmlText $r.Update) + '</td></tr>')
    }
    [void]$sb.Append('</tbody></table></body></html>')
    [System.IO.File]::WriteAllText($html, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    return @{ Csv = $csv; Html = $html; Total = $n; Installed = $ni; Updates = $nu }
}

function Show-InventoryReport {
    Show-Header
    Show-PageTitle "INVENTORY REPORT"
    if (@($script:AppsConfig).Count -eq 0) { Show-Message "The catalog is empty." "Warning"; Wait-KeyPress; return }
    $rows = @(Get-AppInventory)
    $r = Export-AppInventory -Rows $rows
    Write-Host ""
    foreach ($x in @($rows | Where-Object { $_.Installed -eq 'Yes' } | Select-Object -First 40)) {
        Write-Host (" {0,-34} {1,-18} {2}" -f $x.Name, $x.Version, $(if ($x.Update) { '-> update available' } else { '' })) -ForegroundColor $(if ($x.Update) { 'Yellow' } else { 'Green' })
    }
    Write-Host ""
    Show-Message ("{0} catalog app(s): {1} installed, {2} with updates." -f $r.Total, $r.Installed, $r.Updates) "Info"
    Write-Host " CSV : $($r.Csv)" -ForegroundColor Gray
    Write-Host " HTML: $($r.Html)" -ForegroundColor Gray
    Write-ItbHistory -Action 'Inventory' -Result 'OK' -Detail ("{0} apps, {1} installed, {2} updates" -f $r.Total, $r.Installed, $r.Updates)
    if ((Read-Host " Open the HTML report? (Y/N)").Trim().ToUpper() -in @('Y', 'S')) { try { Start-Process -FilePath $r.Html } catch { } }
}

# ---- scheduled tasks -------------------------------------------------------------------
$script:ItbTaskPath  = '\ITToolBox\'
$script:ItbTaskKinds = [ordered]@{
    UpgradeAll = 'Update all apps (winget upgrade --all)'
    Sync       = 'Catalog sync from the default source (safe changes only, https)'
    Inventory  = 'Inventory report (CSV + HTML)'
    Wake       = 'Wake on LAN: turn on the chosen PCs (needs Orchestrator)'
}

function Get-ItbTasks {
    try { return @(Get-ScheduledTask -TaskPath $script:ItbTaskPath -ErrorAction Stop | ForEach-Object {
        $i = $null; try { $i = $_ | Get-ScheduledTaskInfo -ErrorAction Stop } catch { }
        [pscustomobject]@{ Name = $_.TaskName; State = "$($_.State)"; Next = $(if ($i -and $i.NextRunTime) { $i.NextRunTime.ToString('yyyy-MM-dd HH:mm') } else { '' }); Last = $(if ($i -and $i.LastRunTime -and $i.LastRunTime.Year -gt 2000) { $i.LastRunTime.ToString('yyyy-MM-dd HH:mm') } else { '' }); Result = $(if ($i) { "$($i.LastTaskResult)" } else { '' }); Args = "$(@($_.Actions)[0].Arguments)"; Who = "$($_.Principal.UserId)" }
    }) } catch { return @() }
}

# Wake on LAN task (v4.32.0): needs the Orchestrator role. The MAC / broadcast of each PC is resolved NOW and stored in
# the task ("NAME=MAC@broadcast;..."), so it also works as SYSTEM or with the PC list unavailable. No PCs given = every known PC with a MAC.
function Get-ItbWakeList {
    param([string[]]$Pcs = @())
    if (-not (Test-ItbOrchestrator)) { throw 'A scheduled Wake on LAN needs this PC to be an Orchestrator (Remote Box).' }
    $names = @($Pcs | Where-Object { $_ }); if ($names.Count -eq 0) { $names = @(Get-FleetPcs | ForEach-Object { "$($_.Name)" }) }
    $out = @(); $bad = @(); $known = @(Get-FleetPcs)
    foreach ($n in $names) {
        if ("$n" -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$') { $bad += "$n (invalid name)"; continue }
        $mac = $null; $bc = ''
        $pc = @($known | Where-Object { $_.Name -ieq $n })[0]
        if ($pc) { $mac = ConvertTo-WolMac "$($pc.Mac)"; $bc = "$($pc.Bcast)" }
        if (-not $mac) { $w = Get-WolDevice $n; if ($w) { $mac = ConvertTo-WolMac "$($w.MAC)"; $bc = "$($w.Broadcast)" } }
        if (-not $mac) { $bad += "$n (MAC unknown)"; continue }
        if ($bc -and -not (Test-WolBroadcast $bc)) { $bc = '' }
        $out += ("{0}={1}@{2}" -f $n, $mac, $bc)
    }
    if ($bad.Count -gt 0) { throw ("Cannot schedule Wake on LAN: " + ($bad -join ', ')) }
    if ($out.Count -eq 0) { throw 'No PCs to wake: discover PCs first (Remote Box).' }
    return ($out -join ';')
}

# Creates / replaces a task. -RunAs User (default): the current user, elevated, only while logged on (no
# password stored). -RunAs System: the SYSTEM account, whether or not anybody is logged on (data/logs then live in
# the SYSTEM profile). (old text:) as the current user, elevated, only while logged on (no
# password is stored). Schedule: Daily | Weekly (+ day) at HH:mm.
function Register-ItbTask {
    param([ValidateSet('UpgradeAll', 'Sync', 'Inventory', 'Wake')][string]$Kind, [ValidateSet('Daily', 'Weekly')][string]$Every = 'Daily', [string]$At = '03:00', [string]$Day = 'Sunday', [ValidateSet('User', 'System')][string]$RunAs = 'User', [string[]]$Pcs = @())
    if ([string]::IsNullOrEmpty($ScriptPath)) { throw 'the script must run from a .ps1 file' }
    if ($At -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw "invalid time '$At' (HH:mm)" }
    $exe = (Get-Process -Id $PID).Path
    $arg = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" -RunTask $Kind"
    if ($Kind -eq 'Wake') { $arg += " -WakeList `"$(Get-ItbWakeList -Pcs $Pcs)`"" }
    $act = New-ScheduledTaskAction -Execute $exe -Argument $arg
    $t = [datetime]::ParseExact($At, 'H:mm', [Globalization.CultureInfo]::InvariantCulture)
    $trg = if ($Every -eq 'Weekly') { New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At $t } else { New-ScheduledTaskTrigger -Daily -At $t }
    # Already running as SYSTEM (agent, remote session, scheduled run): there is no interactive user to run as
    $isSystem = $false; try { $isSystem = [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem } catch { }
    if ($RunAs -eq 'System' -or $isSystem) { $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
    else { $pr = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest }
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstances IgnoreNew
    $name = "ITToolBox - $Kind"
    Register-ScheduledTask -TaskName $name -TaskPath $script:ItbTaskPath -Action $act -Trigger $trg -Principal $pr -Settings $set -Description "ITToolBox v${SCRIPT_VERSION}: $($script:ItbTaskKinds[$Kind])" -Force | Out-Null
    return $name
}

function Unregister-ItbTask { param([string]$Name) Unregister-ScheduledTask -TaskName $Name -TaskPath $script:ItbTaskPath -Confirm:$false -ErrorAction Stop }
function Start-ItbTask { param([string]$Name) Start-ScheduledTask -TaskName $Name -TaskPath $script:ItbTaskPath -ErrorAction Stop }
function Get-ItbTaskLog {
    param([string]$Kind)
    $f = Get-ChildItem -LiteralPath (Get-ItbSubDir 'logs') -Filter "task-$Kind-*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    return $f
}

function Show-ScheduledTasksMenu {
    do {
        Show-Header
        Show-PageTitle "SCHEDULED TASKS (Windows Task Scheduler)"
        $ts = @(Get-ItbTasks)
        if ($ts.Count -eq 0) { Write-Host " No ITToolBox tasks yet." -ForegroundColor DarkGray }
        for ($i = 0; $i -lt $ts.Count; $i++) {
            Write-Host (" [{0}] {1,-26} {2,-9} next: {3,-16} last: {4} (result {5})" -f ($i + 1), $ts[$i].Name, $ts[$i].State, $ts[$i].Next, $ts[$i].Last, $ts[$i].Result) -ForegroundColor White
        }
        Write-Host ""
        Write-Host " Tasks run this script hidden with -RunTask, elevated: as you (while you are logged on) or as SYSTEM (even with nobody logged on)." -ForegroundColor DarkGray
        Write-Host " Each run writes a log in $(Get-ItbSubDir 'logs') and entries in the history." -ForegroundColor DarkGray
        Show-PageFooter "[N] New / replace a task`n[D] Delete a task`n[R] Run a task now`n[L] Show the last log of a task`n[V] Back"
        $k = (Read-Host).Trim().ToUpper()
        if ($k -eq 'V') { return }
        if ($k -eq 'N') {
            $kinds = @($script:ItbTaskKinds.Keys)
            for ($i = 0; $i -lt $kinds.Count; $i++) { Write-Host ("   [{0}] {1}" -f ($i + 1), $script:ItbTaskKinds[$kinds[$i]]) -ForegroundColor White }
            $c = (Read-Host " Task [1-$($kinds.Count)]").Trim()
            if ($c -notmatch '^\d$' -or [int]$c -lt 1 -or [int]$c -gt $kinds.Count) { continue }
            $kind = $kinds[[int]$c - 1]
            $wp = @()
            if ($kind -eq 'Wake') {
                if (-not (Test-ItbOrchestrator)) { Show-Message "Turn the Orchestrator on first (Remote Box): a scheduled Wake on LAN needs it." "Warning"; Wait-KeyPress; continue }
                $wp = @(Select-FleetPcs); if ($wp.Count -eq 0) { continue }
            }
            $ev = if ((Read-Host " [1] Daily  [2] Weekly").Trim() -eq '2') { 'Weekly' } else { 'Daily' }
            $day = 'Sunday'
            if ($ev -eq 'Weekly') { $dd = (Read-Host " Day (Monday..Sunday, ENTER = Sunday)").Trim(); if ($dd -match '^(?i)(monday|tuesday|wednesday|thursday|friday|saturday|sunday)$') { $day = (Get-Culture).TextInfo.ToTitleCase($dd.ToLower()) } }
            $at = (Read-Host " Time HH:mm (ENTER = 03:00)").Trim(); if (-not $at) { $at = '03:00' }
            $ra = 'User'; if ((Read-Host " Run [1] while I am logged on (as me)  [2] even with NOBODY logged on (SYSTEM)").Trim() -eq '2') { $ra = 'System' }
            try { $n = Register-ItbTask -Kind $kind -Every $ev -At $at -Day $day -RunAs $ra -Pcs $wp; Show-Message "Task '$n' saved ($ev $(if ($ev -eq 'Weekly') { $day }) $at)." "Success" } catch { Show-Message "Could not create the task: $($_.Exception.Message)" "Error" }
            Wait-KeyPress; continue
        }
        if (@('D', 'R', 'L') -contains $k) {
            if ($ts.Count -eq 0) { continue }
            $n = (Read-Host " Task number").Trim()
            if ($n -notmatch '^\d+$' -or [int]$n -lt 1 -or [int]$n -gt $ts.Count) { continue }
            $t = $ts[[int]$n - 1]
            try {
                if ($k -eq 'D') { if ((Read-Host " Type YES to delete '$($t.Name)'").Trim().ToUpper() -eq 'YES') { Unregister-ItbTask $t.Name; Show-Message "Deleted." "Success" } }
                elseif ($k -eq 'R') { Start-ItbTask $t.Name; Show-Message "Started in the background: see the log with [L] when it ends." "Success" }
                else {
                    $kind = ($t.Name -replace '^ITToolBox - ', '')
                    $f = Get-ItbTaskLog $kind
                    if ($f) { Write-Host ""; Get-Content -LiteralPath $f.FullName -Tail 40 | ForEach-Object { Write-Host " $_" -ForegroundColor Gray } } else { Show-Message "No log yet." "Info" }
                }
            } catch { Show-Message $_.Exception.Message "Error" }
            Wait-KeyPress
        }
    } while ($true)
}

# Headless run started by a scheduled task: .\ITToolBox.ps1 -RunTask UpgradeAll|Sync|Inventory
# Returns the process exit code (0 = ok).
function Invoke-ItbRunTask {
    param([string]$Kind, [string]$WakeList = '')
    $script:ItbRunTask = $Kind
    $log = Join-Path (Get-ItbSubDir 'logs') ("task-{0}-{1}.log" -f $Kind, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    try { Start-Transcript -LiteralPath $log -Force | Out-Null } catch { }
    $rc = 0
    try {
        Write-Host "ITToolBox v$SCRIPT_VERSION - scheduled task $Kind - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $env:COMPUTERNAME"
        switch ($Kind) {
            'UpgradeAll' {
                if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { throw 'winget is not available' }
                & winget upgrade --all --include-unknown --silent --accept-source-agreements --accept-package-agreements --disable-interactivity
                $c = $LASTEXITCODE
                Write-ItbHistory -Action 'Update all' -Result (Get-ExitResult $c) -Code $c
                if ((Get-ExitResult $c) -eq 'FAILED') { $rc = 1 }
            }
            'Sync' {
                $src = Resolve-CatalogSource $script:SyncSettings.DefaultUrl
                if (-not $src) { throw 'the default catalog source is not valid' }
                if (-not (Test-AutoSafeSource $src)) { throw 'automatic sync needs an https (or local file) source' }
                $b = Get-CatalogBytes -Source $src -Quiet
                if ($null -eq $b -or $b.Length -eq 0) { throw "could not download the catalog ($($script:LastCatalogError))" }
                $e = @{ Json = ((Convert-BytesToText $b) | ConvertFrom-Json); Hash = (Get-Sha256Hex -Bytes $b) }
                Invoke-StartupApps -Src $src -E $e -Auto $true
                Write-ItbHistory -Action 'Sync' -Result 'OK' -Detail $script:SyncSettings.DefaultUrl
            }
            'Inventory' {
                $r = Export-AppInventory -Rows @(Get-AppInventory)
                Write-Host "CSV : $($r.Csv)"; Write-Host "HTML: $($r.Html)"
                Write-ItbHistory -Action 'Inventory' -Result 'OK' -Detail ("{0} apps, {1} installed, {2} updates" -f $r.Total, $r.Installed, $r.Updates)
            }
            'Wake' {
                $n = 0; $fail = 0
                foreach ($it in @("$WakeList" -split ';' | Where-Object { $_ })) {
                    if ($it -notmatch '^([A-Za-z0-9][A-Za-z0-9._-]{0,62})=([0-9A-Fa-f:\-]{12,17})@([0-9.]*)$') { continue }
                    $wn = $Matches[1]; $wm = $Matches[2]; $wb = $Matches[3]
                    $r = Send-WolPacket -Mac $wm -Broadcast $wb
                    Write-Host ("{0}: {1}" -f $wn, $(if ($r.Sent -gt 0) { 'magic packet sent' } else { 'could not send' }))
                    Write-ItbHistory -Action 'Scheduled wake' -Result $(if ($r.Sent -gt 0) { 'OK' } else { 'FAILED' }) -Target $wn -Detail $wm
                    if ($r.Sent -gt 0) { $n++ } else { $fail++ }
                }
                if ($n -eq 0) { throw 'no magic packet could be sent' }
                if ($fail -gt 0) { $rc = 1 }
            }
            default { throw "unknown task '$Kind' (UpgradeAll, Sync, Inventory, Wake)" }
        }
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)"
        Write-ItbHistory -Action $Kind -Result 'FAILED' -Detail $_.Exception.Message
        $rc = 2
    } finally {
        try { Stop-Transcript | Out-Null } catch { }
        # keep the 30 newest logs per task
        try { Get-ChildItem -LiteralPath (Get-ItbSubDir 'logs') -Filter "task-$Kind-*.log" | Sort-Object LastWriteTime -Descending | Select-Object -Skip 30 | Remove-Item -Force } catch { }
    }
    return $rc
}

# ---- remote deployment (WinRM) ----------------------------------------------------------
# Runs on each remote PC. winget is resolved from WindowsApps when it is not on the PATH of
# the remote session; downloads are verified with SHA-256 when the catalog has one.
$script:RemoteDeploySb = {
    param($Items, [string]$Verb)
    $ProgressPreference = 'SilentlyContinue'
    $wg = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source
    if (-not $wg) {
        $wg = Get-ChildItem "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    function RunDl($u, $p, $sh) {
        $ext = [IO.Path]::GetExtension(([Uri]$u).AbsolutePath).ToLowerInvariant(); if ($ext -notin '.msi', '.exe') { $ext = '.exe' }
        $f = Join-Path $env:TEMP ("itb_" + [Guid]::NewGuid().ToString('N') + $ext)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
            (New-Object Net.WebClient).DownloadFile($u, $f)
            if ($sh) { $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant(); if ($h -ne $sh) { return @{ Code = $null; Detail = "SHA-256 mismatch ($h)" } } }
            if ($ext -eq '.msi') { $a = if ($p -match '(?i)(^|\s)/(qn|quiet|passive)') { $p } else { "/qn /norestart $p".Trim() }; $c = (Start-Process msiexec.exe -ArgumentList "/i `"$f`" $a" -Wait -PassThru).ExitCode }
            else { $a = if ($p) { $p } else { '/S /quiet /norestart' }; $c = (Start-Process $f -ArgumentList $a -Wait -PassThru).ExitCode }
            return @{ Code = $c; Detail = '' }
        } catch { return @{ Code = $null; Detail = $_.Exception.Message } } finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    }
    if ($Verb -eq 'UpgradeAll') {
        $r = @{ Code = $null; Detail = '' }
        try {
            if (-not $wg) { throw 'winget not found on this PC' }
            $o = & $wg upgrade --all --silent --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1 | Out-String
            $r.Code = $LASTEXITCODE; $r.Detail = (($o -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '').Trim()
        } catch { $r.Detail = $_.Exception.Message }
        [pscustomobject]@{ Computer = $env:COMPUTERNAME; Name = 'All apps'; ID = 'winget upgrade --all'; Code = $r.Code; Detail = $r.Detail }
        return
    }
    foreach ($it in @($Items)) {
        $r = @{ Code = $null; Detail = '' }
        try {
            if ($it.Prereq -and $Verb -eq 'Install') {
                if ($it.Prereq.Type -eq 'Winget' -and $wg) { & $wg install --id $it.Prereq.ID --exact --silent --accept-source-agreements --accept-package-agreements --disable-interactivity | Out-Null }
                elseif ($it.Prereq.Type -eq 'Download') { [void](RunDl $it.Prereq.ID $it.Prereq.Params $it.Prereq.Sha256) }
            }
            if ($it.Type -eq 'Winget' -or $it.Type -eq 'MSStore') {
                if (-not $wg) { throw 'winget not found on this PC' }
                $src = if ($it.Type -eq 'MSStore') { @('--source', 'msstore') } else { @() }
                $wa2 = @($Verb.ToLower(), '--id', $it.ID, '--exact') + $src + @('--silent', '--accept-source-agreements', '--disable-interactivity')
                if ($Verb -eq 'Install') { $wa2 += '--accept-package-agreements' }
                $o = & $wg @wa2 2>&1 | Out-String
                $r.Code = $LASTEXITCODE; $r.Detail = (($o -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '').Trim()
            } elseif ($it.Type -eq 'Download' -and $Verb -eq 'Install') { $r = RunDl $it.Url $it.Params $it.Sha256 }
            elseif ($Verb -eq 'Uninstall' -and $it.Type -eq 'Download') {
                $m = if ($it.UninstallMatch) { $it.UninstallMatch } else { "*$($it.Name)*" }
                if ($m -match '^\{[0-9A-Fa-f\-]{36}\}$') { $r.Code = (Start-Process msiexec.exe -ArgumentList "/x $m /qn /norestart" -Wait -PassThru).ExitCode }
                else {
                    $e = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like $m })
                    if ($e.Count -ne 1) { throw "$($e.Count) installed programs match '$m' (set an exact 'Uninstall match')" }
                    $cmd = if ($e[0].QuietUninstallString) { $e[0].QuietUninstallString } else { $e[0].UninstallString }
                    if ($cmd -match '(?i)msiexec' -and $cmd -notmatch '(?i)/(qn|quiet|passive)') { $cmd = ($cmd -replace '(?i)/I\s*\{', '/X{') + ' /qn /norestart' }
                    cmd /c $cmd | Out-Null; $r.Code = $LASTEXITCODE
                }
            } else { throw "type $($it.Type) is not supported remotely" }
        } catch { $r.Detail = $_.Exception.Message }
        [pscustomobject]@{ Computer = $env:COMPUTERNAME; Name = $it.Name; ID = $it.ID; Code = $r.Code; Detail = $r.Detail }
    }
}

# Parses "pc1, pc2 pc3" / one per line / @C:\list.txt into a unique list of names.
function ConvertTo-ComputerList {
    param([string]$Text)
    $t = "$Text".Trim()
    if ($t.StartsWith('@')) { $p = $t.Substring(1).Trim('"'); if (Test-Path -LiteralPath $p) { $t = (Get-Content -LiteralPath $p -Raw) } else { return @() } }
    return @($t -split '[,;\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$' } | Select-Object -Unique)
}

# Deploys apps to remote PCs over WinRM. Asks for alternate credentials when -AskCredential
# (Read-Host, so it also works from the Web UI). Returns the result rows.
function Invoke-RemoteDeploy {
    param([string[]]$Computers, [object[]]$Apps, [ValidateSet('Install', 'Uninstall', 'UpgradeAll')][string]$Verb = 'Install', [switch]$AskCredential, [pscredential]$Credential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Invoke-RemoteDeploy' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ }); $apps = @($Apps | Where-Object { $_ })
    if ($pcs.Count -eq 0 -or ($apps.Count -eq 0 -and $Verb -ne 'UpgradeAll')) { Show-Message "Nothing to deploy (no computers or no apps)." "Warning"; return @() }
    $cred = $Credential
    if ($AskCredential -and -not $cred) {
        $u = (Read-Host " User for the remote PCs (DOMAIN\user)").Trim()
        if ($u) { $pw = Read-Host " Password" -AsSecureString; $cred = New-Object System.Management.Automation.PSCredential($u, $pw) }
    }
    # Items: GitHub assets are resolved here once; Script apps are skipped.
    $items = @()
    foreach ($a in $apps) {
        $it = @{ Name = "$($a.Name)"; ID = "$($a.ID)"; Type = "$($a.Type)"; Params = "$($a.Params)"; Sha256 = "$($a.Sha256)"; UninstallMatch = "$($a.UninstallMatch)"; Url = ''; Prereq = $null }
        if ($a.Type -eq 'Download') { $it.Url = "$($a.ID)" }
        if ($a.Type -eq 'GitHub') {
            if ($Verb -eq 'Install') { try { $g = Resolve-GitHubAsset -Spec $a.ID; $it.Type = 'Download'; $it.Url = $g.Url; $it.Sha256 = $g.Sha256 } catch { Show-Message "$($a.Name): $($_.Exception.Message)" "Error"; continue } }
            else { $it.Type = 'Download' }
        }
        if ($a.Type -eq 'Script') { Show-Message "$($a.Name): remote install scripts are not deployed remotely (skipped)." "Warning"; continue }
        if ($a.Prereq -and @('Winget', 'Download') -contains "$($a.Prereq.Type)") { $it.Prereq = @{ Type = "$($a.Prereq.Type)"; ID = "$($a.Prereq.ID)"; Params = "$($a.Prereq.Params)"; Sha256 = "$($a.Prereq.Sha256)" } }
        $items += $it
    }
    if ($Verb -eq 'UpgradeAll') { $items = @(@{ Name = 'All apps'; ID = 'winget upgrade --all' }) }
    if ($items.Count -eq 0) { return @() }
    Initialize-FleetClient -Targets $pcs
    # 1) which PCs answer WinRM
    $ok = @(); $rows = @(); $i = 0
    foreach ($pc in $pcs) {
        $i++; Show-Progress -Activity 'Remote deployment' -Status ("Checking WinRM {0}/{1}: {2}" -f $i, $pcs.Count, $pc) -Percent ([int]($i * 20 / $pcs.Count)) -Id 6
        try { $wa = @{ ComputerName = $pc; ErrorAction = 'Stop' }; if ($cred) { $wa.Credential = $cred; $wa.Authentication = 'Default' }; [void](Test-WSMan @wa); $ok += $pc }
        catch { $em = "$($_.Exception.Message)".Split("`n")[0]; $hint = Get-WinrmHint $em; Write-Host "  [X] $pc : WinRM not reachable ($em)" -ForegroundColor Red; if ($hint) { Write-Host "      -> $hint" -ForegroundColor Yellow }; foreach ($it in $items) { $rows += [pscustomobject]@{ Computer = $pc; Name = $it.Name; ID = $it.ID; Code = $null; Detail = $(if ($hint) { "WinRM not reachable: $hint" } else { 'WinRM not reachable' }) } } }
    }
    # 2) run on all reachable PCs in parallel (background job), with live progress
    if ($ok.Count -gt 0) {
        Write-Host (" {0} on {1} PC(s): {2}" -f $(if ($Verb -eq 'Install') { 'Installing' } elseif ($Verb -eq 'UpgradeAll') { 'Updating' } else { 'Uninstalling' }), $ok.Count, (($items | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Cyan
        $ia = @{ ComputerName = $ok; ScriptBlock = $script:RemoteDeploySb; ArgumentList = @(, $items) + @($Verb); AsJob = $true; ThrottleLimit = 16 }
        if ($cred) { $ia.Credential = $cred }
        $job = Invoke-Command @ia
        $t0 = [datetime]::UtcNow
        try {
            while ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') {
                $done = @($job.ChildJobs | Where-Object { $_.State -ne 'Running' -and $_.State -ne 'NotStarted' }).Count
                Show-Progress -Activity 'Remote deployment' -Status ("{0}/{1} PC(s) finished - {2}" -f $done, $ok.Count, (Format-Elapsed ([datetime]::UtcNow - $t0).TotalSeconds)) -Percent (20 + [int]($done * 80 / $ok.Count)) -Id 6
                if ($global:ITB_ProgressHook -and (Get-Command UI-CheckCancel -ErrorAction SilentlyContinue)) { try { UI-CheckCancel } catch { Stop-Job $job; throw } }
                Start-Sleep -Milliseconds 500
            }
            $rows += @(Receive-Job $job -ErrorAction SilentlyContinue -ErrorVariable rerr | Select-Object Computer, Name, ID, Code, Detail)
            foreach ($cj in @($job.ChildJobs | Where-Object { $_.State -eq 'Failed' })) {
                $why = "$($cj.JobStateInfo.Reason.Message)".Split("`n")[0]
                foreach ($it in $items) { $rows += [pscustomobject]@{ Computer = $cj.Location; Name = $it.Name; ID = $it.ID; Code = $null; Detail = $why } }
            }
        } finally { Remove-Job $job -Force -ErrorAction SilentlyContinue; Complete-Progress -Id 6 }
    } else { Complete-Progress -Id 6 }
    # 3) report + history
    Write-Host ""
    foreach ($r in $rows) {
        $res = Get-ExitResult $r.Code
        Write-ItbHistory -Action "Remote $($Verb.ToLower())" -App @{ Name = $r.Name; ID = $r.ID; Type = '' } -Result $res -Code $r.Code -Detail $r.Detail -Target $r.Computer
        $col = switch ($res) { 'OK' { 'Green' } 'NO CHANGE' { 'Gray' } default { 'Red' } }
        Write-Host ("  {0,-18} {1,-28} {2,-9} {3}" -f $r.Computer, $r.Name, $res, $(if ($null -ne $r.Code) { "code $($r.Code) " } else { '' }) + $r.Detail) -ForegroundColor $col
    }
    $nOk = @($rows | Where-Object { (Get-ExitResult $_.Code) -ne 'FAILED' -and (Get-ExitResult $_.Code) -ne 'UNKNOWN' }).Count
    Show-Message ("Remote deployment finished: {0} of {1} result(s) OK." -f $nOk, $rows.Count) $(if ($nOk -eq $rows.Count) { 'Success' } else { 'Warning' })
    return $rows
}

function Show-RemoteDeployMenu {
    param([object[]]$Apps, [string]$Verb = 'Install')
    Show-Header
    Show-PageTitle "DEPLOY TO OTHER PCs (WinRM)"
    Write-Host " Apps: $((@($Apps) | ForEach-Object { $_.Name }) -join ', ')" -ForegroundColor White
    Write-Host ""
    Write-Host " Needs PowerShell remoting on the targets: run [Remote Box] > agent mode on each one (or Enable-PSRemoting / GPO)," -ForegroundColor DarkGray
    Write-Host " an admin account on them" -ForegroundColor DarkGray
    Write-Host " and winget installed there for Winget / Store apps. Downloads run on each PC (SHA-256 checked)." -ForegroundColor DarkGray
    $t = (Read-Host " Computers (comma / space separated, @C:\path\list.txt, or ENTER = choose from the discovered PCs)").Trim()
    if (-not $t) { $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { return } }
    else { $pcs = @(ConvertTo-ComputerList $t) }
    if ($pcs.Count -eq 0) { Show-Message "No valid computer names." "Error"; Wait-KeyPress; return }
    $ac = Read-FleetAuthChoice
    if ((Read-Host (" {0} {1} app(s) on {2} PC(s). Type YES to continue" -f $Verb, @($Apps).Count, $pcs.Count)).Trim().ToUpper() -ne 'YES') { return }
    [void](Invoke-RemoteDeploy -Computers $pcs -Apps $Apps -Verb $Verb -Auth $ac)
    Wait-KeyPress
}

