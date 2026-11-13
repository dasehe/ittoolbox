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
    return [ordered]@{
        Tool = 'ITToolBox'; Proto = 1; Host = [Environment]::MachineName; Fqdn = $fq; Version = $SCRIPT_VERSION
        OS = [Environment]::OSVersion.VersionString; Ips = @((Get-ItbLocalNets) | ForEach-Object { $_.Ip })
        WinRM = $winrm; Admin = (Test-FleetAdmin); Group = $Group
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
    Invoke-FleetStep 'Remove the agent folder' { Remove-Item -LiteralPath (Get-ItbAgentDir) -Recurse -Force -ErrorAction Stop } $log
    if ($DisableRemoting) { Invoke-FleetStep 'Disable PowerShell remoting' { Disable-PSRemoting -Force | Out-Null } $log }
    Write-Host ""
    Show-Message "Agent mode OFF.$(if (-not $DisableRemoting) { ' (WinRM stays on; use the option to turn it off too.)' })" "Success"
    Write-ItbHistory -Action 'Agent disable' -Result 'OK'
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
    $rows = @($Pcs | Where-Object { $_ } | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Target = "$($_.Target)"; Ip = "$($_.Ip)"; Version = "$($_.Version)"; OS = "$($_.OS)"; WinRM = [bool]$_.WinRM; Group = "$($_.Group)"; LastSeen = "$($_.LastSeen)"; Manual = [bool]$_.Manual } })
    [IO.File]::WriteAllText((Get-FleetFile), (ConvertTo-Json -InputObject @($rows) -Depth 4), (New-Object Text.UTF8Encoding($false)))
}
function Add-FleetPc {
    param([string]$Name)
    $n = "$Name".Trim()
    if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') { throw "Invalid name or IP '$n'." }
    $all = @(Get-FleetPcs)
    if ($all | Where-Object { $_.Name -ieq $n -or $_.Target -ieq $n -or $_.Ip -eq $n }) { return }
    $all += [pscustomobject]@{ Name = $n; Target = $n; Ip = $(if ($n -match '^\d+\.\d+\.\d+\.\d+$') { $n } else { '' }); Version = ''; OS = ''; WinRM = $false; Group = ''; LastSeen = ''; Manual = $true }
    Save-FleetPcs $all
}
function Remove-FleetPc {
    param([string[]]$Names)
    Save-FleetPcs @(Get-FleetPcs | Where-Object { $Names -inotcontains $_.Name })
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
                $found["$($j.Host)".ToLowerInvariant()] = [pscustomobject]@{ Name = "$($j.Host)"; Target = "$($j.Host)"; Ip = $ep.Address.ToString(); Version = "$($j.Version)"; OS = "$($j.OS)"; WinRM = [bool]$j.WinRM; Group = "$($j.Group)"; LastSeen = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Manual = $false; Online = $true }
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
    if (-not $NoSave -and $res.Count -gt 0) {
        $all = @(Get-FleetPcs | Where-Object { -not $found.ContainsKey("$($_.Name)".ToLowerInvariant()) }) + $res
        Save-FleetPcs ($all | Sort-Object Name)
    }
    return $res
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

# Client side of WinRM on THIS PC: the service must run and, outside a domain, the targets must be in
# TrustedHosts. Asks before changing anything. Windows only (no-op elsewhere).
function Initialize-FleetClient {
    param([string[]]$Targets)
    if ($env:ITB_NO_FLEETCLIENT) { return }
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
        if ((Read-Host " Add them? (Y/N)").Trim().ToUpper() -in @('Y', 'S')) {
            Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value (($have + $miss) -join ',') -Force
            Write-Host " TrustedHosts updated." -ForegroundColor Green
        }
    } catch { }
}

