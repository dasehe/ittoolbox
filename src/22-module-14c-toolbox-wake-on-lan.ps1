# ============================================================================
# MODULE 14c: TOOLBOX - WAKE ON LAN
#
# Devices (Name / MAC / optional broadcast / UDP port) and packs (named groups of devices)
# live in Module 4c and are rewritten by Save-WolToScript. Pure ASCII, PS 5.1 and 7+.
#
# ConvertTo-WolMac / Test-WolBroadcast       -> input normalization / validation
# ConvertTo-CanonicalWolDevice / Test-WolDevice / Convert-RawWolDevices
# ConvertTo-CanonicalWolPack                 -> canonical forms (packs hold device NAMES)
# Initialize-WolData / Save-WolToScript      -> load from / persist to Module 4c
# New-WolMagicPacket / Get-WolLocalTargets / Send-WolUdp / Send-WolPacket
#                                            -> 6 x FF + 16 x MAC, sent on every local network
# Invoke-WolWake                             -> wakes a list of devices (each MAC only once)
# Show-WolMenu                               -> main screen: tick devices AND packs, [W] wake
# Show-WolManageMenu                         -> add / edit / delete devices, packs, JSON
# Export-WolMenu / Invoke-WolImport          -> JSON (Format ITToolBoxDB, WolDevices / WolPacks)
# ============================================================================

$WOL_DEFAULT_PORT = 9
$WOL_STATUS_SECONDS = 5                      # online/offline check interval of the live Wake on LAN screen
$script:WolLive      = @{}                   # MAC -> @{ Online; Via; IP } (live status, this session)
$script:WolHostCache = @{}                   # IP  -> @{ Name; At; Task } (reverse DNS, this session)
$script:WolIpDirty   = $false                # an IP was learned and is not saved yet
$script:WolNameByMac = @{}                   # MAC -> last host name seen while it was online
$script:WolIntervalSec = $WOL_STATUS_SECONDS
$WOL_MAX_DEVICES  = 1000
$WOL_MAX_PACKS    = 200

# "aa-bb-cc-dd-ee-ff", "AABB.CCDD.EEFF", "aabbccddeeff" ... -> "AA:BB:CC:DD:EE:FF", or $null.
function ConvertTo-WolMac {
    param([object]$Text)
    $s = ConvertTo-SafeText $Text 40
    $h = [regex]::Replace($s, '[:\-\.\s]', '')
    if ($h -notmatch '^[0-9A-Fa-f]{12}$') { return $null }
    $h = $h.ToUpperInvariant()
    return ((0..5 | ForEach-Object { $h.Substring($_ * 2, 2) }) -join ':')
}

# Empty = automatic (every local network). Otherwise a dotted IPv4 address.
function Test-WolBroadcast {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $true }
    if ($Text -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $false }
    $ip = $null
    return ([System.Net.IPAddress]::TryParse($Text, [ref]$ip) -and $ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork)
}

function ConvertTo-CanonicalWolDevice {
    param([object]$d)
    $mac  = ConvertTo-WolMac $d.MAC
    $port = $WOL_DEFAULT_PORT
    $pRaw = ConvertTo-SafeText $d.Port 10
    if ($pRaw -ne "") {
        $pi = 0
        if ([int]::TryParse($pRaw, [ref]$pi) -and $pi -ge 1 -and $pi -le 65535) { $port = $pi } else { $port = 0 }
    }
    return @{
        Name      = ConvertTo-SafeText $d.Name 80
        MAC       = $(if ($mac) { $mac } else { "" })
        Broadcast = ConvertTo-SafeText $d.Broadcast 45
        Port      = $port
        IP        = ConvertTo-SafeText $d.IP 45
    }
}

# Returns $null when OK, or the reason the device is rejected.
function Test-WolDevice {
    param([hashtable]$D)
    if ([string]::IsNullOrWhiteSpace($D.Name)) { return "missing name" }
    if ([string]::IsNullOrWhiteSpace($D.MAC))  { return "invalid MAC address" }
    if (-not (Test-WolBroadcast $D.Broadcast)) { return "invalid broadcast address '$($D.Broadcast)'" }
    if (-not (Test-WolBroadcast $D.IP))        { return "invalid IP address '$($D.IP)'" }
    if ($D.Port -lt 1 -or $D.Port -gt 65535)   { return "invalid UDP port" }
    return $null
}

# Raw entries -> @{ Valid; Invalid; Duplicates }. Unique by name AND by MAC (first one wins).
function Convert-RawWolDevices {
    param([object[]]$Raw)
    $valid = @(); $invalid = @(); $dups = 0
    $seenN = @{}; $seenM = @{}; $i = 0
    foreach ($r in @($Raw)) {
        $i++
        if ($null -eq $r) { continue }
        if ($r -isnot [System.Management.Automation.PSCustomObject] -and $r -isnot [hashtable]) {
            $invalid += "device #${i}: not an object"; continue
        }
        $d = ConvertTo-CanonicalWolDevice $r
        $label = if ($d.Name) { $d.Name } else { "device #$i" }
        $err = Test-WolDevice -D $d
        if ($err) { $invalid += "${label}: $err"; continue }
        $kn = $d.Name.ToLowerInvariant()
        if ($seenN.ContainsKey($kn) -or $seenM.ContainsKey($d.MAC)) { $dups++; continue }
        $seenN[$kn] = $true; $seenM[$d.MAC] = $true
        $valid += $d
    }
    return @{ Valid = $valid; Invalid = $invalid; Duplicates = $dups }
}

function ConvertTo-CanonicalWolPack {
    param([object]$p)
    $names = @(); $seen = @{}
    foreach ($n in @($p.Devices)) {
        $t = ConvertTo-SafeText $n 80
        if ($t -and -not $seen.ContainsKey($t.ToLowerInvariant())) { $seen[$t.ToLowerInvariant()] = $true; $names += $t }
    }
    return @{ Name = (ConvertTo-SafeText $p.Name 100); Devices = $names }
}

function Get-WolDevice {
    param([string]$Name)
    return (@($script:WolDevices | Where-Object { $_.Name -ieq $Name }) | Select-Object -First 1)
}

function Get-WolDeviceByMac {
    param([string]$Mac)
    return (@($script:WolDevices | Where-Object { $_.MAC -eq $Mac }) | Select-Object -First 1)
}

function Get-WolPack {
    param([string]$Name)
    return (@($script:WolPacks | Where-Object { $_.Name -ieq $Name }) | Select-Object -First 1)
}

# Loads Module 4c into memory. Pack members that point to unknown devices are dropped.
function Initialize-WolData {
    $cfg  = $WolConfig
    $conv = Convert-RawWolDevices -Raw @($cfg.Devices)
    $script:WolDevices = @($conv.Valid)
    $script:WolPacks   = @()
    $seen = @{}
    foreach ($rp in @($cfg.Packs)) {
        if ($null -eq $rp) { continue }
        $p = ConvertTo-CanonicalWolPack $rp
        if ([string]::IsNullOrWhiteSpace($p.Name) -or $seen.ContainsKey($p.Name.ToLowerInvariant())) { continue }
        $seen[$p.Name.ToLowerInvariant()] = $true
        $members = @()
        foreach ($n in @($p.Devices)) { $d = Get-WolDevice $n; if ($d) { $members += $d.Name } }
        $script:WolPacks += @{ Name = $p.Name; Devices = $members }
    }
}

function ConvertTo-WolDeviceLiteral {
    param([object]$d)
    return "@{Name=$(ConvertTo-PsLiteral $d.Name); MAC=$(ConvertTo-PsLiteral $d.MAC); Broadcast=$(ConvertTo-PsLiteral $d.Broadcast); Port=$([int]$d.Port); IP=$(ConvertTo-PsLiteral $d.IP)}"
}

function ConvertTo-WolPackLiteral {
    param([object]$p)
    $items = @(@($p.Devices) | ForEach-Object { ConvertTo-PsLiteral $_ })
    $arr   = if ($items.Count -gt 0) { "@(" + ($items -join ", ") + ")" } else { "@()" }
    return "@{Name=$(ConvertTo-PsLiteral $p.Name); Devices=$arr}"
}

# Rewrites the WolConfig section (Module 4c).
function Save-WolToScript {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$WolConfig = @{`n    Devices = @(`n")
    foreach ($d in @($script:WolDevices | Sort-Object Name)) {
        [void]$sb.Append("        " + (ConvertTo-WolDeviceLiteral $d) + "`n")
    }
    [void]$sb.Append("    )`n    Packs = @(`n")
    foreach ($p in @($script:WolPacks | Sort-Object Name)) {
        [void]$sb.Append("        " + (ConvertTo-WolPackLiteral $p) + "`n")
    }
    [void]$sb.Append("    )`n}`n")
    $r = Update-ScriptSection -Name "WOL" -NewBlock $sb.ToString()
    if ($r) { Sync-FleetWol }
    return $r
}

# -----------------------------------------------------------------------------
# Sending
# -----------------------------------------------------------------------------

# Magic packet: 6 x 0xFF followed by the MAC repeated 16 times (102 bytes).
function New-WolMagicPacket {
    param([string]$Mac)
    $mb = New-Object byte[] 6
    for ($i = 0; $i -lt 6; $i++) { $mb[$i] = [Convert]::ToByte($Mac.Substring($i * 3, 2), 16) }
    $pkt = New-Object byte[] 102
    for ($i = 0; $i -lt 6; $i++) { $pkt[$i] = 255 }
    for ($r = 0; $r -lt 16; $r++) {
        for ($i = 0; $i -lt 6; $i++) { $pkt[6 + $r * 6 + $i] = $mb[$i] }
    }
    return ,$pkt
}

# Every active IPv4 network of this PC: @{ Local; Bcast; Name }. Skips loopback, tunnels,
# link-local (169.254.x.x) and /32 addresses (no broadcast domain).
function Get-WolLocalTargets {
    $t = @()
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ($ni.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            if ($ni.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel) { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                if ($null -eq $ua.IPv4Mask) { continue }
                $ip = $ua.Address.GetAddressBytes()
                if ($ip[0] -eq 169 -and $ip[1] -eq 254) { continue }
                $m = $ua.IPv4Mask.GetAddressBytes()
                $b = New-Object byte[] 4
                $same = $true
                for ($i = 0; $i -lt 4; $i++) {
                    $b[$i] = [byte](($ip[$i] -bor ((-bnot $m[$i]) -band 255)) -band 255)
                    if ($b[$i] -ne $ip[$i]) { $same = $false }
                }
                if ($same) { continue }
                $t += @{ Local = $ua.Address; Bcast = ([System.Net.IPAddress]::new([byte[]]$b)); Name = $ni.Name }
            }
        }
    } catch { }
    return @($t)
}

