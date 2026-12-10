# ============================================================================
# MODULE 9c: REMOTE PCs - AGENT MODE AND ORCHESTRATOR (v4.16.0)
#
# Two roles, both inside this script:
#   AGENT        "Prepare this PC to receive orders": Enable-ItbAgent turns on PowerShell remoting
#                (WinRM), opens the firewall for the orchestrator only, keeps a copy of the script
#                in ProgramData and registers a SYSTEM task that runs `ITToolBox.ps1 -Agent` at boot.
#                That hidden process only answers discovery (UDP 47820); orders travel over WinRM,
#                authenticated with Windows accounts (no extra secret, nothing new to protect).
#   ORCHESTRATOR Find-ItbPcs broadcasts a discovery request, lists the PCs running ITToolBox
#                (known PCs are kept in fleet\known.json) and Show-FleetMenu deploys to them
#                (Invoke-RemoteDeploy, Module 9b): install, uninstall, update all.
# Functions: Get-ItbAgentConfig, Get-ItbBeaconInfo, Start-ItbBeacon, Invoke-ItbAgentMain (-Agent),
#   Enable-ItbAgent, Disable-ItbAgent, Get-ItbAgentStatus, Find-ItbPcs, ConvertTo-FleetTargets,
#   Get-FleetPcs, Save-FleetPcs, Add-FleetPc, Remove-FleetPc, Test-FleetPc, Initialize-FleetClient,
#   Select-FleetPcs, Show-FleetMenu, Show-FleetAgentMenu, Show-FleetGuide, Get-FleetGuideLines
# ============================================================================

$script:ItbBeaconPort = 47820
$script:ItbAgentTask  = 'ITToolBox Agent'
$script:ItbAgentPath  = '\ITToolBox-Agent\'
$script:ItbAgentRule  = 'ITToolBox Agent discovery'

function Get-ItbAgentDir {
    $d = if ($env:ITB_AGENT_DIR) { $env:ITB_AGENT_DIR } else { Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'ITToolBox\Agent' }
    if (-not (Test-Path -LiteralPath $d)) { try { New-Item -ItemType Directory -Path $d -Force | Out-Null } catch { } }
    return $d
}
function Test-FleetAdmin {
    try { return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { return $false }
}
function Get-ItbAgentPort { if ($env:ITB_AGENT_PORT -match '^\d{4,5}$') { return [int]$env:ITB_AGENT_PORT } return $script:ItbBeaconPort }

# agent.json: { Group, AllowFrom }. Group = optional label; AllowFrom = firewall scope (LocalSubnet | Any | IPs / CIDRs)
function Get-ItbAgentConfig {
    $c = @{ Group = ''; AllowFrom = 'LocalSubnet' }
    try {
        $f = Join-Path (Get-ItbAgentDir) 'agent.json'
        if (Test-Path -LiteralPath $f) {
            $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
            if ($j.Group) { $c.Group = "$($j.Group)" }
            if ($j.AllowFrom) { $c.AllowFrom = "$($j.AllowFrom)" }
        }
    } catch { }
    return $c
}

# IPv4 networks of this PC: Ip, Mask, Broadcast (directed broadcast of each subnet).
function Get-ItbLocalNets {
    $r = @()
    try {
        foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up -or $ni.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or -not $ua.IPv4Mask) { continue }
                $ip = $ua.Address.GetAddressBytes(); $m = $ua.IPv4Mask.GetAddressBytes()
                if ($ip[0] -eq 169 -and $ip[1] -eq 254) { continue }
                $b = @(0..3 | ForEach-Object { [int]$ip[$_] -bor (255 - [int]$m[$_]) })
                $r += [pscustomobject]@{ Ip = $ua.Address.ToString(); Mask = $ua.IPv4Mask.ToString(); Broadcast = ($b -join '.') }
            }
        }
    } catch { }
    return @($r)
}

# "10.0.0.0/24, 192.168.1.5, srv01" -> IPs and names (CIDR /22 .. /32 expanded; bigger ranges are refused)
function ConvertTo-FleetTargets {
    param([string]$Text)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($x in @("$Text" -split '[,;\s]+' | Where-Object { $_ })) {
        if ($x -match '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
            $ipS = $Matches[1]; $p = [int]$Matches[2]
            $ipo = $null
            if ($p -lt 22 -or $p -gt 32 -or -not [Net.IPAddress]::TryParse($ipS, [ref]$ipo)) { continue }
            $by = $ipo.GetAddressBytes()
            [uint64]$n = ([uint64]$by[0] -shl 24) -bor ([uint64]$by[1] -shl 16) -bor ([uint64]$by[2] -shl 8) -bor [uint64]$by[3]
            [uint64]$mask = (([uint64]4294967295) -shl (32 - $p)) -band ([uint64]4294967295)
            [uint64]$net = $n -band $mask
            $cnt = [uint64][math]::Pow(2, 32 - $p)
            $first = if ($p -ge 31) { 0 } else { 1 }; $last = if ($p -ge 31) { $cnt - 1 } else { $cnt - 2 }
            for ([uint64]$k = $first; $k -le $last; $k++) {
                $v = $net + $k
                $out.Add(('{0}.{1}.{2}.{3}' -f (($v -shr 24) -band 255), (($v -shr 16) -band 255), (($v -shr 8) -band 255), ($v -band 255)))
            }
        }
        elseif ($x -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') { $out.Add($x) }
    }
    return @($out | Select-Object -Unique)
}

# ---- agent side -------------------------------------------------------------------------------
# What this PC answers to a discovery request (JSON). No secrets: name, version, OS, addresses, WinRM state.
function Get-ItbBeaconInfo {
    param([string]$Group = '')
    $winrm = $false
    try { $s = Get-Service -Name WinRM -ErrorAction Stop; $winrm = ($s.Status -eq 'Running') } catch { }
    $fq = ''; try { $fq = [Net.Dns]::GetHostEntry([Environment]::MachineName).HostName } catch { }
    $nic = & $script:ItbNicSb
    return [ordered]@{
        Tool = 'ITToolBox'; Proto = 1; Host = [Environment]::MachineName; Fqdn = $fq; Version = $SCRIPT_VERSION
        OS = [Environment]::OSVersion.VersionString; Ips = @((Get-ItbLocalNets) | ForEach-Object { $_.Ip })
        WinRM = $winrm; Admin = (Test-FleetAdmin); Group = $Group; Mac = "$($nic.Mac)"; Bcast = "$($nic.Bcast)"
    }
}

# UDP responder. Answers "ITB-DISCOVER 1 [group]" (unicast, to the sender). An agent with a Group only
# answers requests that carry the same group. -MaxSeconds 0 = forever.
function Start-ItbBeacon {
    param([int]$Port = (Get-ItbAgentPort), [string]$Group = '', [int]$MaxSeconds = 0, [string]$LogFile = '')
    $sock = New-Object Net.Sockets.UdpClient
    $sock.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::Socket, [Net.Sockets.SocketOptionName]::ReuseAddress, $true)
    $sock.Client.Bind((New-Object Net.IPEndPoint([Net.IPAddress]::Any, $Port)))
    $sock.Client.ReceiveTimeout = 1000
    $t0 = [datetime]::UtcNow; $answered = 0
    try {
        while ($true) {
            if ($MaxSeconds -gt 0 -and ([datetime]::UtcNow - $t0).TotalSeconds -ge $MaxSeconds) { break }
            $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
            try { $b = $sock.Receive([ref]$ep) } catch { continue }
            try {
                if ($b.Length -gt 200) { continue }
                $req = [Text.Encoding]::ASCII.GetString($b).Trim()
                if ($req -notmatch '^ITB-DISCOVER 1(?: (.{0,64}))?$') { continue }
                $rg = if ($Matches[1]) { $Matches[1].Trim() } else { '' }
                if ($Group -and $rg -ne $Group) { continue }
                $out = [Text.Encoding]::UTF8.GetBytes(((Get-ItbBeaconInfo -Group $Group) | ConvertTo-Json -Compress))
                [void]$sock.Send($out, $out.Length, $ep)
                $answered++
                if ($LogFile) { Add-Content -LiteralPath $LogFile -Value ("{0} answered {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $ep.Address) -ErrorAction SilentlyContinue }
            } catch { }
        }
    } finally { try { $sock.Close() } catch { } }
    return $answered
}

# Entry point of `ITToolBox.ps1 -Agent` (hidden, started by the SYSTEM task). Never returns on its own.
function Invoke-ItbAgentMain {
    $cfg = Get-ItbAgentConfig
    $log = Join-Path (Get-ItbAgentDir) 'agent.log'
    try { if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 1MB) { Move-Item -LiteralPath $log -Destination "$log.old" -Force } } catch { }
    $max = 0; if ($env:ITB_AGENT_MAX -match '^\d{1,5}$') { $max = [int]$env:ITB_AGENT_MAX }
    Add-Content -LiteralPath $log -Value ("{0} agent v{1} started (port {2}, group '{3}')" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $SCRIPT_VERSION, (Get-ItbAgentPort), $cfg.Group) -ErrorAction SilentlyContinue
    while ($true) {
        try { [void](Start-ItbBeacon -Group $cfg.Group -MaxSeconds $max -LogFile $log); if ($max -gt 0) { break } }
        catch { Add-Content -LiteralPath $log -Value ("{0} error: {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $_.Exception.Message) -ErrorAction SilentlyContinue; Start-Sleep -Seconds 10 }
    }
    return 0
}

function Invoke-FleetStep {
    param([string]$Text, [scriptblock]$Do, [System.Collections.ArrayList]$Log)
    try { $d = & $Do; Write-Host ("  [OK] {0}" -f $Text) -ForegroundColor Green; [void]$Log.Add([pscustomobject]@{ Step = $Text; Ok = $true; Detail = "$d" }) }
    catch { $m = "$($_.Exception.Message)".Split("`n")[0]; Write-Host ("  [X]  {0}: {1}" -f $Text, $m) -ForegroundColor Red; [void]$Log.Add([pscustomobject]@{ Step = $Text; Ok = $false; Detail = $m }) }
}

# Prepares THIS PC to receive orders. -AllowFrom: LocalSubnet (default) | Any | "10.0.0.5,10.0.1.0/24".
# -Workgroup: also sets LocalAccountTokenFilterPolicy=1 (needed to administer a PC that is not in a domain
# with a LOCAL admin account). Returns the step log.
function Enable-ItbAgent {
    param([string]$Group = '', [string]$AllowFrom = 'LocalSubnet', [switch]$Workgroup)
    if (Test-ItbOrchestrator) { throw 'This PC is an Orchestrator. Turn Orchestrator off first (Remote Box): a PC is either Orchestrator or Agent, never both.' }
    if (-not (Test-FleetAdmin)) { throw 'Run ITToolBox as Administrator to prepare this PC.' }
    if ([string]::IsNullOrEmpty($ScriptPath)) { throw 'The script must run from a .ps1 file (not pasted in the console).' }
    $Group = "$Group".Trim(); if ($Group.Length -gt 64 -or $Group -match '[^\x20-\x7E]') { throw 'Invalid group name (max. 64 ASCII characters).' }
    $AllowFrom = "$AllowFrom".Trim(); if (-not $AllowFrom) { $AllowFrom = 'LocalSubnet' }
    if ($AllowFrom -notmatch '^(LocalSubnet|Any|[0-9\.\/,\s]+)$') { throw "Invalid scope '$AllowFrom' (LocalSubnet, Any or IPs / CIDRs)." }
    $ra = @($AllowFrom -split '[,\s]+' | Where-Object { $_ })
    $dir = Get-ItbAgentDir; $dest = Join-Path $dir 'ITToolBox.ps1'; $port = Get-ItbAgentPort
    $log = New-Object System.Collections.ArrayList
    Write-Host ""
    Invoke-FleetStep 'Enable PowerShell remoting (WinRM)' { Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null } $log
    Invoke-FleetStep "WinRM firewall rule: only from $AllowFrom" {
        $rules = @(Get-NetFirewallRule -Name 'WINRM-HTTP-In-TCP*' -ErrorAction Stop)
        if ($rules.Count -eq 0) { throw 'WinRM firewall rules not found' }
        $rules | Set-NetFirewallRule -RemoteAddress $ra -Enabled True -ErrorAction Stop
    } $log
    Invoke-FleetStep "Firewall rule for discovery (UDP $port) from $AllowFrom" {
        Get-NetFirewallRule -DisplayName $script:ItbAgentRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule -DisplayName $script:ItbAgentRule -Direction Inbound -Protocol UDP -LocalPort $port -Action Allow -Profile Any -RemoteAddress $ra | Out-Null
    } $log
    if ($Workgroup) {
        Invoke-FleetStep 'Workgroup: allow remote local administrators (LocalAccountTokenFilterPolicy=1)' {
            Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name LocalAccountTokenFilterPolicy -Value 1 -Type DWord -Force
        } $log
    }
    Invoke-FleetStep "Microsoft Defender: exclude the agent folder (so the script copy is not blocked)" {
        if (-not (Get-Command Add-MpPreference -ErrorAction SilentlyContinue)) { return 'Defender cmdlets not available (other antivirus?): add the exclusion by hand' }
        try { Add-MpPreference -ExclusionPath $dir -ErrorAction Stop; return "excluded: $dir" }
        catch { return "could not add it ($("$($_.Exception.Message)".Split("`n")[0])): add the exclusion by hand if the agent is blocked" }
    } $log
    Invoke-FleetStep "Copy this script to $dest" {
        if ((Resolve-Path -LiteralPath $ScriptPath).Path -ne $dest) { Copy-Item -LiteralPath $ScriptPath -Destination $dest -Force }
        $cfgJson = ([ordered]@{ Group = $Group; AllowFrom = $AllowFrom; Workgroup = [bool]$Workgroup; Version = $SCRIPT_VERSION; Enabled = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') } | ConvertTo-Json)
        [IO.File]::WriteAllText((Join-Path $dir 'agent.json'), $cfgJson, (New-Object Text.UTF8Encoding($false)))
    } $log
    Invoke-FleetStep "Register the startup task '$($script:ItbAgentTask)' (SYSTEM) and start it" {
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $act = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dest`" -Agent"
        $trg = New-ScheduledTaskTrigger -AtStartup
        $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -Action $act -Trigger $trg -Principal $pr -Settings $set -Description "ITToolBox v${SCRIPT_VERSION} agent: answers discovery, orders arrive over WinRM" -Force | Out-Null
        Stop-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction SilentlyContinue
        Start-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction Stop
    } $log
    $bad = @($log | Where-Object { -not $_.Ok }).Count
    Write-Host ""
    if ($bad -eq 0) { Show-Message "This PC is ready to receive orders (agent mode ON). Discover it from the orchestrator with [1]." "Success" }
    else { Show-Message "$bad step(s) failed - see above." "Warning" }
    Write-ItbHistory -Action 'Agent enable' -Result $(if ($bad -eq 0) { 'OK' } else { 'FAILED' }) -Detail "scope=$AllowFrom group=$Group"
    return @($log)
}

# Turns agent mode off. -DisableRemoting also turns WinRM off (Disable-PSRemoting).
function Disable-ItbAgent {
    param([switch]$DisableRemoting)
    if (-not (Test-FleetAdmin)) { throw 'Run ITToolBox as Administrator.' }
    $log = New-Object System.Collections.ArrayList
    Write-Host ""
    Invoke-FleetStep 'Stop and remove the startup task' {
        Stop-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -Confirm:$false -ErrorAction Stop
    } $log
    Invoke-FleetStep 'Remove the discovery firewall rule' { Get-NetFirewallRule -DisplayName $script:ItbAgentRule -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop } $log
    Invoke-FleetStep 'Revert the workgroup setting (if it was set by agent mode)' {
        $f = Join-Path (Get-ItbAgentDir) 'agent.json'
        if ((Test-Path -LiteralPath $f) -and ((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).Workgroup -eq $true)) {
            Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name LocalAccountTokenFilterPolicy -ErrorAction Stop
        }
    } $log
    Invoke-FleetStep 'Remove the Defender exclusion of the agent folder' {
        if (Get-Command Remove-MpPreference -ErrorAction SilentlyContinue) { try { Remove-MpPreference -ExclusionPath (Get-ItbAgentDir) -ErrorAction Stop } catch { } }
    } $log
    Invoke-FleetStep 'Remove the agent folder' { Remove-Item -LiteralPath (Get-ItbAgentDir) -Recurse -Force -ErrorAction Stop } $log
    if ($DisableRemoting) { Invoke-FleetStep 'Disable PowerShell remoting' { Disable-PSRemoting -Force | Out-Null } $log }
    Write-Host ""
    Show-Message "Agent mode OFF.$(if (-not $DisableRemoting) { ' (WinRM stays on; use the option to turn it off too.)' })" "Success"
    Write-ItbHistory -Action 'Agent disable' -Result 'OK'
    return @($log)
}

# Stops the agent service (the startup task and the -Agent process) WITHOUT uninstalling anything: it
# starts again at the next boot or with Start-ItbAgentService. Uninstall = Disable-ItbAgent.
function Stop-ItbAgentService {
    if (-not (Test-FleetAdmin)) { throw 'Run ITToolBox as Administrator.' }
    $log = New-Object System.Collections.ArrayList
    Invoke-FleetStep 'Stop the agent service (startup task)' {
        Stop-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction Stop
    } $log
    Invoke-FleetStep 'Stop any leftover agent process' {
        $f = [IO.Path]::GetFullPath((Join-Path (Get-ItbAgentDir) 'ITToolBox.ps1'))
        foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '-Agent\b' -and $_.CommandLine -like "*$f*" -and [int]$_.ProcessId -ne $PID })) { & taskkill.exe /PID $p.ProcessId /T /F 2>&1 | Out-Null }
    } $log
    Write-ItbHistory -Action 'Agent stop' -Result 'OK'
    return @($log)
}
function Start-ItbAgentService {
    if (-not (Test-FleetAdmin)) { throw 'Run ITToolBox as Administrator.' }
    $log = New-Object System.Collections.ArrayList
    Invoke-FleetStep 'Start the agent service (startup task)' {
        Start-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction Stop
    } $log
    Write-ItbHistory -Action 'Agent start' -Result 'OK'
    return @($log)
}

# State of agent mode on this PC (read only).
function Get-ItbAgentStatus {
    $cfg = Get-ItbAgentConfig
    $o = [ordered]@{ Task = 'Not installed'; Running = $false; WinRM = $false; Firewall = $false; Script = $false; Listening = $false; Group = $cfg.Group; AllowFrom = $cfg.AllowFrom; Admin = (Test-FleetAdmin); Version = '' }
    try { $t = Get-ScheduledTask -TaskName $script:ItbAgentTask -TaskPath $script:ItbAgentPath -ErrorAction Stop; $o.Task = "$($t.State)"; $o.Running = ($t.State -eq 'Running') } catch { }
    try { $o.WinRM = ((Get-Service -Name WinRM -ErrorAction Stop).Status -eq 'Running') -and [bool](Test-WSMan -ErrorAction Stop) } catch { }
    try { $o.Firewall = [bool](Get-NetFirewallRule -DisplayName $script:ItbAgentRule -ErrorAction Stop | Where-Object { $_.Enabled -eq 'True' }) } catch { }
    $f = Join-Path (Get-ItbAgentDir) 'ITToolBox.ps1'
    if (Test-Path -LiteralPath $f) { $o.Script = $true; try { $m = [regex]::Match([IO.File]::ReadAllText($f), '\$SCRIPT_VERSION\s*=\s*"([\d.]+)"'); if ($m.Success) { $o.Version = $m.Groups[1].Value } } catch { } }
    if (-not $o.Script -and $o.Task -ne 'Not installed') { $o.Task += ' (agent script missing: antivirus may have quarantined it - check Windows Security > Protection history)' }
    try { $o.Listening = (@(Find-ItbPcs -Seconds 1 -NoBroadcast -Extra @('127.0.0.1') -NoSave -Group $cfg.Group).Count -gt 0) } catch { }
    return [pscustomobject]$o
}

# ---- orchestrator side -------------------------------------------------------------------------
function Get-FleetFile { return (Join-Path (Get-ItbSubDir 'fleet') 'known.json') }
function Get-FleetPcs {
    try {
        $f = Get-FleetFile
        if (Test-Path -LiteralPath $f) { return @((Get-Content -LiteralPath $f -Raw | ConvertFrom-Json) | Where-Object { $_.Name }) }
    } catch { }
    return @()
}
function Save-FleetPcs {
    param([object[]]$Pcs)
    $rows = @($Pcs | Where-Object { $_ } | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Target = "$($_.Target)"; Ip = "$($_.Ip)"; Version = "$($_.Version)"; OS = "$($_.OS)"; WinRM = [bool]$_.WinRM; Group = "$($_.Group)"; LastSeen = "$($_.LastSeen)"; Manual = [bool]$_.Manual; Mac = "$(ConvertTo-WolMac "$($_.Mac)")"; Bcast = "$($_.Bcast)"; Cred = "$($_.Cred)" } })
    [IO.File]::WriteAllText((Get-FleetFile), (ConvertTo-Json -InputObject @($rows) -Depth 4), (New-Object Text.UTF8Encoding($false)))
    Sync-FleetWol
}
function Add-FleetPc {
    param([string]$Name)
    $n = "$Name".Trim()
    if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') { throw "Invalid name or IP '$n'." }
    $all = @(Get-FleetPcs)
    if ($all | Where-Object { $_.Name -ieq $n -or $_.Target -ieq $n -or $_.Ip -eq $n }) { return }
    $all += [pscustomobject]@{ Name = $n; Target = $n; Ip = $(if ($n -match '^\d+\.\d+\.\d+\.\d+$') { $n } else { '' }); Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = ''; Bcast = '' }
    Save-FleetPcs $all
}
function Remove-FleetPc {
    param([string[]]$Names)
    Save-FleetPcs @(Get-FleetPcs | Where-Object { $Names -inotcontains $_.Name })
}