function Get-FleetGuideLines {
    return @(
        'HOW IT WORKS',
        '  Orders travel over WinRM (PowerShell remoting, port 5985) with a Windows administrator account.',
        '  ITToolBox adds two things on top: AGENT mode (prepares a PC) and the ORCHESTRATOR (finds PCs and deploys).',
        '',
        '1) ON EACH PC YOU WANT TO MANAGE  (agent)',
        '   Run ITToolBox as Administrator > Remote PCs > "This PC: agent mode" > Prepare.',
        '   It enables WinRM, opens the firewall only for your subnet (or the scope you choose), keeps a copy of',
        '   the script in ProgramData and runs a hidden SYSTEM task at boot that answers discovery (UDP 47820).',
        '   Shortcut: choose "Agent Mode" on the start screen (or Settings > Start mode) and it does it for you.',
        '   Many PCs at once: run the same on each with a GPO / script, or use: ITToolBox.ps1 -EnableAgent',
        '',
        '2) ON YOUR PC  (orchestrator)',
        '   Remote PCs > [1] Discover: finds every PC running the agent on your network(s).',
        '   Other subnets: type them (10.0.5.0/24) - broadcasts do not cross routers. You can also add PCs by name.',
        '   Then pick PCs and: install / uninstall apps, or update everything.',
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
    Show-PageTitle "REMOTE PCs - HOW IT WORKS"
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
    param([object[]]$Pcs, [string[]]$OnlineNames = @())
    if (@($Pcs).Count -eq 0) { Write-Host "   (no known PCs - use [1] Discover)" -ForegroundColor DarkGray; return }
    Write-Host ("   {0,-18} {1,-16} {2,-8} {3,-6} {4}" -f 'PC', 'IP', 'Version', 'WinRM', 'Last seen') -ForegroundColor DarkGray
    foreach ($p in $Pcs) {
        $on = $OnlineNames -contains $p.Name
        Write-Host ("   {0,-18} {1,-16} {2,-8} {3,-6} {4}{5}" -f $p.Name, $p.Ip, $p.Version, $(if ($p.WinRM) { 'yes' } else { 'no' }), $p.LastSeen, $(if ($on) { '  <- answers now' } else { '' })) -ForegroundColor $(if ($on) { 'Green' } else { 'Gray' })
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
        Write-Host "   [2] Turn agent mode off" -ForegroundColor Red
        Write-Host "   [3] Refresh" -ForegroundColor Cyan
        Show-PageFooter "[1-3] Choose`n[B] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            '1' {
                if (-not $s.Admin) { Show-Message "Run ITToolBox as Administrator." "Error"; Wait-KeyPress; break }
                $g = (Read-Host " Group name (optional; the orchestrator must use the same; ENTER = none)").Trim()
                $a = (Read-Host " Who may connect? ENTER = my subnet | ANY | IPs / CIDRs (10.0.0.5,10.0.1.0/24)").Trim()
                if ($a -ieq 'any') { $a = 'Any' }
                $wg = ((Read-Host " Is this PC outside a domain (workgroup) and managed with a LOCAL admin account? (Y/N)").Trim().ToUpper() -in @('Y', 'S'))
                try { [void](Enable-ItbAgent -Group $g -AllowFrom $a -Workgroup:$wg) } catch { Show-Message $_.Exception.Message "Error" }
                Wait-KeyPress
            }
            '2' {
                if ((Read-Host " Type YES to turn agent mode off").Trim().ToUpper() -eq 'YES') {
                    $dr = ((Read-Host " Also turn WinRM off? (Y/N)").Trim().ToUpper() -in @('Y', 'S'))
                    try { [void](Disable-ItbAgent -DisableRemoting:$dr) } catch { Show-Message $_.Exception.Message "Error" }
                    Wait-KeyPress
                }
            }
            'B' { return }
            '' { }
        }
    } while ($true)
}