# One UDP datagram to $Dest:$Port, optionally from a given local address. $true on success.
function Send-WolUdp {
    param([byte[]]$Packet, [System.Net.IPAddress]$Local, [System.Net.IPAddress]$Dest, [int]$Port)
    $c = $null
    try {
        if ($Local) { $c = New-Object System.Net.Sockets.UdpClient((New-Object System.Net.IPEndPoint($Local, 0))) }
        else        { $c = New-Object System.Net.Sockets.UdpClient }
        $c.EnableBroadcast = $true
        [void]$c.Send($Packet, $Packet.Length, (New-Object System.Net.IPEndPoint($Dest, $Port)))
        return $true
    }
    catch { return $false }
    finally { if ($c) { try { $c.Close() } catch { } } }
}

# Sends the magic packet. With a Broadcast address it goes there only; otherwise it goes out
# through EVERY active local network (subnet broadcast + 255.255.255.255), $Repeat times.
# Returns @{ Sent = datagrams sent; Routes = networks used }.
function Send-WolPacket {
    param([string]$Mac, [string]$Broadcast = "", [int]$Port = 9, [int]$Repeat = 2)
    $pkt = New-WolMagicPacket -Mac $Mac
    $sent = 0; $routes = 0
    for ($n = 0; $n -lt $Repeat; $n++) {
        if ($n -gt 0) { Start-Sleep -Milliseconds 120 }
        if ($Broadcast) {
            $routes = 1
            if (Send-WolUdp -Packet $pkt -Local $null -Dest ([System.Net.IPAddress]::Parse($Broadcast)) -Port $Port) { $sent++ }
            continue
        }
        $targets = @(Get-WolLocalTargets)
        if ($targets.Count -eq 0) {
            $routes = 1
            if (Send-WolUdp -Packet $pkt -Local $null -Dest ([System.Net.IPAddress]::Broadcast) -Port $Port) { $sent++ }
            continue
        }
        $routes = $targets.Count
        foreach ($tg in $targets) {
            foreach ($dest in @($tg.Bcast, [System.Net.IPAddress]::Broadcast)) {
                if (Send-WolUdp -Packet $pkt -Local $tg.Local -Dest $dest -Port $Port) { $sent++ }
            }
        }
    }
    return @{ Sent = $sent; Routes = $routes }
}

# Wakes a list of device hashtables {Name; MAC; Broadcast; Port}. Each MAC is sent only once.
function Invoke-WolWake {
    param([object[]]$Devices, [string[]]$Missing = @())
    $seen = @{}; $list = @()
    foreach ($d in @($Devices)) {
        if ($null -eq $d -or $seen.ContainsKey($d.MAC)) { continue }
        $seen[$d.MAC] = $true
        $list += $d
    }
    if ($list.Count -eq 0) { Show-Message "Nothing to wake." "Warning"; Wait-KeyPress; return }

    Show-Header
    Show-PageTitle "WAKE ON LAN - SENDING TO $($list.Count) DEVICE(S)"
    foreach ($d in $list) {
        $r = Send-WolPacket -Mac $d.MAC -Broadcast $d.Broadcast -Port $d.Port
        if ($r.Sent -gt 0) {
            Show-Message "Magic packet sent: $($d.Name)  [$($d.MAC)]  - $($r.Routes) network(s), UDP $($d.Port)" "Success"
        } else {
            Show-Message "Could not send the packet for $($d.Name) [$($d.MAC)] (no usable network?)." "Error"
        }
    }
    if (@($Missing).Count -gt 0) {
        Write-Host ""
        Show-Message "Skipped (device no longer exists): $(@($Missing) -join ', ')" "Warning"
    }
    Write-Host ""
    Write-Host " Wake on LAN gives no reply: allow 30-60 s for the devices to boot." -ForegroundColor DarkGray
    Write-Host " If one does not start: enable WoL in its BIOS/NIC, and send it from the same LAN" -ForegroundColor DarkGray
    Write-Host " (or set that device's directed broadcast address)." -ForegroundColor DarkGray
    Wait-KeyPress
}

# Picked items ({Kind="Device"|"Pack"; Item}) -> @{ Devices; Missing }.
function Resolve-WolTargets {
    param([object[]]$Picked)
    $out = @(); $missing = @()
    foreach ($v in @($Picked)) {
        if ($v.Kind -eq "Device") { $out += $v.Item; continue }
        foreach ($n in @($v.Item.Devices)) {
            $d = Get-WolDevice $n
            if ($d) { $out += $d } else { $missing += "$n (pack $($v.Item.Name))" }
        }
    }
    return @{ Devices = $out; Missing = $missing }
}

# -----------------------------------------------------------------------------
# Main screen
# -----------------------------------------------------------------------------

function Get-WolPickItems {
    $items = @()
    foreach ($d in @($script:WolDevices | Sort-Object Name)) {
        $note = $d.MAC + $(if ($d.Broadcast) { " -> $($d.Broadcast)" } else { "" })
        $items += [PSCustomObject]@{ Label = $d.Name; Value = @{ Kind = "Device"; Item = $d }
                                     Tag = "Devices"; Disabled = $false; Note = $note }
    }
    foreach ($p in @($script:WolPacks | Sort-Object Name)) {
        $n = @($p.Devices).Count
        $items += [PSCustomObject]@{ Label = $p.Name; Value = @{ Kind = "Pack"; Item = $p }
                                     Tag = "Packs"; Disabled = $false; Note = "$n device$(if ($n -ne 1) { 's' })" }
    }
    return $items
}