# ---- Remote Box (v4.18.0): role, wake, power, remote scripts ------------------------------------
# A PC is EITHER Orchestrator (controls others) OR Agent (is controlled), never both.
function Get-ItbRoleFile { return (Join-Path (Get-ItbSubDir 'fleet') 'role.json') }
function Test-ItbAgentInstalled {
    try { $f = Join-Path (Get-ItbAgentDir) 'agent.json'; if (Test-Path -LiteralPath $f) { return [bool](Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).Enabled } } catch { }
    return $false
}
function Test-ItbOrchestrator {
    try { $f = Get-ItbRoleFile; if (Test-Path -LiteralPath $f) { return [bool](Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).Orchestrator } } catch { }
    return $false
}
function Get-ItbRole {
    if (Test-ItbAgentInstalled) { return 'Agent' }
    if (Test-ItbOrchestrator) { return 'Orchestrator' }
    return 'None'
}
# Returns $null when done, or the reason it was refused.
function Set-ItbOrchestrator {
    param([bool]$On)
    if ($On -and (Test-ItbAgentInstalled)) { return 'This PC is an Agent. Turn agent mode off first: a PC is either Orchestrator or Agent, never both.' }
    try { [IO.File]::WriteAllText((Get-ItbRoleFile), (ConvertTo-Json -InputObject ([ordered]@{ Orchestrator = $On; Changed = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') })), (New-Object Text.UTF8Encoding($false))) }
    catch { return "Could not save the role: $($_.Exception.Message)" }
    Write-ItbHistory -Action $(if ($On) { 'Orchestrator on' } else { 'Orchestrator off' }) -Result 'OK'
    return $null
}
function Assert-ItbOrchestrator {
    if (Test-ItbAgentInstalled) { throw 'This PC is an Agent: it cannot control other PCs. Turn agent mode off and enable Orchestrator in Remote Box.' }
    if (-not (Test-ItbOrchestrator)) { throw 'Orchestrator is off. Enable it in Remote Box first (a PC is either Orchestrator or Agent).' }
}

# Main NIC (default gateway first): Mac (AA:BB:..), Ip, Bcast. Runs locally and, as a script block, on remote PCs.
$script:ItbNicSb = {
    $best = $null
    try {
        foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up -or $ni.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            $hex = $ni.GetPhysicalAddress().ToString(); if ($hex -notmatch '^[0-9A-F]{12}$') { continue }
            $ip4 = $null
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) { if ($ua.Address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and $ua.IPv4Mask -and -not $ua.Address.ToString().StartsWith('169.254.')) { $ip4 = $ua; break } }
            if (-not $ip4) { continue }
            $ib = $ip4.Address.GetAddressBytes(); $mb = $ip4.IPv4Mask.GetAddressBytes()
            $o = [pscustomobject]@{ Mac = ((0..5 | ForEach-Object { $hex.Substring($_ * 2, 2) }) -join ':'); Ip = $ip4.Address.ToString(); Bcast = ((0..3 | ForEach-Object { [int]$ib[$_] -bor (255 - [int]$mb[$_]) }) -join '.'); Gw = ($ni.GetIPProperties().GatewayAddresses.Count -gt 0) }
            if (-not $best -or ($o.Gw -and -not $best.Gw)) { $best = $o }
        }
    } catch { }
    if ($best) { return [pscustomobject]@{ Mac = $best.Mac; Ip = $best.Ip; Bcast = $best.Bcast } }
    return [pscustomobject]@{ Mac = ''; Ip = ''; Bcast = '' }
}

function Read-FleetCredential {
    $u = (Read-Host " User for the remote PCs (DOMAIN\user)").Trim()
    if (-not $u) { return $null }
    $pw = Read-Host " Password" -AsSecureString
    return (New-Object System.Management.Automation.PSCredential($u, $pw))
}

# MAC of a known PC: saved value, then WinRM query, then the ARP / neighbor cache. Saves what it finds.
function Resolve-FleetMac {
    param([string]$Name, [pscredential]$Credential)
    $all = @(Get-FleetPcs); $pc = $all | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if (-not $pc) { return $null }
    if ($pc.Mac -and (ConvertTo-WolMac $pc.Mac)) { return $pc }
    $nic = $null
    try {
        $tgt = if ($pc.Target) { "$($pc.Target)" } else { "$($pc.Name)" }
        Initialize-FleetClient -Targets @($tgt)
        $ia = @{ ComputerName = $tgt; ScriptBlock = $script:ItbNicSb; ErrorAction = 'Stop' }; if ($Credential) { $ia.Credential = $Credential }
        $nic = Invoke-Command @ia
    } catch { }
    if (-not $nic -or -not (ConvertTo-WolMac "$($nic.Mac)")) {
        $nic = $null
        try {
            $ip = "$($pc.Ip)"
            if ($ip -match '^\d+\.\d+\.\d+\.\d+$') {
                $m = ''
                if (Get-Command Get-NetNeighbor -ErrorAction SilentlyContinue) { $m = "$((Get-NetNeighbor -IPAddress $ip -ErrorAction SilentlyContinue | Where-Object { $_.LinkLayerAddress -and $_.State -ne 'Unreachable' } | Select-Object -First 1).LinkLayerAddress)" }
                if (-not (ConvertTo-WolMac $m)) { $a = (& arp -a $ip 2>$null | Out-String); $mm = [regex]::Match($a, '([0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}'); if ($mm.Success) { $m = $mm.Value } }
                if (ConvertTo-WolMac $m) { $nic = [pscustomobject]@{ Mac = $m; Ip = $ip; Bcast = '' } }
            }
        } catch { }
    }
    if (-not $nic) { return $pc }
    $pc.Mac = ConvertTo-WolMac "$($nic.Mac)"
    if ($nic.Bcast) { $pc.Bcast = "$($nic.Bcast)" }
    if (-not $pc.Ip -and $nic.Ip) { $pc.Ip = "$($nic.Ip)" }
    Save-FleetPcs $all
    return $pc
}

# ---- Shared list: Wake on LAN devices <-> Remote Box PCs (v4.22.0) -------------------------------
# One logical list shown in both places. Anything added / found / edited in one side appears in the
# other (PCs without a MAC stay only in Remote Box). Deleting an entry on one side deletes it on the
# other: the link file (fleet\wol-link.json) remembers what was shared at the last sync.
function Get-FleetWolLinkFile { return (Join-Path (Get-ItbSubDir 'fleet') 'wol-link.json') }
function Sync-FleetWol {
    if ($script:FleetWolBusy) { return }
    $script:FleetWolBusy = $true
    try {
        if ((Get-ItbRole) -eq 'Agent') { return }
        $pcs = New-Object System.Collections.ArrayList; foreach ($q in @(Get-FleetPcs)) { [void]$pcs.Add($q) }
        $linkF = Get-FleetWolLinkFile; $link = @()
        try { if (Test-Path -LiteralPath $linkF) { $link = @((Get-Content -LiteralPath $linkF -Raw | ConvertFrom-Json) | Where-Object { $_.Mac }) } } catch { $link = @() }
        $findPc = { param($mac, $name) $r = $null; foreach ($q in $pcs) { if ($mac -and (ConvertTo-WolMac "$($q.Mac)") -eq $mac) { $r = $q; break } }; if (-not $r) { foreach ($q in $pcs) { if ($name -and "$($q.Name)" -ieq $name) { $r = $q; break } } }; $r }
        $findDev = { param($mac, $name) $d = $null; if ($mac) { $d = Get-WolDeviceByMac $mac }; if (-not $d -and $name) { $d = Get-WolDevice $name }; $d }
        $fleetChanged = $false; $wolChanged = $false
        # 1. deletions on one side since the last sync
        foreach ($l in $link) {
            $mac = ConvertTo-WolMac "$($l.Mac)"; $name = "$($l.Name)"
            $pc = & $findPc $mac $name; $dev = & $findDev $mac $name
            if ($pc -and -not $dev) { [void]$pcs.Remove($pc); $fleetChanged = $true }
            elseif ($dev -and -not $pc) {
                $script:WolDevices = @($script:WolDevices | Where-Object { -not [object]::ReferenceEquals($_, $dev) })
                foreach ($pk in @($script:WolPacks)) { $pk.Devices = @(@($pk.Devices) | Where-Object { $_ -ine $dev.Name }) }
                $wolChanged = $true
            }
        }
        # 2. WoL devices -> Remote Box
        foreach ($d in @($script:WolDevices)) {
            $pc = & $findPc $d.MAC $d.Name
            if (-not $pc) {
                $ip = "$($d.IP)"; $tg = if ($ip -match '^\d+\.\d+\.\d+\.\d+$') { $ip } else { "$($d.Name)" }
                if ("$($d.Name)" -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') {
                    [void]$pcs.Add([pscustomobject]@{ Name = "$($d.Name)"; Target = $tg; Ip = $ip; Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true; Mac = "$($d.MAC)"; Bcast = "$($d.Broadcast)" }); $fleetChanged = $true
                }
            } else {
                if (-not (ConvertTo-WolMac "$($pc.Mac)") -and $d.MAC) { $pc.Mac = "$($d.MAC)"; $fleetChanged = $true }
                if (-not "$($pc.Ip)" -and "$($d.IP)") { $pc.Ip = "$($d.IP)"; $fleetChanged = $true }
                if (-not "$($pc.Bcast)" -and "$($d.Broadcast)") { $pc.Bcast = "$($d.Broadcast)"; $fleetChanged = $true }
            }
        }
        # 3. Remote Box PCs with a MAC -> WoL
        foreach ($pc in @($pcs)) {
            $mac = ConvertTo-WolMac "$($pc.Mac)"; if (-not $mac) { continue }
            if (& $findDev $mac "$($pc.Name)") { continue }
            $bc = "$($pc.Bcast)"; if ($bc -and -not (Test-WolBroadcast $bc)) { $bc = '' }
            $e = Add-WolDevice -Name "$($pc.Name)" -Mac $mac -Broadcast $bc -IP "$($pc.Ip)"
            if (-not $e) { $wolChanged = $true }
        }
        if ($fleetChanged) { Save-FleetPcs @($pcs) }
        if ($wolChanged) { [void](Save-WolToScript) }
        $rows = @(foreach ($pc in $pcs) { $mac = ConvertTo-WolMac "$($pc.Mac)"; if ($mac -and (& $findDev $mac "$($pc.Name)")) { [ordered]@{ Mac = $mac; Name = "$($pc.Name)" } } })
        try { [IO.File]::WriteAllText($linkF, (ConvertTo-Json -InputObject @($rows) -Depth 3), (New-Object Text.UTF8Encoding($false))) } catch { }
    } catch { } finally { $script:FleetWolBusy = $false }
}

# Adds a known PC to Wake on LAN (MAC and broadcast are obtained automatically). Returns $null or the reason it failed.
function Add-FleetPcToWol {
    param([string]$Name, [pscredential]$Credential)
    $pc = Resolve-FleetMac -Name $Name -Credential $Credential
    if (-not $pc) { return "PC '$Name' is not in the list." }
    $mac = ConvertTo-WolMac "$($pc.Mac)"
    if (-not $mac) { return "Could not get the MAC of '$($pc.Name)'. Discover it again (agent v4.18+), make WinRM reachable, or add it by hand in Wake on LAN." }
    if (Get-WolDeviceByMac $mac) { return $null }
    $bc = "$($pc.Bcast)"; if ($bc -and -not (Test-WolBroadcast $bc)) { $bc = '' }
    return (Add-WolDevice -Name $pc.Name -Mac $mac -Broadcast $bc -IP "$($pc.Ip)")
}

# Wakes known PCs (MAC from the list, Wake on LAN devices or auto-detected). Returns rows { Name; Mac; Sent; Detail }.
function Invoke-FleetWake {
    param([string[]]$Names)
    $rows = @()
    foreach ($n in @($Names | Where-Object { $_ })) {
        $pc = Resolve-FleetMac -Name $n; $mac = $null; $bc = ''
        if ($pc) { $mac = ConvertTo-WolMac "$($pc.Mac)"; $bc = "$($pc.Bcast)" }
        if (-not $mac) { $w = Get-WolDevice $n; if ($w) { $mac = $w.MAC; $bc = "$($w.Broadcast)" } }
        if (-not $mac) { $rows += [pscustomobject]@{ Name = $n; Mac = ''; Sent = 0; Detail = 'MAC unknown (discover it with an agent v4.18+ or add it to Wake on LAN)' }; continue }
        if ($bc -and -not (Test-WolBroadcast $bc)) { $bc = '' }
        $r = Send-WolPacket -Mac $mac -Broadcast $bc
        $rows += [pscustomobject]@{ Name = $n; Mac = $mac; Sent = [int]$r.Sent; Detail = $(if ($r.Sent -gt 0) { 'magic packet sent' } else { 'could not send' }) }
        Write-ItbHistory -Action 'Remote wake' -Result $(if ($r.Sent -gt 0) { 'OK' } else { 'FAILED' }) -Target $n -Detail $mac
    }
    return @($rows)
}

# "90" (s) | 30s | 10m | 2h | 1d | 22:30 (next time today/tomorrow) -> seconds, or -1 when invalid. Max 30 days.
function ConvertTo-DelaySeconds {
    param([string]$Text)
    $t = "$Text".Trim().ToLowerInvariant(); $s = -1
    if ($t -match '^(\d{1,7})\s*(s|m|h|d)?$') { $mul = switch ($Matches[2]) { 'm' { 60 } 'h' { 3600 } 'd' { 86400 } default { 1 } }; $s = [int64]$Matches[1] * $mul }
    elseif ($t -match '^([01]?\d|2[0-3]):([0-5]\d)$') { $at = (Get-Date).Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2]); if ($at -le (Get-Date)) { $at = $at.AddDays(1) }; $s = [int64][Math]::Ceiling(($at - (Get-Date)).TotalSeconds) }
    if ($s -lt 0 -or $s -gt 2592000) { return -1 }
    return [int]$s
}
function Get-FleetPowerArgs {
    param([ValidateSet('Shutdown', 'Restart', 'Cancel')][string]$Action, [int]$DelaySec = 0, [string]$Message = '', [switch]$Force)
    if ($Action -eq 'Cancel') { return @('/a') }
    $d = [Math]::Max(0, [Math]::Min($DelaySec, 2592000))
    $a = @($(if ($Action -eq 'Restart') { '/r' } else { '/s' }), '/t', "$d")
    if ($Force) { $a += '/f' }
    $m = ("$Message" -replace '[^\x20-\x7E]', '').Trim(); if ($m.Length -gt 200) { $m = $m.Substring(0, 200) }
    if ($m) { $a += '/c'; $a += $m }
    return $a
}

$script:RemotePowerSb = {
    param([string[]]$A, [string]$Action)
    $o = & (Join-Path $env:SystemRoot 'System32\shutdown.exe') @A 2>&1 | Out-String
    [pscustomobject]@{ Computer = $env:COMPUTERNAME; Name = $Action; ID = 'shutdown.exe'; Code = $LASTEXITCODE; Detail = (($o -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '').Trim() }
}
$script:RemoteInventorySb = {
    param($Items)
    $rp = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $reg = @(Get-ItemProperty $rp -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName })
    $wg = @{}
    # winget under WinRM: the PATH alias is not available (network logon, no app execution alias), and a child powershell
    # has the same token. 1) resolve the real winget.exe in WindowsApps; 2) if it still fails, run it ONCE as SYSTEM
    # through a temporary scheduled task (SYSTEM can run it), write the export to a file and read it back here.
    try {
        $exe = $null; $c0 = Get-Command winget -ErrorAction SilentlyContinue; if ($c0) { $exe = $c0.Source }
        if (-not $exe) { $c1 = @(Resolve-Path (Join-Path $env:ProgramFiles 'WindowsApps\Microsoft.DesktopAppInstaller_*_8wekyb3d8bbwe\winget.exe') -ErrorAction SilentlyContinue | Sort-Object Path -Descending); if ($c1.Count -gt 0) { $exe = $c1[0].Path } }
        $tmp = Join-Path $env:ProgramData ('itb_inv_' + [Guid]::NewGuid().ToString('N') + '.json')
        try {
            if ($exe) { & $exe export -o $tmp --include-versions --accept-source-agreements --disable-interactivity 2>&1 | Out-Null }
            if (-not (Test-Path -LiteralPath $tmp)) {
                $cmd = '$e = (Get-Command winget -ErrorAction SilentlyContinue).Source; if (-not $e) { $r = @(Resolve-Path (Join-Path $env:ProgramFiles "WindowsApps\Microsoft.DesktopAppInstaller_*_8wekyb3d8bbwe\winget.exe") -ErrorAction SilentlyContinue | Sort-Object Path -Descending); if ($r.Count) { $e = $r[0].Path } }; if ($e) { & $e export -o "' + $tmp + '" --include-versions --accept-source-agreements --disable-interactivity 2>&1 | Out-Null }'
                $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
                $tn = 'ITB_inv_' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
                try {
                    $act = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument ('-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand ' + $enc)
                    $pr = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
                    [void](Register-ScheduledTask -TaskName $tn -Action $act -Principal $pr -Force -ErrorAction Stop)
                    Start-ScheduledTask -TaskName $tn -ErrorAction Stop
                    $t0 = Get-Date
                    do { Start-Sleep -Seconds 2; $st = (Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue).State } while ($st -eq 'Running' -and ((Get-Date) - $t0).TotalSeconds -lt 120)
                } finally { Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue }
            }
            if (Test-Path -LiteralPath $tmp) { $j = Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json; foreach ($s in @($j.Sources)) { foreach ($q in @($s.Packages)) { if ($q.PackageIdentifier) { $wg["$($q.PackageIdentifier)".ToLowerInvariant()] = "$($q.Version)" } } } }
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    } catch { }
    foreach ($it in @($Items)) {
        $ok = $false; $ver = ''; $src = ''
        $k = "$($it.ID)".ToLowerInvariant()
        if ($k -and $wg.ContainsKey($k)) { $ok = $true; $ver = $wg[$k]; $src = 'winget' }
        if (-not $ok) {
            $m = "$($it.Match)"; $e = $null
            if ($m -match '^\{[0-9A-Fa-f\-]{36}\}$') { $e = @($reg | Where-Object { $_.PSChildName -eq $m }) | Select-Object -First 1 }
            elseif ($m) { $e = @($reg | Where-Object { $_.DisplayName -like $m }) | Select-Object -First 1 }
            else { $e = @($reg | Where-Object { $_.DisplayName -like "*$($it.Name)*" }) | Select-Object -First 1 }
            if ($e) { $ok = $true; $ver = "$($e.DisplayVersion)"; $src = 'registry' }
        }
        [pscustomobject]@{ Computer = $env:COMPUTERNAME; Name = "$($it.Name)"; ID = "$($it.ID)"; Code = $(if ($ok) { 0 } else { 1 }); Detail = $(if ($ok) { ("$ver $src").Trim() } else { 'not installed' }) }
    }
}
$script:RemoteScriptSb = {
    param($Items)
    foreach ($it in @($Items)) {
        $r = @{ Code = $null; Detail = '' }
        $tmp = Join-Path $env:TEMP ('itb_' + [Guid]::NewGuid().ToString('N') + '.ps1')
        try {
            [IO.File]::WriteAllText($tmp, [string]$it.Code, (New-Object Text.UTF8Encoding($true)))
            $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            if ($it.Engine -eq '7') { $p7 = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source; if (-not $p7) { throw 'PowerShell 7 is not installed on this PC' }; $exe = $p7 }
            $o = & $exe -NoProfile -ExecutionPolicy Bypass -File $tmp @($it.Args) 2>&1 | Out-String
            $r.Code = $LASTEXITCODE; $r.Detail = (($o -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1) -join '').Trim()
        } catch { $r.Detail = $_.Exception.Message } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        [pscustomobject]@{ Computer = $env:COMPUTERNAME; Name = $it.Name; ID = 'script'; Code = $r.Code; Detail = $r.Detail }
    }
}

# Runs a script block on several PCs over WinRM (check, parallel job, live progress). Returns rows { Computer; Name; ID; Code; Detail }.
function Invoke-FleetJob {
    param([string[]]$Computers, [scriptblock]$Sb, [object[]]$Arg = @(), [string]$Activity = 'Remote task', [string]$Label = 'task', [pscredential]$Credential)
    $pcs = @($Computers | Where-Object { $_ }); $ok = @(); $rows = @(); $i = 0
    if ($pcs.Count -eq 0) { return @() }
    Initialize-FleetClient -Targets $pcs
    foreach ($pc in $pcs) {
        $i++; Show-Progress -Activity $Activity -Status ("Checking WinRM {0}/{1}: {2}" -f $i, $pcs.Count, $pc) -Percent ([int]($i * 20 / $pcs.Count)) -Id 6
        try { $wa = @{ ComputerName = $pc; ErrorAction = 'Stop' }; if ($Credential) { $wa.Credential = $Credential; $wa.Authentication = 'Default' }; [void](Test-WSMan @wa); $ok += $pc }
        catch { $em = "$($_.Exception.Message)".Split("`n")[0]; $hint = Get-WinrmHint $em; Write-Host "  [X] $pc : WinRM not reachable ($em)" -ForegroundColor Red; if ($hint) { Write-Host "      -> $hint" -ForegroundColor Yellow }; $rows += [pscustomobject]@{ Computer = $pc; Name = $Label; ID = ''; Code = $null; Detail = $(if ($hint) { "WinRM not reachable: $hint" } else { 'WinRM not reachable' }) } }
    }
    if ($ok.Count -gt 0) {
        $ia = @{ ComputerName = $ok; ScriptBlock = $Sb; ArgumentList = $Arg; AsJob = $true; ThrottleLimit = 16 }
        if ($Credential) { $ia.Credential = $Credential }
        $job = Invoke-Command @ia; $t0 = [datetime]::UtcNow
        try {
            while ($job.State -eq 'Running' -or $job.State -eq 'NotStarted') {
                $done = @($job.ChildJobs | Where-Object { $_.State -ne 'Running' -and $_.State -ne 'NotStarted' }).Count
                Show-Progress -Activity $Activity -Status ("{0}/{1} PC(s) finished - {2}" -f $done, $ok.Count, (Format-Elapsed ([datetime]::UtcNow - $t0).TotalSeconds)) -Percent (20 + [int]($done * 80 / $ok.Count)) -Id 6
                if ($global:ITB_ProgressHook -and (Get-Command UI-CheckCancel -ErrorAction SilentlyContinue)) { try { UI-CheckCancel } catch { Stop-Job $job; throw } }
                Start-Sleep -Milliseconds 500
            }
            $rows += @(Receive-Job $job -ErrorAction SilentlyContinue | Select-Object Computer, Name, ID, Code, Detail)
            foreach ($cj in @($job.ChildJobs | Where-Object { $_.State -eq 'Failed' })) { $rows += [pscustomobject]@{ Computer = $cj.Location; Name = $Label; ID = ''; Code = $null; Detail = "$($cj.JobStateInfo.Reason.Message)".Split("`n")[0] } }
        } finally { Remove-Job $job -Force -ErrorAction SilentlyContinue; Complete-Progress -Id 6 }
    } else { Complete-Progress -Id 6 }
    return @($rows)
}
function Write-FleetRows {
    param([object[]]$Rows, [string]$Action)
    Write-Host ""
    foreach ($r in @($Rows)) {
        $res = Get-ExitResult $r.Code
        Write-ItbHistory -Action $Action -App @{ Name = $r.Name; ID = $r.ID; Type = '' } -Result $res -Code $r.Code -Detail $r.Detail -Target $r.Computer
        $col = switch ($res) { 'OK' { 'Green' } 'NO CHANGE' { 'Gray' } default { 'Red' } }
        Write-Host ("  {0,-18} {1,-28} {2,-9} {3}" -f $r.Computer, $r.Name, $res, $(if ($null -ne $r.Code) { "code $($r.Code) " } else { '' }) + $r.Detail) -ForegroundColor $col
    }
    $nOk = @($Rows | Where-Object { (Get-ExitResult $_.Code) -notin @('FAILED', 'UNKNOWN') }).Count
    Show-Message ("{0}: {1} of {2} result(s) OK." -f $Action, $nOk, @($Rows).Count) $(if ($nOk -eq @($Rows).Count) { 'Success' } else { 'Warning' })
}

# Power control on remote PCs: Shutdown | Restart | Cancel (scheduled). -DelaySec 0 = now; > 0 = scheduled restart / shutdown.
function Invoke-FleetPower {
    param([string[]]$Computers, [ValidateSet('Shutdown', 'Restart', 'Cancel')][string]$Action, [int]$DelaySec = 0, [string]$Message = '', [switch]$Force, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Invoke-FleetPower' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ })
    if ($pcs.Count -eq 0) { Show-Message "No computers selected." "Warning"; return @() }
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    $a = Get-FleetPowerArgs -Action $Action -DelaySec $DelaySec -Message $Message -Force:$Force
    $lab = if ($Action -eq 'Cancel') { 'Cancel scheduled' } elseif ($DelaySec -gt 0) { "Scheduled $($Action.ToLower()) (${DelaySec}s)" } else { $Action }
    $rows = Invoke-FleetJob -Computers $pcs -Sb $script:RemotePowerSb -Arg (@(, $a) + @($Action)) -Activity "Remote $($Action.ToLower())" -Label $lab -Credential $Credential
    foreach ($r in @($rows)) { if ($r.Name -eq $Action) { $r.Name = $lab } }
    Write-FleetRows -Rows $rows -Action "Remote $($Action.ToLower())"
    return @($rows)
}

# Checks which catalog apps (default: the whole catalog) are installed on remote PCs (registry + winget when available).
# Returns rows { Computer; Category; Name; ID; Installed (Yes / No / ?); Version; Detail }. Read-only; CSV in the reports folder.
function Invoke-FleetInventory {
    param([string[]]$Computers, [object[]]$Apps = $null, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Invoke-FleetInventory' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ })
    if ($null -eq $Apps) { $Apps = @($script:AppsConfig) }
    $Apps = @($Apps | Where-Object { $_ })
    if ($pcs.Count -eq 0) { Show-Message "No computers selected." "Warning"; return @() }
    if ($Apps.Count -eq 0) { Show-Message "The catalog is empty." "Warning"; return @() }
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    $items = @($Apps | ForEach-Object { [pscustomobject]@{ Name = "$($_.Name)"; ID = "$($_.ID)"; Type = "$($_.Type)"; Match = "$($_.UninstallMatch)" } })
    $cat = @{}; foreach ($a in $Apps) { $cat["$($a.Name)"] = "$($a.Category)" }
    $raw = Invoke-FleetJob -Computers $pcs -Sb $script:RemoteInventorySb -Arg (, $items) -Activity 'Remote app check' -Label 'App check' -Credential $Credential
    $rows = @(foreach ($r in @($raw)) {
        $inst = if ($r.Code -eq 0) { 'Yes' } elseif ($r.Code -eq 1) { 'No' } else { '?' }
        [pscustomobject][ordered]@{ Computer = "$($r.Computer)"; Category = "$($cat["$($r.Name)"])"; Name = "$($r.Name)"; ID = "$($r.ID)"; Installed = $inst; Version = $(if ($inst -eq 'Yes') { "$($r.Detail)" } else { '' }); Detail = $(if ($inst -eq '?') { "$($r.Detail)" } elseif ($inst -eq 'No') { 'not installed' } else { '' }) }
    })
    Write-Host ""
    foreach ($g in @($rows | Group-Object Computer | Sort-Object Name)) {
        $n = @($g.Group | Where-Object { $_.Installed -eq 'Yes' }).Count; $tot = @($g.Group | Where-Object { $_.ID }).Count
        if ($tot -eq 0) { Write-Host ("  [X] {0}: {1}" -f $g.Name, (@($g.Group)[0].Detail)) -ForegroundColor Red; Write-ItbHistory -Action 'Remote app check' -Result 'FAILED' -Target $g.Name -Detail (@($g.Group)[0].Detail); continue }
        Write-Host ("  {0}: {1} of {2} catalog app(s) installed" -f $g.Name, $n, $tot) -ForegroundColor Cyan
        foreach ($x in @($g.Group | Where-Object { $_.Installed -eq 'Yes' } | Select-Object -First 60)) { Write-Host ("      [OK] {0,-34} {1}" -f $x.Name, $x.Version) -ForegroundColor Green }
        $miss = @($g.Group | Where-Object { $_.Installed -eq 'No' }); if ($miss.Count -gt 0) { Write-Host ("      Not installed ({0}): {1}" -f $miss.Count, ((@($miss | Select-Object -First 40 | ForEach-Object { $_.Name })) -join ', ')) -ForegroundColor DarkGray }
        Write-ItbHistory -Action 'Remote app check' -Result 'OK' -Target $g.Name -Detail ("{0}/{1} installed" -f $n, $tot)
    }
    $csv = ''
    try { $csv = Join-Path (Get-ItbSubDir 'reports') ("ITToolBox_RemoteInventory_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss')); @($rows | Where-Object { $_.ID }) | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8; Write-Host ""; Write-Host "  CSV: $csv" -ForegroundColor DarkGray } catch { $csv = '' }
    $script:FleetInventoryCsv = $csv
    return @($rows)
}

# Runs library scripts ({Name; Engine; Source; Url; Code; Params}) on remote PCs. Link scripts are downloaded here once.
function Invoke-RemoteScripts {
    param([string[]]$Computers, [object[]]$Scripts, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Invoke-RemoteScripts' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ }); $items = @()
    if ($pcs.Count -eq 0 -or @($Scripts).Count -eq 0) { Show-Message "Nothing to run (no computers or no scripts)." "Warning"; return @() }
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    foreach ($s in @($Scripts)) {
        $code = if ($s.Source -eq 'Url') { Get-RemoteScriptContent -Url $s.Url } else { $s.Code }
        if ($null -eq $code -or "$code".Trim() -eq '') { Show-Message "$($s.Name): no code to run (skipped)." "Warning"; continue }
        $items += [pscustomobject]@{ Name = "$($s.Name)"; Engine = $(if ($s.Engine -eq '7') { '7' } else { '5.1' }); Code = [string]$code; Args = @(Split-ArgumentString "$($s.Params)") }
    }
    if ($items.Count -eq 0) { return @() }
    Write-Host (" Running {0} script(s) on {1} PC(s): {2}" -f $items.Count, $pcs.Count, (($items | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Cyan
    $rows = Invoke-FleetJob -Computers $pcs -Sb $script:RemoteScriptSb -Arg @(, $items) -Activity 'Remote scripts' -Label 'scripts' -Credential $Credential
    Write-FleetRows -Rows $rows -Action 'Remote script'
    return @($rows)
}

# Broadcasts a discovery request and collects the answers for -Seconds. -Extra: more targets (CIDR / IP / name),
# e.g. other subnets, because broadcasts do not cross routers. Merges the result into the known PCs.
function Find-ItbPcs {
    param([string]$Group = '', [int]$Seconds = 3, [int]$Port = (Get-ItbAgentPort), [string[]]$Extra = @(), [switch]$NoBroadcast, [switch]$NoSave)
    $targets = New-Object System.Collections.Generic.List[string]
    if (-not $NoBroadcast) {
        $targets.Add('255.255.255.255')
        foreach ($n in (Get-ItbLocalNets)) { if (-not $targets.Contains($n.Broadcast)) { $targets.Add($n.Broadcast) } }
    }
    foreach ($e in $Extra) { foreach ($x in (ConvertTo-FleetTargets $e)) { if (-not $targets.Contains($x)) { $targets.Add($x) } } }
    $udp = New-Object Net.Sockets.UdpClient 0
    $found = @{}
    try {
        $udp.EnableBroadcast = $true
        $udp.Client.ReceiveTimeout = 250
        $msg = [Text.Encoding]::ASCII.GetBytes("ITB-DISCOVER 1 $Group".TrimEnd())
        foreach ($t in $targets) { try { [void]$udp.Send($msg, $msg.Length, $t, $Port) } catch { } }
        $t0 = [datetime]::UtcNow
        while (([datetime]::UtcNow - $t0).TotalSeconds -lt $Seconds) {
            Show-Progress -Activity 'Discovering PCs' -Status ("{0} PC(s) found - {1} target(s)" -f $found.Count, $targets.Count) -Percent ([int](([datetime]::UtcNow - $t0).TotalSeconds * 100 / $Seconds)) -Id 7
            $ep = New-Object Net.IPEndPoint([Net.IPAddress]::Any, 0)
            try { $b = $udp.Receive([ref]$ep) } catch { continue }
            try {
                if ($b.Length -gt 4096) { continue }
                $j = [Text.Encoding]::UTF8.GetString($b) | ConvertFrom-Json
                if ($j.Tool -ne 'ITToolBox' -or -not $j.Host -or "$($j.Host)" -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-_]{0,63}$') { continue }
                $found["$($j.Host)".ToLowerInvariant()] = [pscustomobject]@{ Name = "$($j.Host)"; Target = "$($j.Host)"; Ip = $ep.Address.ToString(); Version = "$($j.Version)"; OS = "$($j.OS)"; WinRM = [bool]$j.WinRM; Group = "$($j.Group)"; LastSeen = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Manual = $false; Online = $true; Mac = $(ConvertTo-WolMac "$($j.Mac)"); Bcast = "$($j.Bcast)" }
            } catch { }
        }
    } finally { try { $udp.Close() } catch { }; Complete-Progress -Id 7 }
    # Target = name when it resolves (domain / DNS), else the IP (workgroup)
    foreach ($k in @($found.Keys)) {
        $p = $found[$k]; $ok = $false
        try { $tk = [Net.Dns]::GetHostAddressesAsync($p.Name); $ok = ($tk.Wait(1500) -and @($tk.Result).Count -gt 0) } catch { }
        if (-not $ok) { $p.Target = $p.Ip }
    }
    $res = @($found.Values | Sort-Object Name)
    $prev = @{}; foreach ($o in @(Get-FleetPcs)) { $prev["$($o.Name)".ToLowerInvariant()] = $o }
    foreach ($p in $res) { $o = $prev[$p.Name.ToLowerInvariant()]; if ($o) { if (-not $p.Mac -and $o.Mac) { $p.Mac = "$($o.Mac)" }; if (-not $p.Bcast -and $o.Bcast) { $p.Bcast = "$($o.Bcast)" } } }
    if (-not $NoSave -and $res.Count -gt 0) {
        $all = @(Get-FleetPcs | Where-Object { -not $found.ContainsKey("$($_.Name)".ToLowerInvariant()) }) + $res
        Save-FleetPcs ($all | Sort-Object Name)
    }
    return $res
}

# How often the Remote Box checks in the background which PCs run the agent (seconds). Default 10; saved in fleet\settings.json.
function Get-FleetCheckSec {
    $s = 10
    try { $f = Join-Path (Get-ItbSubDir 'fleet') 'settings.json'; if (Test-Path -LiteralPath $f) { $v = [int](Get-Content -LiteralPath $f -Raw | ConvertFrom-Json).CheckSec; if ($v -ge 3 -and $v -le 600) { $s = $v } } } catch { }
    return $s
}
# Returns $null when saved, or the reason it was refused (3 to 600 seconds).
function Set-FleetCheckSec {
    param([object]$Sec)
    $n = 0; if (-not [int]::TryParse("$Sec".Trim(), [ref]$n) -or $n -lt 3 -or $n -gt 600) { return 'The interval must be a whole number of seconds between 3 and 600.' }
    try { $f = Join-Path (Get-ItbSubDir 'fleet') 'settings.json'; [IO.File]::WriteAllText($f, (ConvertTo-Json -InputObject ([ordered]@{ CheckSec = $n }) -Compress), (New-Object Text.UTF8Encoding($false))) } catch { return "Could not save: $($_.Exception.Message)" }
    return $null
}

# Which known PCs answer as agents right now? Unicast probe to each PC (IP, else its target); updates the saved info
# (agent version / WinRM) of the ones that answer. Returns the names that answer. -OnlyNoAgent = only PCs never seen as agents.
function Test-FleetAgents {
    param([string[]]$Names = @(), [switch]$OnlyNoAgent, [int]$Seconds = 2)
    $pcs = @(Get-FleetPcs | Where-Object { (-not $Names.Count -or $Names -icontains $_.Name) -and (-not $OnlyNoAgent -or -not $_.Version) })
    $tg = @($pcs | ForEach-Object { if ($_.Ip) { "$($_.Ip)" } elseif ($_.Target) { "$($_.Target)" } } | Where-Object { $_ } | Select-Object -Unique)
    if ($tg.Count -eq 0) { return @() }
    $f = @(Find-ItbPcs -Extra $tg -NoBroadcast -Seconds $Seconds)
    return @($f | ForEach-Object { "$($_.Name)" })
}

# Which known PCs are reachable AT ALL (ping, or TCP 5985 / 445 / 135 open)? Returns their names. A PC that answers here but
# not as an agent is "WoL only"; one that answers nothing is shown as OFFLINE.
function Test-FleetReach {
    param([string[]]$Names = @(), [int]$TimeoutMs = 1200)
    $pcs = @(Get-FleetPcs | Where-Object { -not $Names.Count -or $Names -icontains $_.Name })
    if ($pcs.Count -eq 0) { return @() }
    $ent = New-Object System.Collections.ArrayList
    foreach ($p in $pcs) {
        $h = "$($p.Name)"; if ($p.Ip) { $h = "$($p.Ip)" } elseif ($p.Target) { $h = "$($p.Target)" }
        $e = @{ Name = "$($p.Name)"; Ping = $null; Tcp = @() }
        try { $e.Ping = (New-Object System.Net.NetworkInformation.Ping).SendPingAsync($h, $TimeoutMs) } catch { }
        foreach ($port in 5985, 445, 135) { try { $c = New-Object System.Net.Sockets.TcpClient; $e.Tcp += @{ C = $c; T = $c.ConnectAsync($h, $port) } } catch { } }
        [void]$ent.Add($e)
    }
    $t0 = Get-Date
    do {
        $pending = 0
        foreach ($e in $ent) {
            if ($e.Ping -and -not $e.Ping.IsCompleted) { $pending++ }
            foreach ($x in $e.Tcp) { if (-not $x.T.IsCompleted) { $pending++ } }
        }
        if ($pending -gt 0) { Start-Sleep -Milliseconds 40 }
    } while ($pending -gt 0 -and ((Get-Date) - $t0).TotalMilliseconds -lt ($TimeoutMs + 400))
    $up = @()
    foreach ($e in $ent) {
        $ok = $false
        try { if ($e.Ping -and $e.Ping.IsCompleted -and -not $e.Ping.IsFaulted -and "$($e.Ping.Result.Status)" -eq 'Success') { $ok = $true } } catch { }
        foreach ($x in $e.Tcp) { try { if ($x.C.Connected) { $ok = $true } } catch { }; try { $x.C.Close() } catch { } }
        if ($ok) { $up += $e.Name }
    }
    return @($up)
}

# Default saved credential of ONE PC (known.json, field Cred). '' = none. Returns $null or the error.
function Set-FleetPcCred {
    param([string]$Name, [string]$Cred)
    $Cred = "$Cred".Trim()
    if ($Cred -and -not (Get-FleetCreds | Where-Object { $_.Name -ieq $Cred })) { return "Saved credential '$Cred' not found." }
    $all = @(Get-FleetPcs); $hit = $false
    foreach ($p in $all) { if ($p.Name -ieq "$Name".Trim()) { $p | Add-Member -NotePropertyName Cred -NotePropertyValue $Cred -Force; $hit = $true } }
    if (-not $hit) { return "PC '$Name' is not in the list." }
    Save-FleetPcs $all
    Write-ItbHistory -Action 'PC default credential' -Result 'OK' -Target $Name -Detail $(if ($Cred) { $Cred } else { '(none)' })
    return $null
}
function Get-FleetPcCred {
    param([string]$Computer)
    $c = "$Computer".Trim()
    $p = @(Get-FleetPcs) | Where-Object { $_.Name -ieq $c -or $_.Target -ieq $c -or ($_.Ip -and $_.Ip -eq $c) } | Select-Object -First 1
    if ($p -and "$($p.Cred)") { return "$($p.Cred)" }
    return ''
}

# WinRM reachable? Returns @{ Ok; Detail; Hint }. -Credential optional.
function Get-WinrmHint {
    param([string]$Msg)
    if ($Msg -match '(?i)access is denied|denegado|unauthorized|credentials') { return 'Wrong user / password, or the account is not an administrator there. Use "other credentials" (DOMAIN\user or PC\user).' }
    if ($Msg -match '(?i)trustedhosts|authentication scheme|Kerberos|negotiate') { return 'This PC is not in a domain: add the target to TrustedHosts (ITToolBox offers to do it) and use a local admin account.' }
    if ($Msg -match '(?i)cannot be resolved|no such host|name or service|could not find') { return 'The name does not resolve: use the IP address.' }
    if ($Msg -match '(?i)time(d)? ?out|cannot connect|no puede conectar|connection|refused|firewall') { return 'No answer on port 5985: the PC is off, WinRM is not enabled or the firewall blocks it. Run "This PC: agent mode" on it.' }
    return ''
}
function Test-FleetPc {
    param([string]$Computer, [pscredential]$Credential)
    try {
        $a = @{ ComputerName = $Computer; ErrorAction = 'Stop' }; if ($Credential) { $a.Credential = $Credential; $a.Authentication = 'Default' }
        [void](Test-WSMan @a)
        return [pscustomobject]@{ Computer = $Computer; Ok = $true; Detail = 'WinRM OK'; Hint = '' }
    } catch { $m = "$($_.Exception.Message)".Split("`n")[0]; return [pscustomobject]@{ Computer = $Computer; Ok = $false; Detail = $m; Hint = (Get-WinrmHint $m) } }
}

# Targets that WinRM would refuse on THIS PC for lack of TrustedHosts (outside a domain). @() when none / not Windows.
function Get-FleetUntrusted {
    param([string[]]$Targets)
    try {
        # the WSMan: drive only exists while the WinRM service runs (Initialize-FleetClient starts it as well)
        $ws = Get-Service -Name WinRM -ErrorAction Stop
        if ($ws.Status -ne 'Running') { Start-Service -Name WinRM -ErrorAction Stop }
        $dom = $true; try { $dom = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { }
        if ($dom) { return @() }
        $cur = "$((Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value)"
        if ($cur -eq '*') { return @() }
        $have = @($cur -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        return @($Targets | Where-Object { $_ -and ($have -notcontains $_) } | Select-Object -Unique)
    } catch { return @() }
}
# Adds targets to TrustedHosts (the caller has asked the user).
function Add-FleetTrusted {
    param([string[]]$Targets)
    $cur = "$((Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value)"
    $have = @($cur -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value ((@($have) + @($Targets | Where-Object { $_ -and ($have -notcontains $_) })) -join ',') -Force
}

# Client side of WinRM on THIS PC: the service must run and, outside a domain, the targets must be in
# TrustedHosts. Asks before changing anything. Windows only (no-op elsewhere).
function Initialize-FleetClient {
    param([string[]]$Targets)
    if ($env:ITB_NO_FLEETCLIENT) { return }
    # a quick web operation has no console to ask on: the page asks (NEEDTRUST) and repeats the request
    if ($script:ItbQuick) { $um = @(Get-FleetUntrusted $Targets); if ($um.Count -gt 0) { throw ('NEEDTRUST:' + ($um -join ',')) } }
    try {
        $s = Get-Service -Name WinRM -ErrorAction Stop
        if ($s.Status -ne 'Running') { Start-Service -Name WinRM -ErrorAction Stop; Write-Host " WinRM service started on this PC." -ForegroundColor DarkGray }
        $dom = $true; try { $dom = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { }
        if ($dom) { return }
        $cur = "$((Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value)"
        if ($cur -eq '*') { return }
        $have = @($cur -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $miss = @($Targets | Where-Object { $_ -and ($have -notcontains $_) } | Select-Object -Unique)
        if ($miss.Count -eq 0) { return }
        Write-Host " This PC is not in a domain: WinRM only talks to hosts listed in TrustedHosts." -ForegroundColor Yellow
        Write-Host (" Add to TrustedHosts: {0}" -f ($miss -join ', ')) -ForegroundColor Yellow
        if ((Read-Host " Add them? (Y/N)").Trim().ToUpper() -in @('Y')) {
            Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value (($have + $miss) -join ',') -Force
            Write-Host " TrustedHosts updated." -ForegroundColor Green
        }
    } catch { }
}

function Get-FleetGuideLines {
    return @(
        'HOW IT WORKS',
        '  Orders travel over WinRM (PowerShell remoting, port 5985) with a Windows administrator account.',
        '  ITToolBox adds two things on top: AGENT mode (prepares a PC) and the ORCHESTRATOR (finds PCs and controls them).',
        '',
        '1) ON EACH PC YOU WANT TO MANAGE  (agent)',
        '   Run ITToolBox as Administrator > Remote Box > "This PC: agent mode" > Prepare.',
        '   It enables WinRM, opens the firewall only for your subnet (or the scope you choose), keeps a copy of',
        '   the script in ProgramData and runs a hidden SYSTEM task at boot that answers discovery (UDP 47820).',
        '   It needs NO logged-on user: the task starts with Windows and WinRM works without a session (SYSTEM).',
        '   Shortcut: choose "Agent Mode" on the start screen (or Settings > Start mode) and it does it for you.',
        '   Many PCs at once: run the same on each with a GPO / script, or use: ITToolBox.ps1 -EnableAgent',
        '',
        '2) ON YOUR PC  (orchestrator)',
        '   Remote Box > [1] Discover: finds every PC running the agent on your network(s).',
        '   Other subnets: type them (10.0.5.0/24) - broadcasts do not cross routers. You can also add PCs by name.',
        '   Then pick PCs and: install apps, packs and scripts, uninstall, update everything, or control their power:',
        '   Wake on LAN (turn on saved PCs), shut down, restart, scheduled restart / shutdown (30m, 2h, 22:30) and cancel.',
        '   Add PCs to Wake on LAN: the MAC and broadcast are detected automatically (discovery, WinRM or ARP cache).',
        '   Update the agents: [U] pushes THIS version (a clean copy: no catalog, keys or settings) over WinRM; the agent verifies it',
        '   (SHA-256 + syntax), keeps a .bak and rolls back by itself if it does not come back. PCs marked "outdated" need it.',
        '   ROLE: a PC is either Orchestrator or Agent, never both. Enable the one you need in Remote Box; turn it off to switch.',
        '',
        '3) ACCOUNTS',
        '   Domain: your admin account just works (Kerberos). Nothing else to do.',
        '   Workgroup: use a local administrator of the target as credentials (PC\admin). ITToolBox offers to add',
        '   the target to TrustedHosts on your PC, and agent mode asks about the "workgroup" setting on the target.',
        '',
        'SECURITY',
        '   Discovery only reveals name, version, OS and IPs. It runs nothing. Without credentials nobody can order anything.',
        '   Limit the scope (default: local subnet), use a group name, and turn agent mode off when not needed.',
        '',
        'PROBLEMS',
        '   "WinRM not reachable": PC off / agent not enabled / firewall. "Access denied": wrong user or not admin there.'
    )
}
function Show-FleetGuide {
    Show-Header
    Show-PageTitle "REMOTE BOX - HOW IT WORKS"
    foreach ($l in (Get-FleetGuideLines)) { $c = if ($l -match '^[A-Z0-9\)]') { 'Cyan' } else { 'Gray' }; Write-Host (' ' + $l) -ForegroundColor $c }
    Wait-KeyPress
}

function Select-FleetPcs {
    $known = @(Get-FleetPcs)
    if ($known.Count -eq 0) {
        Show-Message "No known PCs yet. Use [1] Discover (or type names now)." "Warning"
        $t = (Read-Host " Computers (names / IPs, ENTER = cancel)").Trim()
        if (-not $t) { return @() }
        $l = @(ConvertTo-ComputerList $t); foreach ($x in $l) { try { Add-FleetPc $x } catch { } }
        return $l
    }
    $items = @($known | ForEach-Object {
        [pscustomobject]@{ Label = $_.Name; Value = $_; Tag = $(if ($_.Group) { $_.Group } else { 'PCs' }); Disabled = $false; Note = $(if (-not $_.WinRM -and -not $_.Manual) { 'WinRM off' } else { $null }); Desc = ("{0} | v{1} | seen {2}" -f $_.Ip, $_.Version, $_.LastSeen) }
    })
    $res = Invoke-SelectionMenu -Title "SELECT PCs" -Items $items -Actions @(@{ Key = 'G'; Text = 'Use the selected PCs' }) -GroupByTag
    if ($res -and $res.Action -eq 'G' -and @($res.Items).Count -gt 0) { return @($res.Items | ForEach-Object { if ($_.Target) { "$($_.Target)" } else { "$($_.Name)" } }) }
    return @()
}

function Show-FleetPcTable {
    param([object[]]$Pcs, [string[]]$OnlineNames = @(), [switch]$Probed, [string[]]$UpNames = @())
    if (@($Pcs).Count -eq 0) { Write-Host "   (no known PCs - use [1] Discover)" -ForegroundColor DarkGray; return }
    Write-Host ("   {0,-18} {1,-16} {2,-8} {3,-6} {4}" -f 'PC', 'IP', 'Version', 'WinRM', 'Last seen') -ForegroundColor DarkGray
    foreach ($p in $Pcs) {
        $on = $OnlineNames -contains $p.Name
        $off = ($Probed -and -not $on -and ($UpNames -notcontains $p.Name))
        $cr = ''; if ($p.Cred) { $cr = "  [login: $($p.Cred)]" }
        if ($p.Version -and (Test-FleetOutdated "$($p.Version)")) { $cr += '  [outdated: [U] updates it]' }
        $tail = ''; $col = 'Gray'
        if ($on) { $tail = '  <- answers now'; $col = 'Green' }
        elseif ($off) { $tail = '  <- OFFLINE (no connection)'; $col = 'Red' }
        elseif ($Probed -and -not $p.Version) { $tail = '  <- WoL only (no agent)'; $col = 'Red' }
        Write-Host ("   {0,-18} {1,-16} {2,-8} {3,-6} {4}{5}{6}" -f $p.Name, $p.Ip, $p.Version, $(if ($p.WinRM) { 'yes' } else { 'no' }), $p.LastSeen, $tail, $cr) -ForegroundColor $col
    }
}

# ---- menus ---------------------------------------------------------------------------------------
function Show-FleetAgentMenu {
    do {
        Show-Header
        Show-PageTitle "THIS PC: AGENT MODE (receive orders)"
        $s = Get-ItbAgentStatus
        $f = { param($ok) if ($ok) { 'OK' } else { 'NO' } }
        Write-Host (" Startup task : {0}" -f $s.Task) -ForegroundColor $(if ($s.Running) { 'Green' } else { 'Yellow' })
        Write-Host (" WinRM        : {0}    Firewall (discovery): {1}    Script copy: {2} {3}" -f (& $f $s.WinRM), (& $f $s.Firewall), (& $f $s.Script), $s.Version) -ForegroundColor Gray
        Write-Host (" Answers discovery now: {0}    Scope: {1}    Group: '{2}'" -f (& $f $s.Listening), $s.AllowFrom, $s.Group) -ForegroundColor Gray
        Write-Host ""
        Write-Host "   [1] Prepare this PC to receive orders  (WinRM + firewall + startup task)" -ForegroundColor Green
        Write-Host "   [2] Uninstall agent mode  (task + firewall + folder; optional WinRM)" -ForegroundColor Red
        Write-Host "   [3] Refresh" -ForegroundColor Cyan
        Write-Host "   [4] Stop the service now  (stays installed; starts again at boot)" -ForegroundColor Yellow
        Write-Host "   [5] Start the service" -ForegroundColor Green
        Show-PageFooter "[1-5] Choose`n[B] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            '1' {
                if (-not $s.Admin) { Show-Message "Run ITToolBox as Administrator." "Error"; Wait-KeyPress; break }
                $g = (Read-Host " Group name (optional; the orchestrator must use the same; ENTER = none)").Trim()
                $a = (Read-Host " Who may connect? ENTER = my subnet | ANY | IPs / CIDRs (10.0.0.5,10.0.1.0/24)").Trim()
                if ($a -ieq 'any') { $a = 'Any' }
                $wg = ((Read-Host " Is this PC outside a domain (workgroup) and managed with a LOCAL admin account? (Y/N)").Trim().ToUpper() -in @('Y'))
                try { [void](Enable-ItbAgent -Group $g -AllowFrom $a -Workgroup:$wg) } catch { Show-Message $_.Exception.Message "Error" }
                Wait-KeyPress
            }
            '2' {
                if ((Read-Host " Type YES to turn agent mode off").Trim().ToUpper() -eq 'YES') {
                    $dr = ((Read-Host " Also turn WinRM off? (Y/N)").Trim().ToUpper() -in @('Y'))
                    try { [void](Disable-ItbAgent -DisableRemoting:$dr) } catch { Show-Message $_.Exception.Message "Error" }
                    Wait-KeyPress
                }
            }
            '4' { try { [void](Stop-ItbAgentService); Show-Message "Agent service stopped." "Success" } catch { Show-Message $_.Exception.Message "Error" }; Wait-KeyPress }
            '5' { try { [void](Start-ItbAgentService); Start-Sleep -Seconds 2 } catch { Show-Message $_.Exception.Message "Error" }; Wait-KeyPress }
            'B' { return }
            '' { }
        }
    } while ($true)
}

# START MODE "Agent Mode": turns agent mode on directly (defaults: saved agent.json, else this subnet) and shows its
# status. Returns 'menu' (continue to the main menu) or 'quit' (leave; the agent keeps running as a startup task).
function Show-ItbAgentMode {
    $res = 'quit'
    $held = $false   # the user stopped the service on purpose: do not start it again in this screen
    do {
        Show-Header
        Show-PageTitle "AGENT MODE"
        $s = Get-ItbAgentStatus
        if (-not $held -and -not ($s.Running -and $s.WinRM -and $s.Firewall -and $s.Script)) {
            if (-not $s.Admin) { Show-Message "Run ITToolBox as Administrator to enable agent mode." "Error" }
            else {
                Write-Host " Preparing this PC to receive orders..." -ForegroundColor Cyan
                $cfg = Get-ItbAgentConfig
                $dom = $true; try { $dom = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { }
                if (-not $dom) { Write-Host " [!] Not in a domain: remote local administrators are allowed (LocalAccountTokenFilterPolicy=1). Turn agent mode off to revert." -ForegroundColor Yellow }
                try { [void](Enable-ItbAgent -Group $cfg.Group -AllowFrom $cfg.AllowFrom -Workgroup:(-not $dom)) } catch { Show-Message $_.Exception.Message "Error" }
                Start-Sleep -Seconds 2
                $s = Get-ItbAgentStatus
            }
        }
        $y = { param($b) if ($b) { 'OK' } else { 'NO' } }
        Write-Host ""
        Write-Host (" This PC       : {0}   (ITToolBox v{1})" -f [Environment]::MachineName, $SCRIPT_VERSION) -ForegroundColor White
        Write-Host (" Startup task  : {0}" -f $s.Task) -ForegroundColor $(if ($s.Running) { 'Green' } else { 'Yellow' })
        Write-Host (" WinRM: {0}   Firewall: {1}   Answers discovery: {2}" -f (& $y $s.WinRM), (& $y $s.Firewall), (& $y $s.Listening)) -ForegroundColor Gray
        Write-Host (" Allowed from  : {0}    Group: '{1}'" -f $s.AllowFrom, $s.Group) -ForegroundColor Gray
        Write-Host ""
        if ($s.Running -and $s.WinRM) { Write-Host " READY: this PC can be found and controlled from the orchestrator (Remote Box > Discover)." -ForegroundColor Green }
        elseif ($held) { Write-Host " STOPPED: the service is installed but not running (it starts again at boot)." -ForegroundColor Yellow }
        else { Write-Host " NOT READY: see the status above." -ForegroundColor Red }
        Write-Host ""
        Write-Host "   [R] Refresh" -ForegroundColor Cyan
        Write-Host "   [S] Stop the service now  (stays installed)" -ForegroundColor Yellow
        Write-Host "   [T] Start the service" -ForegroundColor Green
        Write-Host "   [O] Uninstall agent mode  (task, firewall rule, folder; optional WinRM)" -ForegroundColor Red
        Write-Host "   [M] Continue to the main menu" -ForegroundColor White
        Write-Host "   [Q] Quit  (the agent is persistent: it keeps running; reopen this screen to stop or uninstall it)" -ForegroundColor White
        switch ((Read-Host " Option [Q]").Trim().ToUpper()) {
            'R' { }
            'S' { try { [void](Stop-ItbAgentService); $held = $true } catch { Show-Message $_.Exception.Message "Error" }; Wait-KeyPress }
            'T' { try { [void](Start-ItbAgentService); $held = $false; Start-Sleep -Seconds 2 } catch { Show-Message $_.Exception.Message "Error" }; Wait-KeyPress }
            'O' {
                if ((Read-Host " Type YES to uninstall agent mode").Trim().ToUpper() -eq 'YES') {
                    $dr = ((Read-Host " Also turn WinRM off? (Y/N)").Trim().ToUpper() -in @('Y'))
                    $off = $false
                    try { [void](Disable-ItbAgent -DisableRemoting:$dr); $off = $true } catch { Show-Message $_.Exception.Message "Error" }
                    Wait-KeyPress
                    # leave this screen: it would switch the agent on again at the top of the loop
                    if ($off) { return 'menu' }
                }
            }
            'M' { return 'menu' }
            default { return 'quit' }
        }
    } while ($true)
}

# Apps + packs + scripts picker for the remote install. Returns @{ Apps; Scripts } or $null.
function Select-RemoteInstallItems {
    $apps = @(); $scripts = @()
    do {
        Write-Host ""
        Write-Host ("   Selected: {0} app(s), {1} script(s)" -f $apps.Count, $scripts.Count) -ForegroundColor DarkGray
        Write-Host "   [A] Choose apps   [P] Choose packs   [S] Choose scripts   [G] Go   [B] Cancel" -ForegroundColor Cyan
        switch ((Read-Host " Option").Trim().ToUpper()) {
            'A' { $it = Get-AppItems; if ($it.Count) { $r = Invoke-SelectionMenu -Title "CHOOSE APPS" -Items $it -Actions @(@{ Key = 'G'; Text = 'Add the selected apps' }) -GroupByTag; if ($r -and $r.Action -eq 'G') { $apps += @($r.Items) } } }
            'P' {
                $pk = @($script:AppLists); if ($pk.Count -eq 0) { Show-Message "There are no packs." "Warning"; break }
                $pi = @($pk | ForEach-Object { [pscustomobject]@{ Label = $_.Name; Value = $_; Tag = 'Packs'; Disabled = $false; Note = ("{0} app(s)" -f @($_.Apps).Count) } })
                $r = Invoke-SelectionMenu -Title "CHOOSE PACKS" -Items $pi -Actions @(@{ Key = 'G'; Text = 'Add the apps of the selected packs' }) -GroupByTag
                if ($r -and $r.Action -eq 'G') { foreach ($p in @($r.Items)) { $apps += @($p.Apps) } }
            }
            'S' { $it = Get-ScriptItems; if ($it.Count) { $r = Invoke-SelectionMenu -Title "CHOOSE SCRIPTS" -Items $it -Actions @(@{ Key = 'G'; Text = 'Add the selected scripts' }) -GroupByTag; if ($r -and $r.Action -eq 'G') { $scripts += @($r.Items) } } else { Show-Message "The script library is empty." "Warning" } }
            'G' { if ($apps.Count + $scripts.Count -gt 0) { $seen = @{}; $ua = @($apps | Where-Object { $_ -and -not $seen["$($_.Name)".ToLowerInvariant()]++ }); return @{ Apps = $ua; Scripts = @($scripts | Select-Object -Unique) } } }
            'B' { return $null }
        }
    } while ($true)
}

function Test-FleetDestPath { param([string]$Path) return [bool]("$Path".Trim() -match '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)[^<>"|?*]*$') }
function Format-FleetSize {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}
# No size limit: files travel in 1 MB chunks over the WinRM session, with an overall bar (Id 6) and a per-file bar (Id 7).
$script:FleetChunk = 1MB
$script:RemoteChunkWriteSb = { param($Path, $B64, $First) $b = [Convert]::FromBase64String($B64); $m = if ($First) { 'Create' } else { 'Append' }; $fs = [IO.File]::Open($Path, $m, 'Write', 'Read'); try { if ($b.Length) { $fs.Write($b, 0, $b.Length) } } finally { $fs.Dispose() } }
$script:RemoteChunkReadSb = { param($Path, [int64]$Off, [int]$Len) $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite'); try { [void]$fs.Seek($Off, 'Begin'); $buf = New-Object byte[] $Len; $n = $fs.Read($buf, 0, $Len); if ($n -lt $Len) { $t = New-Object byte[] $n; [Array]::Copy($buf, $t, $n); $buf = $t } } finally { $fs.Dispose() }; [Convert]::ToBase64String($buf) }
$script:RemoteMkdirsSb = { param($Dirs) foreach ($d in @($Dirs)) { if (-not (Test-Path -LiteralPath $d)) { [void](New-Item -ItemType Directory -Path $d -Force) } } }
$script:RemoteTreeSb = {
    param($Path)
    $it = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $it.PSIsContainer) { return @([pscustomobject]@{ Rel = $it.Name; Full = $it.FullName; Size = [int64]$it.Length; IsDir = $false }) }
    $root = $it.FullName.TrimEnd('\', '/'); $out = @([pscustomobject]@{ Rel = $it.Name; Full = $root; Size = [int64]0; IsDir = $true })
    foreach ($c in @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue)) { $out += [pscustomobject]@{ Rel = ($it.Name + $c.FullName.Substring($root.Length)); Full = $c.FullName; Size = $(if ($c.PSIsContainer) { [int64]0 } else { [int64]$c.Length }); IsDir = [bool]$c.PSIsContainer } }
    return $out
}
# Local files / folders -> flat list { Full; Rel; Size; IsDir } (Rel = name under the destination folder).
function Get-LocalTransferTree {
    param([string[]]$Paths)
    $out = @()
    foreach ($f in @($Paths)) {
        $it = Get-Item -LiteralPath $f -Force -ErrorAction Stop
        if (-not $it.PSIsContainer) { $out += [pscustomobject]@{ Full = $it.FullName; Rel = $it.Name; Size = [int64]$it.Length; IsDir = $false }; continue }
        $root = $it.FullName.TrimEnd('\', '/'); $out += [pscustomobject]@{ Full = $root; Rel = $it.Name; Size = [int64]0; IsDir = $true }
        foreach ($c in @(Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue)) { $out += [pscustomobject]@{ Full = $c.FullName; Rel = ($it.Name + $c.FullName.Substring($root.Length)); Size = $(if ($c.PSIsContainer) { [int64]0 } else { [int64]$c.Length }); IsDir = [bool]$c.PSIsContainer } }
    }
    return @($out)
}
function Show-FleetTransferProgress {
    param($St, [string]$Label, [string]$File, [int64]$FileDone, [int64]$FileSize)
    $el = ([datetime]::UtcNow - $St.T0).TotalSeconds; $spd = if ($el -gt 1) { $St.Done / $el } else { 0 }
    $p = if ($St.Total -gt 0) { [int](100 * $St.Done / $St.Total) } else { 100 }
    $eta = if ($spd -gt 0 -and $St.Total -gt $St.Done) { ' - ETA ' + (Format-Elapsed (($St.Total - $St.Done) / $spd)) } else { '' }
    Show-Progress -Activity ("Transfer: $Label") -Status ("file {0}/{1} - {2} of {3} - {4}/s{5}" -f $St.FileNo, $St.FileCnt, (Format-FleetSize $St.Done), (Format-FleetSize $St.Total), (Format-FleetSize $spd), $eta) -Percent $p -Id 6
    $fp = if ($FileSize -gt 0) { [int](100 * $FileDone / $FileSize) } else { 100 }
    Show-Progress -Activity $File -Status ("{0} of {1}" -f (Format-FleetSize $FileDone), (Format-FleetSize $FileSize)) -Percent $fp -Id 7
}
# Local items -> folder on the remote session. $St is shared across PCs (overall progress).
function Copy-ItemsToRemote {
    param($Session, [object[]]$Items, [string]$Dest, $St, [string]$Label)
    $dirs = @($Dest) + @($Items | Where-Object { $_.IsDir } | ForEach-Object { Join-RemotePath $Dest $_.Rel }) + @($Items | Where-Object { -not $_.IsDir -and $_.Rel -match '\\|/' } | ForEach-Object { Split-Path (Join-RemotePath $Dest ($_.Rel -replace '/', '\')) -Parent })
    Invoke-Command -Session $Session -ScriptBlock $script:RemoteMkdirsSb -ArgumentList (, @($dirs | Select-Object -Unique)) -ErrorAction Stop
    foreach ($f in @($Items | Where-Object { -not $_.IsDir })) {
        $St.FileNo++; $rp = Join-RemotePath $Dest ($f.Rel -replace '/', '\'); $done = [int64]0; $first = $true
        $fs = [IO.File]::Open($f.Full, 'Open', 'Read', 'ReadWrite')
        try {
            $buf = New-Object byte[] $script:FleetChunk
            do {
                $n = $fs.Read($buf, 0, $buf.Length); $chunk = $buf; if ($n -ne $buf.Length) { $chunk = New-Object byte[] $n; [Array]::Copy($buf, $chunk, $n) }
                if ($n -gt 0 -or $first) { Invoke-Command -Session $Session -ScriptBlock $script:RemoteChunkWriteSb -ArgumentList $rp, ([Convert]::ToBase64String($chunk)), $first -ErrorAction Stop }
                $first = $false; $done += $n; $St.Done += $n
                Show-FleetTransferProgress -St $St -Label $Label -File $f.Rel -FileDone $done -FileSize $f.Size
                if ($global:ITB_ProgressHook -and (Get-Command UI-CheckCancel -ErrorAction SilentlyContinue)) { UI-CheckCancel }
            } while ($n -gt 0)
        } finally { $fs.Dispose() }
    }
}
# Remote tree (from RemoteTreeSb) -> local folder.
function Copy-ItemsFromRemote {
    param($Session, [object[]]$Items, [string]$LocalDir, $St, [string]$Label)
    foreach ($d in @($Items | Where-Object { $_.IsDir })) { [void](New-Item -ItemType Directory -Path (Join-Path $LocalDir ($d.Rel -replace '\\', [IO.Path]::DirectorySeparatorChar)) -Force) }
    foreach ($f in @($Items | Where-Object { -not $_.IsDir })) {
        $St.FileNo++; $lp = Join-Path $LocalDir ($f.Rel -replace '\\', [IO.Path]::DirectorySeparatorChar); $lpd = Split-Path $lp -Parent
        if (-not (Test-Path -LiteralPath $lpd)) { [void](New-Item -ItemType Directory -Path $lpd -Force) }
        $done = [int64]0; $out = [IO.File]::Open($lp, 'Create', 'Write', 'None')
        try {
            do {
                $len = [int][Math]::Min([int64]$script:FleetChunk, [int64]$f.Size - $done); if ($len -le 0) { break }
                $b64 = Invoke-Command -Session $Session -ScriptBlock $script:RemoteChunkReadSb -ArgumentList $f.Full, $done, $len -ErrorAction Stop
                $bytes = [Convert]::FromBase64String("$b64"); if ($bytes.Length -eq 0) { break }
                $out.Write($bytes, 0, $bytes.Length); $done += $bytes.Length; $St.Done += $bytes.Length
                Show-FleetTransferProgress -St $St -Label $Label -File $f.Rel -FileDone $done -FileSize $f.Size
                if ($global:ITB_ProgressHook -and (Get-Command UI-CheckCancel -ErrorAction SilentlyContinue)) { UI-CheckCancel }
            } while ($done -lt $f.Size)
        } finally { $out.Dispose() }
    }
}

# Copies local files / folders to a folder on remote PCs over a WinRM session, with overall and per-file progress.
# Returns rows { Computer; Name; ID; Code; Detail } (Code 0 = OK). Destination must be an absolute path on the target. No size limit.
function Send-FleetFiles {
    param([string[]]$Computers, [string[]]$Paths, [string]$Dest, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Send-FleetFiles' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ }); $src = @(); $dst = "$Dest".Trim().TrimEnd('\')
    if ($pcs.Count -eq 0) { Show-Message "No computers selected." "Warning"; return @() }
    if (-not (Test-FleetDestPath "$dst\")) { Show-Message "Destination must be an absolute path on the remote PC (C:\Folder or \\server\share)." "Error"; return @() }
    foreach ($x in @($Paths | Where-Object { $_ })) {
        $q = "$x".Trim().Trim('"')
        if (Test-Path -LiteralPath $q) { $src += (Resolve-Path -LiteralPath $q).ProviderPath } else { Show-Message "Not found here (skipped): $q" "Warning" }
    }
    if ($src.Count -eq 0) { Show-Message "No valid files or folders to send." "Warning"; return @() }
    $items = @(Get-LocalTransferTree -Paths $src); $files = @($items | Where-Object { -not $_.IsDir })
    $bytes = [int64](($files | Measure-Object Size -Sum).Sum)
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    Initialize-FleetClient -Targets $pcs
    $rows = @(); $lab0 = ("{0} file(s) -> {1}" -f $files.Count, $dst)
    $st = @{ Done = [int64]0; Total = ($bytes * $pcs.Count); FileNo = 0; FileCnt = ($files.Count * $pcs.Count); T0 = [datetime]::UtcNow }
    try {
        foreach ($pc in $pcs) {
            $sess = $null
            try {
                $sa = @{ ComputerName = $pc; ErrorAction = 'Stop' }; if ($Credential) { $sa.Credential = $Credential }
                $sess = New-PSSession @sa
                Copy-ItemsToRemote -Session $sess -Items $items -Dest $dst -St $st -Label $pc
                $rows += [pscustomobject]@{ Computer = $pc; Name = $lab0; ID = 'copy'; Code = 0; Detail = ("{0} sent" -f (Format-FleetSize $bytes)) }
            } catch {
                if ("$($_.Exception.Message)" -match 'cancel') { throw }
                $em = "$($_.Exception.Message)".Split("`n")[0]; $hint = Get-WinrmHint $em
                $rows += [pscustomobject]@{ Computer = $pc; Name = $lab0; ID = 'copy'; Code = $null; Detail = $(if ($hint) { "$em -> $hint" } else { $em }) }
            } finally { if ($sess) { Remove-PSSession $sess -ErrorAction SilentlyContinue } }
        }
    } finally { Complete-Progress -Id 7; Complete-Progress -Id 6 }
    Write-FleetRows -Rows $rows -Action 'Remote send files'
    return @($rows)
}

# Copies files / folders FROM remote PCs to a local folder over WinRM (same chunked transfer, overall + per-file progress, no size limit).
# One PC -> straight into LocalDir; several PCs -> one sub folder per PC. Returns rows { Computer; Name; ID; Code; Detail }.
function Receive-FleetFiles {
    param([string[]]$Computers, [string[]]$RemotePaths, [string]$LocalDir, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Receive-FleetFiles' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ }); $rps = @($RemotePaths | ForEach-Object { "$_".Trim().Trim('"') } | Where-Object { $_ })
    if ($pcs.Count -eq 0) { Show-Message "No computers selected." "Warning"; return @() }
    if ($rps.Count -eq 0) { Show-Message "No remote files or folders given." "Warning"; return @() }
    foreach ($q in $rps) { if (-not (Test-FleetDestPath $q)) { Show-Message "Remote path must be absolute (C:\Folder or \\server\share): $q" "Error"; return @() } }
    if (-not "$LocalDir".Trim()) { Show-Message "Give the local destination folder." "Error"; return @() }
    if (-not (Test-Path -LiteralPath $LocalDir -PathType Container)) { try { [void](New-Item -ItemType Directory -Path $LocalDir -Force -ErrorAction Stop) } catch { Show-Message "Cannot create local folder: $LocalDir" "Error"; return @() } }
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    Initialize-FleetClient -Targets $pcs
    $rows = @(); $work = @()
    try {
        # phase 1: connect and list everything (so the overall bar knows the grand total)
        foreach ($pc in $pcs) {
            $sess = $null; $trees = @(); $fail = @()
            try {
                $sa = @{ ComputerName = $pc; ErrorAction = 'Stop' }; if ($Credential) { $sa.Credential = $Credential }
                $sess = New-PSSession @sa
                foreach ($rp in $rps) {
                    try { $trees += , @(Invoke-Command -Session $sess -ScriptBlock $script:RemoteTreeSb -ArgumentList $rp -ErrorAction Stop) }
                    catch { $fail += ("{0}: {1}" -f $rp, "$($_.Exception.Message)".Split("`n")[0]) }
                }
                $work += [pscustomobject]@{ Pc = $pc; Sess = $sess; Trees = $trees; Fail = $fail }
            } catch {
                if ($sess) { Remove-PSSession $sess -ErrorAction SilentlyContinue }
                $em = "$($_.Exception.Message)".Split("`n")[0]; $hint = Get-WinrmHint $em
                $rows += [pscustomobject]@{ Computer = $pc; Name = 'get files'; ID = 'copy'; Code = $null; Detail = $(if ($hint) { "$em -> $hint" } else { $em }) }
            }
        }
        $all = @($work | ForEach-Object { foreach ($t in $_.Trees) { @($t | Where-Object { -not $_.IsDir }) } })
        $st = @{ Done = [int64]0; Total = [int64](($all | Measure-Object Size -Sum).Sum); FileNo = 0; FileCnt = $all.Count; T0 = [datetime]::UtcNow }
        # phase 2: copy
        foreach ($w in $work) {
            $dest = if ($pcs.Count -gt 1) { Join-Path $LocalDir (($w.Pc -replace '[\\/:*?"<>|]', '_')) } else { $LocalDir }
            $lab = ("{0} item(s) -> {1}" -f $w.Trees.Count, $dest); $before = $st.Done
            try {
                foreach ($t in $w.Trees) { Copy-ItemsFromRemote -Session $w.Sess -Items $t -LocalDir $dest -St $st -Label $w.Pc }
                if ($w.Fail.Count -gt 0) { $rows += [pscustomobject]@{ Computer = $w.Pc; Name = $lab; ID = 'copy'; Code = $(if ($w.Trees.Count -gt 0) { 0 } else { $null }); Detail = ("{0} received; not copied: {1}" -f (Format-FleetSize ($st.Done - $before)), ($w.Fail -join ' | ')) } }
                else { $rows += [pscustomobject]@{ Computer = $w.Pc; Name = $lab; ID = 'copy'; Code = 0; Detail = ("{0} received" -f (Format-FleetSize ($st.Done - $before))) } }
            } catch {
                if ("$($_.Exception.Message)" -match 'cancel') { throw }
                $rows += [pscustomobject]@{ Computer = $w.Pc; Name = $lab; ID = 'copy'; Code = $null; Detail = "$($_.Exception.Message)".Split("`n")[0] }
            }
        }
    } finally { foreach ($w in $work) { if ($w.Sess) { Remove-PSSession $w.Sess -ErrorAction SilentlyContinue } }; Complete-Progress -Id 7; Complete-Progress -Id 6 }
    Write-FleetRows -Rows $rows -Action 'Remote get files'
    return @($rows)
}

# ---- Remote update of the agent (v4.32.0) ------------------------------------------------------
# The orchestrator pushes a CLEAN copy of this script (every data section reset: no catalog, scripts, keys or
# settings leave this PC) to the agents. On the target: SHA-256 + syntax check, .bak, swap, restart the SYSTEM
# task; if the task does not stay Running the previous copy (and task definition) is restored.
function Test-FleetOutdated {
    param([string]$Version)
    try { return ([version]"$Version" -lt [version]$SCRIPT_VERSION) } catch { return $false }
}
# Returns the script text with every data section back to its default (same markers, parser-checked).
function Get-ItbCleanScriptText {
    if ([string]::IsNullOrEmpty($ScriptPath) -or -not (Test-Path -LiteralPath $ScriptPath)) { throw 'The script must run from a .ps1 file.' }
    $c = [IO.File]::ReadAllText($ScriptPath, [Text.Encoding]::UTF8)
    $nl = if ($c.Contains("`r`n")) { "`r`n" } else { "`n" }
    $url = "$BUILTIN_CATALOG_URL"
    $sync = @("`$SyncConfig = @{", "    DefaultUrl = '$url'", "    LastUrl    = ''", "    LastSync   = ''", "    LastHash   = ''", "    RecentUrls = @()", "    PinnedCerts = @()",
        "    StartupEnabled    = `$false", "    StartupMode       = 'Ask'", "    StartupApps       = `$true", "    StartupScripts    = `$false", "    StartupWol        = `$false",
        "    StartupSourceMode = 'Shared'", "    StartupSource     = ''", "    StartupAppsUrl    = ''", "    StartupScriptsUrl = ''", "    StartupWolUrl     = ''",
        "    StartupServeEnabled = `$false", "    StartupServeDir     = ''", "    StartupLocalHosts   = ''", "}") -join "`n"
    $def = [ordered]@{
        APPSCONFIG = "`$AppsConfig = @(`n)"; CATEGORIES = "`$CategoriesConfig = @(`n)"; LISTS = "`$PredefinedLists = @(`n)"; SYNCCONFIG = $sync
        SCRIPTS = "`$ScriptsConfig = @(`n)"; WOL = "`$WolConfig = @{`n    Devices = @(`n    )`n    Packs = @(`n    )`n}"
        AI = "`$script:AI_StateJson = @'`n{}`n'@"; NETAGENT = "`$script:NA_StateJson = @'`n{}`n'@"
    }
    foreach ($k in $def.Keys) {
        $mS = @([regex]::Matches($c, '(?m)^# <<' + $k + '_START>>')); $mE = @([regex]::Matches($c, '(?m)^# <<' + $k + '_END>>'))
        if ($mS.Count -ne 1 -or $mE.Count -ne 1) { throw "Section $k not found exactly once." }
        $i1 = $mS[0].Index + $mS[0].Length; $i2 = $mE[0].Index
        if ($i2 -le $i1) { throw "Section $k markers are out of order." }
        $lead = [regex]::Match($c.Substring($i1, $i2 - $i1), '^(\r?\n)+').Value; if (-not $lead) { $lead = $nl }
        $c = $c.Substring(0, $i1) + $lead + ([regex]::Replace($def[$k], '\r?\n', $nl)) + $nl + $c.Substring($i2)
    }
    $tk = $null; $er = $null; [void][Management.Automation.Language.Parser]::ParseInput($c, [ref]$tk, [ref]$er)
    if ($er -and @($er).Count -gt 0) { throw "The clean copy does not parse: $($er[0].Message)" }
    return $c
}
# Writes the clean copy to a temp file (UTF-8 with BOM, like the script itself). Returns { Path; Sha; Size; Version }.
function New-ItbUpdatePackage {
    $txt = Get-ItbCleanScriptText
    $f = Join-Path ([IO.Path]::GetTempPath()) ('itb_update_' + [Guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($f, $txt, (New-Object Text.UTF8Encoding($true)))
    $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($f))).Replace('-', '')
    return [pscustomobject]@{ Path = $f; Sha = $sha; Size = (Get-Item -LiteralPath $f).Length; Version = "$SCRIPT_VERSION" }
}
# ---- Update ITToolBox itself (v4.38.0) ------------------------------------------------------------------
# Downloads the latest published ITToolBox.ps1 (tag vX.Y.Z of the repository), checks it against the SHA-256
# published in the same tag (ITToolBox.ps1.sha256), copies EVERY data section of this script into it (catalog,
# categories, packs, scripts, Wake on LAN, sync and AI / NetAgent settings: they live inside the script) and swaps
# the file, keeping a backup of the current one. The running process keeps the old code until it is restarted.
# An Orchestrator then updates its agent PCs from Remote Box (the agents are pushed THIS version, so restart first).
$script:ITB_RawBase = 'https://raw.githubusercontent.com/dasehe/ittoolbox'
# Tags that have a published GitHub Release = the stable versions. $null when the API cannot be read.
function Get-ItbReleaseTags {
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        $r = Invoke-RestMethod -Uri 'https://api.github.com/repos/dasehe/ittoolbox/releases?per_page=50' -Headers @{ 'User-Agent' = 'ITToolBox'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 20 -ErrorAction Stop
        return @(@($r) | Where-Object { $_ -and -not $_.draft -and -not $_.prerelease } | ForEach-Object { [string]$_.tag_name })
    } catch { return $null } finally { $ProgressPreference = $pp }
}
# Stable = newest tag with a GitHub Release. Development (beta) = a newer tag that has no release yet: it is
# downloadable too, but may be unfinished. Without a readable release list every tag counts as stable.
# Tag / Version / Newer describe the stable one; DevTag / DevVersion / DevNewer the development one ('' when none).
function Get-ItbLatestVersion {
    $all = @(Get-NetAgentTags -Max 100 -Refresh)
    if ($all.Count -eq 0) { throw 'No published version found on GitHub.' }
    $rel = Get-ItbReleaseTags
    $stable = $null
    if ($rel -and $rel.Count -gt 0) { $stable = @($all | Where-Object { $rel -contains $_.Tag })[0] }
    $verified = [bool]$stable
    if (-not $stable) { $stable = $all[0] }
    $sv = $stable.Tag.TrimStart('v')
    $o = [ordered]@{ Tag = $stable.Tag; Version = $sv; Newer = ([version]$sv -gt [version]$SCRIPT_VERSION)
        DevTag = ''; DevVersion = ''; DevNewer = $false; Verified = $verified; RunningDev = ($verified -and ($rel -notcontains "v$SCRIPT_VERSION")) }
    if ($verified -and ([version]$all[0].Tag.TrimStart('v') -gt [version]$sv)) {
        $o.DevTag = $all[0].Tag; $o.DevVersion = $all[0].Tag.TrimStart('v'); $o.DevNewer = ([version]$o.DevVersion -gt [version]$SCRIPT_VERSION)
    }
    return [pscustomobject]$o
}
# New script text with every data section taken from the current one (sections missing in the new one are dropped).
function Merge-ItbConfig {
    param([string]$NewText, [string]$OldText)
    $nl = if ($OldText.Contains("`r`n")) { "`r`n" } else { "`n" }
    $c = [regex]::Replace($NewText, '\r?\n', $nl)
    $names = @([regex]::Matches($OldText, '(?m)^# <<([A-Z0-9_]+)_START>>') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    $kept = 0
    foreach ($k in $names) {
        $oS = @([regex]::Matches($OldText, '(?m)^# <<' + $k + '_START>>')); $oE = @([regex]::Matches($OldText, '(?m)^# <<' + $k + '_END>>'))
        $nS = @([regex]::Matches($c, '(?m)^# <<' + $k + '_START>>')); $nE = @([regex]::Matches($c, '(?m)^# <<' + $k + '_END>>'))
        if ($oS.Count -ne 1 -or $oE.Count -ne 1 -or $nS.Count -ne 1 -or $nE.Count -ne 1) { continue }
        $o1 = $oS[0].Index + $oS[0].Length; $o2 = $oE[0].Index; $n1 = $nS[0].Index + $nS[0].Length; $n2 = $nE[0].Index
        if ($o2 -le $o1 -or $n2 -le $n1) { continue }
        $c = $c.Substring(0, $n1) + $OldText.Substring($o1, $o2 - $o1) + $c.Substring($n2); $kept++
    }
    $tk = $null; $er = $null; [void][Management.Automation.Language.Parser]::ParseInput($c, [ref]$tk, [ref]$er)
    if ($er -and @($er).Count -gt 0) { throw "The updated script does not parse after copying your data: $($er[0].Message)" }
    return [pscustomobject]@{ Text = $c; Sections = $kept }
}
# Returns @{ Updated; From; To; Backup; Detail; Role }. -Text / -Expected: tests (skip the download).
function Update-ItbSelf {
    param([string]$Tag = '', [switch]$Force, [string]$Base = '')
    if ([string]::IsNullOrEmpty($ScriptPath) -or -not (Test-Path -LiteralPath $ScriptPath)) { throw 'The script must run from a .ps1 file.' }
    if (Test-ItbAgentInstalled) { throw 'This PC is an Agent: its ITToolBox is updated from the Orchestrator (Remote Box > update agents).' }
    if (-not $Base) { $Base = $script:ITB_RawBase }
    $role = Get-ItbRole
    if (-not $Tag) { $l = Get-ItbLatestVersion; $Tag = $l.Tag; if (-not $l.Newer -and -not $Force) { return [pscustomobject]@{ Updated = $false; From = $SCRIPT_VERSION; To = $l.Version; Backup = ''; Role = $role; Detail = "ITToolBox v$SCRIPT_VERSION is the latest published version." } } }
    if ($Tag -notmatch '^v\d+\.\d+\.\d+$') { throw "invalid version '$Tag'" }
    $url = "$Base/$Tag/ITToolBox.ps1"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_self_' + [Guid]::NewGuid().ToString('N')); $tmpS = "$tmp.sha256"
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    $mtx = $null; $owned = $false; $newF = "$ScriptPath.new"
    try {
        Write-Host "  Downloading ITToolBox $($Tag): $url" -ForegroundColor Gray
        try { Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop } catch { throw "could not download $Tag ($("$($_.Exception.Message)".Split("`n")[0]))" }
        try { Invoke-WebRequest -Uri "$url.sha256" -OutFile $tmpS -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop } catch { throw "$Tag publishes no checksum (ITToolBox.ps1.sha256): not updating." }
        $pub = ([regex]::Match([IO.File]::ReadAllText($tmpS), '\b[0-9A-Fa-f]{64}\b').Value).ToUpperInvariant()
        $bytes = [IO.File]::ReadAllBytes($tmp)
        $got = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '')
        if (-not $pub -or $got -ne $pub) { throw "integrity check failed for $Tag (SHA-256 $got, published $pub). Nothing was changed." }
        Write-Host "  SHA-256 checked." -ForegroundColor Green
        $newText = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
        $vm = [regex]::Match($newText, '(?m)^\$SCRIPT_VERSION\s*=\s*"([\d.]+)"')
        if (-not $vm.Success -or "v$($vm.Groups[1].Value)" -ne $Tag) { throw "the downloaded script is not version $Tag." }
        # one writer at a time (same mutex as Update-ScriptSection)
        try {
            $hk = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes(([string]$ScriptPath).ToLowerInvariant()))).Replace('-', '')
            $mtx = New-Object System.Threading.Mutex($false, ('ITToolBoxWrite_' + $hk))
            try { $owned = $mtx.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        } catch { $mtx = $null }
        $oldText = [IO.File]::ReadAllText($ScriptPath, [Text.Encoding]::UTF8)
        $m = Merge-ItbConfig -NewText $newText -OldText $oldText
        Write-Host ("  Your data was copied into the new version ({0} sections)." -f $m.Sections) -ForegroundColor Green
        $bd = Get-ItbSubDir 'backups'
        $bak = Join-Path $bd ("ITToolBox-v$SCRIPT_VERSION-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.ps1')
        Copy-Item -LiteralPath $ScriptPath -Destination $bak -Force
        [IO.File]::WriteAllText($newF, $m.Text, (New-Object Text.UTF8Encoding($true)))
        for ($try = 1; ; $try++) {
            try { Move-Item -LiteralPath $newF -Destination $ScriptPath -Force -ErrorAction Stop; break }
            catch { if ($try -ge 10) { throw }; Start-Sleep -Milliseconds 300 }
        }
        Write-ItbHistory -Action 'Update ITToolBox' -Result 'OK' -Target $env:COMPUTERNAME -Detail "v$SCRIPT_VERSION -> $Tag (backup $bak)"
        Write-Host "  ITToolBox updated: v$SCRIPT_VERSION -> $Tag. Backup: $bak" -ForegroundColor Green
        Write-Host "  Restart ITToolBox to run the new version." -ForegroundColor Yellow
        if ($role -eq 'Orchestrator') { Write-Host "  This PC is an Orchestrator: after restarting, open Remote Box and update the agent PCs ([U]) to push the new version." -ForegroundColor Yellow }
        return [pscustomobject]@{ Updated = $true; From = $SCRIPT_VERSION; To = $Tag.TrimStart('v'); Backup = $bak; Role = $role; Detail = "Updated to $Tag." }
    } finally {
        $ProgressPreference = $pp
        foreach ($f in @($tmp, $tmpS, $newF)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        if ($mtx) { if ($owned) { try { $mtx.ReleaseMutex() } catch { } }; $mtx.Dispose() }
    }
}
function Show-UpdateSelfMenu {
    Show-Header
    Show-PageTitle 'UPDATE ITTOOLBOX'
    Write-Host "  Installed: v$SCRIPT_VERSION   ($ScriptPath)" -ForegroundColor Gray
    try { $l = Get-ItbLatestVersion } catch { Show-Message "Could not read the latest version from GitHub: $("$($_.Exception.Message)".Split("`n")[0])" 'Warning'; Wait-KeyPress; return }
    if ($l.RunningDev) { Write-Host "  This is a DEVELOPMENT version (beta): it has no published release." -ForegroundColor Yellow }
    Write-Host ("  Stable (release): $($l.Tag)" + $(if ($l.Newer) { '   <- newer' } else { '   (you have it or newer)' })) -ForegroundColor $(if ($l.Newer) { 'Green' } else { 'Gray' })
    if ($l.DevTag) { Write-Host ("  Development (beta): $($l.DevTag)" + $(if ($l.DevNewer) { '   <- newer, NOT released: may be unfinished or unstable' } else { '   (you have it)' })) -ForegroundColor Yellow }
    Write-Host "  Your catalog, packs, scripts, Wake on LAN devices and settings are kept; a backup of this script is saved." -ForegroundColor DarkGray
    if ((Get-ItbRole) -eq 'Orchestrator') { Write-Host "  This PC is an Orchestrator: afterwards, update the agent PCs from Remote Box." -ForegroundColor DarkGray }
    $opts = @(); $tags = @{}
    if ($l.Newer) { $opts += '[1] Update to the stable version'; $tags['1'] = $l.Tag }
    if ($l.DevNewer) { $opts += '[2] Install the DEVELOPMENT version (beta)'; $tags['2'] = $l.DevTag }
    if ($opts.Count -eq 0) { Show-Message "ITToolBox v$SCRIPT_VERSION is the latest version." 'Success'; Wait-KeyPress; return }
    foreach ($o in $opts) { Write-Host "  $o" -ForegroundColor Yellow }
    Write-Host "  [V] Back" -ForegroundColor Yellow
    $c = (Read-Host).Trim().ToUpper()
    if (-not $tags.ContainsKey($c)) { return }
    $tag = $tags[$c]
    if ($c -eq '2') {
        Write-Host "  WARNING: $tag is a development (beta) version, not a release. It may contain bugs. A backup of the current script is kept so you can go back." -ForegroundColor Yellow
        if (-not (AI-Confirm "Install the development version $tag anyway?")) { return }
    } elseif (-not (AI-Confirm "Update to $tag now?")) { return }
    try { [void](Update-ItbSelf -Tag $tag) } catch { Show-Message "Update failed: $("$($_.Exception.Message)".Split("`n")[0])" 'Error' }
    Wait-KeyPress
}

$script:RemoteAgentDirSb = { Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'ITToolBox\Agent' }
# Runs ON the agent PC (Windows PowerShell 5.1, as the connecting admin).
$script:RemoteAgentUpdateSb = {
    param([string]$Dir, [string]$Sha, [string]$Ver, [string]$TaskName, [string]$TaskPath)
    $r = [ordered]@{ Computer = $env:COMPUTERNAME; Name = 'agent update'; ID = 'update'; Code = 1; Detail = '' }
    $new = Join-Path $Dir 'update\ITToolBox.ps1'; $cur = Join-Path $Dir 'ITToolBox.ps1'; $bak = Join-Path $Dir 'ITToolBox.ps1.bak'
    $rb = Join-Path $Dir 'rollback'; $xmlF = Join-Path $rb 'task.xml'; $ajBak = Join-Path $rb 'agent.json'
    $swapped = $false; $stopped = $false
    # helpers (run on the agent PC)
    $procsOf = { param($f) @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '-Agent\b' -and $_.CommandLine -like "*$f*" }) }
    $killAgent = { param($f) foreach ($p in @(& $procsOf $f)) { & taskkill.exe /PID $p.ProcessId /T /F 2>&1 | Out-Null } }
    $waitGone = { param($f, $sec) $end = (Get-Date).AddSeconds($sec); do { if (@(& $procsOf $f).Count -eq 0) { return $true }; Start-Sleep -Milliseconds 500 } while ((Get-Date) -lt $end); return $false }
    # last task result + tail of agent.log, to see WHY an agent did not stay up
    $diag = {
        $d = @()
        try { $ti = Get-ScheduledTaskInfo -TaskName $TaskName -TaskPath $TaskPath -ErrorAction Stop; $d += ('task result 0x{0:X}' -f $ti.LastTaskResult) } catch { }
        try { $lg = Join-Path $Dir 'agent.log'; if (Test-Path -LiteralPath $lg) { $d += ('agent.log: ' + (@(Get-Content -LiteralPath $lg -Tail 4 -ErrorAction Stop) -join ' | ')) } } catch { }
        ($d -join '; ')
    }
    # Running for 5 consecutive seconds and (if $NeedVer) agent.log shows "agent v<NeedVer> started" after $T0
    $health = {
        param([string]$NeedVer, [datetime]$T0, [int]$Max)
        $streak = 0; $logOk = [string]::IsNullOrEmpty($NeedVer)
        for ($i = 0; $i -lt $Max; $i++) {
            Start-Sleep -Seconds 1
            $st = (Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue).State
            if ($st -eq 'Running') { $streak++ } else { $streak = 0 }
            if (-not $logOk) {
                try {
                    foreach ($l in @(Get-Content -LiteralPath (Join-Path $Dir 'agent.log') -Tail 20 -ErrorAction Stop)) {
                        if ($l -match ('^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) agent v' + [regex]::Escape($NeedVer) + ' started')) {
                            if ([datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) -ge $T0.AddSeconds(-2)) { $logOk = $true }
                        }
                    }
                } catch { }
            }
            if ($streak -ge 5 -and $logOk) { return $true }
        }
        return $false
    }
    try {
        if (-not (Test-Path -LiteralPath $cur)) { throw 'The agent is not installed here (no agent script copy).' }
        if (-not (Test-Path -LiteralPath $new)) { throw 'The update file did not arrive.' }
        $h = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($new))).Replace('-', '')
        if ($h -ne $Sha) { throw 'Checksum mismatch: the file was damaged in transit (nothing changed).' }
        $tk = $null; $er = $null; [void][Management.Automation.Language.Parser]::ParseFile($new, [ref]$tk, [ref]$er)
        if ($er -and @($er).Count -gt 0) { throw "The new script does not parse on this PC: $($er[0].Message) (nothing changed)." }
        # Save the current setup (script copy, scheduled task definition, agent.json) so it can be put back as it was
        [void](New-Item -ItemType Directory -Path $rb -Force)
        Copy-Item -LiteralPath $cur -Destination $bak -Force
        try { Export-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction Stop | Set-Content -LiteralPath $xmlF -Encoding Unicode -Force } catch { }
        $ajCur = Join-Path $Dir 'agent.json'
        if (Test-Path -LiteralPath $ajCur) { Copy-Item -LiteralPath $ajCur -Destination $ajBak -Force }
        $stopped = $true
        Stop-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue
        & $killAgent $cur
        if (-not (& $waitGone $cur 15)) { throw 'The old agent process did not stop (nothing changed).' }
        Move-Item -LiteralPath $new -Destination $cur -Force; $swapped = $true
        try {
            $aj = Join-Path $Dir 'agent.json'
            if (Test-Path -LiteralPath $aj) { $j = Get-Content -LiteralPath $aj -Raw | ConvertFrom-Json; $j | Add-Member -NotePropertyName Version -NotePropertyValue $Ver -Force; [IO.File]::WriteAllText($aj, ($j | ConvertTo-Json), (New-Object Text.UTF8Encoding($false))) }
        } catch { }
        $t0 = Get-Date
        Start-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction Stop
        if (-not (& $health $Ver $t0 30)) { throw ('The agent did not stay running with the new version (' + (& $diag) + ').') }
        Remove-Item -LiteralPath (Join-Path $Dir 'update') -Recurse -Force -ErrorAction SilentlyContinue
        $r.Code = 0; $r.Detail = "updated to v$Ver (backup: ITToolBox.ps1.bak)"
    } catch {
        $m = "$($_.Exception.Message)".Split("`n")[0]
        if ($swapped -and (Test-Path -LiteralPath $bak)) {
            # put everything back as it was: stop, restore script + agent.json, re-create the task from the saved
            # definition if it is gone, start it and check it is really up
            try {
                Stop-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue
                & $killAgent $cur; [void](& $waitGone $cur 10)
                Copy-Item -LiteralPath $bak -Destination $cur -Force
                if (Test-Path -LiteralPath $ajBak) { Copy-Item -LiteralPath $ajBak -Destination (Join-Path $Dir 'agent.json') -Force }
                if (-not (Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $xmlF)) {
                    [void](Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Xml ([IO.File]::ReadAllText($xmlF)) -Force -ErrorAction Stop)
                }
                Start-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction Stop
                if (& $health '' (Get-Date) 15) { $m += ' - previous version restored and running' } else { $m += ' - previous version restored but the task is NOT running (' + (& $diag) + ')' }
            }
            catch { $m += ' - ROLLBACK FAILED, restore ITToolBox.ps1.bak by hand' }
        } elseif ($stopped) { try { Start-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue } catch { } }
        $r.Detail = $m
    }
    [pscustomobject]$r
}
# Pushes this version of ITToolBox to the agent copy on remote PCs. Same version = skipped (unless -Force);
# an agent with a NEWER version needs -Force. Returns rows { Computer; Name; ID; Code; Detail } (Code 0 = OK).
function Update-FleetAgents {
    param([string[]]$Computers, [switch]$Force, [pscredential]$Credential, [switch]$AskCredential, [string]$Auth = '')
    if ($Auth) { return (Invoke-FleetAuthSplit -Cmd 'Update-FleetAgents' -Params $PSBoundParameters -Auth $Auth) }
    $pcs = @($Computers | Where-Object { $_ })
    if ($pcs.Count -eq 0) { Show-Message "No computers selected." "Warning"; return @() }
    if ($AskCredential -and -not $Credential) { $Credential = Read-FleetCredential }
    $known = @{}; foreach ($k in @(Get-FleetPcs)) { $known["$($k.Name)".ToLowerInvariant()] = $k; if ($k.Target) { $known["$($k.Target)".ToLowerInvariant()] = $k } }
    $rows = @(); $todo = @()
    foreach ($pc in $pcs) {
        $v = ''; $k = $known["$pc".ToLowerInvariant()]; if ($k) { $v = "$($k.Version)" }
        if ($v -and -not $Force) {
            if ($v -eq $SCRIPT_VERSION) { $rows += [pscustomobject]@{ Computer = $pc; Name = 'agent update'; ID = 'update'; Code = 0; Detail = "already v$v (skipped)" }; continue }
            $newer = $false; try { $newer = ([version]$v -gt [version]$SCRIPT_VERSION) } catch { }
            if ($newer) { $rows += [pscustomobject]@{ Computer = $pc; Name = 'agent update'; ID = 'update'; Code = 1; Detail = "agent has a NEWER version (v$v > v$SCRIPT_VERSION); use Force to downgrade" }; continue }
        }
        $todo += $pc
    }
    if ($todo.Count -gt 0) {
        $pkg = New-ItbUpdatePackage
        try {
            Initialize-FleetClient -Targets $todo
            $items = @([pscustomobject]@{ Full = $pkg.Path; Rel = 'ITToolBox.ps1'; Size = [int64]$pkg.Size; IsDir = $false })
            $st = @{ Done = [int64]0; Total = ([int64]$pkg.Size * $todo.Count); FileNo = 0; FileCnt = $todo.Count; T0 = [datetime]::UtcNow }
            foreach ($pc in $todo) {
                $sess = $null
                try {
                    $sa = @{ ComputerName = $pc; ErrorAction = 'Stop' }; if ($Credential) { $sa.Credential = $Credential }
                    $sess = New-PSSession @sa
                    $dir = "$(Invoke-Command -Session $sess -ScriptBlock $script:RemoteAgentDirSb -ErrorAction Stop)".Trim()
                    Copy-ItemsToRemote -Session $sess -Items $items -Dest (Join-RemotePath $dir 'update') -St $st -Label $pc
                    $x = Invoke-Command -Session $sess -ScriptBlock $script:RemoteAgentUpdateSb -ArgumentList $dir, $pkg.Sha, $pkg.Version, $script:ItbAgentTask, $script:ItbAgentPath -ErrorAction Stop
                    $rows += [pscustomobject]@{ Computer = $pc; Name = 'agent update'; ID = 'update'; Code = [int]$x.Code; Detail = "$($x.Detail)" }
                } catch {
                    if ("$($_.Exception.Message)" -match 'cancel') { throw }
                    $em = "$($_.Exception.Message)".Split("`n")[0]; $hint = Get-WinrmHint $em
                    $rows += [pscustomobject]@{ Computer = $pc; Name = 'agent update'; ID = 'update'; Code = 1; Detail = $(if ($hint) { "$em -> $hint" } else { $em }) }
                } finally { if ($sess) { Remove-PSSession $sess -ErrorAction SilentlyContinue } }
            }
        } finally { Complete-Progress -Id 7; Complete-Progress -Id 6; Remove-Item -LiteralPath $pkg.Path -Force -ErrorAction SilentlyContinue }
        # confirm with the discovery beacon: the agent must now report the new version
        $okPcs = @($rows | Where-Object { $_.Code -eq 0 -and $todo -contains $_.Computer } | ForEach-Object { $_.Computer })
        if ($okPcs.Count -gt 0) {
            try {
                $names = @($okPcs | ForEach-Object { $k = $known["$_".ToLowerInvariant()]; if ($k) { "$($k.Name)" } else { "$_" } })
                [void](Test-FleetAgents -Names $names -Seconds 4)
                $now = @{}; foreach ($k in @(Get-FleetPcs)) { $now["$($k.Name)".ToLowerInvariant()] = "$($k.Version)"; if ($k.Target) { $now["$($k.Target)".ToLowerInvariant()] = "$($k.Version)" } }
                foreach ($r in @($rows | Where-Object { $okPcs -contains $_.Computer })) {
                    $nv = $now["$($r.Computer)".ToLowerInvariant()]
                    if ($nv -eq $SCRIPT_VERSION) { $r.Detail += ' - confirmed by discovery' } else { $r.Detail += " - discovery reports v$nv (it may need a few seconds)" }
                }
            } catch { }
        }
    }
    Write-FleetRows -Rows $rows -Action 'Remote agent update'
    return @($rows)
}

# ---- Credential manager (v4.20.0) -----------------------------------------------------------------
# Saved logins for remote / local PCs. The password is protected with DPAPI (Windows: only this user on this
# PC can read it). File: fleet\creds.json. Auth specs: 'current' (this script's permissions) | 'ask' |
# 'auto' (the credential assigned to each PC) | a saved credential name.
function Get-FleetCredFile { return (Join-Path (Get-ItbSubDir 'fleet') 'creds.json') }
function Protect-FleetSecret {
    param([securestring]$Secret)
    if (-not (($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows)) { throw 'Saved credentials need Windows (DPAPI).' }
    return (ConvertFrom-SecureString -SecureString $Secret)
}
function Unprotect-FleetSecret {
    param([string]$Text)
    return (ConvertTo-SecureString -String $Text)
}
function Get-FleetCreds {
    try {
        $f = Get-FleetCredFile
        if (Test-Path -LiteralPath $f) {
            $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
            return @(@($j) | Where-Object { $_ -and $_.Name } | ForEach-Object { [pscustomobject]@{ Name = "$($_.Name)"; User = "$($_.User)"; Secret = "$($_.Secret)"; Pcs = @(@($_.Pcs) | Where-Object { $_ } | ForEach-Object { "$_" }); Note = "$($_.Note)" } })
        }
    } catch { }
    return @()
}
function Save-FleetCreds {
    param([object[]]$All)
    $arr = @(@($All) | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; User = "$($_.User)"; Secret = "$($_.Secret)"; Pcs = @($_.Pcs); Note = "$($_.Note)" } })
    [IO.File]::WriteAllText((Get-FleetCredFile), (ConvertTo-Json -InputObject @($arr) -Depth 4), (New-Object Text.UTF8Encoding($false)))
}
function Test-FleetCredName { param([string]$Name) return [bool]("$Name" -match '^[A-Za-z0-9][A-Za-z0-9 ._-]{0,39}$' -and "$Name".ToLowerInvariant() -notin @('current', 'ask', 'auto')) }
# Adds or updates a credential. An empty password on an existing one keeps the saved password. Returns $null or the error.
function Set-FleetCred {
    param([string]$Name, [string]$User, [securestring]$Password, [string[]]$Pcs = @(), [string]$Note = '')
    $Name = "$Name".Trim(); $User = "$User".Trim()
    if (-not (Test-FleetCredName $Name)) { return 'Name: 1-40 letters, digits, space . _ - (not current / ask / auto).' }
    if (-not $User -or $User.Length -gt 128 -or $User -match '[\x00-\x1F"<>|*?]') { return 'User: DOMAIN\user or user@domain (max 128).' }
    $all = @(Get-FleetCreds); $old = $all | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    $sec = $null
    if ($Password -and $Password.Length -gt 0) { try { $sec = Protect-FleetSecret $Password } catch { return "$($_.Exception.Message)" } }
    elseif ($old -and $old.Secret) { $sec = $old.Secret } else { return 'Password required for this credential.' }
    $pl = @($Pcs | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and ($_ -eq '*' -or $_ -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') } | Select-Object -Unique)
    $rec = [pscustomobject]@{ Name = $Name; User = $User; Secret = $sec; Pcs = $pl; Note = "$Note".Trim() }
    Save-FleetCreds (@($all | Where-Object { $_.Name -ine $Name }) + $rec)
    Write-ItbHistory -Action 'Credential saved' -Result 'OK' -Target $Name -Detail $User
    return $null
}
function Remove-FleetCred {
    param([string[]]$Names)
    Save-FleetCreds @(Get-FleetCreds | Where-Object { $Names -inotcontains $_.Name })
    Write-ItbHistory -Action 'Credential removed' -Result 'OK' -Target ($Names -join ', ')
}
function Get-FleetCredential {
    param([string]$Name)
    $c = Get-FleetCreds | Where-Object { $_.Name -ieq "$Name".Trim() } | Select-Object -First 1
    if (-not $c) { return $null }
    try { return (New-Object System.Management.Automation.PSCredential($c.User, (Unprotect-FleetSecret $c.Secret))) } catch { return $null }
}
# Credential for ONE PC. $null = use this script's own (current) permissions.
function Resolve-FleetAuthFor {
    param([string]$Computer, [string]$Auth, [pscredential]$AskedCred)
    $a = "$Auth".Trim()
    if (-not $a -or $a -ieq 'current') { return $null }
    if ($a -ieq 'ask') { return $AskedCred }
    if ($a -match '^manual:([A-Za-z0-9+/=]*):([A-Za-z0-9+/=]*)$') {
        $mu = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])).Trim(); $mp = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[2]))
        if (-not $mu) { throw 'Manual credential: type the user (DOMAIN\user or PC\user).' }
        $ss = New-Object Security.SecureString; foreach ($ch in $mp.ToCharArray()) { $ss.AppendChar($ch) }; $ss.MakeReadOnly()
        return (New-Object System.Management.Automation.PSCredential($mu, $ss))
    }
    if ($a -ieq 'auto') {
        $cs = @(Get-FleetCreds)
        $dn = Get-FleetPcCred -Computer $Computer   # the default credential set on that PC wins
        $c = $null; if ($dn) { $c = $cs | Where-Object { $_.Name -ieq $dn } | Select-Object -First 1 }
        if (-not $c) { $c = $cs | Where-Object { @($_.Pcs) -icontains $Computer } | Select-Object -First 1 }
        if (-not $c) { $c = $cs | Where-Object { @($_.Pcs) -contains '*' } | Select-Object -First 1 }
        if ($c) { return (Get-FleetCredential $c.Name) }
        return $null
    }
    $cr = Get-FleetCredential $a
    if (-not $cr) { throw "Saved credential '$a' not found, has no password yet (imported: open Credentials and enter it) or cannot be read by this user." }
    return $cr
}
# Groups computers by the credential they use: @{ Cred; Pcs }.
function Split-FleetAuth {
    param([string[]]$Computers, [string]$Auth)
    $asked = $null; if ("$Auth".Trim() -ieq 'ask') { $asked = Read-FleetCredential }
    $groups = @{}; $order = @()
    foreach ($pc in @($Computers | Where-Object { $_ })) {
        $c = Resolve-FleetAuthFor -Computer $pc -Auth $Auth -AskedCred $asked
        $k = if ($c) { $c.UserName } else { '' }
        if (-not $groups.ContainsKey($k)) { $groups[$k] = @{ Cred = $c; Pcs = @() }; $order += $k }
        $groups[$k].Pcs += $pc
    }
    return @($order | ForEach-Object { $groups[$_] })
}
# Runs a fleet function once per credential group (used when -Auth is given).
function Invoke-FleetAuthSplit {
    param([string]$Cmd, [hashtable]$Params, [string]$Auth)
    $rows = @()
    foreach ($g in @(Split-FleetAuth -Computers $Params.Computers -Auth $Auth)) {
        $p = @{} + $Params; $p.Computers = @($g.Pcs); [void]$p.Remove('Auth'); [void]$p.Remove('AskCredential')
        if ($g.Cred) { $p.Credential = $g.Cred }
        $rows += @(& $Cmd @p)
    }
    return @($rows)
}

# ---- Remote file explorer (v4.20.0) ------------------------------------------------------------
# Runs with the permissions of the account used for the connection (agent PCs: whatever it may access).
$script:RemoteFsSb = {
    param($Op, $Path, $Arg)
    $r = [ordered]@{ Ok = $true; Detail = ''; Path = "$Path"; Items = @(); Text = '' }
    try {
        $leaf = { param($n) if ("$n" -match '[\\/:*?"<>|]' -or "$n" -in @('', '.', '..')) { throw "Invalid name: $n" } }
        switch ($Op) {
            'List' {
                if (-not "$Path") {
                    $r.Items = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } | ForEach-Object { [ordered]@{ Name = $_.Name; IsDir = $true; Size = [int64]$_.TotalSize; Modified = ("{0:N0} GB free" -f ($_.AvailableFreeSpace / 1GB)); Attr = 'Drive' } })
                } else {
                    $all = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)
                    $r.Detail = if ($all.Count -gt 5000) { "Showing 5000 of $($all.Count)" } else { '' }
                    $r.Items = @($all | Sort-Object @{ e = { -not $_.PSIsContainer } }, Name | Select-Object -First 5000 | ForEach-Object { [ordered]@{ Name = $_.Name; IsDir = [bool]$_.PSIsContainer; Size = $(if ($_.PSIsContainer) { [int64]0 } else { [int64]$_.Length }); Modified = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); Attr = "$($_.Attributes)" } })
                }
            }
            'Mkdir' { & $leaf $Arg; $np = Join-Path $Path $Arg; if (Test-Path -LiteralPath $np) { throw 'Already exists.' }; [void](New-Item -ItemType Directory -Path $np -ErrorAction Stop); $r.Detail = "Folder created: $np" }
            'NewFile' { & $leaf $Arg; $np = Join-Path $Path $Arg; if (Test-Path -LiteralPath $np) { throw 'Already exists.' }; [IO.File]::WriteAllText($np, '', (New-Object Text.UTF8Encoding($false))); $r.Detail = "File created: $np" }
            'ReadText' {
                $it = Get-Item -LiteralPath $Path -ErrorAction Stop
                if ($it.PSIsContainer) { throw 'It is a folder.' }; if ($it.Length -gt 5242880) { throw 'Too large to edit here (max 5 MB: the browser editor gets slow). Download it instead.' }
                $r.Text = [IO.File]::ReadAllText($it.FullName)
            }
            'WriteText' {
                $it = Get-Item -LiteralPath $Path -ErrorAction Stop; if ($it.PSIsContainer) { throw 'It is a folder.' }
                [IO.File]::WriteAllText($it.FullName, [string]$Arg, (New-Object Text.UTF8Encoding($false))); $r.Detail = "Saved: $($it.FullName)"
            }
            'Rename' { & $leaf $Arg; $it = Get-Item -LiteralPath $Path -ErrorAction Stop; Rename-Item -LiteralPath $it.FullName -NewName $Arg -ErrorAction Stop; $r.Detail = "Renamed to $Arg" }
            'Delete' {
                $it = Get-Item -LiteralPath $Path -Force -ErrorAction Stop; $fp = $it.FullName.TrimEnd('\')
                $prot = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $(if ($env:SystemDrive) { "$($env:SystemDrive)\Users" })) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
                if ($fp.Length -le 3 -or ($prot -icontains $fp)) { throw "Refused: system location ($fp)." }
                Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop; $r.Detail = "Deleted: $fp"
            }
            'Size' { $it = Get-Item -LiteralPath $Path -ErrorAction Stop; $r.Detail = "$(if ($it.PSIsContainer) { [int64](Get-ChildItem -LiteralPath $it.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } else { $it.Length })" }
            default { throw "Unknown operation: $Op" }
        }
    } catch { $r.Ok = $false; $r.Detail = "$($_.Exception.Message)".Split("`n")[0] }
    [pscustomobject]$r
}
# One explorer operation on one PC. Returns the remote result { Ok; Detail; Path; Items; Text }.
function Invoke-FleetFs {
    param([string]$Computer, [ValidateSet('List', 'Mkdir', 'NewFile', 'ReadText', 'WriteText', 'Rename', 'Delete', 'Size')][string]$Op, [string]$Path = '', [string]$Arg = '', [pscredential]$Credential, [string]$Auth = '')
    if ("$Path" -and -not (Test-FleetDestPath "$Path")) { throw "Path must be absolute on the remote PC (C:\Folder or \\server\share): $Path" }
    if ($Op -ne 'List' -and -not "$Path") { throw 'A path is required.' }
    if (-not $Credential -and $Auth) { $Credential = Resolve-FleetAuthFor -Computer $Computer -Auth $Auth }
    Initialize-FleetClient -Targets @($Computer)
    $ia = @{ ComputerName = $Computer; ScriptBlock = $script:RemoteFsSb; ArgumentList = @($Op, $Path, $Arg); ErrorAction = 'Stop' }; if ($Credential) { $ia.Credential = $Credential }
    try { $res = Invoke-Command @ia } catch { $em = "$($_.Exception.Message)".Split("`n")[0]; $h = Get-WinrmHint $em; throw $(if ($h) { "$em -> $h" } else { $em }) }
    if ($Op -notin @('List', 'ReadText', 'Size')) { Write-ItbHistory -Action "Remote file: $Op" -Result $(if ($res.Ok) { 'OK' } else { 'FAILED' }) -Target $Computer -Detail "$Path $Arg".Trim() }
    return $res
}
# Copies a remote file / folder to a LOCAL folder (WinRM session, 1 MB chunks, no size limit, overall + per-file progress). Returns $null or the error.
function Receive-FleetFile {
    param([string]$Computer, [string]$RemotePath, [string]$LocalDir, [pscredential]$Credential, [string]$Auth = '')
    if (-not (Test-FleetDestPath "$RemotePath")) { return 'Remote path must be absolute.' }
    if (-not (Test-Path -LiteralPath $LocalDir -PathType Container)) { try { [void](New-Item -ItemType Directory -Path $LocalDir -Force -ErrorAction Stop) } catch { return "Cannot create local folder: $LocalDir" } }
    if (-not $Credential -and $Auth) { $Credential = Resolve-FleetAuthFor -Computer $Computer -Auth $Auth }
    $sess = $null
    try {
        Initialize-FleetClient -Targets @($Computer)
        $sa = @{ ComputerName = $Computer; ErrorAction = 'Stop' }; if ($Credential) { $sa.Credential = $Credential }
        $sess = New-PSSession @sa
        $tree = @(Invoke-Command -Session $sess -ScriptBlock $script:RemoteTreeSb -ArgumentList $RemotePath -ErrorAction Stop)
        $files = @($tree | Where-Object { -not $_.IsDir })
        $st = @{ Done = [int64]0; Total = [int64](($files | Measure-Object Size -Sum).Sum); FileNo = 0; FileCnt = $files.Count; T0 = [datetime]::UtcNow }
        try { Copy-ItemsFromRemote -Session $sess -Items $tree -LocalDir $LocalDir -St $st -Label $Computer } finally { Complete-Progress -Id 7; Complete-Progress -Id 6 }
        Write-ItbHistory -Action 'Remote file: Download' -Result 'OK' -Target $Computer -Detail "$RemotePath -> $LocalDir ($(Format-FleetSize $st.Done))"
        return $null
    } catch { return "$($_.Exception.Message)".Split("`n")[0] } finally { if ($sess) { Remove-PSSession $sess -ErrorAction SilentlyContinue } }
}
# Lists a folder of THIS PC for the Web UI file picker (drives / root when empty). Returns { Path; Parent; Items }.
function Get-ItbLocalList {
    param([string]$Path = '')
    $items = @(); $parent = ''; $p = "$Path".Trim().Trim('"')
    if (-not $p) {
        $items = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } | ForEach-Object { [ordered]@{ Name = $_.Name; IsDir = $true; Size = [int64]0; Modified = '' } })
    } else {
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw "Folder not found: $p" }
        $full = (Resolve-Path -LiteralPath $p).ProviderPath; $p = $full
        $pp = Split-Path -Parent $full; if ($pp) { $parent = $pp }
        $all = @(Get-ChildItem -LiteralPath $full -Force -ErrorAction Stop | Sort-Object @{ e = { -not $_.PSIsContainer } }, Name | Select-Object -First 1500)
        $items = @($all | ForEach-Object { [ordered]@{ Name = $_.Name; IsDir = [bool]$_.PSIsContainer; Size = $(if ($_.PSIsContainer) { [int64]0 } else { [int64]$_.Length }); Modified = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm') } })
    }
    return [ordered]@{ Path = $p; Parent = $parent; Items = $items }
}
function Join-RemotePath { param([string]$Dir, [string]$Name) return ("$Dir".TrimEnd('\') + '\' + $Name) }
function Get-RemoteParent { param([string]$Path) $p = "$Path".TrimEnd('\'); if ($p -match '^[A-Za-z]:$') { return '' }; $i = $p.LastIndexOf('\'); if ($i -lt 0) { return '' }; $r = $p.Substring(0, $i); if ($r -match '^[A-Za-z]:$') { return $r + '\' }; return $r }

# Basic console explorer for one remote PC.
function Show-FleetExplorer {
    param([string]$Computer, [string]$Auth = '')
    $path = ''; $cred = $null
    try { if ($Auth -ieq 'ask') { $cred = Read-FleetCredential; $Auth = '' } } catch { }
    do {
        try { $res = Invoke-FleetFs -Computer $Computer -Op List -Path $path -Credential $cred -Auth $Auth } catch { Show-Message "$($_.Exception.Message)" "Error"; Wait-KeyPress; return }
        if (-not $res.Ok) { Show-Message $res.Detail "Error"; $path = Get-RemoteParent $path; if (-not $path -and $res.Detail) { Wait-KeyPress }; continue }
        $items = @($res.Items)
        Show-Header; Show-PageTitle ("FILES: {0}" -f $Computer)
        Write-Host (" Folder: {0}" -f $(if ($path) { $path } else { '(drives)' })) -ForegroundColor Cyan
        for ($i = 0; $i -lt $items.Count; $i++) { $it = $items[$i]; Write-Host ("  {0,3}. {1,-44} {2,12} {3}" -f ($i + 1), $(if ($it.IsDir) { "[$($it.Name)]" } else { $it.Name }), $(if ($it.IsDir) { '<dir>' } else { '{0:N0} KB' -f ([math]::Ceiling($it.Size / 1KB)) }), $it.Modified) -ForegroundColor $(if ($it.IsDir) { 'Yellow' } else { 'White' }) }
        if ($res.Detail) { Write-Host " $($res.Detail)" -ForegroundColor DarkGray }
        Write-Host "`n  [number] open folder / file menu   [..] up   [N] new folder   [F] new file   [U] upload   [B] back" -ForegroundColor Green
        $c = (Read-Host " Option").Trim()
        if ($c -in @('b', 'B')) { return }
        if ($c -eq '..') { $path = Get-RemoteParent $path; continue }
        $act = $null; $target = $null
        if ($c -match '^\d+$' -and [int]$c -ge 1 -and [int]$c -le $items.Count) {
            $it = $items[[int]$c - 1]; $full = if ($path) { Join-RemotePath $path $it.Name } else { $it.Name }
            if ($it.IsDir) { $path = $full; continue }
            $a = (Read-Host (" {0}: [V] view / edit text  [G] download  [R] rename  [D] delete  [ENTER] cancel" -f $it.Name)).Trim().ToUpper()
            $act = $a; $target = $full; $tname = $it.Name
        } elseif ($c.ToUpper() -in @('N', 'F', 'U')) { $act = $c.ToUpper() } else { continue }
        try {
            switch ($act) {
                'N' { $n = (Read-Host " Folder name").Trim(); if ($n -and $path) { $r = Invoke-FleetFs -Computer $Computer -Op Mkdir -Path $path -Arg $n -Credential $cred -Auth $Auth; Show-Message $r.Detail $(if ($r.Ok) { 'Success' } else { 'Error' }); Wait-KeyPress } }
                'F' { $n = (Read-Host " File name").Trim(); if ($n -and $path) { $r = Invoke-FleetFs -Computer $Computer -Op NewFile -Path $path -Arg $n -Credential $cred -Auth $Auth; Show-Message $r.Detail $(if ($r.Ok) { 'Success' } else { 'Error' }); Wait-KeyPress } }
                'U' { if ($path) { $lp = @((Read-Host " Local files / folders (full paths, separated by ;)") -split ';' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ }); if ($lp.Count) { [void](Send-FleetFiles -Computers @($Computer) -Paths $lp -Dest $path -Credential $cred -Auth $Auth); Wait-KeyPress } } }
                'G' { $ld = (Read-Host " Local folder to save into").Trim(); if ($ld) { $e = Receive-FleetFile -Computer $Computer -RemotePath $target -LocalDir $ld -Credential $cred -Auth $Auth; Show-Message $(if ($e) { $e } else { "Downloaded to $ld" }) $(if ($e) { 'Error' } else { 'Success' }); Wait-KeyPress } }
                'R' { $n = (Read-Host " New name").Trim(); if ($n) { $r = Invoke-FleetFs -Computer $Computer -Op Rename -Path $target -Arg $n -Credential $cred -Auth $Auth; Show-Message $r.Detail $(if ($r.Ok) { 'Success' } else { 'Error' }); Wait-KeyPress } }
                'D' { if ((Read-Host " Delete $target on $Computer? Type YES").Trim().ToUpper() -eq 'YES') { $r = Invoke-FleetFs -Computer $Computer -Op Delete -Path $target -Credential $cred -Auth $Auth; Show-Message $r.Detail $(if ($r.Ok) { 'Success' } else { 'Error' }); Wait-KeyPress } }
                'V' {
                    $r = Invoke-FleetFs -Computer $Computer -Op ReadText -Path $target -Credential $cred -Auth $Auth
                    if (-not $r.Ok) { Show-Message $r.Detail "Error"; Wait-KeyPress } else {
                        Write-Host ("`n----- {0} -----" -f $tname) -ForegroundColor Cyan; Write-Host $r.Text; Write-Host "-----"
                        if ((Read-Host " Replace the content? [Y] type new text (single line, \n = new line)  [ENTER] no").Trim().ToUpper() -in @('Y')) {
                            $nt = (Read-Host " New content").Replace('\n', "`n"); $w = Invoke-FleetFs -Computer $Computer -Op WriteText -Path $target -Arg $nt -Credential $cred -Auth $Auth; Show-Message $w.Detail $(if ($w.Ok) { 'Success' } else { 'Error' })
                        }
                        Wait-KeyPress
                    }
                }
            }
        } catch { Show-Message "$($_.Exception.Message)" "Error"; Wait-KeyPress }
    } while ($true)
}

# Credential manager menu (console).
function Show-FleetCredMenu {
    do {
        Show-Header; Show-PageTitle "REMOTE BOX: CREDENTIALS"
        $cs = @(Get-FleetCreds)
        if ($cs.Count -eq 0) { Write-Host "  (no saved credentials)" -ForegroundColor DarkGray }
        $i = 0; foreach ($c in $cs) { $i++; Write-Host ("  {0,2}. {1,-22} {2,-30} PCs: {3}" -f $i, $c.Name, $c.User, $(if (@($c.Pcs).Count) { @($c.Pcs) -join ', ' } else { '(none)' })) -ForegroundColor White }
        Write-Host "`n  Passwords are protected with Windows DPAPI (only this user on this PC can use them)." -ForegroundColor DarkGray
        $kp = @(Get-FleetPcs)
        if ($kp.Count) { Write-Host ("  Default per PC: " + (($kp | ForEach-Object { "$($_.Name)=$(if ($_.Cred) { $_.Cred } else { '-' })" }) -join '  ')) -ForegroundColor DarkGray }
        Write-Host "  [A] Add / update   [D] Delete   [P] Default credential of a PC   [B] Back" -ForegroundColor Green
        switch ((Read-Host " Option").Trim().ToUpper()) {
            'P' {
                $pn = (Read-Host " PC name (as in the list)").Trim(); if (-not $pn) { break }
                $cn = (Read-Host " Credential name (ENTER = none)").Trim()
                $e = Set-FleetPcCred -Name $pn -Cred $cn; Show-Message $(if ($e) { $e } else { 'Saved.' }) $(if ($e) { 'Error' } else { 'Success' }); Wait-KeyPress
            }
            'A' {
                $n = (Read-Host " Name").Trim(); if (-not $n) { break }
                $u = (Read-Host " User (DOMAIN\user)").Trim(); $pw = Read-Host " Password (ENTER = keep the saved one)" -AsSecureString
                $pl = @((Read-Host " PCs that use it (names separated by space, * = all, ENTER = none)") -split '[,;\s]+' | Where-Object { $_ })
                $e = Set-FleetCred -Name $n -User $u -Password $pw -Pcs $pl; Show-Message $(if ($e) { $e } else { 'Saved.' }) $(if ($e) { 'Error' } else { 'Success' }); Wait-KeyPress
            }
            'D' { $n = (Read-Host " Name to delete").Trim(); if ($n) { Remove-FleetCred -Names @($n); Show-Message 'Deleted.' 'Success'; Wait-KeyPress } }
            'B' { return }
        }
    } while ($true)
}


function Read-FleetAuthChoice {
    $cs = @(Get-FleetCreds)
    Write-Host "  Run with: [ENTER] each PC's default credential (else saved for it, else this account)  [C] this account only  [A] or [M] manual: type user/password" -ForegroundColor DarkGray
    if ($cs.Count) { Write-Host ("  Saved credentials: " + (($cs | ForEach-Object { $_.Name }) -join ', ') + "  (type a name)") -ForegroundColor DarkGray }
    $x = (Read-Host " Credential").Trim()
    if (-not $x) { return 'auto' }
    if ($x.ToUpper() -eq 'C') { return 'current' }
    if ($x.ToUpper() -in @('A', 'M')) { return 'ask' }
    if ($x.ToUpper() -eq 'U') { return 'auto' }
    if (-not (Get-FleetCreds | Where-Object { $_.Name -ieq $x })) { Show-Message "Credential '$x' not found: using the current account." 'Warning'; return 'current' }
    return $x
}

function Show-RemoteInstallMenu {
    $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { return }
    $sel = Select-RemoteInstallItems; if (-not $sel) { return }
    $ac = Read-FleetAuthChoice
    if ((Read-Host (" Install {0} app(s) and run {1} script(s) on {2} PC(s). Type YES to continue" -f @($sel.Apps).Count, @($sel.Scripts).Count, $pcs.Count)).Trim().ToUpper() -ne 'YES') { return }
    if (@($sel.Apps).Count -gt 0) { [void](Invoke-RemoteDeploy -Computers $pcs -Apps $sel.Apps -Verb Install -Auth $ac) }
    if (@($sel.Scripts).Count -gt 0) { [void](Invoke-RemoteScripts -Computers $pcs -Scripts $sel.Scripts -Auth $ac) }
    Wait-KeyPress
}

function Show-FleetPowerMenu {
    do {
        Show-Header
        Show-PageTitle "REMOTE BOX: POWER"
        Write-Host "   [1] Wake on LAN  (turn on saved PCs)" -ForegroundColor Green
        Write-Host "   [2] Shut down PCs" -ForegroundColor Red
        Write-Host "   [3] Restart PCs" -ForegroundColor Yellow
        Write-Host "   [4] Scheduled restart / shutdown  (in 30m, 2h, or at 22:30)" -ForegroundColor Magenta
        Write-Host "   [5] Cancel a scheduled restart / shutdown" -ForegroundColor Cyan
        Show-PageFooter "[1-5] Choose`n[B] Back"
        $o = (Read-Host).Trim().ToUpper()
        if ($o -eq 'B') { return }
        if ($o -notin @('1', '2', '3', '4', '5')) { continue }
        $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { continue }
        if ($o -eq '1') {
            $rows = @(Invoke-FleetWake -Names $pcs)
            foreach ($r in $rows) { Write-Host ("  {0,-18} {1,-18} {2}" -f $r.Name, $r.Mac, $r.Detail) -ForegroundColor $(if ($r.Sent -gt 0) { 'Green' } else { 'Red' }) }
            Wait-KeyPress; continue
        }
        $act = 'Shutdown'; $delay = 0; $msg = ''
        if ($o -eq '3') { $act = 'Restart' }
        if ($o -eq '5') { $act = 'Cancel' }
        if ($o -eq '4') {
            if ((Read-Host " [R] Restart  [S] Shut down (ENTER = R)").Trim().ToUpper() -eq 'S') { $act = 'Shutdown' } else { $act = 'Restart' }
            $delay = ConvertTo-DelaySeconds (Read-Host " When? 30s | 30m | 2h | 22:30")
            if ($delay -le 0) { Show-Message "Invalid time." "Error"; Wait-KeyPress; continue }
        }
        if ($act -ne 'Cancel') { $msg = (Read-Host " Message shown to the user (ENTER = none)").Trim() }
        $ac = Read-FleetAuthChoice
        if ((Read-Host (" {0} {1} PC(s). Type YES to continue" -f $act, $pcs.Count)).Trim().ToUpper() -ne 'YES') { continue }
        [void](Invoke-FleetPower -Computers $pcs -Action $act -DelaySec $delay -Message $msg -Auth $ac)
        Wait-KeyPress
    } while ($true)
}

function Show-FleetMenu {
    $online = @()
    do {
        $role = Get-ItbRole
        Show-Header
        Show-PageTitle "REMOTE BOX"
        Write-Host (" Role of this PC: {0}" -f $(switch ($role) { 'Orchestrator' { 'ORCHESTRATOR (controls other PCs)' } 'Agent' { 'AGENT (can be controlled; cannot control others)' } default { 'not set' } })) -ForegroundColor $(if ($role -eq 'None') { 'Yellow' } else { 'Green' })
        if ($role -ne 'Orchestrator') {
            Write-Host ""
            if ($role -eq 'Agent') {
                Write-Host "   [7] Agent mode status / turn it off" -ForegroundColor White
            } else {
                Write-Host "   [O] Enable ORCHESTRATOR on this PC  (find PCs, install, power, Wake on LAN)" -ForegroundColor Green
                Write-Host "   [7] Enable AGENT mode on this PC    (be controlled by an orchestrator)" -ForegroundColor White
            }
            Write-Host "   [8] How it works / setup guide" -ForegroundColor White
            Show-PageFooter "[O/7/8] Choose`n[B] Back"
            switch ((Read-Host).Trim().ToUpper()) {
                'O' { if ($role -eq 'None') { $e = Set-ItbOrchestrator $true; if ($e) { Show-Message $e "Error"; Wait-KeyPress } } }
                '7' { Show-FleetAgentMenu }
                '8' { Show-FleetGuide }
                'B' { return }
            }
            continue
        }
        $ivs = Get-FleetCheckSec
        if (-not $script:FleetProbeAt -or ((Get-Date) - $script:FleetProbeAt).TotalSeconds -ge $ivs) { $script:FleetProbeAt = Get-Date; if (@(Get-FleetPcs).Count -gt 0) { Write-Host " Checking which PCs run the agent..." -ForegroundColor DarkGray; $up = @(Test-FleetAgents -Seconds 1); $script:FleetUp = @(Test-FleetReach) + $up; $online = @($online | Where-Object { $up -notcontains $_.Name }) + @($up | ForEach-Object { [pscustomobject]@{ Name = $_ } }) } }
        $known = @(Get-FleetPcs)
        Write-Host (" Known PCs: {0}   |   answering now: {1}" -f $known.Count, @($online).Count) -ForegroundColor DarkGray
        Show-FleetPcTable -Pcs $known -OnlineNames @($online | ForEach-Object { $_.Name }) -Probed -UpNames @($script:FleetUp)
        Write-Host ""
        Write-Host "   [1] Discover PCs running ITToolBox  (broadcast + optional other subnets)" -ForegroundColor Cyan
        Write-Host "   [2] Install on PCs  (apps, packs, scripts)" -ForegroundColor Green
        Write-Host "   [3] Uninstall apps on PCs" -ForegroundColor Red
        Write-Host "   [4] Update all apps on PCs  (winget upgrade --all)" -ForegroundColor Magenta
        Write-Host "   [5] Power: wake, shut down, restart, scheduled restart" -ForegroundColor Yellow
        Write-Host "   [6] Test connection (WinRM) to PCs" -ForegroundColor Yellow
        Write-Host "   [7] Add / remove PCs in the list" -ForegroundColor Yellow
        Write-Host "   [I] Check installed apps on PCs  (catalog vs what is installed)" -ForegroundColor Cyan
        Write-Host ("   [T] Agent check speed: every {0} s  (the list re-checks when it redraws)" -f $ivs) -ForegroundColor DarkGray
        Write-Host "   [U] Update ITToolBox on the agent PCs  (push this version, clean copy)" -ForegroundColor Magenta
        Write-Host "   [F] Send files / folders to PCs" -ForegroundColor Cyan
        Write-Host "   [G] Get files / folders from PCs  (to a local folder)" -ForegroundColor Cyan
        Write-Host "   [E] Explore files of a PC  (create / rename / delete / upload / download)" -ForegroundColor Cyan
        Write-Host "   [C] Credentials manager  (saved logins for one or several PCs)" -ForegroundColor Cyan
        Write-Host "   [W] Add PCs to Wake on LAN  (MAC detected automatically)" -ForegroundColor Cyan
        Write-Host "   [8] How it works / setup guide" -ForegroundColor White
        Write-Host "   [O] Turn Orchestrator off  (to use this PC as an Agent)" -ForegroundColor DarkGray
        Show-PageFooter "[1-8, I, T, U, F, G, E, C, W, O] Choose`n[B] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            '1' {
                $g = (Read-Host " Group (ENTER = none)").Trim()
                $x = (Read-Host " Other subnets / IPs to probe (e.g. 10.0.5.0/24 ; ENTER = only this LAN)").Trim()
                $online = @(Find-ItbPcs -Group $g -Extra @($x))
                if ($online.Count -eq 0) { Show-Message "No PC answered. Is agent mode ON there? (they must be on the same LAN or in the subnets you typed)" "Warning"; Wait-KeyPress }
                else {
                    Show-Message ("{0} PC(s) found and saved to the list." -f $online.Count) "Success"
                    if ((Read-Host " Add them to Wake on LAN too? (Y/N)").Trim().ToUpper() -in @('Y')) { foreach ($p in $online) { $e = Add-FleetPcToWol -Name $p.Name; Write-Host ("  {0,-18} {1}" -f $p.Name, $(if ($e) { $e } else { 'in Wake on LAN' })) -ForegroundColor $(if ($e) { 'Yellow' } else { 'Green' }) }; Wait-KeyPress }
                }
            }
            '2' { Show-RemoteInstallMenu }
            '3' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $items = Get-AppItems
                if ($items.Count -eq 0) { Show-Message "The catalog is empty." "Warning"; Wait-KeyPress; break }
                $res = Invoke-SelectionMenu -Title ("UNINSTALL ON {0} PC(S): CHOOSE APPS" -f $pcs.Count) -Items $items -Actions @(@{ Key = 'G'; Text = "Uninstall on the selected PCs" }) -GroupByTag
                if (-not $res -or $res.Action -ne 'G' -or @($res.Items).Count -eq 0) { break }
                $ac = Read-FleetAuthChoice
                if ((Read-Host (" Uninstall {0} app(s) on {1} PC(s). Type YES to continue" -f @($res.Items).Count, $pcs.Count)).Trim().ToUpper() -ne 'YES') { break }
                [void](Invoke-RemoteDeploy -Computers $pcs -Apps $res.Items -Verb Uninstall -Auth $ac)
                Wait-KeyPress
            }
            '4' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $ac = Read-FleetAuthChoice
                if ((Read-Host (" Update ALL apps on {0} PC(s). Type YES to continue" -f $pcs.Count)).Trim().ToUpper() -ne 'YES') { break }
                [void](Invoke-RemoteDeploy -Computers $pcs -Apps @() -Verb UpgradeAll -Auth $ac)
                Wait-KeyPress
            }
            '5' { Show-FleetPowerMenu }
            '6' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                Initialize-FleetClient -Targets $pcs
                foreach ($p in $pcs) {
                    $r = Test-FleetPc -Computer $p
                    if ($r.Ok) { Write-Host ("  [OK] {0}" -f $p) -ForegroundColor Green } else { Write-Host ("  [X]  {0}: {1}" -f $p, $r.Detail) -ForegroundColor Red; if ($r.Hint) { Write-Host ("       {0}" -f $r.Hint) -ForegroundColor Yellow } }
                }
                Wait-KeyPress
            }
            '7' {
                $t = (Read-Host " Add names / IPs (space separated) or type -name to remove (ENTER = cancel)").Trim()
                if ($t) {
                    foreach ($x in @($t -split '[,;\s]+' | Where-Object { $_ })) {
                        if ($x.StartsWith('-')) { Remove-FleetPc -Names @($x.Substring(1)) } else { try { Add-FleetPc $x } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red } }
                    }
                }
            }
            'E' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                Show-FleetExplorer -Computer $pcs[0] -Auth (Read-FleetAuthChoice)
            }
            'C' { Show-FleetCredMenu }
            'T' {
                $v = (Read-Host (" Check interval in seconds (3-600; 5 / 10 / 20 suggested; now {0}; ENTER = 10)" -f $ivs)).Trim(); if (-not $v) { $v = '10' }
                $e = Set-FleetCheckSec $v; if ($e) { Show-Message $e "Warning"; Wait-KeyPress } else { $script:FleetProbeAt = $null }
            }
            'I' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                if (@($script:AppsConfig).Count -eq 0) { Show-Message "The catalog is empty." "Warning"; Wait-KeyPress; break }
                $ac = Read-FleetAuthChoice
                [void](Invoke-FleetInventory -Computers $pcs -Auth $ac)
                Wait-KeyPress
            }
            'G' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $rp = @((Read-Host " Remote files / folders to get (full paths on the PCs, separated by ;)") -split ';' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ }); if ($rp.Count -eq 0) { break }
                $ld = (Read-Host " Local folder to save into (one sub folder per PC when several)").Trim(); if (-not $ld) { break }
                $ac = Read-FleetAuthChoice
                [void](Receive-FleetFiles -Computers $pcs -RemotePaths $rp -LocalDir $ld -Auth $ac)
                Wait-KeyPress
            }
            'U' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $fo = ((Read-Host " Reinstall even if the agent already has v$SCRIPT_VERSION, or has a newer one? (Y/N)").Trim().ToUpper() -in @('Y'))
                $ac = Read-FleetAuthChoice
                if ((Read-Host (" Update the agent on {0} PC(s) to v{1}. Type YES to continue" -f $pcs.Count, $SCRIPT_VERSION)).Trim().ToUpper() -ne 'YES') { break }
                [void](Update-FleetAgents -Computers $pcs -Force:$fo -Auth $ac)
                Wait-KeyPress
            }
            'F' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $fp = @((Read-Host " Files / folders to send (full paths, separated by ;)") -split ';' | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ }); if ($fp.Count -eq 0) { break }
                $dd = (Read-Host " Destination folder on the remote PCs (e.g. C:\Temp\ITB)").Trim(); if (-not $dd) { break }
                $ac = Read-FleetAuthChoice
                if ((Read-Host (" Send {0} item(s) to {1} PC(s). Type YES to continue" -f $fp.Count, $pcs.Count)).Trim().ToUpper() -ne 'YES') { break }
                [void](Send-FleetFiles -Computers $pcs -Paths $fp -Dest $dd -Auth $ac)
                Wait-KeyPress
            }
            'W' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                foreach ($n in $pcs) { $e = Add-FleetPcToWol -Name $n; Write-Host ("  {0,-18} {1}" -f $n, $(if ($e) { $e } else { 'in Wake on LAN' })) -ForegroundColor $(if ($e) { 'Yellow' } else { 'Green' }) }
                Wait-KeyPress
            }
            '8' { Show-FleetGuide }
            'O' { $e = Set-ItbOrchestrator $false; if ($e) { Show-Message $e "Error"; Wait-KeyPress } }
            'B' { return }
        }
    } while ($true)
}