# START MODE "Agent Mode": turns agent mode on directly (defaults: saved agent.json, else this subnet) and shows its
# status. Returns 'menu' (continue to the main menu) or 'quit' (leave; the agent keeps running as a startup task).
function Show-ItbAgentMode {
    $res = 'quit'
    do {
        Show-Header
        Show-PageTitle "AGENT MODE"
        $s = Get-ItbAgentStatus
        if (-not ($s.Running -and $s.WinRM -and $s.Firewall -and $s.Script)) {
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
        if ($s.Running -and $s.WinRM) { Write-Host " READY: this PC can be found and controlled from the orchestrator (Remote PCs > Discover)." -ForegroundColor Green }
        else { Write-Host " NOT READY: see the status above." -ForegroundColor Red }
        Write-Host ""
        Write-Host "   [R] Refresh" -ForegroundColor Cyan
        Write-Host "   [O] Turn agent mode off" -ForegroundColor Red
        Write-Host "   [M] Continue to the main menu" -ForegroundColor White
        Write-Host "   [Q] Quit  (the agent keeps running in the background)" -ForegroundColor White
        switch ((Read-Host " Option [Q]").Trim().ToUpper()) {
            'R' { }
            'O' { if ((Read-Host " Type YES to turn agent mode off").Trim().ToUpper() -eq 'YES') { try { [void](Disable-ItbAgent) } catch { Show-Message $_.Exception.Message "Error" }; Wait-KeyPress } }
            'M' { return 'menu' }
            default { return 'quit' }
        }
    } while ($true)
}

function Show-FleetMenu {
    $online = @()
    do {
        Show-Header
        Show-PageTitle "REMOTE PCs (orchestrator)"
        $known = @(Get-FleetPcs)
        Write-Host (" Known PCs: {0}   |   answering now: {1}" -f $known.Count, @($online).Count) -ForegroundColor DarkGray
        Show-FleetPcTable -Pcs $known -OnlineNames @($online | ForEach-Object { $_.Name })
        Write-Host ""
        Write-Host "   [1] Discover PCs running ITToolBox  (broadcast + optional other subnets)" -ForegroundColor Cyan
        Write-Host "   [2] Install apps on PCs" -ForegroundColor Green
        Write-Host "   [3] Uninstall apps on PCs" -ForegroundColor Red
        Write-Host "   [4] Update all apps on PCs  (winget upgrade --all)" -ForegroundColor Magenta
        Write-Host "   [5] Test connection (WinRM) to PCs" -ForegroundColor Yellow
        Write-Host "   [6] Add / remove PCs in the list" -ForegroundColor Yellow
        Write-Host "   [7] THIS PC: agent mode  (prepare it to receive orders)" -ForegroundColor White
        Write-Host "   [8] How it works / setup guide" -ForegroundColor White
        Show-PageFooter "[1-8] Choose`n[B] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            '1' {
                $g = (Read-Host " Group (ENTER = none)").Trim()
                $x = (Read-Host " Other subnets / IPs to probe (e.g. 10.0.5.0/24 ; ENTER = only this LAN)").Trim()
                $online = @(Find-ItbPcs -Group $g -Extra @($x))
                if ($online.Count -eq 0) { Show-Message "No PC answered. Is agent mode ON there? (they must be on the same LAN or in the subnets you typed)" "Warning"; Wait-KeyPress }
                else { Show-Message ("{0} PC(s) found and saved to the list." -f $online.Count) "Success"; Start-Sleep -Milliseconds 800 }
            }
            { $_ -in @('2', '3') } {
                $verb = if ($_ -eq '2') { 'Install' } else { 'Uninstall' }
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $items = Get-AppItems
                if ($items.Count -eq 0) { Show-Message "The catalog is empty." "Warning"; Wait-KeyPress; break }
                $res = Invoke-SelectionMenu -Title ("{0} ON {1} PC(S): CHOOSE APPS" -f $verb.ToUpper(), $pcs.Count) -Items $items -Actions @(@{ Key = 'G'; Text = "$verb on the selected PCs" }) -GroupByTag
                if (-not $res -or $res.Action -ne 'G' -or @($res.Items).Count -eq 0) { break }
                $ac = ((Read-Host " Use other credentials? (Y/N, N = your current account)").Trim().ToUpper() -in @('Y', 'S'))
                if ((Read-Host (" {0} {1} app(s) on {2} PC(s). Type YES to continue" -f $verb, @($res.Items).Count, $pcs.Count)).Trim().ToUpper() -ne 'YES') { break }
                [void](Invoke-RemoteDeploy -Computers $pcs -Apps $res.Items -Verb $verb -AskCredential:$ac)
                Wait-KeyPress
            }
            '4' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                $ac = ((Read-Host " Use other credentials? (Y/N, N = your current account)").Trim().ToUpper() -in @('Y', 'S'))
                if ((Read-Host (" Update ALL apps on {0} PC(s). Type YES to continue" -f $pcs.Count)).Trim().ToUpper() -ne 'YES') { break }
                [void](Invoke-RemoteDeploy -Computers $pcs -Apps @() -Verb UpgradeAll -AskCredential:$ac)
                Wait-KeyPress
            }
            '5' {
                $pcs = @(Select-FleetPcs); if ($pcs.Count -eq 0) { break }
                Initialize-FleetClient -Targets $pcs
                foreach ($p in $pcs) {
                    $r = Test-FleetPc -Computer $p
                    if ($r.Ok) { Write-Host ("  [OK] {0}" -f $p) -ForegroundColor Green } else { Write-Host ("  [X]  {0}: {1}" -f $p, $r.Detail) -ForegroundColor Red; if ($r.Hint) { Write-Host ("       {0}" -f $r.Hint) -ForegroundColor Yellow } }
                }
                Wait-KeyPress
            }
            '6' {
                $t = (Read-Host " Add names / IPs (space separated) or type -name to remove (ENTER = cancel)").Trim()
                if ($t) {
                    foreach ($x in @($t -split '[,;\s]+' | Where-Object { $_ })) {
                        if ($x.StartsWith('-')) { Remove-FleetPc -Names @($x.Substring(1)) } else { try { Add-FleetPc $x } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red } }
                    }
                }
            }
            '7' { Show-FleetAgentMenu }
            '8' { Show-FleetGuide }
            'B' { return }
            '' { }
        }
    } while ($true)
}