function Show-WolMenuStatic {
    do {
        $items = @(Get-WolPickItems)
        $empty = ($items.Count -eq 0)
        if ($empty) {
            $items = @([PSCustomObject]@{ Label = "(no devices or packs yet - use [G] to add or import them, or [M] for a MAC)"
                                          Value = $null; Tag = "Devices"; Disabled = $true; Note = $null })
        }
        $res = Invoke-SelectionMenu `
            -Title   "TOOLBOX - WAKE ON LAN" `
            -Items   $items `
            -Actions @(
                @{ Key = "W"; Text = "Wake selected (devices and/or packs)" },
                @{ Key = "M"; Text = "Wake MAC address(es) typed by hand" },
                @{ Key = "S"; Text = "Scan the network for devices (add them)" },
                @{ Key = "G"; Text = "Manage devices / packs / JSON import-export" }
            ) `
            -GroupByTag `
            -FooterHint "Tick any mix of devices and packs, then [W]. A device in several packs is woken once."
        if (-not $res) { return }

        switch ($res.Action) {
            "W" {
                if ($empty -or @($res.Items).Count -eq 0) {
                    Show-Message "Select at least one device or pack first." "Warning"
                    Start-Sleep -Seconds 1
                } else {
                    $t = Resolve-WolTargets -Picked $res.Items
                    Invoke-WolWake -Devices $t.Devices -Missing $t.Missing
                }
            }
            "M" { Show-WolManual }
            "S" { Show-WolScan }
            "G" { Show-WolManageMenu }
        }
    } while ($true)
}

# ----------------------------------------------------------------------------
# LIVE STATUS (online / offline) + NETWORK SCAN
# A device is probed by its IP: the one saved with it, or the one the ARP table shows for
# its MAC. Online = answers ping, or the ARP entry is confirmed (Reachable) for devices that
# block ping. If the IP is taken by another MAC it counts as offline. Unknown IP = "?".
# Learned IPs are kept in the device and saved when you leave the screen.
# ----------------------------------------------------------------------------

# ARP / neighbor table: @{ ByMac = MAC -> @{IP; State}; ByIp = IP -> @{MAC; State} }.
# Incomplete / unreachable entries, multicast, broadcast and link-local are ignored.
function Get-WolNeighbors {
    $rows = @()
    try {
        $rows = @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop |
            ForEach-Object { @{ IP = "$($_.IPAddress)"; MAC = "$($_.LinkLayerAddress)"; State = "$($_.State)" } })
    } catch { $rows = @() }
    if ($rows.Count -eq 0) {
        try {
            foreach ($l in @(& arp.exe -a 2>$null)) {
                $m = [regex]::Match("$l", '^\s*(\d{1,3}(?:\.\d{1,3}){3})\s+([0-9a-fA-F]{2}(?:[-:][0-9a-fA-F]{2}){5})\s+\S+')
                if ($m.Success) { $rows += @{ IP = $m.Groups[1].Value; MAC = $m.Groups[2].Value; State = "Stale" } }
            }
        } catch { }
    }
    $byMac = @{}; $byIp = @{}
    $rank = @{ Reachable = 5; Permanent = 4; Stale = 3; Delay = 3; Probe = 3 }
    foreach ($r in $rows) {
        if (-not $rank.ContainsKey($r.State)) { continue }
        $mac = ConvertTo-WolMac $r.MAC
        if (-not $mac -or $mac -eq "00:00:00:00:00:00" -or $mac -eq "FF:FF:FF:FF:FF:FF") { continue }
        if (([Convert]::ToInt32($mac.Substring(0, 2), 16) -band 1) -eq 1) { continue }
        $ipo = $null
        if (-not [System.Net.IPAddress]::TryParse($r.IP, [ref]$ipo)) { continue }
        $b = $ipo.GetAddressBytes()
        if ($b[0] -ge 224 -or $b[0] -eq 127 -or ($b[0] -eq 169 -and $b[1] -eq 254) -or $b[3] -eq 255) { continue }
        $byIp[$r.IP] = @{ MAC = $mac; State = $r.State }
        if (-not $byMac.ContainsKey($mac) -or $rank[$r.State] -gt $rank[$byMac[$mac].State]) { $byMac[$mac] = @{ IP = $r.IP; State = $r.State } }
    }
    return @{ ByMac = $byMac; ByIp = $byIp }
}

# Starts one asynchronous ping per known IP (nothing blocks). Returns the probe object.
function Start-WolProbe {
    param([object[]]$Devices)
    $nb = Get-WolNeighbors
    $ips = @{}
    foreach ($d in @($Devices)) {
        $ip = "$($d.IP)"
        if (-not $ip -and $nb.ByMac.ContainsKey($d.MAC)) { $ip = $nb.ByMac[$d.MAC].IP }
        if ($ip) { $ips[$ip] = $true }
    }
    $pings = @(); $tasks = @{}
    foreach ($ip in @($ips.Keys)) {
        try { $p = New-Object System.Net.NetworkInformation.Ping; $pings += $p; $tasks[$ip] = $p.SendPingAsync($ip, 1000) } catch { }
    }
    return @{ Tasks = $tasks; Pings = $pings; Started = [datetime]::UtcNow }
}

function Test-WolProbeDone {
    param($Pr)
    if (([datetime]::UtcNow - $Pr.Started).TotalSeconds -gt 3.5) { return $true }
    foreach ($t in @($Pr.Tasks.Values)) { if (-not $t.IsCompleted) { return $false } }
    return $true
}

function Stop-WolProbe {
    param($Pr)
    if ($Pr) { foreach ($p in @($Pr.Pings)) { try { $p.Dispose() } catch { } } }
}

# Turns the finished probe into $script:WolLive (and learns / corrects IPs). Returns $true.
function Complete-WolProbe {
    param($Pr, [object[]]$Devices)
    $nb = Get-WolNeighbors
    $live = @("Reachable", "Permanent", "Stale", "Delay", "Probe")
    foreach ($d in @($Devices)) {
        $ip = "$($d.IP)"
        $learned = $nb.ByMac[$d.MAC]
        $online = $null; $via = ""
        if ($learned -and $live -contains $learned.State -and $learned.IP -ne $ip) {
            # the MAC is seen at another IP (DHCP change, or none saved yet): follow it
            $ip = $learned.IP; $d.IP = $ip; $script:WolIpDirty = $true
            if ($learned.State -eq "Reachable") { $online = $true; $via = "arp" } else { $online = $false }
        }
        elseif ($ip) {
            $owner = $nb.ByIp[$ip]
            $t = $Pr.Tasks[$ip]
            $pingOk = $false
            if ($t -and $t.IsCompleted -and -not $t.IsFaulted -and -not $t.IsCanceled) { try { $pingOk = ("$($t.Result.Status)" -eq "Success") } catch { } }
            if ($owner -and $owner.MAC -ne $d.MAC) { $online = $false }            # the IP belongs to another device
            elseif ($pingOk)                       { $online = $true; $via = "ping" }
            elseif ($owner -and $owner.State -eq "Reachable") { $online = $true; $via = "arp" }
            else                                   { $online = $false }
        }
        $script:WolLive[$d.MAC] = @{ Online = $online; Via = $via; IP = $ip; At = Get-Date }
    }
    Stop-WolProbe $Pr
    return $true
}

# Reverse DNS in the background (cached). Returns $true when a name appeared / changed.
function Step-WolHostNames {
    $changed = $false
    foreach ($d in @($script:WolDevices)) {
        $lv = $script:WolLive[$d.MAC]
        if (-not $lv -or $lv.Online -ne $true -or -not $lv.IP) { continue }
        $ip = $lv.IP; $e = $script:WolHostCache[$ip]
        $ttl = if ($e -and $e.Name) { 600 } else { 120 }
        if ($e -and ($e.Task -or ((Get-Date) - $e.At).TotalSeconds -lt $ttl)) { continue }
        $task = $null
        try { $task = [System.Net.Dns]::GetHostEntryAsync($ip) } catch { }
        $script:WolHostCache[$ip] = @{ Name = $(if ($e) { $e.Name } else { "" }); At = (Get-Date); Task = $task }
    }
    foreach ($ip in @($script:WolHostCache.Keys)) {
        $e = $script:WolHostCache[$ip]
        if ($e.Task -and $e.Task.IsCompleted) {
            $name = ""
            try {
                if (-not $e.Task.IsFaulted -and -not $e.Task.IsCanceled) {
                    $h = "$($e.Task.Result.HostName)"
                    if ($h -and $h -ne $ip -and $h -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $name = ($h -split '\.')[0] }
                }
            } catch { }
            if ($name -ne $e.Name) { $changed = $true }
            $e.Name = $name; $e.Task = $null; $e.At = Get-Date
        }
    }
    foreach ($d in @($script:WolDevices)) {
        $lv = $script:WolLive[$d.MAC]
        if ($lv -and $lv.Online -eq $true -and $lv.IP -and $script:WolHostCache.ContainsKey($lv.IP) -and $script:WolHostCache[$lv.IP].Name) {
            if ($script:WolNameByMac[$d.MAC] -cne $script:WolHostCache[$lv.IP].Name) { $script:WolNameByMac[$d.MAC] = $script:WolHostCache[$lv.IP].Name; $changed = $true }
        }
    }
    return $changed
}

function Format-WolCell {
    param([string]$Text, [int]$Width)
    if ($Text.Length -gt $Width) { return $Text.Substring(0, $Width - 1) + "~" }
    return $Text.PadRight($Width)
}

# Rows for the live screen: devices (sorted) then packs, with their status.
function Get-WolLiveItems {
    $items = @()
    foreach ($d in @($script:WolDevices | Sort-Object Name)) {
        $lv = $script:WolLive[$d.MAC]
        $ip = if ($lv -and $lv.IP) { $lv.IP } else { "$($d.IP)" }
        $hn = if ($script:WolNameByMac.ContainsKey($d.MAC)) { $script:WolNameByMac[$d.MAC] } else { "" }
        $items += [PSCustomObject]@{ Key = "D|$($d.Name)"; Kind = "Device"; Item = $d; Name = $d.Name
                                     Online = $(if ($lv) { $lv.Online } else { $null }); Checked = [bool]$lv
                                     Via = $(if ($lv) { $lv.Via } else { "" }); IP = $ip; Host = $hn; MAC = $d.MAC }
    }
    foreach ($p in @($script:WolPacks | Sort-Object Name)) {
        $on = 0; $off = 0
        foreach ($n in @($p.Devices)) {
            $dv = Get-WolDevice $n
            if (-not $dv) { continue }
            $lv = $script:WolLive[$dv.MAC]
            if ($lv -and $lv.Online -eq $true) { $on++ } elseif ($lv -and $lv.Online -eq $false) { $off++ }
        }
        $items += [PSCustomObject]@{ Key = "P|$($p.Name)"; Kind = "Pack"; Item = $p; Name = $p.Name
                                     Online = $null; Checked = $true; Via = ""; IP = ""; Host = ""; MAC = ""
                                     Note = "$(@($p.Devices).Count) device(s): $on online, $off offline" }
    }
    return @($items)
}

function Show-WolLiveScreen {
    param([object[]]$Items, [hashtable]$Sel, [string]$Buf, [string]$Msg, [datetime]$LastCheck, [bool]$Checking)
    Show-Header
    Show-PageTitle "TOOLBOX - WAKE ON LAN (live)"
    $devs = @($Items | Where-Object { $_.Kind -eq "Device" })
    $nOn  = @($devs | Where-Object { $_.Online -eq $true }).Count
    $nOff = @($devs | Where-Object { $_.Online -eq $false }).Count
    $iv   = if ($script:WolIntervalSec -gt 0) { "every $($script:WolIntervalSec) s" } else { "paused" }
    $lc   = if ($LastCheck -gt [datetime]::MinValue) { $LastCheck.ToString("HH:mm:ss") } else { "-" }
    Write-Host " Status check: $iv | last: $lc$(if ($Checking) { ' (checking...)' }) | online $nOn | offline $nOff" -ForegroundColor DarkGray
    Write-Host ""
    $w = 80; try { $w = [Console]::WindowWidth } catch { }
    $showMac = ($w -ge 108)
    $i = 0; $lastKind = ""
    if ($Items.Count -eq 0) {
        Write-Host "  (no devices or packs yet - use [S] to scan the network, [G] to add or import, [M] for a MAC)" -ForegroundColor DarkGray
    }
    foreach ($it in $Items) {
        $i++
        if ($it.Kind -ne $lastKind) {
            Write-Host ""
            Write-Host " --- $(if ($it.Kind -eq 'Device') { 'Devices' } else { 'Packs' }) ---" -ForegroundColor Cyan
            $lastKind = $it.Kind
        }
        $on = ($Sel[$it.Key] -eq $true)
        $mark = if ($on) { "[X]" } else { "[ ]" }
        if ($it.Kind -eq "Pack") {
            Write-Host ("  {0} {1,2}. {2}  [{3}]" -f $mark, $i, $it.Name, $it.Note) -ForegroundColor $(if ($on) { "Green" } else { "White" })
            continue
        }
        $st = if     ($it.Online -eq $true)  { " ON  " }
              elseif ($it.Online -eq $false) { " off " }
              elseif ($it.IP -and -not $it.Checked) { " ... " }
              else { "  ?  " }
        $col = if ($it.Online -eq $true) { "Green" } elseif ($it.Online -eq $false) { "Red" } else { "DarkGray" }
        $ipTxt = if ($it.IP) { $it.IP } else { "(no IP yet)" }
        Write-Host ("  {0} {1,2}. " -f $mark, $i) -NoNewline -ForegroundColor $(if ($on) { "Green" } else { "White" })
        Write-Host (Format-WolCell $it.Name 22) -NoNewline -ForegroundColor $(if ($on) { "Green" } else { "White" })
        Write-Host (" [{0}] " -f $st.Trim().PadRight(3)) -NoNewline -ForegroundColor $col
        Write-Host (Format-WolCell $ipTxt 15) -NoNewline -ForegroundColor Gray
        Write-Host (" " + (Format-WolCell $it.Host 18)) -NoNewline -ForegroundColor Cyan
        if ($showMac) { Write-Host (" " + $it.MAC) -NoNewline -ForegroundColor DarkGray }
        Write-Host ""
    }
    Write-Host ""
    $foot = "[No.] Toggle (e.g. 1,3)   [T] all   [F] select the OFFLINE ones`n[W] Wake selected   [M] MAC by hand   [S] Scan network   [G] Manage`n[R] Check now   [I] Interval ($(if ($script:WolIntervalSec -gt 0) { "$($script:WolIntervalSec) s" } else { 'paused' }))   [V] Back"
    if ($Msg) { $foot += "`n$Msg" }
    Show-PageFooter $foot
    Write-Host $Buf -NoNewline
}

function Test-WolLiveInput {
    if ($script:UI_JobActive) { return $false }   # Web UI task: use the static menu
    try { if ([Console]::IsInputRedirected) { return $false }; $null = [Console]::KeyAvailable; return $true } catch { return $false }
}

# Live Wake on LAN screen: refreshes the online/offline status every few seconds while it
# waits for keys. Single letters act at once; numbers need ENTER. Falls back to the static
# menu when the console cannot be polled (redirected input, some hosts).
function Show-WolMenu {
    Sync-FleetWol
    if (-not (Test-WolLiveInput)) { Show-WolMenuStatic; return }
    $sel = @{}; $buf = ""; $msg = ""; $probe = $null
    $next = [datetime]::UtcNow; $last = [datetime]::MinValue; $draw = $true
    try {
        while ($true) {
            $now = [datetime]::UtcNow
            $devs = @($script:WolDevices)
            if ($probe -and (Test-WolProbeDone $probe)) {
                [void](Complete-WolProbe -Pr $probe -Devices $devs); $probe = $null
                $last = Get-Date; $next = $now.AddSeconds([Math]::Max(1, $script:WolIntervalSec)); $draw = $true
            }
            elseif (-not $probe -and $script:WolIntervalSec -gt 0 -and $now -ge $next -and $devs.Count -gt 0) {
                $probe = Start-WolProbe -Devices $devs
            }
            if (Step-WolHostNames) { $draw = $true }
            if ($draw) {
                $items = @(Get-WolLiveItems)
                Show-WolLiveScreen -Items $items -Sel $sel -Buf $buf -Msg $msg -LastCheck $last -Checking ([bool]$probe)
                $draw = $false
            }
            if (-not [Console]::KeyAvailable) { Start-Sleep -Milliseconds 120; continue }

            $k = [Console]::ReadKey($true)
            $ch = $k.KeyChar
            if ($k.Key -eq [ConsoleKey]::Backspace) {
                if ($buf.Length -gt 0) { $buf = $buf.Substring(0, $buf.Length - 1); $draw = $true }
                continue
            }
            $cmd = $null
            if ($k.Key -eq [ConsoleKey]::Enter) { $cmd = $buf.Trim().ToUpper(); $buf = "" }
            elseif ($buf.Length -eq 0 -and "$ch" -match '^[A-Za-z]$') { $cmd = "$ch".ToUpper() }
            elseif ($ch -match '^[0-9, ]$') { $buf += $ch; Write-Host $ch -NoNewline; continue }
            else { continue }

            $msg = ""; $draw = $true
            $items = @(Get-WolLiveItems)
            switch -Regex ($cmd) {
                '^$' { }
                '^V$' { return }
                '^T$' {
                    $all = ($items.Count -gt 0) -and (@($items | Where-Object { $sel[$_.Key] -ne $true }).Count -eq 0)
                    foreach ($it in $items) { $sel[$it.Key] = (-not $all) }
                }
                '^F$' {
                    $sel = @{}
                    foreach ($it in $items) { if ($it.Kind -eq "Device" -and $it.Online -eq $false) { $sel[$it.Key] = $true } }
                    if ($sel.Count -eq 0) { $msg = "No device is known to be offline." }
                }
                '^W$' {
                    $picked = @($items | Where-Object { $sel[$_.Key] -eq $true } | ForEach-Object { @{ Kind = $_.Kind; Item = $_.Item } })
                    if ($picked.Count -eq 0) { $msg = "Select at least one device or pack first." }
                    else {
                        $tg = Resolve-WolTargets -Picked $picked
                        Invoke-WolWake -Devices $tg.Devices -Missing $tg.Missing
                        Stop-WolProbe $probe; $probe = $null; $next = [datetime]::UtcNow.AddSeconds(2)
                    }
                }
                '^M$' { Show-WolManual;      Stop-WolProbe $probe; $probe = $null; $next = [datetime]::UtcNow }
                '^S$' { Show-WolScan;        Stop-WolProbe $probe; $probe = $null; $next = [datetime]::UtcNow }
                '^G$' { Show-WolManageMenu;  Stop-WolProbe $probe; $probe = $null; $next = [datetime]::UtcNow }
                '^R$' { Stop-WolProbe $probe; $probe = $null; $next = [datetime]::UtcNow }
                '^I$' {
                    $script:WolIntervalSec = switch ($script:WolIntervalSec) { 5 { 10 } 10 { 30 } 30 { 0 } default { 5 } }
                    $next = [datetime]::UtcNow
                }
                '^[0-9, ]+$' {
                    foreach ($tok in @($cmd -split '[,\s]+' | Where-Object { $_ -match '^\d+$' })) {
                        $n = [int]$tok
                        if ($n -ge 1 -and $n -le $items.Count) { $kk = $items[$n - 1].Key; $sel[$kk] = -not ($sel[$kk] -eq $true) }
                        else { $msg = "No item number $n." }
                    }
                }
                default { $msg = "Unknown option '$cmd'." }
            }
            # drop selections of items that no longer exist
            $keys = @($items | ForEach-Object { $_.Key })
            foreach ($kk in @($sel.Keys)) { if ($keys -notcontains $kk) { $sel.Remove($kk) } }
        }
    }
    finally {
        Stop-WolProbe $probe
        if ($script:WolIpDirty) {
            $script:WolIpDirty = $false
            if (Save-WolToScript) { Write-Host ""; Write-Host " Saved the IP address(es) detected for your devices." -ForegroundColor DarkGray }
        }
    }
}

# --- Network scan --------------------------------------------------------------------

function ConvertTo-WolUInt {
    param([System.Net.IPAddress]$Ip)
    $b = $Ip.GetAddressBytes()
    return ([uint32]$b[0] * 16777216) + ([uint32]$b[1] * 65536) + ([uint32]$b[2] * 256) + [uint32]$b[3]
}

function ConvertFrom-WolUInt {
    param([uint32]$N)
    return ("{0}.{1}.{2}.{3}" -f [math]::Floor($N / 16777216), ([math]::Floor($N / 65536) % 256), ([math]::Floor($N / 256) % 256), ($N % 256))
}

# Active IPv4 networks of this PC: @{ Name; Local; First; Last } (host range, at most a /24).
function Get-WolLocalNetworks {
    $nets = @(); $seen = @{}
    try {
        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($ni.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ($ni.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
            if ($ni.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel) { continue }
            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork -or $null -eq $ua.IPv4Mask) { continue }
                $ipb = $ua.Address.GetAddressBytes()
                if ($ipb[0] -eq 169 -and $ipb[1] -eq 254) { continue }
                $ip = ConvertTo-WolUInt $ua.Address; $mk = ConvertTo-WolUInt $ua.IPv4Mask
                $net = $ip -band $mk; $bc = $net -bor ([uint32]4294967295 -bxor $mk)
                $first = $net + 1; $lastIp = $bc - 1
                if (($lastIp - $first) -gt 253) { $net24 = $ip -band [uint32]4294967040; $first = $net24 + 1; $lastIp = $net24 + 254 }   # never more than a /24
                if ($lastIp -lt $first) { continue }
                $key = "$first-$lastIp"; if ($seen.ContainsKey($key)) { continue }; $seen[$key] = $true
                $nets += @{ Name = $ni.Name; Local = $ip; First = [uint32]$first; Last = [uint32]$lastIp }
            }
        }
    } catch { }
    return @($nets)
}

# Ping-sweeps the networks, reads the ARP table and resolves names.
# Returns @{ IP; MAC; Host } sorted by IP.
function Invoke-WolNetworkScan {
    param([object[]]$Networks)
    $found = @{}
    foreach ($n in @($Networks)) {
        $first = [uint32]$n.First; $last = [uint32]$n.Last
        Write-Host (" Scanning {0} - {1} ({2})..." -f (ConvertFrom-WolUInt $first), (ConvertFrom-WolUInt $last), $n.Name) -ForegroundColor Cyan
        $pings = @(); $tasks = @()
        for ($u = $first; $u -le $last; $u++) {
            if ($u -eq [uint32]$n.Local) { continue }
            try { $p = New-Object System.Net.NetworkInformation.Ping; $pings += $p; $tasks += $p.SendPingAsync((ConvertFrom-WolUInt $u), 700) } catch { }
        }
        $deadline = [datetime]::UtcNow.AddSeconds(8)
        $tot = [Math]::Max(1, $tasks.Count)
        while ([datetime]::UtcNow -lt $deadline) {
            $left = @($tasks | Where-Object { -not $_.IsCompleted }).Count
            Show-Progress -Activity ("Scanning {0}" -f $n.Name) -Status ("{0}/{1} addresses answered or timed out" -f ($tot - $left), $tot) -Percent ([int](($tot - $left) * 100 / $tot)) -Id 4
            if ($left -eq 0) { break }
            Start-Sleep -Milliseconds 150
        }
        Complete-Progress -Id 4
        foreach ($p in $pings) { try { $p.Dispose() } catch { } }
        $nb = Get-WolNeighbors
        foreach ($ip in @($nb.ByIp.Keys)) {
            $v = ConvertTo-WolUInt ([System.Net.IPAddress]::Parse($ip))
            if ($v -lt $first -or $v -gt $last -or $v -eq [uint32]$n.Local) { continue }
            $found[$ip] = @{ IP = $ip; MAC = $nb.ByIp[$ip].MAC; Host = "" }
        }
    }
    if ($found.Count -gt 0) {
        Write-Host " Resolving names for $($found.Count) device(s)..." -ForegroundColor DarkGray
        $dns = @{}
        foreach ($ip in @($found.Keys)) { try { $dns[$ip] = [System.Net.Dns]::GetHostEntryAsync($ip) } catch { } }
        $deadline = [datetime]::UtcNow.AddSeconds(4); $t0 = [datetime]::UtcNow
        while ([datetime]::UtcNow -lt $deadline -and @($dns.Values | Where-Object { -not $_.IsCompleted }).Count -gt 0) { Show-BusyTick 'Resolving device names' $t0; Start-Sleep -Milliseconds 150 }
        Clear-BusyLine
        foreach ($ip in @($dns.Keys)) {
            $tk = $dns[$ip]
            try {
                if ($tk.IsCompleted -and -not $tk.IsFaulted -and -not $tk.IsCanceled) {
                    $h = "$($tk.Result.HostName)"
                    if ($h -and $h -ne $ip -and $h -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $found[$ip].Host = ($h -split '\.')[0] }
                }
            } catch { }
        }
    }
    return @($found.Values | Sort-Object { ConvertTo-WolUInt ([System.Net.IPAddress]::Parse($_.IP)) })
}

# Scans the LAN and lets you save the devices found (name editable) with their MAC and IP.
function Show-WolScan {
    Show-Header
    Show-PageTitle "WAKE ON LAN - SCAN THE NETWORK"
    $nets = @(Get-WolLocalNetworks)
    if ($nets.Count -eq 0) { Show-Message "No active IPv4 network found." "Error"; Wait-KeyPress; return }
    Write-Host " Looks for devices that are ON right now (ping + ARP). A device that is off" -ForegroundColor Gray
    Write-Host " cannot be found: add it by hand once it has been seen, or scan while it is on." -ForegroundColor Gray
    Write-Host ""
    $res = @(Invoke-WolNetworkScan -Networks $nets)
    if ($res.Count -eq 0) { Show-Message "No devices answered." "Warning"; Wait-KeyPress; return }

    # known devices: refresh their IP; the rest are candidates
    $updated = 0; $items = @()
    foreach ($r in $res) {
        $known = Get-WolDeviceByMac $r.MAC
        if ($known -and "$($known.IP)" -ne $r.IP) { $known.IP = $r.IP; $updated++ }
        $label = "{0,-15} {1}  {2}" -f $r.IP, $r.MAC, $r.Host
        $items += [PSCustomObject]@{ Label = $label; Value = $r; Tag = "Found"; Disabled = [bool]$known
                                     Note = $(if ($known) { "already saved as '$($known.Name)'" } else { $null }) }
    }
    if ($updated -gt 0) { if (Save-WolToScript) { Show-Message "$updated saved device(s) updated with their current IP." "Info"; Start-Sleep -Seconds 1 } }
    if (@($items | Where-Object { -not $_.Disabled }).Count -eq 0) {
        Show-Message "All the devices found are already saved." "Success"; Wait-KeyPress; return
    }
    $sel = Invoke-SelectionMenu -Title "DEVICES FOUND ON THE NETWORK - select the ones to save" -Items $items -GroupByTag `
        -Actions @(@{ Key = "A"; Text = "Save selected as Wake on LAN devices" })
    if (-not $sel -or $sel.Action -ne "A" -or @($sel.Items).Count -eq 0) { return }

    Show-Header
    Show-PageTitle "SAVE DEVICES"
    Write-Host " Type a name for each device (ENTER = suggested name, - = skip)." -ForegroundColor Gray
    Write-Host ""
    $ok = 0
    foreach ($r in @($sel.Items)) {
        $def = if ($r.Host) { $r.Host } else { "Device-" + ($r.IP -split '\.')[-1] }
        while ($true) {
            $nm = (Read-Host " $($r.IP)  $($r.MAC)  Name [$def]").Trim()
            if ($nm -eq "-") { break }
            if ($nm -eq "") { $nm = $def }
            $err = Add-WolDevice -Name $nm -Mac $r.MAC -IP $r.IP
            if ($err) { Show-Message "Cannot add '$nm': $err." "Error"; continue }
            Show-Message "Saved '$nm'." "Success"; $ok++; break
        }
    }
    Write-Host ""
    Show-Message "$ok device(s) saved." $(if ($ok -gt 0) { "Success" } else { "Info" })
    Wait-KeyPress
}

# Wakes one or several MACs typed by hand; a single new MAC can be saved as a device afterwards.
function Show-WolManual {
    Show-Header
    Show-PageTitle "WAKE ON LAN - MAC TYPED BY HAND"
    Write-Host " One MAC, or several separated by commas." -ForegroundColor Gray
    Write-Host " Accepted: AA:BB:CC:DD:EE:FF  AA-BB-CC-DD-EE-FF  AABB.CCDD.EEFF  AABBCCDDEEFF" -ForegroundColor DarkGray
    $t = (Read-Host " MAC(s) (ENTER = cancel)").Trim()
    if ($t -eq "") { return }

    $macs = @(); $bad = @()
    foreach ($tok in @($t -split '[,;]+' | Where-Object { $_.Trim() })) {
        $m = ConvertTo-WolMac $tok
        if ($m) { if ($macs -notcontains $m) { $macs += $m } } else { $bad += $tok.Trim() }
    }
    if ($bad.Count -gt 0) { Show-Message "Invalid MAC(s) ignored: $($bad -join ', ')" "Warning" }
    if ($macs.Count -eq 0) { Wait-KeyPress; return }

    $bc = (Read-Host " Broadcast address (ENTER = automatic: every local network)").Trim()
    if (-not (Test-WolBroadcast $bc)) { Show-Message "Invalid broadcast address." "Error"; Wait-KeyPress; return }
    $port = $WOL_DEFAULT_PORT
    $pt = (Read-Host " UDP port (ENTER = $WOL_DEFAULT_PORT)").Trim()
    if ($pt -ne "") {
        $pi = 0
        if (-not [int]::TryParse($pt, [ref]$pi) -or $pi -lt 1 -or $pi -gt 65535) { Show-Message "Invalid port." "Error"; Wait-KeyPress; return }
        $port = $pi
    }

    $devs = @($macs | ForEach-Object {
        $known = Get-WolDeviceByMac $_
        $nm = if ($known) { $known.Name } else { "(manual) $_" }
        @{ Name = $nm; MAC = $_; Broadcast = $bc; Port = $port }
    })
    Invoke-WolWake -Devices $devs

    if ($macs.Count -eq 1 -and -not (Get-WolDeviceByMac $macs[0])) {
        $nm = (Read-Host " Save $($macs[0]) as a device? Name (ENTER = no)").Trim()
        if ($nm -ne "") {
            $err = Add-WolDevice -Name $nm -Mac $macs[0] -Broadcast $bc -Port $port
            if ($err) { Show-Message "Not saved: $err." "Error" } else { Show-Message "Device '$nm' saved." "Success" }
            Wait-KeyPress
        }
    }
}

# -----------------------------------------------------------------------------
# Devices
# -----------------------------------------------------------------------------

# Adds and saves a device. Returns $null on success or the reason it was refused.
function Add-WolDevice {
    param([string]$Name, [string]$Mac, [string]$Broadcast = "", [object]$Port = 9, [string]$IP = "")
    $d = ConvertTo-CanonicalWolDevice @{ Name = $Name; MAC = $Mac; Broadcast = $Broadcast; Port = $Port; IP = $IP }
    $err = Test-WolDevice -D $d
    if ($err) { return $err }
    if (Get-WolDevice $d.Name) { return "a device named '$($d.Name)' already exists" }
    $o = Get-WolDeviceByMac $d.MAC
    if ($o) { return "that MAC is already saved as '$($o.Name)'" }
    if (@($script:WolDevices).Count -ge $WOL_MAX_DEVICES) { return "too many devices (limit $WOL_MAX_DEVICES)" }
    $script:WolDevices += $d
    [void](Save-WolToScript)
    return $null
}

function Get-WolDeviceItems {
    param([string[]]$ExcludeNames = @())
    $items = @()
    $ex = @($ExcludeNames | ForEach-Object { "$_".ToLowerInvariant() })
    foreach ($d in @($script:WolDevices | Sort-Object Name)) {
        $excl = ($ex -contains $d.Name.ToLowerInvariant())
        $items += [PSCustomObject]@{ Label = $d.Name; Value = $d; Tag = "Devices"; Disabled = $excl
                                     Note = $(if ($excl) { "already in pack" } else { $d.MAC }) }
    }
    return $items
}

function Show-AddWolDevice {
    Show-Header
    Show-PageTitle "ADD WAKE-ON-LAN DEVICE"
    $name = (Read-Host " Device name (ENTER = cancel)").Trim()
    if ($name -eq "") { return }
    $mac = (Read-Host " MAC address").Trim()
    if (-not (ConvertTo-WolMac $mac)) { Show-Message "Invalid MAC address." "Error"; Wait-KeyPress; return }
    $bc = (Read-Host " Broadcast address (ENTER = automatic)").Trim()
    $pt = (Read-Host " UDP port (ENTER = $WOL_DEFAULT_PORT)").Trim()
    $ipt = (Read-Host " IP address, used to see if it is online (ENTER = detect automatically)").Trim()
    $err = Add-WolDevice -Name $name -Mac $mac -Broadcast $bc -Port $(if ($pt) { $pt } else { $WOL_DEFAULT_PORT }) -IP $ipt
    if ($err) { Show-Message "Cannot add: $err." "Error" } else { Show-Message "Device '$name' added." "Success" }
    Wait-KeyPress
}

function Show-EditWolDevice {
    $items = @(Get-WolDeviceItems)
    if ($items.Count -eq 0) { Show-Message "There are no devices to edit." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "EDIT DEVICE - select it" -Items $items -GroupByTag -Single `
        -Actions @(@{ Key = "E"; Text = "Edit selected" })
    if (-not $res -or $res.Action -ne "E" -or @($res.Items).Count -eq 0) { return }

    $orig = $res.Items[0]
    $d = @{ Name = $orig.Name; MAC = $orig.MAC; Broadcast = $orig.Broadcast; Port = $orig.Port; IP = "$($orig.IP)" }   # edit a copy
    do {
        Show-Header
        Show-PageTitle "EDITING: $($d.Name)"
        Write-Host "  [1] Name     : $($d.Name)" -ForegroundColor White
        Write-Host "  [2] MAC      : $($d.MAC)" -ForegroundColor White
        Write-Host "  [3] Broadcast: $(if ($d.Broadcast) { $d.Broadcast } else { '(automatic)' })" -ForegroundColor Gray
        Write-Host "  [4] UDP port : $($d.Port)" -ForegroundColor Gray
        Write-Host "  [5] IP       : $(if ($d.IP) { $d.IP } else { '(detected automatically)' })" -ForegroundColor Gray
        Show-PageFooter "[1-5] Edit field`n[G] Save changes`n[V] Cancel without saving"
        $k = (Read-Host).Trim().ToUpper()

        if ($k -eq "1") { $v = (Read-Host " Name (ENTER = no change)").Trim(); if ($v) { $d.Name = ConvertTo-SafeText $v 80 } }
        elseif ($k -eq "2") { $v = (Read-Host " MAC (ENTER = no change)").Trim(); if ($v) { $d.MAC = $v } }
        elseif ($k -eq "3") { $d.Broadcast = ConvertTo-SafeText (Read-Host " Broadcast address (ENTER = automatic)") 45 }
        elseif ($k -eq "4") { $v = (Read-Host " UDP port (ENTER = $WOL_DEFAULT_PORT)").Trim(); $d.Port = $(if ($v) { $v } else { $WOL_DEFAULT_PORT }) }
        elseif ($k -eq "5") { $d.IP = ConvertTo-SafeText (Read-Host " IP address (ENTER = detect automatically)") 45 }
        elseif ($k -eq "V") { return }
        elseif ($k -eq "G") {
            $c = ConvertTo-CanonicalWolDevice $d
            $err = Test-WolDevice -D $c
            if (-not $err) {
                $o1 = Get-WolDevice $c.Name
                $o2 = Get-WolDeviceByMac $c.MAC
                if ($o1 -and -not [object]::ReferenceEquals($o1, $orig)) { $err = "another device already has that name" }
                elseif ($o2 -and -not [object]::ReferenceEquals($o2, $orig)) { $err = "that MAC is already saved as '$($o2.Name)'" }
            }
            if ($err) { Show-Message "Cannot save: $err." "Error"; Wait-KeyPress }
            else {
                $old = $orig.Name
                $orig.Name = $c.Name; $orig.MAC = $c.MAC; $orig.Broadcast = $c.Broadcast; $orig.Port = $c.Port; $orig.IP = $c.IP
                if ($old -cne $c.Name) {
                    foreach ($p in $script:WolPacks) {
                        $p.Devices = @(@($p.Devices) | ForEach-Object { if ($_ -ieq $old) { $c.Name } else { $_ } })
                    }
                }
                if (Save-WolToScript) { Show-Message "Device '$($orig.Name)' saved." "Success" }
                Wait-KeyPress; return
            }
        }
    } while ($true)
}

function Show-DeleteWolDevices {
    $items = @(Get-WolDeviceItems)
    if ($items.Count -eq 0) { Show-Message "There are no devices to delete." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "DELETE DEVICES" -Items $items -GroupByTag `
        -Actions @(@{ Key = "E"; Text = "Delete selected" }) -FooterHint "They are also removed from every pack."
    if (-not $res -or $res.Action -ne "E" -or @($res.Items).Count -eq 0) { return }
    Show-Header
    Show-PageTitle "CONFIRM DELETION"
    foreach ($d in $res.Items) { Write-Host "   - $($d.Name)  [$($d.MAC)]" -ForegroundColor White }
    Write-Host ""
    if ((Read-Host " Type YES to confirm").Trim().ToUpper() -ne "YES") { return }
    $gone = @($res.Items | ForEach-Object { $_.Name.ToLowerInvariant() })
    $script:WolDevices = @($script:WolDevices | Where-Object { $gone -notcontains $_.Name.ToLowerInvariant() })
    foreach ($p in $script:WolPacks) {
        $p.Devices = @(@($p.Devices) | Where-Object { $gone -notcontains "$_".ToLowerInvariant() })
    }
    if (Save-WolToScript) { Show-Message "$(@($res.Items).Count) device(s) deleted." "Success" }
    Wait-KeyPress
}

# -----------------------------------------------------------------------------
# Packs (named groups of devices)
# -----------------------------------------------------------------------------

function Show-WolPacksMenu {
    do {
        Show-Header
        Show-PageTitle "WAKE ON LAN - PACKS (device groups)"
        $packs = @($script:WolPacks | Sort-Object Name)
        if ($packs.Count -eq 0) { Write-Host " No packs yet." -ForegroundColor Yellow }
        for ($i = 0; $i -lt $packs.Count; $i++) {
            $n = @($packs[$i].Devices).Count
            Write-Host "   $($i+1). $($packs[$i].Name)  ($n device$(if ($n -ne 1) { 's' }))" -ForegroundColor White
        }
        Show-PageFooter "[No.] Edit pack`n[C] Create new pack`n[V] Back"
        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }

        if ($inp -eq "C") {
            Show-Header
            Show-PageTitle "CREATE WOL PACK"
            $name = ConvertTo-SafeText (Read-Host " Pack name (ENTER = cancel)") 100
            if ($name -eq "") { continue }
            if (Get-WolPack $name) { Show-Message "A pack named '$name' already exists." "Error"; Wait-KeyPress; continue }
            if (@($script:WolPacks).Count -ge $WOL_MAX_PACKS) { Show-Message "Too many packs (limit $WOL_MAX_PACKS)." "Error"; Wait-KeyPress; continue }
            $script:WolPacks += @{ Name = $name; Devices = @() }
            [void](Save-WolToScript)
            Show-WolPackDetail -PackName $name
        }
        elseif ($inp -match '^\d+$' -and [int]$inp -ge 1 -and [int]$inp -le $packs.Count) {
            Show-WolPackDetail -PackName $packs[[int]$inp - 1].Name
        }
    } while ($true)
}

function Show-WolPackDetail {
    param([string]$PackName)
    do {
        $pack = Get-WolPack $PackName
        if (-not $pack) { Show-Message "Pack '$PackName' not found." "Error"; Wait-KeyPress; return }
        $n = @($pack.Devices).Count

        Show-Header
        Show-PageTitle "WOL PACK: $($pack.Name)  ($n device$(if ($n -ne 1) { 's' }))"
        if ($n -eq 0) { Write-Host " (empty pack)" -ForegroundColor DarkGray }
        foreach ($nm in @($pack.Devices)) {
            $d = Get-WolDevice $nm
            Write-Host "   - $nm$(if ($d) { '  [' + $d.MAC + ']' })" -ForegroundColor White
        }
        Show-PageFooter "[W] Wake this pack now`n[A] Add devices`n[Q] Remove devices`n[R] Rename pack`n[B] Delete pack`n[V] Back"
        $k = (Read-Host).Trim().ToUpper()

        if ($k -eq "V") { return }
        elseif ($k -eq "W") {
            $t = Resolve-WolTargets -Picked @(@{ Kind = "Pack"; Item = $pack })
            Invoke-WolWake -Devices $t.Devices -Missing $t.Missing
        }
        elseif ($k -eq "A") {
            $items = @(Get-WolDeviceItems -ExcludeNames @($pack.Devices))
            if (@($items | Where-Object { -not $_.Disabled }).Count -eq 0) {
                Show-Message "No devices left to add (create devices in Manage first)." "Info"; Wait-KeyPress; continue
            }
            $res = Invoke-SelectionMenu -Title "ADD DEVICES TO: $($pack.Name)" -Items $items -GroupByTag `
                -Actions @(@{ Key = "G"; Text = "Save selection to pack" })
            if ($res -and $res.Action -eq "G" -and @($res.Items).Count -gt 0) {
                $pack.Devices = @(@($pack.Devices) + @($res.Items | ForEach-Object { $_.Name }))
                if (Save-WolToScript) { Show-Message "$(@($res.Items).Count) device(s) added." "Success" }
                Start-Sleep -Seconds 1
            }
        }
        elseif ($k -eq "Q") {
            if ($n -eq 0) { Show-Message "The pack is empty." "Warning"; Wait-KeyPress; continue }
            $items = @(Get-WolDeviceItems | Where-Object { @($pack.Devices) -contains $_.Label })
            $res = Invoke-SelectionMenu -Title "REMOVE DEVICES FROM: $($pack.Name)" -Items $items -GroupByTag `
                -Actions @(@{ Key = "Q"; Text = "Remove selected from pack" })
            if ($res -and $res.Action -eq "Q" -and @($res.Items).Count -gt 0) {
                $gone = @($res.Items | ForEach-Object { $_.Name.ToLowerInvariant() })
                $pack.Devices = @(@($pack.Devices) | Where-Object { $gone -notcontains "$_".ToLowerInvariant() })
                if (Save-WolToScript) { Show-Message "$(@($res.Items).Count) device(s) removed from the pack." "Success" }
                Start-Sleep -Seconds 1
            }
        }
        elseif ($k -eq "R") {
            $nn = ConvertTo-SafeText (Read-Host " New name [$($pack.Name)] (ENTER = cancel)") 100
            if ($nn -eq "" -or $nn -ceq $pack.Name) { continue }
            $other = Get-WolPack $nn
            if ($other -and -not [object]::ReferenceEquals($other, $pack)) { Show-Message "A pack with that name already exists." "Error"; Wait-KeyPress; continue }
            $pack.Name = $nn; $PackName = $nn
            if (Save-WolToScript) { Show-Message "Pack renamed to '$nn'." "Success" }
            Start-Sleep -Seconds 1
        }
        elseif ($k -eq "B") {
            if ((Read-Host " Delete pack '$($pack.Name)'? (YES)").Trim().ToUpper() -eq "YES") {
                $script:WolPacks = @($script:WolPacks | Where-Object { -not [object]::ReferenceEquals($_, $pack) })
                if (Save-WolToScript) { Show-Message "Pack deleted." "Success" }
                Wait-KeyPress; return
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# JSON export / import
# -----------------------------------------------------------------------------

function ConvertTo-ExportWolDevice {
    param([object]$d)
    return [ordered]@{ Name = "$($d.Name)"; MAC = "$($d.MAC)"; Broadcast = "$($d.Broadcast)"; Port = [int]$d.Port; IP = "$($d.IP)" }
}

function ConvertTo-ExportWolPack {
    param([object]$p)
    return [ordered]@{ Name = "$($p.Name)"; Devices = @(@($p.Devices) | ForEach-Object { "$_" }) }
}

# Exports ticked devices and/or packs (a pack always brings the devices it needs) or everything.
function Export-WolMenu {
    $items = @(Get-WolPickItems)
    if ($items.Count -eq 0) { Show-Message "There is nothing to export yet." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "EXPORT WAKE ON LAN - select devices and/or packs" -Items $items -GroupByTag `
        -Actions @(@{ Key = "X"; Text = "Export selected" }, @{ Key = "A"; Text = "Export everything" }) `
        -FooterHint "A pack always brings along the devices it contains."
    if (-not $res) { return }

    $devs = @(); $packs = @()
    if ($res.Action -eq "A") { $devs = @($script:WolDevices); $packs = @($script:WolPacks) }
    else {
        if (@($res.Items).Count -eq 0) { Show-Message "Select something to export first." "Warning"; Start-Sleep -Seconds 1; return }
        foreach ($v in @($res.Items)) {
            if ($v.Kind -eq "Device") { $devs += $v.Item }
            else {
                $packs += $v.Item
                foreach ($n in @($v.Item.Devices)) { $d = Get-WolDevice $n; if ($d) { $devs += $d } }
            }
        }
    }
    $seen = @{}
    $devs = @($devs | Where-Object { if ($seen.ContainsKey($_.MAC)) { $false } else { $seen[$_.MAC] = $true; $true } })

    $path = Show-SaveFileDialog -Title "Export Wake on LAN" -Default "ITToolBox_WoL.json"
    if (-not $path) { return }
    try {
        Write-JsonFile -Path $path -Data ([ordered]@{
            Format         = "ITToolBoxDB"
            SchemaVersion  = 1
            ExportVersion  = $SCRIPT_VERSION
            ExportDate     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            TotalWolDevices = $devs.Count
            WolDevices     = @($devs | Sort-Object Name | ForEach-Object { ConvertTo-ExportWolDevice $_ })
            TotalWolPacks  = $packs.Count
            WolPacks       = @($packs | Sort-Object Name | ForEach-Object { ConvertTo-ExportWolPack $_ })
        })
        Show-Message "Exported $($devs.Count) device(s) and $($packs.Count) pack(s) to: $path" "Success"
    }
    catch { Show-Message "Error exporting: $($_.Exception.Message)" "Error" }
    Wait-KeyPress
}

# Parses JSON into validated devices and packs. Accepts a Wake-on-LAN export or a full
# ITToolBoxDB file that has WolDevices / WolPacks sections, or a bare array of devices.
# Returns @{ Ok; Error; HasWol; Devices; Packs; Invalid; Duplicates }
function ConvertFrom-WolObject {
    param([object]$Json)
    $res = @{ Ok = $false; Error = ""; HasWol = $false; Devices = @(); Packs = @(); Invalid = @(); Duplicates = 0 }
    if ($null -eq $Json) { $res.Error = "the file is empty."; return $res }

    $rawD = @(); $rawP = @()
    if ($Json -isnot [System.Management.Automation.PSCustomObject]) { $rawD = @($Json); $res.HasWol = $true }
    else {
        $props = @($Json.PSObject.Properties.Name)
        if (($props -contains "Format") -and (@("ITToolBoxDB","AppManagerDB") -notcontains "$($Json.Format)")) {
            $res.Error = "its 'Format' is '$(ConvertTo-SafeText $Json.Format 40)', not 'ITToolBoxDB'."; return $res
        }
        if ($props -contains "WolDevices") { $rawD = @($Json.WolDevices); $res.HasWol = $true }
        if ($props -contains "WolPacks")   { $rawP = @($Json.WolPacks);   $res.HasWol = $true }
        if (-not $res.HasWol) {
            if ($props -contains "MAC") { $rawD = @($Json); $res.HasWol = $true }
            else { $res.Ok = $true; return $res }
        }
    }
    if ($rawD.Count -gt $WOL_MAX_DEVICES) { $res.Error = "too many devices ($($rawD.Count); the limit is $WOL_MAX_DEVICES)."; return $res }
    if ($rawP.Count -gt $WOL_MAX_PACKS)   { $res.Error = "too many packs ($($rawP.Count); the limit is $WOL_MAX_PACKS)."; return $res }

    $conv = Convert-RawWolDevices -Raw $rawD
    $res.Devices = @($conv.Valid); $res.Invalid += @($conv.Invalid); $res.Duplicates = $conv.Duplicates

    $seen = @{}
    foreach ($p in $rawP) {
        if ($null -eq $p) { continue }
        if ($p -isnot [System.Management.Automation.PSCustomObject]) { $res.Invalid += "pack: not an object"; continue }
        $c = ConvertTo-CanonicalWolPack $p
        if ([string]::IsNullOrWhiteSpace($c.Name)) { $res.Invalid += "pack without a name (skipped)"; continue }
        if ($seen.ContainsKey($c.Name.ToLowerInvariant())) { $res.Invalid += "pack '$($c.Name)': duplicated name (skipped)"; continue }
        $seen[$c.Name.ToLowerInvariant()] = $true
        $res.Packs += $c
    }
    $res.Ok = $true
    return $res
}

function Get-WolDeviceDiff {
    param([hashtable]$L, [hashtable]$R)
    $d = @()
    if ($L.MAC -cne $R.MAC)             { $d += "MAC" }
    if ($L.Broadcast -cne $R.Broadcast) { $d += "broadcast" }
    if ([int]$L.Port -ne [int]$R.Port)  { $d += "port" }
    return @($d)
}

function Get-WolPackSignature {
    param([object]$P)
    return ((@(@($P.Devices) | ForEach-Object { "$_".ToLowerInvariant() } | Sort-Object)) -join "|")
}

# Keeps only the pack members that exist as devices here (canonical names). @{ Names; Dropped }
function Resolve-WolMembers {
    param([object[]]$Names)
    $ok = @(); $dropped = 0
    foreach ($n in @($Names)) {
        $d = Get-WolDevice $n
        if ($d) { $ok += $d.Name } else { $dropped++ }
    }
    return @{ Names = $ok; Dropped = $dropped }
}

# Download/read -> validate -> preview -> choose mode -> confirm -> apply -> save.
# Compares a parsed Wake on LAN file (ConvertFrom-WolObject) with this PC.
# Devices are matched by name, packs by name. Returns @{NewD; ChgD; SameD; Conf; NewP; ChgP; SameP}.
function Get-WolImportPlan {
    param([hashtable]$P)
    $p = $P
    $localByName = @{}
    foreach ($d in $script:WolDevices) { $localByName[$d.Name.ToLowerInvariant()] = $d }
    $newD = @(); $chgD = @(); $sameD = 0; $conf = @()
    foreach ($r in $p.Devices) {
        $owner = Get-WolDeviceByMac $r.MAC
        $k = $r.Name.ToLowerInvariant()
        if (-not $localByName.ContainsKey($k)) {
            if ($owner) { $conf += "$($r.Name): MAC already saved as '$($owner.Name)'"; continue }
            $newD += $r
        } else {
            $l = $localByName[$k]
            if ($owner -and -not [object]::ReferenceEquals($owner, $l)) { $conf += "$($r.Name): MAC already saved as '$($owner.Name)'"; continue }
            $df = @(Get-WolDeviceDiff -L $l -R $r)
            if ($df.Count -gt 0) { $chgD += @{ Local = $l; Remote = $r; Diff = $df } } else { $sameD++ }
        }
    }
    # Pack members that exist neither here nor in the file can never be applied: ignore them when comparing.
    $known = @{}
    foreach ($d in $script:WolDevices) { $known[$d.Name.ToLowerInvariant()] = $true }
    foreach ($r in $newD) { $known[$r.Name.ToLowerInvariant()] = $true }
    $newP = @(); $chgP = @(); $sameP = 0
    foreach ($r in $p.Packs) {
        $l = Get-WolPack $r.Name
        $rm = @{ Devices = @(@($r.Devices) | Where-Object { $known.ContainsKey("$_".ToLowerInvariant()) }) }
        if (-not $l) { $newP += $r }
        elseif ((Get-WolPackSignature $l) -cne (Get-WolPackSignature $rm)) { $chgP += @{ Local = $l; Remote = $r } }
        else { $sameP++ }
    }
    return @{ NewD = $newD; ChgD = $chgD; SameD = $sameD; Conf = $conf; NewP = $newP; ChgP = $chgP; SameP = $sameP }
}

# Applies a Wake on LAN plan in memory: devices first, then packs (members are resolved
# against the final device list). Returns how many pack members had to be left out.
function Invoke-WolApply {
    param($AddD, $UpdD, $AddP, $UpdP)
    foreach ($r in @($AddD)) { $script:WolDevices += @{ Name = $r.Name; MAC = $r.MAC; Broadcast = $r.Broadcast; Port = [int]$r.Port; IP = "$($r.IP)" } }
    foreach ($c in @($UpdD)) { $c.Local.MAC = $c.Remote.MAC; $c.Local.Broadcast = $c.Remote.Broadcast; $c.Local.Port = [int]$c.Remote.Port }
    $dropped = 0
    foreach ($r in @($AddP)) {
        $m = Resolve-WolMembers $r.Devices; $dropped += $m.Dropped
        $script:WolPacks += @{ Name = $r.Name; Devices = $m.Names }
    }
    foreach ($c in @($UpdP)) {
        $m = Resolve-WolMembers $c.Remote.Devices; $dropped += $m.Dropped
        $c.Local.Devices = $m.Names
    }
    return $dropped
}

function Invoke-WolImport {
    param([hashtable]$Source)

    Show-Header
    Show-PageTitle "IMPORT WAKE ON LAN"
    Write-Host " Source: $($Source.Value)" -ForegroundColor Cyan
    if ($Source.Note) { Show-Message $Source.Note "Info" }
    if ($Source.Kind -eq "Url" -and -not $Source.Secure) {
        Show-Message "Plain HTTP: the content can be altered in transit (MACs and names only; nothing is executed)." "Warning"
    }

    $tries = 0; $text = ""
    while ($true) {
        $tries++
        $bytes = Get-CatalogBytes -Source $Source
        if ($null -eq $bytes) {
            if ($script:LastCertFailure -and $tries -lt 3 -and (Confirm-PinCertificate -Failure $script:LastCertFailure)) { continue }
            Wait-KeyPress; return $false
        }
        $text  = Convert-BytesToText $bytes
        $first = $text.TrimStart()
        if ($first.Length -gt 0 -and ($first[0] -eq '{' -or $first[0] -eq '[')) { break }
        if ($tries -lt 3 -and $Source.Kind -eq "Url" -and -not $Source.Note -and (Test-ShareLikeUrl $Source.Value)) {
            $Source = @{ Kind = "Url"; Value = (Get-ShareDirectUrl -Url $Source.Value); Secure = $Source.Secure
                         Note = "That address returned a web page; retrying with the share's direct download address (/download)." }
            Show-Message $Source.Note "Info"; continue
        }
        Show-Message "The source did not return JSON." "Error"
        Wait-KeyPress; return $false
    }

    try { $json = $text | ConvertFrom-Json }
    catch { Show-Message "Invalid JSON: $($_.Exception.Message)" "Error"; Wait-KeyPress; return $false }
    $p = ConvertFrom-WolObject -Json $json
    if (-not $p.Ok)     { Show-Message "Not usable: $($p.Error)" "Error"; Wait-KeyPress; return $false }
    if (-not $p.HasWol) { Show-Message "This file has no Wake on LAN section (WolDevices / WolPacks)." "Warning"; Wait-KeyPress; return $false }

    # -- plan: devices matched by name, packs by name ---------------------------------
    $wp = Get-WolImportPlan -P $p
    $newD = $wp.NewD; $chgD = $wp.ChgD; $sameD = $wp.SameD; $conf = $wp.Conf
    $newP = $wp.NewP; $chgP = $wp.ChgP; $sameP = $wp.SameP

    Show-Header
    Show-PageTitle "WAKE ON LAN - IMPORT PREVIEW"
    Write-Host " Source: $($Source.Value)" -ForegroundColor White
    Write-Host " DEVICES  new: $($newD.Count)   changed: $($chgD.Count)   identical: $sameD   conflicts: $($conf.Count)" -ForegroundColor White
    Write-Host " PACKS    new: $($newP.Count)   changed: $($chgP.Count)   identical: $sameP" -ForegroundColor White
    if ($p.Duplicates -gt 0) { Write-Host " $($p.Duplicates) duplicate entr$(if ($p.Duplicates -eq 1) { 'y' } else { 'ies' }) ignored." -ForegroundColor DarkGray }
    $bad = @($p.Invalid) + @($conf)
    if ($bad.Count -gt 0) {
        Show-Message "$($bad.Count) entr$(if ($bad.Count -eq 1) { 'y' } else { 'ies' }) rejected (never applied):" "Warning"
        Write-PlanLines -Lines @($bad | ForEach-Object { "x $_" }) -Max 6 -Color Yellow
    }
    Write-Host ""
    if ($newD.Count -gt 0) {
        Write-Host "   NEW devices" -ForegroundColor Green
        Write-PlanLines -Lines @($newD | Sort-Object Name | ForEach-Object { "+ $($_.Name)  [$($_.MAC)]" }) -Color Green
    }
    if ($chgD.Count -gt 0) {
        Write-Host "   CHANGED devices" -ForegroundColor Yellow
        Write-PlanLines -Lines @($chgD | ForEach-Object { "~ $($_.Remote.Name)  [changes: $($_.Diff -join ', ')]" }) -Color Yellow
    }
    if ($newP.Count -gt 0) {
        Write-Host "   NEW packs" -ForegroundColor Green
        Write-PlanLines -Lines @($newP | ForEach-Object { "+ $($_.Name)  ($(@($_.Devices).Count) devices)" }) -Color Green
    }
    if ($chgP.Count -gt 0) {
        Write-Host "   CHANGED packs" -ForegroundColor Yellow
        Write-PlanLines -Lines @($chgP | ForEach-Object { "~ $($_.Remote.Name)  ($(@($_.Remote.Devices).Count) devices)" }) -Color Yellow
    }
    if (($newD.Count + $chgD.Count + $newP.Count + $chgP.Count) -eq 0) {
        Write-Host ""
        Show-Message "Nothing to import: this PC already has these devices and packs." "Success"
        Wait-KeyPress; return $false
    }
    Write-Host ""
    Write-Host " Devices and packs only on this PC are never removed by an import." -ForegroundColor DarkGray
    Show-PageFooter "[A] Add new only`n[U] Add new + update changed`n[P] Pick one by one`n[V] Cancel"

    $addD = @(); $updD = @(); $addP = @(); $updP = @()
    switch ((Read-Host).Trim().ToUpper()) {
        "A" { $addD = $newD; $addP = $newP }
        "U" { $addD = $newD; $addP = $newP; $updD = $chgD; $updP = $chgP }
        "P" {
            $items = @()
            foreach ($r in $newD) { $items += [PSCustomObject]@{ Label = $r.Name; Value = @{ K = "ND"; I = $r }; Tag = "New devices"; Disabled = $false; Note = $r.MAC } }
            foreach ($c in $chgD) { $items += [PSCustomObject]@{ Label = $c.Remote.Name; Value = @{ K = "CD"; I = $c }; Tag = "Changed devices"; Disabled = $false; Note = "changes: $($c.Diff -join ', ')" } }
            foreach ($r in $newP) { $items += [PSCustomObject]@{ Label = $r.Name; Value = @{ K = "NP"; I = $r }; Tag = "New packs"; Disabled = $false; Note = "$(@($r.Devices).Count) devices" } }
            foreach ($c in $chgP) { $items += [PSCustomObject]@{ Label = $c.Remote.Name; Value = @{ K = "CP"; I = $c }; Tag = "Changed packs"; Disabled = $false; Note = "$(@($c.Remote.Devices).Count) devices" } }
            $pick = Invoke-SelectionMenu -Title "PICK ITEMS TO APPLY" -Items $items -GroupByTag -Actions @(@{ Key = "G"; Text = "Apply selected" })
            if (-not $pick -or $pick.Action -ne "G" -or @($pick.Items).Count -eq 0) { Show-Message "Nothing selected. Nothing was changed." "Info"; Wait-KeyPress; return $false }
            foreach ($v in @($pick.Items)) {
                switch ($v.K) { "ND" { $addD += $v.I } "CD" { $updD += $v.I } "NP" { $addP += $v.I } "CP" { $updP += $v.I } }
            }
        }
        default { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }
    }

    if (@($script:WolDevices).Count + $addD.Count -gt $WOL_MAX_DEVICES -or @($script:WolPacks).Count + $addP.Count -gt $WOL_MAX_PACKS) {
        Show-Message "That would exceed the limits ($WOL_MAX_DEVICES devices / $WOL_MAX_PACKS packs). Nothing was changed." "Error"
        Wait-KeyPress; return $false
    }

    Show-Header
    Show-PageTitle "CONFIRM"
    Write-Host " Devices: +$($addD.Count) added   ~$($updD.Count) updated" -ForegroundColor White
    Write-Host " Packs  : +$($addP.Count) added   ~$($updP.Count) replaced" -ForegroundColor White
    if ((Read-Host " Type YES to apply").Trim().ToUpper() -ne "YES") { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }

    $dropped = Invoke-WolApply -AddD $addD -UpdD $updD -AddP $addP -UpdP $updP

    if (Save-WolToScript) {
        Show-Message "Done. Devices +$($addD.Count) ~$($updD.Count) | Packs +$($addP.Count) ~$($updP.Count)" "Success"
    } else { Show-Message "Applied in memory, but saving to the script failed." "Warning" }
    if ($dropped -gt 0) { Show-Message "$dropped pack member(s) pointed to devices that do not exist here and were left out." "Warning" }
    Wait-KeyPress
    return $true
}

function Show-WolImportMenu {
    Show-Header
    Show-PageTitle "IMPORT WAKE ON LAN FROM JSON"
    Write-Host " Accepts a Wake-on-LAN export, or a full ITToolBoxDB file that has" -ForegroundColor Gray
    Write-Host " WolDevices / WolPacks sections. Type a URL (http:// or https://) or a" -ForegroundColor Gray
    Write-Host " file path; F = browse for a file." -ForegroundColor Gray
    $t = (Read-Host " Source (ENTER = cancel)").Trim()
    if ($t -eq "") { return }
    if ($t.ToUpper() -eq "F") {
        $t = Show-OpenFileDialog -Title "Select a Wake on LAN JSON"
        if (-not $t) { return }
    }
    $src = Resolve-CatalogSource $t
    if (-not $src) { Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"; Wait-KeyPress; return }
    [void](Invoke-WolImport -Source $src)
}

# -----------------------------------------------------------------------------
# Menus
# -----------------------------------------------------------------------------

function Show-WolManageMenu {
    do {
        Show-Header
        Show-PageTitle "WAKE ON LAN - MANAGE"
        Write-Host " Saved: $(@($script:WolDevices).Count) device(s), $(@($script:WolPacks).Count) pack(s)" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host "  [1] Add device"                    -ForegroundColor Yellow
        Write-Host "  [2] Edit device"                   -ForegroundColor Cyan
        Write-Host "  [3] Delete device(s)"              -ForegroundColor Red
        Write-Host "  [4] Packs (groups of devices)"     -ForegroundColor Green
        Show-PageFooter "[1-4] Choose`n[V] Back"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-AddWolDevice }
            "2" { Show-EditWolDevice }
            "3" { Show-DeleteWolDevices }
            "4" { Show-WolPacksMenu }
            "V" { return }
        }
    } while ($true)
}


