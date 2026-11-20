# ============================================================================
# MODULE 14d: TOOLBOX - NETAGENT (local AI network agent, Ollama)
#
# Natural-language network agent: talks to a local / LAN Ollama server, runs an updatable
# list of actions (ping sweep, public IPs, discovery, nmap scan, Wi-Fi AP info, ...) and,
# when it cannot do something, researches it on the web or lets you teach it the command.
# Missing external tools are offered for install via winget (free/open-source only).
# Pure ASCII, PS 5.1 and 7+. Entry point: Invoke-NetAgent  (-SelfTest | -Once | -Url | -Model)
# Internal prefix: functions NA-*, variables $script:NA_*.
# Modules: NA-0 State | NA-1 UI | NA-2 Processes | NA-3 Network | NA-4 Wi-Fi |
#          NA-5 Dependencies | NA-6 Actions | NA-7 Ollama | NA-8 Learning | NA-9 Agent
# State (config + custom actions) is persisted in the NETAGENT block below through
# Update-ScriptSection (parser-checked, atomic). DO NOT move or remove the markers.
# ============================================================================
$script:NA_Version = '1.0.0'
$script:NA_DataDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ITToolBox\NetAgent'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

# <<NETAGENT_START>>
$script:NA_StateJson = @'
{}
'@
# <<NETAGENT_END>>

function NA-ToHash($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [string]) { return $o }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = NA-ToHash $p.Value }
        return $h
    }
    if ($o -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $o.Keys) { $h[$k] = NA-ToHash $o[$k] }
        return $h
    }
    if ($o -is [System.Collections.IEnumerable]) {
        $l = New-Object System.Collections.ArrayList
        foreach ($i in $o) { [void]$l.Add((NA-ToHash $i)) }
        return ,$l.ToArray()
    }
    return $o
}

function NA-NewState {
    return [ordered]@{
        Config    = [ordered]@{ Url = 'http://localhost:11434'; Model = ''; MaxSteps = 8; HistoryTurns = 6; Detail = $false; NmapAsked = $false; Iface = '' }
        Custom    = @()
        Overrides = [ordered]@{}
        Deleted   = @()
        Tools     = @()
        Files     = @()
        Presets   = @()
    }
}

function NA-HasScriptFile { return (-not [string]::IsNullOrEmpty($ScriptPath) -and (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) }

function NA-LoadState {
    $st = NA-NewState
    $json = $script:NA_StateJson
    if (-not (NA-HasScriptFile)) {
        $f = Join-Path $script:NA_DataDir 'state.json'
        if (Test-Path -LiteralPath $f) { try { $json = [IO.File]::ReadAllText($f) } catch {} }
    }
    if ($json -and $json.Trim().Length -gt 2) {
        try {
            $h = NA-ToHash ($json | ConvertFrom-Json)
            foreach ($k in $h.Keys) {
                if ($k -eq 'Config') { foreach ($c in $h.Config.Keys) { $st.Config[$c] = $h.Config[$c] } }
                else { $st[$k] = $h[$k] }
            }
        } catch { Write-Host "[NetAgent] Unreadable state, using defaults: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    foreach ($k in 'Custom', 'Deleted', 'Tools', 'Files', 'Presets') { $st[$k] = @($st[$k]) }
    $script:NA_State = $st
}

function NA-SaveState {
    $json = ConvertTo-Json -InputObject $script:NA_State -Depth 20 -Compress
    $script:NA_StateJson = $json
    if (NA-HasScriptFile) {
        $block = '$script:NA_StateJson = @''' + "`n" + $json + "`n" + '''@' + "`n"
        if (Update-ScriptSection -Name 'NETAGENT' -NewBlock $block) { return }
    }
    try {
        if (-not (Test-Path -LiteralPath $script:NA_DataDir)) { New-Item -ItemType Directory -Path $script:NA_DataDir -Force | Out-Null }
        [IO.File]::WriteAllText((Join-Path $script:NA_DataDir 'state.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Host "[NetAgent] Could not save state: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ============================================================================
# MODULO NA-1: INTERFAZ (paneles etiquetados en consola)
# ============================================================================
$script:NA_B = @{ TL = [string][char]0x256D; TR = [string][char]0x256E; BL = [string][char]0x2570; BR = [string][char]0x256F; H = [string][char]0x2500; V = [string][char]0x2502; X = [string][char]0x253C; L = [string][char]0x251C; R = [string][char]0x2524; T = [string][char]0x252C; U = [string][char]0x2534; TL2 = [string][char]0x250C; TR2 = [string][char]0x2510; BL2 = [string][char]0x2514; BR2 = [string][char]0x2518 }
$script:NA_Short = @{ conectado = '*'; frecuencia_mhz = 'MHz'; senal_pct = '%'; senal_dbm_aprox = 'dBm'; estandar = 'Std'; util_canal = 'Util'; clientes = 'Cli'; canal = 'Ca'; banda = 'Banda'; fabricante = 'Fab.'; seguridad = 'Seg.'; ssid = 'SSID'; bssid = 'BSSID'; ap = 'AP'; ip = 'IP'; mac = 'MAC'; ms = 'ms'; cidr = 'CIDR'; hostname = 'Nombre'; interface = 'Interfaz'; prefix = 'Prefijo'; local_ip = 'IP local'; interfaz = 'Interfaz'; descripcion = 'Descripcion' }
$script:NA_Label = @{ access_points = 'Puntos de acceso (BSSID)'; connected = 'Conectado a'; networks = 'Redes'; hosts_up = 'Equipos activos'; scanned = 'Direcciones escaneadas'; unique_ips = 'IPs unicas'; public_ipv4 = 'IP publica IPv4'; public_ipv6 = 'IP publica IPv6'; by_interface = 'Por interfaz'; interfaces = 'Interfaces'; interfaz_seleccionada = 'Interfaz seleccionada'; bssid_ap = 'BSSID del AP'; frecuencia_mhz = 'Frecuencia (MHz)'; senal_pct = 'Senal (%)'; senal_dbm_aprox = 'Senal (dBm aprox.)'; velocidad_rx_mbps = 'Velocidad RX (Mbps)'; velocidad_tx_mbps = 'Velocidad TX (Mbps)'; mac_adaptador = 'MAC del adaptador'; fabricante_ap = 'Fabricante del AP'; mac_virtual = 'MAC virtual'; estandar = 'Estandar'; autenticacion = 'Autenticacion'; local_ip = 'IP local' }

function NA-Width {
    $w = 0
    try { $w = $Host.UI.RawUI.WindowSize.Width } catch {}
    if (-not $w -or $w -lt 60) { $w = 100 }
    if ($w -gt 150) { $w = 150 }
    return ($w - 1)
}

function NA-WrapLines([string[]]$Lines, [int]$Width) {
    $out = New-Object System.Collections.ArrayList
    foreach ($l in @($Lines)) {
        foreach ($s0 in ([string]$l -split "\r?\n")) {
            $s = $s0
            while ($s.Length -gt $Width) {
                $cut = $s.LastIndexOf(' ', $Width - 1)
                if ($cut -lt ($Width / 2)) { $cut = $Width }
                [void]$out.Add($s.Substring(0, $cut))
                $s = $s.Substring($cut).TrimStart()
            }
            [void]$out.Add($s)
        }
    }
    return ,$out.ToArray()
}

function NA-Seg([string]$T, [string]$C = 'Gray') { return [pscustomobject]@{ T = $T; C = $C } }
function NA-LineOf($Segs) { return [pscustomobject]@{ Segs = @($Segs) } }

function NA-PanelRow($Segs, [int]$Inner, [string]$Color) {
    $B = $script:NA_B
    Write-Host ($B.V + ' ') -NoNewline -ForegroundColor $Color
    $used = 0
    foreach ($s in @($Segs)) {
        $txt = [string]$s.T
        if ($script:AI_TrActive) { $txt = AI-Tr $txt }
        if ($used + $txt.Length -gt $Inner) { $txt = $txt.Substring(0, [Math]::Max(0, $Inner - $used)) }
        Write-Host $txt -NoNewline -ForegroundColor $s.C
        $used += $txt.Length
    }
    Write-Host ((' ' * [Math]::Max(0, $Inner - $used)) + ' ' + $B.V) -ForegroundColor $Color
}

function NA-Panel {
    param([string]$Title, [object[]]$Lines, [string]$Color = 'Cyan')
    $B = $script:NA_B
    $w = NA-Width
    $inner = $w - 4
    $t = ''
    if ($Title) { if ($script:AI_TrActive) { $Title = AI-Tr $Title }; $t = " $Title " }
    $rep = [Math]::Max(0, $w - 3 - $t.Length)
    Write-Host ($B.TL + $B.H + $t + ($B.H * $rep) + $B.TR) -ForegroundColor $Color
    foreach ($l in @($Lines)) {
        if (($null -eq $l) -or ($l -is [string])) {
            foreach ($s in (NA-WrapLines @($(if ($script:AI_TrActive) { AI-Tr ([string]$l) } else { [string]$l })) $inner)) { NA-PanelRow @((NA-Seg $s 'White')) $inner $Color }
        } else { NA-PanelRow $l.Segs $inner $Color }
    }
    Write-Host ($B.BL + ($B.H * ($w - 2)) + $B.BR) -ForegroundColor $Color
}

function NA-Info([string]$Text, [string]$Color = 'DarkGray') { Write-Host $Text -ForegroundColor $Color }

function NA-Ask([string]$Prompt) {
    Write-Host $Prompt -NoNewline -ForegroundColor Cyan
    $r = Read-Host
    if ($null -eq $r) { return $null }
    return $r.Trim()
}

function NA-Confirm([string]$Question, [bool]$Default = $false) {
    $sfx = ' [s/N] '
    if ($Default) { $sfx = ' [S/n] ' }
    Write-Host ($Question + $sfx) -NoNewline -ForegroundColor Yellow
    $r = Read-Host
    if ($null -eq $r -or $r.Trim() -eq '') { return $Default }
    return ($r.Trim().ToLower() -in @('s', 'si', 'y', 'yes'))
}

function NA-Cell($v) {
    if ($null -eq $v) { return '' }
    if ($v -is [bool]) { if ($v) { return 'si' } else { return '' } }
    if ($v -is [System.Collections.IDictionary]) { return ($v.Keys | ForEach-Object { "$_=$($v[$_])" }) -join ' ' }
    if (($v -is [System.Collections.IEnumerable]) -and ($v -isnot [string])) { return (@($v) | ForEach-Object { [string]$_ }) -join ', ' }
    return [string]$v
}

function NA-TableLines($Rows, [string[]]$Hide) {
    $Rows = @($Rows)
    $cols = New-Object System.Collections.ArrayList
    foreach ($r in $Rows) { foreach ($k in $r.Keys) { if (($cols -notcontains $k) -and ($Hide -notcontains $k)) { [void]$cols.Add($k) } } }
    $keep = @()
    foreach ($k in $cols) {
        $any = $false
        foreach ($r in $Rows) { if ((NA-Cell $r[$k]) -ne '') { $any = $true; break } }
        if ($any) { $keep += $k }
    }
    if ($keep.Count -eq 0) { return @() }
    $objs = @()
    foreach ($r in $Rows) {
        $o = [ordered]@{}
        foreach ($k in $keep) {
            $hdr = $k
            if ($script:NA_Short.ContainsKey($k)) { $hdr = $script:NA_Short[$k] }
            $o[$hdr] = NA-Cell $r[$k]
        }
        $objs += [pscustomobject]$o
    }
    $txt = ($objs | Format-Table -AutoSize -Wrap | Out-String -Width ((NA-Width) - 4)).TrimEnd()
    return @($txt -split "\r?\n")
}

function NA-CellColor([string]$Col, [string]$V, [string]$Default = 'Gray') {
    $v = $V.Trim()
    if ($v -eq '') { return 'DarkGray' }
    $n = 0.0
    $isNum = [double]::TryParse($v, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)
    switch -Regex ($Col) {
        '^(ms|rtt)$' { if ($isNum) { if ($n -le 20) { return 'Green' }; if ($n -le 100) { return 'Yellow' }; return 'Red' }; return $Default }
        '^(senal_pct|%|signal)$' { if ($isNum) { if ($n -ge 70) { return 'Green' }; if ($n -ge 40) { return 'Yellow' }; return 'Red' }; return $Default }
        '^(senal_dbm_aprox|dBm)$' { if ($isNum) { if ($n -ge -60) { return 'Green' }; if ($n -ge -75) { return 'Yellow' }; return 'Red' }; return $Default }
        '^(conectado|\*|sel)$' { return 'Green' }
        '^banda$' { if ($v -like '2.4*') { return 'DarkYellow' }; if ($v -like '6*') { return 'Magenta' }; return 'Cyan' }
        '^(seguridad|autenticacion|auth)$' {
            if ($v -match '(?i)open|abiert|wep') { return 'Red' }
            if ($v -match '(?i)owe') { return 'Yellow' }
            if ($v -match '(?i)wpa[23]') { return 'Green' }
            return 'Yellow'
        }
        '^(mac|bssid|bssid_ap|mac_adaptador)$' { return 'Gray' }
        '^mac_virtual$' { return 'DarkYellow' }
        '^(ip|local_ip)$' { return 'White' }
        '^(hostname|servicio|accion)$' { return 'Cyan' }
        '^ap$' { return 'Magenta' }
        '^puerto$' { return 'Green' }
        '^tipo$' { if ($v -like 'Wi-Fi*') { return 'Cyan' }; return 'Green' }
        '^riesgo$' { if ($v -eq 'safe') { return 'Green' }; return 'Yellow' }
        '^estado$' { if ($v -like 'no *') { return 'Red' }; if ($v -like 'instalada*') { return 'Green' }; return $Default }
        '^(hosts_up|public_ipv4|public_ipv6|unique_ips)$' { return 'Green' }
        '^(interfaz|ssid|name)$' { return 'White' }
        default { return $Default }
    }
}

function NA-KeyLabel([string]$k) {
    if ($script:NA_Label.ContainsKey($k)) { return $script:NA_Label[$k] }
    $s = $k.Replace('_', ' ')
    if ($s.Length -gt 0) { $s = $s.Substring(0, 1).ToUpper() + $s.Substring(1) }
    return $s
}

function NA-IsList($v) { return (($v -is [System.Collections.IEnumerable]) -and ($v -isnot [string]) -and ($v -isnot [System.Collections.IDictionary])) }

function NA-ColTable($Rows, [string[]]$Hide = @()) {
    $out = New-Object System.Collections.ArrayList
    $Rows = @($Rows)
    $cols = New-Object System.Collections.ArrayList
    foreach ($r in $Rows) { foreach ($k in $r.Keys) { if (($cols -notcontains $k) -and ($Hide -notcontains $k)) { [void]$cols.Add($k) } } }
    $keep = @()
    foreach ($k in $cols) {
        foreach ($r in $Rows) { if ((NA-Cell $r[$k]) -ne '') { $keep += $k; break } }
    }
    if ($keep.Count -eq 0) { return ,$out.ToArray() }
    $B = $script:NA_B
    $inner = (NA-Width) - 4
    $hdr = @{}; $w = @{}; $right = @{}
    foreach ($k in $keep) {
        if ($script:NA_Short.ContainsKey($k)) { $h = $script:NA_Short[$k] } else { $h = $k.Replace('_', ' '); $h = $h.Substring(0, 1).ToUpper() + $h.Substring(1) }
        $hdr[$k] = $h
        $mx = $h.Length; $num = $true
        foreach ($r in $Rows) {
            $c = NA-Cell $r[$k]
            if ($c.Length -gt $mx) { $mx = $c.Length }
            if ($c -ne '' -and $c -notmatch '^-?\d+([.,]\d+)?$') { $num = $false }
        }
        $w[$k] = [Math]::Min($mx, 40)
        $right[$k] = $num
    }
    # grid: | c1 | c2 | ... |  => sum(w) + 3*n + 1
    for ($guard = 0; $guard -lt 200; $guard++) {
        $sum = ($keep | ForEach-Object { $w[$_] } | Measure-Object -Sum).Sum + 3 * $keep.Count + 1
        if ($sum -le $inner) { break }
        $widest = $null
        foreach ($k in $keep) { if ($w[$k] -gt 6 -and ($null -eq $widest -or $w[$k] -gt $w[$widest])) { $widest = $k } }
        if ($null -eq $widest) { break }
        $w[$widest] = [Math]::Max(6, $w[$widest] - [Math]::Max(1, ($sum - $inner)))
    }
    $fmt = {
        param($text, $width, $isRight)
        $t = [string]$text
        if ($t.Length -gt $width) { $t = $t.Substring(0, [Math]::Max(1, $width - 1)) + '~' }
        if ($isRight) { return $t.PadLeft($width) }
        return $t.PadRight($width)
    }
    $rule = {
        param($l, $m, $r)
        $segs = New-Object System.Collections.ArrayList
        $i = 0
        foreach ($k in $keep) {
            $lead = $m; if ($i -eq 0) { $lead = $l }
            [void]$segs.Add((NA-Seg ($lead + ($B.H * ($w[$k] + 2))) 'DarkGray'))
            $i++
        }
        [void]$segs.Add((NA-Seg $r 'DarkGray'))
        return (NA-LineOf $segs.ToArray())
    }
    $row = {
        param($cells, $colorFn)
        $segs = New-Object System.Collections.ArrayList
        foreach ($k in $keep) {
            [void]$segs.Add((NA-Seg ($B.V + ' ') 'DarkGray'))
            [void]$segs.Add((NA-Seg (& $fmt $cells[$k] $w[$k] $right[$k]) (& $colorFn $k $cells[$k])))
            [void]$segs.Add((NA-Seg ' ' 'Gray'))
        }
        [void]$segs.Add((NA-Seg $B.V 'DarkGray'))
        return (NA-LineOf $segs.ToArray())
    }
    [void]$out.Add((& $rule $B.TL2 $B.T $B.TR2))
    [void]$out.Add((& $row $hdr { param($k, $v) 'Cyan' }))
    [void]$out.Add((& $rule $B.L $B.X $B.R))
    $n = 0
    foreach ($r in $Rows) {
        $cells = @{}
        foreach ($k in $keep) { $cells[$k] = NA-Cell $r[$k] }
        [void]$out.Add((& $row $cells { param($k, $v) NA-CellColor $k $v 'Gray' }))
        $n++
        if ($n -lt $Rows.Count) { [void]$out.Add((& $rule $B.L $B.X $B.R)) }
    }
    [void]$out.Add((& $rule $B.BL2 $B.U $B.BR2))
    return ,$out.ToArray()
}

function NA-KvLines($d, [int]$Indent = 0) {
    $out = New-Object System.Collections.ArrayList
    $kw = 0
    foreach ($k in $d.Keys) { $l = (NA-KeyLabel $k).Length; if ($l -gt $kw) { $kw = $l } }
    if ($kw -gt 26) { $kw = 26 }
    $inner = (NA-Width) - 4
    foreach ($k in $d.Keys) {
        $c = NA-Cell $d[$k]
        if ($c -eq '') { continue }
        $lab = NA-KeyLabel $k
        if ($lab.Length -gt $kw) { $lab = $lab.Substring(0, $kw) }
        $pre = (' ' * $Indent) + $lab.PadRight($kw) + '  '
        if (($pre.Length + $c.Length) -gt $inner) { [void]$out.Add(("$pre$c")); continue }
        [void]$out.Add((NA-LineOf @((NA-Seg $pre 'DarkCyan'), (NA-Seg $c (NA-CellColor $k $c 'White')))))
    }
    return ,$out.ToArray()
}

function NA-Render($Res) {
    $lines = New-Object System.Collections.ArrayList
    if ($Res -is [System.Collections.IDictionary]) {
        if ($Res.Contains('access_points') -and $Res.Contains('connected')) { return ,(NA-WifiRenderLines $Res) }
        if ($Res.Contains('stdout') -and $Res.Contains('exit_code')) {
            $o = @(([string]$Res['stdout']) -split "\r?\n")
            if ($o.Count -eq 1 -and $o[0] -eq '') { $o = @('(sin salida)') }
            foreach ($l in ($o | Select-Object -First 200)) { [void]$lines.Add($l) }
            if ($o.Count -gt 200) { [void]$lines.Add((NA-LineOf @((NA-Seg "... ($($o.Count - 200) lineas mas)" 'DarkGray')))) }
            if ($Res['stderr']) { foreach ($l in (([string]$Res['stderr']) -split "\r?\n")) { [void]$lines.Add((NA-LineOf @((NA-Seg $l 'Red')))) } }
            $col = 'Green'; if ($Res['exit_code'] -ne 0) { $col = 'Red' }
            [void]$lines.Add((NA-LineOf @((NA-Seg 'codigo de salida: ' 'DarkCyan'), (NA-Seg ([string]$Res['exit_code']) $col))))
            return ,$lines.ToArray()
        }
        $scalars = [ordered]@{}; $dicts = New-Object System.Collections.ArrayList; $tables = New-Object System.Collections.ArrayList; $notes = @()
        foreach ($k in $Res.Keys) {
            $v = $Res[$k]
            if ($k -eq 'hosts') { continue }
            if ($k -in 'notes', 'note') { $notes += @($v | Where-Object { $_ }); continue }
            if ($v -is [System.Collections.IDictionary]) { [void]$dicts.Add(@{ Title = $k; Data = $v }); continue }
            if ((NA-IsList $v) -and @($v).Count -gt 0 -and (@($v) | Where-Object { $_ -isnot [System.Collections.IDictionary] }).Count -eq 0) { [void]$tables.Add(@{ Title = $k; Rows = @($v) }); continue }
            $scalars[$k] = $v
        }
        foreach ($l in (NA-KvLines $scalars)) { [void]$lines.Add($l) }
        foreach ($d in $dicts) {
            [void]$lines.Add('')
            [void]$lines.Add((NA-LineOf @((NA-Seg (NA-KeyLabel $d.Title) 'Yellow'))))
            foreach ($l in (NA-KvLines $d.Data 2)) { [void]$lines.Add($l) }
        }
        if ($Res.Contains('hosts')) {
            $hosts = @($Res['hosts'])
            [void]$lines.Add('')
            if ($hosts.Count -gt 0) {
                [void]$lines.Add((NA-LineOf @((NA-Seg "Dispositivos ($($hosts.Count))" 'Yellow'))))
                $hrows = @($hosts | ForEach-Object { $h = [ordered]@{}; foreach ($k in $_.Keys) { if ($k -ne 'ports') { $h[$k] = $_[$k] } }; $h })
                foreach ($l in (NA-ColTable $hrows @())) { [void]$lines.Add($l) }
                $prow = @()
                foreach ($h in $hosts) { foreach ($p in @($h['ports'])) { if ($p) { $prow += [ordered]@{ ip = $h['ip']; puerto = "$($p['port'])/$($p['proto'])"; servicio = $p['service']; version = $p['version'] } } } }
                if ($prow.Count -gt 0) {
                    [void]$lines.Add('')
                    [void]$lines.Add((NA-LineOf @((NA-Seg "Puertos abiertos ($($prow.Count))" 'Yellow'))))
                    foreach ($l in (NA-ColTable $prow @())) { [void]$lines.Add($l) }
                }
            } else { [void]$lines.Add((NA-LineOf @((NA-Seg '(ningun dispositivo)' 'DarkGray')))) }
        }
        foreach ($t in $tables) {
            [void]$lines.Add('')
            [void]$lines.Add((NA-LineOf @((NA-Seg ("{0} ({1})" -f (NA-KeyLabel $t.Title), $t.Rows.Count) 'Yellow'))))
            foreach ($l in (NA-ColTable $t.Rows @('mac_virtual'))) { [void]$lines.Add($l) }
        }
        if ($notes.Count -gt 0) {
            [void]$lines.Add('')
            foreach ($n in $notes) { [void]$lines.Add((NA-LineOf @((NA-Seg ('! ' + [string]$n) 'Yellow')))) }
        }
        return ,$lines.ToArray()
    }
    return @([string]$Res)
}

function NA-ResultPanel($Name, $Res, $Secs) {
    $t = "RESULTADO de $Name"
    if ($null -ne $Secs) { $t += ' - {0:N1}s' -f $Secs }
    NA-Panel $t (NA-Render $Res) 'Magenta'
}

# ============================================================================
# MODULO NA-2: PROCESOS HIJOS (rastreados para poder cancelarlos)
# ============================================================================
$script:NA_Procs = New-Object System.Collections.ArrayList
$script:NA_Abort = $false

function NA-Emit([string]$Text) { Write-Host ('  > ejecuta: ' + $Text) -ForegroundColor Yellow }

function NA-CheckCancel {
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { $script:NA_Abort = $true }
        }
    } catch {}
    return $script:NA_Abort
}

function NA-KillTree($p) {
    try { if (-not $p.HasExited) { & taskkill.exe /F /T /PID $p.Id 2>&1 | Out-Null; if (-not $p.HasExited) { $p.Kill() } } } catch {}
}

function NA-KillAll {
    $script:NA_Abort = $true
    foreach ($p in @($script:NA_Procs)) { NA-KillTree $p }
}

function NA-QuoteArg([string]$a) {
    if ($a -eq '') { return '""' }
    if ($a -notmatch '[\s"]') { return $a }
    return '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function NA-RunProc {
    param([string]$File, [string[]]$ArgList = @(), [string]$RawArgs = $null, [int]$TimeoutSec = 120, [string]$Encoding = 'utf-8')
    if ($script:NA_Abort) { throw 'Cancelado por el usuario' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    if (-not [string]::IsNullOrEmpty($RawArgs)) { $psi.Arguments = $RawArgs } else { $psi.Arguments = (@($ArgList) | ForEach-Object { NA-QuoteArg $_ }) -join ' ' }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $enc = [Text.Encoding]::GetEncoding($Encoding)
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    [void]$script:NA_Procs.Add($p)
    $so = $p.StandardOutput.ReadToEndAsync()
    $se = $p.StandardError.ReadToEndAsync()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $t0 = [datetime]::UtcNow
    $bl = "Working: " + [IO.Path]::GetFileNameWithoutExtension($File)
    try {
        while (-not $p.HasExited) {
            Start-Sleep -Milliseconds 120
            Show-BusyTick $bl $t0
            if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) { NA-KillTree $p; throw "Tiempo agotado ($TimeoutSec s)" }
            if (NA-CheckCancel) { NA-KillTree $p; throw 'Cancelado por el usuario' }
        }
        $p.WaitForExit()
        return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = [string]$so.Result; StdErr = [string]$se.Result }
    } finally {
        Clear-BusyLine
        if (-not $p.HasExited) { NA-KillTree $p }
        [void]$script:NA_Procs.Remove($p)
    }
}

function NA-RunShell([string]$Command, [string]$Shell = 'powershell', [int]$TimeoutSec = 120) {
    NA-Emit "[$Shell] $Command"
    if ($Shell -eq 'cmd') {
        $r = NA-RunProc -File 'cmd.exe' -RawArgs ('/d /s /c "chcp 65001>nul & ' + $Command + '"') -TimeoutSec $TimeoutSec
    } else {
        $pre = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; `$ProgressPreference='SilentlyContinue'; "
        $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pre + $Command))
        $r = NA-RunProc -File 'powershell.exe' -RawArgs ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $b64) -TimeoutSec $TimeoutSec
    }
    return [ordered]@{ exit_code = $r.ExitCode; stdout = $r.StdOut.Trim(); stderr = $r.StdErr.Trim() }
}

# ============================================================================
# MODULO NA-3: HERRAMIENTAS DE RED (acciones nativas)
# ============================================================================
$script:NA_Auto = @('', 'auto', 'local', 'toda', 'todas')
$script:NA_WarnSweep = 1024

function NA-IpToUInt([string]$ip) {
    $b = ([Net.IPAddress]::Parse($ip)).GetAddressBytes()
    return ([uint64]$b[0] * 16777216) + ([uint64]$b[1] * 65536) + ([uint64]$b[2] * 256) + [uint64]$b[3]
}
function NA-UIntToIp([uint64]$n) {
    return '{0}.{1}.{2}.{3}' -f [int](($n -shr 24) -band 255), [int](($n -shr 16) -band 255), [int](($n -shr 8) -band 255), [int]($n -band 255)
}
function NA-MaskOf([int]$prefix) {
    if ($prefix -le 0) { return [uint64]0 }
    return (([uint64]4294967295 -shl (32 - $prefix)) -band [uint64]4294967295)
}
function NA-ParseCidr([string]$text) {
    $t = $text.Trim()
    if (-not ($t -match '^(\d{1,3}(?:\.\d{1,3}){3})(?:/(\d{1,2}))?$')) { throw "'$text' no es una IP/CIDR valida (ej. 192.168.1.0/24)" }
    $ip = $Matches[1]
    $prefix = 32
    if ($Matches[2]) { $prefix = [int]$Matches[2] }
    if ($prefix -gt 32) { throw "Prefijo invalido en '$text'" }
    try { [void][Net.IPAddress]::Parse($ip) } catch { throw "'$text' no es una IP valida" }
    $net = (NA-IpToUInt $ip) -band (NA-MaskOf $prefix)
    return @{ Net = [uint64]$net; Prefix = $prefix; Cidr = ('{0}/{1}' -f (NA-UIntToIp $net), $prefix); Size = [uint64]([math]::Pow(2, 32 - $prefix)) }
}
function NA-HostList($n) {
    $first = [uint64]$n.Net
    $last = $first + $n.Size - 1
    if ($n.Prefix -lt 31) { $first++; $last-- }
    $out = New-Object System.Collections.ArrayList
    for ($i = $first; $i -le $last; $i++) { [void]$out.Add((NA-UIntToIp $i)) }
    return ,$out.ToArray()
}
function NA-IsPrivateIp([uint64]$ip) {
    foreach ($r in @(@('10.0.0.0', 8), @('172.16.0.0', 12), @('192.168.0.0', 16), @('127.0.0.0', 8), @('169.254.0.0', 16))) {
        $m = NA-MaskOf $r[1]
        if (($ip -band $m) -eq (NA-IpToUInt $r[0])) { return $true }
    }
    return $false
}
function NA-IsPrivateTarget([string]$val) {
    if ($script:NA_Auto -contains $val.Trim().ToLower()) { return $true }
    foreach ($tok in ($val.Trim() -split '[,\s]+')) {
        if (-not $tok) { continue }
        try {
            $c = NA-ParseCidr $tok
            if (-not (NA-IsPrivateIp $c.Net) -or -not (NA-IsPrivateIp ($c.Net + $c.Size - 1))) { return $false }
            continue
        } catch {}
        $base = $tok
        if ($tok -match '^(\d{1,3}(?:\.\d{1,3}){3})-\d+$') { $base = $Matches[1] }
        try {
            $ip = [Net.IPAddress]::Parse($base)
            if ($ip.AddressFamily -ne 'InterNetwork' -or -not (NA-IsPrivateIp (NA-IpToUInt $base))) { return $false }
            continue
        } catch {}
        try {
            $ips = @([Net.Dns]::GetHostAddresses($tok) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
            if ($ips.Count -eq 0) { return $false }
            foreach ($i in $ips) { if (-not (NA-IsPrivateIp (NA-IpToUInt $i.ToString()))) { return $false } }
        } catch { return $false }
    }
    return $true
}

function NA-LocalNets([switch]$All) {
    $sel = [string]$script:NA_State.Config.Iface
    $out = New-Object System.Collections.ArrayList
    try {
        $ad = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
        foreach ($a in $ad) {
            if ($sel -and -not $All -and $a.Name -ne $sel) { continue }
            foreach ($ip in @(Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
                if ($ip.IPAddress -like '127.*' -or $ip.IPAddress -like '169.254.*') { continue }
                $c = NA-ParseCidr ('{0}/{1}' -f $ip.IPAddress, $ip.PrefixLength)
                [void]$out.Add([ordered]@{ interface = $a.Name; ip = $ip.IPAddress; cidr = $c.Cidr; prefix = [int]$ip.PrefixLength })
            }
        }
    } catch {}
    return $out.ToArray()
}


function NA-IfaceList {
    $out = New-Object System.Collections.ArrayList
    $sel = [string]$script:NA_State.Config.Iface
    try {
        foreach ($a in @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })) {
            $ips = @(Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -notlike '127.*' } | ForEach-Object { $_.IPAddress })
            $tipo = 'Ethernet/otro'
            if (($a.PhysicalMediaType -like '*802.11*') -or ($a.Name -match 'wi-?fi|wlan|inal')) { $tipo = 'Wi-Fi' }
            $mark = ''; if ($sel -and $a.Name -eq $sel) { $mark = '*' }
            [void]$out.Add([ordered]@{ sel = $mark; interfaz = $a.Name; tipo = $tipo; ip = ($ips -join ', '); descripcion = $a.InterfaceDescription })
        }
    } catch {}
    return $out.ToArray()
}

function NA-Fn-ListInterfaces {
    $sel = [string]$script:NA_State.Config.Iface
    if (-not $sel) { $sel = '(todas)' }
    return [ordered]@{ interfaz_seleccionada = $sel; interfaces = @(NA-IfaceList) }
}

function NA-SelectIface([string]$Query) {
    $q = $Query.Trim().Trim([char]34).Trim([char]39)
    $all = @(NA-IfaceList)
    if (-not $q -or $q -match '^(0|todas?|all|cualquiera|auto)$') {
        $script:NA_State.Config.Iface = ''; NA-SaveState
        NA-Info 'Interfaz: todas las interfaces activas.' 'Green'
        return 'Interfaz seleccionada: todas las interfaces activas.'
    }
    $hit = $null
    $n = 0
    if ([int]::TryParse($q, [ref]$n) -and $n -ge 1 -and $n -le $all.Count) { $hit = $all[$n - 1] }
    if (-not $hit) { $hit = @($all | Where-Object { $_['interfaz'] -ieq $q }) | Select-Object -First 1 }
    if (-not $hit) {
        $isW = ($q -match '^(wifi|wi-fi|wlan|inalambric\w*)$')
        $isE = ($q -match '^(ethernet|cable|lan)$')
        $c = @($all | Where-Object { $_['interfaz'] -like "*$q*" -or $_['descripcion'] -like "*$q*" -or ($isW -and $_['tipo'] -eq 'Wi-Fi') -or ($isE -and $_['tipo'] -ne 'Wi-Fi') })
        if ($c.Count -eq 1) { $hit = $c[0] }
        elseif ($c.Count -gt 1) { $msg = "'$q' es ambiguo: " + (($c | ForEach-Object { $_['interfaz'] }) -join ', '); NA-Info $msg 'Yellow'; return $msg }
    }
    if (-not $hit) { $msg = "No existe la interfaz '$q'. Activas: " + ((@($all | ForEach-Object { $_['interfaz'] })) -join ', '); NA-Info $msg 'Yellow'; return $msg }
    $script:NA_State.Config.Iface = [string]$hit['interfaz']; NA-SaveState
    NA-Info "Interfaz: $($hit['interfaz']) ($($hit['ip']))" 'Green'
    return "Interfaz seleccionada: $($hit['interfaz']) ($($hit['ip'])). Las acciones de red usaran solo esta interfaz."
}

function NA-Targets($network) {
    $nets = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $pairs = New-Object System.Collections.ArrayList
    if ($script:NA_Auto -contains ([string]$network).Trim().ToLower()) {
        foreach ($n in @(NA-LocalNets)) { [void]$pairs.Add(@($n.cidr, $n.ip)) }
        if ($pairs.Count -eq 0) { $why = ''; if ($script:NA_State.Config.Iface) { $why = " en la interfaz '$($script:NA_State.Config.Iface)' (usa /interfaz para cambiarla)" }; throw ('No se detecto ninguna red local activa' + $why) }
    } else {
        foreach ($t in (([string]$network).Trim() -split '[,\s]+')) { if ($t) { [void]$pairs.Add(@($t, $null)) } }
    }
    foreach ($p in $pairs) {
        $c = NA-ParseCidr $p[0]
        if ($c.Size -gt $script:NA_WarnSweep) {
            $est = [int][Math]::Ceiling($c.Size / 500.0)
            if ($est -ge 120) { $tx = '{0} min' -f [Math]::Ceiling($est / 60.0) } else { $tx = "$est s" }
            $msg = "Red $($c.Cidr) con $($c.Size) direcciones: puede tardar ~$tx o mas. Ctrl+C cancela."
            Write-Host "  ! $msg" -ForegroundColor Yellow
        }
        $dup = $false
        foreach ($e in $nets) { if ($e.Cidr -eq $c.Cidr) { $dup = $true } }
        if (-not $dup) { [void]$nets.Add($c) }
    }
    return @{ Nets = $nets.ToArray(); Notes = $notes.ToArray() }
}

function NA-Arp {
    $t = @{}
    try {
        foreach ($n in @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction Stop)) {
            if ($n.LinkLayerAddress -match '^[0-9A-Fa-f]{2}(-[0-9A-Fa-f]{2}){5}$') {
                $m = $n.LinkLayerAddress.ToUpper().Replace('-', ':')
                if ($m -ne 'FF:FF:FF:FF:FF:FF' -and -not $m.StartsWith('01:00:5E') -and $m -ne '00:00:00:00:00:00') { $t[$n.IPAddress] = $m }
            }
        }
    } catch {
        try {
            foreach ($line in @(& arp.exe -a)) {
                if ($line -match '(\d{1,3}(?:\.\d{1,3}){3})\s+([0-9a-fA-F]{2}(?:[-:][0-9a-fA-F]{2}){5})') {
                    $m = $Matches[2].ToUpper().Replace('-', ':')
                    if ($m -ne 'FF:FF:FF:FF:FF:FF' -and -not $m.StartsWith('01:00:5E')) { $t[$Matches[1]] = $m }
                }
            }
        } catch {}
    }
    return $t
}

function NA-PingMany([string[]]$Ips, [int]$TimeoutMs) {
    $pings = New-Object System.Collections.ArrayList
    $tasks = New-Object System.Collections.ArrayList
    foreach ($ip in $Ips) {
        $p = New-Object System.Net.NetworkInformation.Ping
        [void]$pings.Add($p)
        [void]$tasks.Add($p.SendPingAsync($ip, $TimeoutMs))
    }
    $arr = [System.Threading.Tasks.Task[]]$tasks.ToArray()
    try {
        while (-not [System.Threading.Tasks.Task]::WaitAll($arr, 250)) { if (NA-CheckCancel) { break } }
    } catch {}
    $alive = @{}
    for ($i = 0; $i -lt $Ips.Count; $i++) {
        $t = $tasks[$i]
        if ($t.Status -eq 'RanToCompletion' -and $t.Result.Status -eq 'Success') { $alive[$Ips[$i]] = [int]$t.Result.RoundtripTime }
    }
    foreach ($p in $pings) { try { $p.Dispose() } catch {} }
    if ($script:NA_Abort) { throw 'Cancelado por el usuario' }
    return $alive
}

# Pings one network in chunks (memory-safe for /16 or larger) with a progress line.
function NA-PingNet($n, [int]$TimeoutMs) {
    $first = [uint64]$n.Net
    $last = $first + $n.Size - 1
    if ($n.Prefix -lt 31) { $first++; $last-- }
    $alive = @{}
    $total = $last - $first + 1
    $done = 0
    $chunk = 512
    $big = ($total -gt 2048)
    for ($s = $first; $s -le $last; $s += $chunk) {
        $e = [Math]::Min($s + $chunk - 1, $last)
        $ips = New-Object System.Collections.ArrayList
        for ($i = $s; $i -le $e; $i++) { [void]$ips.Add((NA-UIntToIp $i)) }
        $r = NA-PingMany $ips.ToArray() $TimeoutMs
        foreach ($k in $r.Keys) { $alive[$k] = $r[$k] }
        $done += $ips.Count
        Show-Progress -Activity ("Ping sweep {0}" -f $n.Cidr) -Status ("{0}/{1} addresses, {2} alive" -f $done, $total, $alive.Count) -Percent ([int]($done * 100 / [Math]::Max(1, $total))) -Id 4
        if ($big -and (Test-ItbConsole)) { Write-Host ("`r  progreso: {0}/{1} direcciones, {2} activas   " -f $done, $total, $alive.Count) -NoNewline -ForegroundColor DarkGray }
    }
    Complete-Progress -Id 4
    if ($big -and (Test-ItbConsole)) { Write-Host '' }
    return @{ Alive = $alive; Count = $total }
}

function NA-ResolveNames([string[]]$Ips) {
    $names = @{}
    if ($Ips.Count -eq 0) { return $names }
    $tasks = New-Object System.Collections.ArrayList
    foreach ($ip in $Ips) { [void]$tasks.Add([Net.Dns]::GetHostEntryAsync($ip)) }
    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks.ToArray(), 3000) } catch {}
    for ($i = 0; $i -lt $Ips.Count; $i++) {
        if ($tasks[$i].Status -eq 'RanToCompletion') { $names[$Ips[$i]] = $tasks[$i].Result.HostName }
    }
    return $names
}

function NA-SortHosts($hosts) {
    return @(@($hosts) | Sort-Object { if ($_['ip']) { NA-IpToUInt $_['ip'] } else { 0 } })
}

function NA-Fn-LocalNetworks { return [ordered]@{ networks = @(NA-LocalNets) } }

function NA-Fn-ArpTable {
    $arp = NA-Arp
    $hosts = @($arp.Keys | ForEach-Object { [ordered]@{ ip = $_; mac = $arp[$_] } })
    return [ordered]@{ hosts = @(NA-SortHosts $hosts) }
}

function NA-Fn-PingSweep {
    param([string]$network = '', [int]$timeout_ms = 800)
    $t = NA-Targets $network
    $total = 0
    foreach ($n in $t.Nets) { $c1 = [uint64]$n.Size; if ($n.Prefix -lt 31) { $c1 -= 2 }; $total += $c1 }
    NA-Emit ('{0} pings ICMP asincronos a {1}' -f $total, ((@($t.Nets) | ForEach-Object { $_.Cidr }) -join ', '))
    $alive = @{}; $total = 0
    foreach ($n in $t.Nets) { $r = NA-PingNet $n $timeout_ms; $total += [uint64]$r.Count; foreach ($k in $r.Alive.Keys) { $alive[$k] = $r.Alive[$k] } }
    $arp = NA-Arp
    $names = NA-ResolveNames @($alive.Keys)
    $hosts = @($alive.Keys | ForEach-Object { [ordered]@{ ip = $_; ms = $alive[$_]; mac = $arp[$_]; hostname = $names[$_] } })
    return [ordered]@{ networks = @($t.Nets | ForEach-Object { $_.Cidr }); scanned = $total; hosts_up = $hosts.Count; notes = @($t.Notes); hosts = @(NA-SortHosts $hosts) }
}

# ---- nmap
function NA-FindNmap {
    $c = Get-Command nmap -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { return $c.Source }
    foreach ($p in @('C:\Program Files (x86)\Nmap\nmap.exe', 'C:\Program Files\Nmap\nmap.exe')) { if (Test-Path -LiteralPath $p) { return $p } }
    return $null
}

function NA-RunNmap([string[]]$NmapArgs, [int]$TimeoutSec = 1800) {
    $exe = NA-FindNmap
    if (-not $exe) { throw 'nmap no esta instalado. Di "instala nmap" o ejecuta: winget install Insecure.Nmap' }
    $all = @($NmapArgs) + @('-oX', '-')
    NA-Emit ($exe + ' ' + ($all -join ' '))
    return NA-RunProc -File $exe -ArgList $all -TimeoutSec $TimeoutSec
}

function NA-NmapHosts($Run) {
    $txt = [string]$Run.StdOut
    $i = $txt.IndexOf('<?xml')
    if ($i -lt 0) { $i = $txt.IndexOf('<nmaprun') }
    if ($i -lt 0) { $m = ($Run.StdErr + $Run.StdOut).Trim(); if (-not $m) { $m = 'nmap fallo sin mensaje' }; throw $m.Substring(0, [Math]::Min(500, $m.Length)) }
    $xml = [xml]$txt.Substring($i)
    $hosts = New-Object System.Collections.ArrayList
    foreach ($h in @($xml.nmaprun.host)) {
        if (-not $h -or $h.status.state -ne 'up') { continue }
        $d = [ordered]@{ ip = $null; mac = $null; vendor = $null; hostname = $null; os = $null; ports = @() }
        foreach ($a in @($h.address)) {
            if ($a.addrtype -in @('ipv4', 'ipv6') -and -not $d.ip) { $d.ip = $a.addr }
            elseif ($a.addrtype -eq 'mac') { $d.mac = $a.addr; $d.vendor = $a.vendor }
        }
        $hn = @($h.hostnames.hostname) | Select-Object -First 1
        if ($hn) { $d.hostname = $hn.name }
        $om = @($h.os.osmatch) | Select-Object -First 1
        if ($om) { $d.os = '{0} ({1}%)' -f $om.name, $om.accuracy }
        $ports = New-Object System.Collections.ArrayList
        foreach ($p in @($h.ports.port)) {
            if (-not $p -or $p.state.state -ne 'open') { continue }
            $ver = $null
            if ($p.service) { $ver = (@($p.service.product, $p.service.version, $p.service.extrainfo) | Where-Object { $_ }) -join ' '; if (-not $ver) { $ver = $null } }
            [void]$ports.Add([ordered]@{ port = [int]$p.portid; proto = $p.protocol; service = $p.service.name; version = $ver })
        }
        $d.ports = $ports.ToArray()
        [void]$hosts.Add($d)
    }
    return $hosts.ToArray()
}

function NA-Fn-DiscoverNetwork {
    param([string]$network = '')
    $t = NA-Targets $network
    $targets = @($t.Nets | ForEach-Object { $_.Cidr })
    if (NA-FindNmap) {
        $hosts = @(NA-NmapHosts (NA-RunNmap (@('-sn', '-T4') + $targets) 900))
        $arp = NA-Arp
        foreach ($h in $hosts) { if (-not $h.mac -and $arp.ContainsKey($h.ip)) { $h.mac = $arp[$h.ip] } }
        $method = 'nmap -sn'
    } else {
        $hosts = @((NA-Fn-PingSweep -network $network)['hosts'])
        $method = 'ping + ARP (di "instala nmap" para mas detalle)'
    }
    return [ordered]@{ method = $method; networks = $targets; hosts_up = $hosts.Count; notes = @($t.Notes); hosts = @(NA-SortHosts $hosts) }
}

function NA-Fn-ScanNetworkDetailed {
    param([string]$network = '', [int]$top_ports = 100, [bool]$os_detection = $true)
    $t = NA-Targets $network
    $targets = @($t.Nets | ForEach-Object { $_.Cidr })
    $notes = New-Object System.Collections.ArrayList
    foreach ($n in $t.Notes) { [void]$notes.Add($n) }
    $a = @('-sV', '--version-intensity', '2', '-T4', '--top-ports', [string]$top_ports)
    if ($os_detection) { $a += @('-O', '--max-os-tries', '1') }
    $run = NA-RunNmap ($a + $targets)
    if ($run.StdOut.IndexOf('<nmaprun') -lt 0 -and $os_detection -and ($run.StdErr -match 'root|privilege')) {
        $a = @('-sV', '--version-intensity', '2', '-T4', '--top-ports', [string]$top_ports)
        [void]$notes.Add('Sin permisos de administrador: se omitio la deteccion de SO (-O). Ejecuta PowerShell como administrador.')
        $run = NA-RunNmap ($a + $targets)
    }
    $hosts = @(NA-NmapHosts $run)
    $arp = NA-Arp
    foreach ($h in $hosts) { if (-not $h.mac -and $arp.ContainsKey($h.ip)) { $h.mac = $arp[$h.ip] } }
    return [ordered]@{ method = ('nmap ' + ($a -join ' ')); networks = $targets; hosts_up = $hosts.Count; notes = $notes.ToArray(); hosts = @(NA-SortHosts $hosts) }
}

function NA-ParsePorts([string]$spec) {
    $set = New-Object System.Collections.Generic.SortedSet[int]
    foreach ($part in ($spec -split ',')) {
        $p = $part.Trim()
        if ($p -match '^(\d+)-(\d+)$') { for ($i = [int]$Matches[1]; $i -le [int]$Matches[2]; $i++) { if ($i -gt 0 -and $i -lt 65536) { [void]$set.Add($i) } } }
        elseif ($p -match '^\d+$') { $v = [int]$p; if ($v -gt 0 -and $v -lt 65536) { [void]$set.Add($v) } }
    }
    return @($set)
}

function NA-TcpScan([string]$TargetHost, [int[]]$Ports) {
    $open = New-Object System.Collections.ArrayList
    for ($o = 0; $o -lt $Ports.Count; $o += 256) {
        $chunk = @($Ports[$o..([Math]::Min($o + 255, $Ports.Count - 1))])
        $clients = @(); $tasks = New-Object System.Collections.ArrayList
        foreach ($p in $chunk) { $c = New-Object System.Net.Sockets.TcpClient; $clients += $c; [void]$tasks.Add($c.ConnectAsync($TargetHost, $p)) }
        try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks.ToArray(), 700) } catch {}
        for ($i = 0; $i -lt $chunk.Count; $i++) { if ($clients[$i].Connected) { [void]$open.Add($chunk[$i]) } }
        foreach ($c in $clients) { try { $c.Close() } catch {} }
        if (NA-CheckCancel) { throw 'Cancelado por el usuario' }
    }
    return $open.ToArray()
}

function NA-Fn-PortScan {
    param([Parameter(Mandatory)][string]$target, [string]$ports = '1-1024')
    if (-not $ports) { $ports = '1-1024' }
    if (NA-FindNmap) {
        $run = NA-RunNmap (@('-sV', '--version-intensity', '2', '-T4', '-p', $ports) + @(($target.Trim()) -split '\s+'))
        return [ordered]@{ method = 'nmap -sV'; target = $target; hosts = @(NA-NmapHosts $run) }
    }
    $pl = @(NA-ParsePorts $ports)
    if ($pl.Count -gt 5000) { throw 'Demasiados puertos para el escaneo sin nmap (max. 5000)' }
    NA-Emit ("conexion TCP a {0} ({1} puertos)" -f $target.Trim(), $pl.Count)
    $found = @(NA-TcpScan $target.Trim() $pl | ForEach-Object { [ordered]@{ port = [int]$_; proto = 'tcp'; service = $null; version = $null } })
    return [ordered]@{ method = 'connect TCP (sin nmap)'; target = $target; hosts = @([ordered]@{ ip = $target.Trim(); ports = $found }) }
}

# ---- IP publica
function NA-FetchIps {
    $v4 = @('https://api.ipify.org', 'https://ipv4.icanhazip.com', 'https://ifconfig.me/ip')
    $v6 = @('https://api64.ipify.org', 'https://ipv6.icanhazip.com')
    NA-Emit ('HTTPS GET a ' + (($v4 + $v6) -join ', '))
    try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch {}
    $c = New-Object System.Net.Http.HttpClient
    $c.Timeout = [TimeSpan]::FromSeconds(5)
    $tasks = New-Object System.Collections.ArrayList
    foreach ($u in ($v4 + $v6)) { [void]$tasks.Add($c.GetStringAsync($u)) }
    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks.ToArray(), 6500) } catch {}
    $r = @{ v4 = $null; v6 = $null }
    foreach ($t in $tasks) {
        if ($t.Status -ne 'RanToCompletion') { continue }
        $s = ([string]$t.Result).Trim()
        $ip = $null
        if ([Net.IPAddress]::TryParse($s, [ref]$ip)) {
            if ($ip.AddressFamily -eq 'InterNetwork' -and -not $r.v4) { $r.v4 = $s }
            if ($ip.AddressFamily -eq 'InterNetworkV6' -and -not $r.v6) { $r.v6 = $s }
        }
    }
    $c.Dispose()
    return $r
}

function NA-Fn-PublicIp {
    $nets = @(NA-LocalNets)
    $r = NA-FetchIps
    $by = New-Object System.Collections.ArrayList
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($nets.Count -gt 1 -and $curl) {
        foreach ($n in $nets) {
            NA-Emit ("curl.exe --interface {0} https://api.ipify.org" -f $n.ip)
            $pub = $null
            try {
                $x = NA-RunProc -File $curl.Source -ArgList @('-s', '--max-time', '4', '--interface', $n.ip, 'https://api.ipify.org') -TimeoutSec 8
                $s = $x.StdOut.Trim(); $ip = $null
                if ([Net.IPAddress]::TryParse($s, [ref]$ip)) { $pub = $s }
            } catch { if ($script:NA_Abort) { throw } }
            [void]$by.Add([ordered]@{ interface = $n.interface; local_ip = $n.ip; public_ip = $pub })
        }
    }
    $uniq = @(@($r.v4, $r.v6) + @($by | ForEach-Object { $_['public_ip'] }) | Where-Object { $_ } | Sort-Object -Unique)
    return [ordered]@{ public_ipv4 = $r.v4; public_ipv6 = $r.v6; by_interface = $by.ToArray(); unique_ips = $uniq
        note = 'Si tienes varias WAN (balanceo/failover), solo se ven las que usa cada interfaz de este equipo.' }
}

function NA-IsAdmin {
    try { return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { return $false }
}

function NA-Fn-CheckTools {
    return [ordered]@{ nmap = (NA-FindNmap); admin = (NA-IsAdmin); powershell = $PSVersionTable.PSVersion.ToString()
        winget = [bool](Get-Command winget -ErrorAction SilentlyContinue); curl = [bool](Get-Command curl.exe -ErrorAction SilentlyContinue) }
}

# ============================================================================
# MODULO NA-4: Wi-Fi (netsh wlan) - AP conectado y todos los BSSID visibles
# ============================================================================
$script:NA_IfMap = @(
    @{ F = 'interface'; P = @('nombre', 'name') }, @{ F = 'description'; P = @('descripcion', 'description') },
    @{ F = 'guid'; P = @('guid') }, @{ F = 'adapter_mac'; P = @('direccion fisica', 'physical address') }, @{ F = 'state'; P = @('estado', 'state') },
    @{ F = 'ssid'; P = @('ssid') }, @{ F = 'bssid'; P = @('bssid') },
    @{ F = 'network_type'; P = @('tipo de red', 'network type') }, @{ F = 'radio_type'; P = @('tipo de radio', 'radio type') },
    @{ F = 'auth'; P = @('autenticacion', 'authentication') }, @{ F = 'cipher'; P = @('cifrado', 'cipher') },
    @{ F = 'band'; P = @('banda', 'band') }, @{ F = 'channel'; P = @('canal', 'channel') },
    @{ F = 'rx'; P = @('velocidad de recepcion', 'receive rate') }, @{ F = 'tx'; P = @('velocidad de transmision', 'transmit rate') },
    @{ F = 'signal'; P = @('senal', 'signal') }, @{ F = 'profile'; P = @('perfil', 'profile') }
)
$script:NA_BssMap = @(
    @{ F = 'signal'; P = @('senal', 'signal') }, @{ F = 'radio_type'; P = @('tipo de radio', 'radio type') },
    @{ F = 'band'; P = @('banda', 'band') }, @{ F = 'channel'; P = @('canal', 'channel') },
    @{ F = 'ch_util'; P = @('utilizacion del canal', 'channel utilization') },
    @{ F = 'stations'; P = @('estaciones conectadas', 'connected stations') }
)
$script:NA_SsidMap = @(
    @{ F = 'network_type'; P = @('tipo de red', 'network type') }, @{ F = 'auth'; P = @('autenticacion', 'authentication') },
    @{ F = 'encryption'; P = @('cifrado', 'encryption') }
)

function NA-Norm([string]$s) {
    if (-not $s) { return '' }
    $d = $s.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $d.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [Globalization.UnicodeCategory]::NonSpacingMark) { [void]$sb.Append($ch) }
    }
    return $sb.ToString().ToLower().Trim()
}

function NA-KV([string]$line) {
    if ($line -match '^\s*([^:]+?)\s*:\s*(.*?)\s*$') { return @((NA-Norm $Matches[1]), $Matches[2]) }
    return $null
}

function NA-MapField([string]$key, $map) {
    foreach ($e in $map) { foreach ($p in $e.P) { if ($key -eq $p -or $key.StartsWith($p + ' (')) { return $e.F } } }
    return $null
}

function NA-ParseIfaces([string]$text) {
    $list = New-Object System.Collections.ArrayList
    $cur = $null
    foreach ($line in ($text -split "\r?\n")) {
        $kv = NA-KV $line
        if (-not $kv) { continue }
        $f = NA-MapField $kv[0] $script:NA_IfMap
        if (-not $f -and $kv[0] -match 'bssid') { $f = 'bssid' }
        if (-not $f) { continue }
        if ($f -eq 'interface') { $cur = @{}; [void]$list.Add($cur) }
        if ($null -ne $cur -and -not $cur.ContainsKey($f)) { $cur[$f] = $kv[1] }
    }
    return $list.ToArray()
}

function NA-ParseNets([string]$text) {
    $aps = New-Object System.Collections.ArrayList
    $ssid = @{}
    $bss = $null
    foreach ($line in ($text -split "\r?\n")) {
        $kv = NA-KV $line
        if (-not $kv) { continue }
        $k = $kv[0]; $v = $kv[1]
        if ($k -match '^ssid \d+$') {
            $nm = $v; if (-not $nm) { $nm = '(oculta)' }
            $ssid = @{ ssid = $nm }; $bss = $null
        } elseif ($k -match '^bssid \d+$') {
            $bss = @{}
            foreach ($x in $ssid.Keys) { $bss[$x] = $ssid[$x] }
            $bss['bssid'] = $v.ToLower()
            [void]$aps.Add($bss)
        } elseif ($null -ne $bss) {
            $f = NA-MapField $k $script:NA_BssMap
            if ($f -and -not $bss.ContainsKey($f)) { $bss[$f] = $v }
        } else {
            $f = NA-MapField $k $script:NA_SsidMap
            if ($f -and -not $ssid.ContainsKey($f)) { $ssid[$f] = $v }
        }
    }
    return $aps.ToArray()
}

function NA-Num($v) { if ([string]$v -match '\d+') { return [int]$Matches[0] }; return $null }

function NA-Freq($ch, $band) {
    $n = 0
    if (-not [int]::TryParse(([string]$ch), [ref]$n)) { return $null }
    $b = ([string]$band).Trim()
    if ($b.StartsWith('6')) { return (5950 + 5 * $n) }
    if ($b.StartsWith('5') -or ($b -eq '' -and $n -gt 14)) { return (5000 + 5 * $n) }
    if ($n -eq 14) { return 2484 }
    return (2407 + 5 * $n)
}

$script:NA_Oui = $null
function NA-Oui([string]$mac) {
    if ($null -eq $script:NA_Oui) {
        $script:NA_Oui = @{}
        $n = NA-FindNmap
        if ($n) {
            $f = Join-Path (Split-Path $n) 'nmap-mac-prefixes'
            if (Test-Path -LiteralPath $f) {
                foreach ($l in [IO.File]::ReadLines($f)) { if ($l.Length -gt 7 -and -not $l.StartsWith('#')) { $script:NA_Oui[$l.Substring(0, 6).ToUpper()] = $l.Substring(7).Trim() } }
            }
        }
    }
    return $script:NA_Oui[$mac.Replace(':', '').Substring(0, 6).ToUpper()]
}

function NA-WifiEnrich($d, $connBssid) {
    $mac = ([string]$d['bssid']).ToUpper().Replace('-', ':')
    $pct = NA-Num $d['signal']
    $freq = NA-Freq $d['channel'] $d['band']
    $band = $d['band']
    if (-not $band -and $freq) { if ($freq -gt 5900) { $band = '6 GHz' } elseif ($freq -gt 3000) { $band = '5 GHz' } else { $band = '2.4 GHz' } }
    $virtual = $false; $vendor = $null; $grp = $null
    if ($mac.Length -ge 14) {
        $grp = $mac.Substring(0, 14)
        try { $virtual = ((([Convert]::ToInt32($mac.Substring(0, 2), 16)) -band 2) -ne 0) } catch {}
        if ($virtual -and $mac.Length -ge 17) { $grp = 'v' + $mac.Substring(9, 5) + $mac.Substring(15, 1) }
        if (-not $virtual) { $vendor = NA-Oui $mac }
    }
    $dbm = $null
    if ($null -ne $pct) { $dbm = [int][Math]::Round($pct / 2 - 100) }
    $conn = ''
    if ($connBssid -and $mac -and ($mac -eq ([string]$connBssid).ToUpper().Replace('-', ':'))) { $conn = '*' }
    $mv = $null; if ($virtual) { $mv = $true }
    return [ordered]@{ conectado = $conn; ssid = $d['ssid']; bssid = $mac; ap = $null; banda = $band; canal = (NA-Num $d['channel']); frecuencia_mhz = $freq
        senal_pct = $pct; senal_dbm_aprox = $dbm; estandar = $d['radio_type']; seguridad = $d['auth']; fabricante = $vendor; mac_virtual = $mv
        ap_grupo = $grp; util_canal = $d['ch_util']; clientes = $d['stations'] }
}

# ---- Wi-Fi: readable panel (connected AP first, every BSSID of the same SSID, security / speed / signal) ----
function NA-WifiGen([string]$Radio, [string]$Band) {
    $r = ([string]$Radio).ToLower()
    if ($r -match '802\.11be') { return 'Wi-Fi 7 (802.11be)' }
    if ($r -match '802\.11ax') { if (([string]$Band).StartsWith('6')) { return 'Wi-Fi 6E (802.11ax)' }; return 'Wi-Fi 6 (802.11ax)' }
    if ($r -match '802\.11ac') { return 'Wi-Fi 5 (802.11ac)' }
    if ($r -match '802\.11n') { return 'Wi-Fi 4 (802.11n)' }
    if ($r) { return ([string]$Radio + ' (antiguo)') }
    return ''
}
function NA-SigQual($Pct) {
    if ($null -eq $Pct -or "$Pct" -eq '') { return '' }
    $p = [int]$Pct
    if ($p -ge 80) { return 'Excelente' }
    if ($p -ge 60) { return 'Buena' }
    if ($p -ge 40) { return 'Justa' }
    return 'Debil'
}
function NA-SigColor($Pct) {
    if ($null -eq $Pct -or "$Pct" -eq '') { return 'DarkGray' }
    $p = [int]$Pct
    if ($p -ge 70) { return 'Green' }
    if ($p -ge 50) { return 'Yellow' }
    if ($p -ge 35) { return 'DarkYellow' }
    return 'Red'
}
function NA-SigBar($Pct, [int]$Len = 10) {
    $p = 0; if ($null -ne $Pct -and "$Pct" -ne '') { $p = [Math]::Max(0, [Math]::Min(100, [int]$Pct)) }
    $f = [int][Math]::Round($p * $Len / 100.0)
    return ('[' + ('#' * $f) + ('-' * ($Len - $f)) + ']')
}
function NA-SecLevel([string]$Auth, [string]$Cipher) {
    $a = (NA-Norm $Auth); $c = (NA-Norm $Cipher)
    if (-not $a) { return [pscustomobject]@{ Text = ''; Color = 'DarkGray' } }
    if ($a -match 'wpa3') { return [pscustomobject]@{ Text = 'Muy buena (WPA3)'; Color = 'Green' } }
    if ($a -match 'wpa2' -and $c -match 'tkip') { return [pscustomobject]@{ Text = 'Mejorable (WPA2 con TKIP)'; Color = 'Yellow' } }
    if ($a -match 'wpa2') {
        $t = 'Buena (WPA2-Personal / AES)'; if ($a -match 'enterprise|empresa|802\.1x') { $t = 'Buena (WPA2-Enterprise)' }
        return [pscustomobject]@{ Text = $t; Color = 'Green' }
    }
    if ($a -match 'wpa') { return [pscustomobject]@{ Text = 'Antigua (WPA): evitar'; Color = 'Yellow' } }
    if ($a -match 'wep|compartida|shared') { return [pscustomobject]@{ Text = 'INSEGURA (WEP)'; Color = 'Red' } }
    if ($a -match 'open|abiert' -or $c -match 'none|ninguno') { return [pscustomobject]@{ Text = 'SIN CIFRADO (red abierta)'; Color = 'Red' } }
    return [pscustomobject]@{ Text = $Auth; Color = 'Gray' }
}
function NA-WifiShortGen([string]$Radio, [string]$Band) {
    $g = NA-WifiGen $Radio $Band
    if ($g -match '^(Wi-Fi \S+)') { return $Matches[1] }
    return [string]$Radio
}
function NA-WifiRenderLines($Res) {
    $L = New-Object System.Collections.ArrayList
    $c = $Res['connected']
    $aps = @($Res['access_points'])
    if ($c) {
        [void]$L.Add((NA-LineOf @((NA-Seg 'CONECTADO AHORA' 'Yellow'))))
        [void]$L.Add((NA-LineOf @((NA-Seg '  Red (SSID)      ' 'DarkCyan'), (NA-Seg ([string]$c['ssid']) 'White'))))
        $apTxt = ''; if ($c['ap']) { $apTxt = '  (' + $c['ap'] + ')' }
        [void]$L.Add((NA-LineOf @((NA-Seg '  MAC emision AP  ' 'DarkCyan'), (NA-Seg ([string]$c['bssid_ap']).ToUpper() 'Cyan'), (NA-Seg $apTxt 'White'), (NA-Seg '   <- BSSID: la MAC concreta que emite' 'DarkGray'))))
        if ($c['fabricante_ap']) { [void]$L.Add((NA-LineOf @((NA-Seg '  Fabricante AP   ' 'DarkCyan'), (NA-Seg ([string]$c['fabricante_ap']) 'Gray')))) }
        elseif ($c['mac_virtual']) { [void]$L.Add((NA-LineOf @((NA-Seg '  Fabricante AP   ' 'DarkCyan'), (NA-Seg '(MAC virtual / multi-SSID: no se puede deducir)' 'DarkGray')))) }
        $ch = ''; if ($c['canal']) { $ch = "canal $($c['canal'])" }; if ($c['frecuencia_mhz']) { $ch += " ($($c['frecuencia_mhz']) MHz)" }
        [void]$L.Add((NA-LineOf @((NA-Seg '  Banda / canal   ' 'DarkCyan'), (NA-Seg (("{0}  {1}" -f $c['banda'], $ch).Trim()) 'White'))))
        $gen = $c['generacion']; if (-not $gen) { $gen = $c['estandar'] }
        if ($gen) { [void]$L.Add((NA-LineOf @((NA-Seg '  Estandar        ' 'DarkCyan'), (NA-Seg ([string]$gen) 'White')))) }
        $sc = NA-SigColor $c['senal_pct']
        [void]$L.Add((NA-LineOf @((NA-Seg '  Senal           ' 'DarkCyan'), (NA-Seg (NA-SigBar $c['senal_pct']) $sc), (NA-Seg (' {0}%  ~{1} dBm  {2}' -f $c['senal_pct'], $c['senal_dbm_aprox'], $c['calidad']) $sc))))
        [void]$L.Add((NA-LineOf @((NA-Seg '  Velocidad       ' 'DarkCyan'), (NA-Seg ("bajada {0} Mbps  /  subida {1} Mbps" -f $c['velocidad_rx_mbps'], $c['velocidad_tx_mbps']) 'White'))))
        $sl = NA-SecLevel ([string]$c['autenticacion']) ([string]$c['cifrado'])
        [void]$L.Add((NA-LineOf @((NA-Seg '  Seguridad       ' 'DarkCyan'), (NA-Seg ("{0} / {1}" -f $c['autenticacion'], $c['cifrado']) 'White'), (NA-Seg ('   ' + $sl.Text) $sl.Color))))
        [void]$L.Add((NA-LineOf @((NA-Seg '  Adaptador       ' 'DarkCyan'), (NA-Seg ("{0}  MAC {1}" -f $c['interfaz'], $c['mac_adaptador']) 'Gray'))))
        if ($c['perfil']) { [void]$L.Add((NA-LineOf @((NA-Seg '  Perfil          ' 'DarkCyan'), (NA-Seg ([string]$c['perfil']) 'Gray')))) }
        if ($null -ne $c['bssid_mismo_ssid']) {
            [void]$L.Add('')
            $n = [int]$c['bssid_mismo_ssid']; $m = [int]$c['aps_mismo_ssid']
            $txt = "Este SSID emite en $n BSSID (~$m AP fisico(s)): la lista de abajo marca cual es el tuyo."
            if ($n -le 1) { $txt = 'Este SSID solo se ve en 1 BSSID.' }
            [void]$L.Add((NA-LineOf @((NA-Seg $txt 'Gray'))))
            if ([int]$c['aps_cocanal'] -gt 0) { [void]$L.Add((NA-LineOf @((NA-Seg ("Atencion: {0} AP(s) de otras redes comparten tu banda y canal (posible interferencia co-canal)." -f $c['aps_cocanal']) 'Yellow')))) }
        }
    }
    if ($c -and $aps.Count -gt 0) {
        $mine = @($aps | Where-Object { $_['ssid'] -eq $c['ssid'] })
        $other = @($aps | Where-Object { $_['ssid'] -ne $c['ssid'] })
        $cpct = $c['senal_pct']
        [void]$L.Add('')
        [void]$L.Add((NA-LineOf @((NA-Seg ("MISMO SSID '{0}': todos los BSSID visibles ({1})" -f $c['ssid'], $mine.Count) 'Yellow'))))
        [void]$L.Add((NA-LineOf @((NA-Seg '    BSSID (MAC emision) AP   Banda   Can Senal                  Est.   vs tu AP' 'DarkGray'))))
        foreach ($a in ($mine | Sort-Object { -[int]$(if ($null -ne $_['senal_pct']) { $_['senal_pct'] } else { 0 }) })) {
            $isMe = ($a['conectado'] -eq '*')
            $d = ''
            if (-not $isMe -and $null -ne $a['senal_pct'] -and $null -ne $cpct) { $dd = [int]$a['senal_pct'] - [int]$cpct; if ($dd -ge 0) { $d = "+$dd%" } else { $d = "$dd%" } }
            $mk = '    '; if ($isMe) { $mk = '>>  ' }
            $rowc = 'Gray'; if ($isMe) { $rowc = 'Cyan' }
            $line = ("{0}{1,-17} {2,-4} {3,-7} {4,3} " -f $mk, ([string]$a['bssid']), [string]$a['ap'], [string]$a['banda'], [string]$a['canal'])
            $est = NA-WifiShortGen ([string]$a['estandar']) ([string]$a['banda'])
            $tail = '  {0,-6} {1}' -f $est, $d
            $tc = 'DarkGray'; if ($isMe) { $tail = '  {0,-6} <- CONECTADO' -f $est; $tc = 'Cyan' }
            $db = ''; if ($null -ne $a['senal_dbm_aprox']) { $db = "$($a['senal_dbm_aprox'])dB" }
            [void]$L.Add((NA-LineOf @((NA-Seg $line $rowc), (NA-Seg (NA-SigBar $a['senal_pct'] 8) (NA-SigColor $a['senal_pct'])), (NA-Seg (' {0,5}' -f $db) 'DarkGray'), (NA-Seg $tail $tc))))
        }
        $better = @($mine | Where-Object { $_['conectado'] -ne '*' -and $null -ne $_['senal_pct'] -and $null -ne $cpct -and ([int]$_['senal_pct'] - [int]$cpct) -ge 15 -and $_['banda'] -eq $c['banda'] })
        if ($better.Count -gt 0) {
            $b = $better | Sort-Object { -[int]$_['senal_pct'] } | Select-Object -First 1
            [void]$L.Add((NA-LineOf @((NA-Seg ("Hay un BSSID de tu mismo SSID y banda con bastante mas senal: {0} ({1}, canal {2}). Posible cliente pegado a un AP lejano." -f ([string]$b['bssid']).ToUpper(), $b['ap'], $b['canal']) 'Yellow'))))
        }
        if ($other.Count -gt 0) {
            [void]$L.Add('')
            [void]$L.Add((NA-LineOf @((NA-Seg ("OTRAS REDES VISIBLES ({0} BSSID)" -f $other.Count) 'Yellow'))))
            [void]$L.Add((NA-LineOf @((NA-Seg '    SSID                 BSSID (MAC emision) Banda   Can Senal' 'DarkGray'))))
            foreach ($a in ($other | Select-Object -First 40)) {
                $ss = [string]$a['ssid']; if ($ss.Length -gt 20) { $ss = $ss.Substring(0, 20) }
                [void]$L.Add((NA-LineOf @((NA-Seg ("    {0,-20} {1,-17} {2,-7} {3,3} " -f $ss, [string]$a['bssid'], [string]$a['banda'], [string]$a['canal']) 'Gray'), (NA-Seg (NA-SigBar $a['senal_pct'] 8) (NA-SigColor $a['senal_pct'])), (NA-Seg (' {0}%' -f $a['senal_pct']) 'DarkGray'))))
            }
            if ($other.Count -gt 40) { [void]$L.Add((NA-LineOf @((NA-Seg ("... ({0} mas)" -f ($other.Count - 40)) 'DarkGray')))) }
        }
    } elseif ($aps.Count -gt 0) {
        [void]$L.Add((NA-LineOf @((NA-Seg ("REDES VISIBLES ({0} BSSID)" -f $aps.Count) 'Yellow'))))
        foreach ($a in $aps) { [void]$L.Add((NA-LineOf @((NA-Seg ("    {0,-20} {1,-17} {2,-7} {3,3} {4}%" -f ([string]$a['ssid']), [string]$a['bssid'], [string]$a['banda'], [string]$a['canal'], $a['senal_pct']) 'Gray')))) }
    }
    $notes = @($Res['notes'] | Where-Object { $_ })
    if ($notes.Count -gt 0) { [void]$L.Add(''); foreach ($n in $notes) { [void]$L.Add((NA-LineOf @((NA-Seg ('! ' + [string]$n) 'DarkYellow')))) } }
    return ,$L.ToArray()
}

function NA-Netsh([string]$Sub) {
    NA-Emit "netsh $Sub"
    $old = [Console]::OutputEncoding
    try {
        try { [Console]::OutputEncoding = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) } catch {}
        $o = (& netsh.exe ($Sub -split ' ') 2>&1 | Out-String)
    } finally { try { [Console]::OutputEncoding = $old } catch {} }
    return $o
}

# Asks Windows to refresh the Wi-Fi scan cache (wlanapi WlanScan) so BSSID lists are not stale.
$script:NA_WlanType = $false
function NA-WifiRescan($Guids) {
    try {
        if (-not $script:NA_WlanType) {
            Add-Type -Namespace NAW -Name Wlan -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("wlanapi.dll")] public static extern uint WlanOpenHandle(uint v, System.IntPtr r, out uint neg, out System.IntPtr h);
[System.Runtime.InteropServices.DllImport("wlanapi.dll")] public static extern uint WlanScan(System.IntPtr h, ref System.Guid g, System.IntPtr ssid, System.IntPtr ie, System.IntPtr res);
[System.Runtime.InteropServices.DllImport("wlanapi.dll")] public static extern uint WlanCloseHandle(System.IntPtr h, System.IntPtr r);
'@
            $script:NA_WlanType = $true
        }
        $neg = [uint32]0; $h = [IntPtr]::Zero
        if ([NAW.Wlan]::WlanOpenHandle(2, [IntPtr]::Zero, [ref]$neg, [ref]$h) -ne 0) { return $false }
        $ok = $false
        try {
            foreach ($gs in @($Guids)) {
                $g = [Guid]::Empty
                if ([Guid]::TryParse([string]$gs, [ref]$g)) { if ([NAW.Wlan]::WlanScan($h, [ref]$g, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero) -eq 0) { $ok = $true } }
            }
        } finally { [void][NAW.Wlan]::WlanCloseHandle($h, [IntPtr]::Zero) }
        if ($ok) { Start-Sleep -Milliseconds 3500 }
        return $ok
    } catch { return $false }
}

function NA-Fn-WifiInfo {
    param([bool]$scan = $true)
    if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw 'wifi_info usa netsh y solo funciona en Windows' }
    $raw = NA-Netsh 'wlan show interfaces'
    $ifs = @(NA-ParseIfaces $raw)
    if ($ifs.Count -eq 0) {
        if ($raw -match 'ubicaci|location') { throw 'Windows exige permiso de ubicacion: Configuracion > Privacidad y seguridad > Ubicacion (activa el servicio y "Permitir que las aplicaciones de escritorio accedan").' }
        $t = $raw.Trim(); throw ('No hay adaptador Wi-Fi activo: ' + $t.Substring(0, [Math]::Min(200, $t.Length)))
    }
    $notes = New-Object System.Collections.ArrayList
    $selIf = [string]$script:NA_State.Config.Iface
    if ($selIf) {
        $m = @($ifs | Where-Object { $_['interface'] -eq $selIf })
        if ($m.Count -gt 0) { $ifs = $m } else { [void]$notes.Add("La interfaz seleccionada ($selIf) no es Wi-Fi: se muestran los adaptadores Wi-Fi.") }
    }
    $cur = $ifs | Where-Object { ((NA-Norm $_['state']) -in @('connected', 'conectado')) -and $_['ssid'] } | Select-Object -First 1
    if (-not $cur) { $cur = $ifs | Where-Object { $_['ssid'] -and $_['bssid'] } | Select-Object -First 1 }
    $connected = $null
    if ($cur) {
        $e = NA-WifiEnrich $cur $null
        $mac = ([string]$cur['adapter_mac']).ToUpper().Replace('-', ':')
        $connected = [ordered]@{ ssid = $e['ssid']; bssid_ap = $e['bssid']; banda = $e['banda']; canal = $e['canal']; frecuencia_mhz = $e['frecuencia_mhz']
            senal_pct = $e['senal_pct']; senal_dbm_aprox = $e['senal_dbm_aprox']; estandar = $cur['radio_type']; autenticacion = $cur['auth']; cifrado = $cur['cipher']
            velocidad_rx_mbps = (NA-Num $cur['rx']); velocidad_tx_mbps = (NA-Num $cur['tx']); perfil = $cur['profile']; interfaz = $cur['interface']
            mac_adaptador = $mac; fabricante_ap = $e['fabricante']; mac_virtual = $e['mac_virtual'] }
    } else {
        [void]$notes.Add('El adaptador Wi-Fi no esta conectado a ningun AP.')
        foreach ($i in $ifs) { [void]$notes.Add(("Diagnostico: interfaz '{0}' estado='{1}' ssid='{2}' bssid='{3}'" -f $i['interface'], $i['state'], $i['ssid'], $i['bssid'])) }
    }
    $aps = @()
    if ($scan) {
        $guids = @($ifs | ForEach-Object { $_['guid'] } | Where-Object { $_ })
        if ($guids.Count -gt 0) {
            NA-Emit 'WlanScan (refresca la lista de APs, ~4 s)'
            if (-not (NA-WifiRescan $guids)) { [void]$notes.Add('No se pudo forzar un nuevo escaneo Wi-Fi; la lista puede ser una cache antigua.') }
        }
        $raw2 = NA-Netsh 'wlan show networks mode=bssid'
        $parsed = @(NA-ParseNets $raw2)
        if ($parsed.Count -eq 0 -and $raw2 -match 'ubicaci|location') { [void]$notes.Add('Windows no devuelve la lista de APs sin permiso de ubicacion (Configuracion > Privacidad y seguridad > Ubicacion).') }
        $cb = $null; if ($cur) { $cb = $cur['bssid'] }
        $aps = @($parsed | ForEach-Object { NA-WifiEnrich $_ $cb })
        $best = @{}
        foreach ($a in $aps) {
            $g = $a['ap_grupo']
            if ($g) { $p = 0; if ($null -ne $a['senal_pct']) { $p = [int]$a['senal_pct'] }; if (-not $best.ContainsKey($g) -or $p -gt $best[$g]) { $best[$g] = $p } }
        }
        $groups = @($best.Keys | Sort-Object { -$best[$_] }, { $_ })
        foreach ($a in $aps) {
            if ($a['ap_grupo']) { $a['ap'] = 'AP' + ([array]::IndexOf($groups, $a['ap_grupo']) + 1) }
            $a.Remove('ap_grupo')
        }
        $aps = @($aps | Sort-Object { if ($_['ap']) { [int]($_['ap'].Substring(2)) } else { 9999 } }, { [string]$_['banda'] }, { [string]$_['ssid'] })
        if ($aps.Count -gt 0) {
            $nss = @($aps | ForEach-Object { $_['ssid'] } | Sort-Object -Unique).Count
            [void]$notes.Add("$($aps.Count) BSSID visibles de $nss SSID; ~$($groups.Count) APs fisicos probables. AP1 = el de mayor senal; agrupo BSSID por MAC base (MAC virtual: octetos 4-5 + primer digito del 6; resto: 5 primeros octetos). Es una heuristica.")
        }
    }
    if ($connected) {
        $connected['generacion'] = NA-WifiGen $cur['radio_type'] $connected['banda']
        $connected['calidad'] = NA-SigQual $connected['senal_pct']
        $connected['nivel_seguridad'] = (NA-SecLevel $cur['auth'] $cur['cipher']).Text
        $me = $aps | Where-Object { $_['conectado'] -eq '*' } | Select-Object -First 1
        if ($me) {
            $connected['ap'] = $me['ap']
            $connected['bssid_mismo_ssid'] = @($aps | Where-Object { $_['ssid'] -eq $me['ssid'] }).Count
            $connected['aps_mismo_ssid'] = @($aps | Where-Object { $_['ssid'] -eq $me['ssid'] -and $_['ap'] } | ForEach-Object { $_['ap'] } | Sort-Object -Unique).Count
            $connected['aps_cocanal'] = @($aps | Where-Object { $_['banda'] -eq $me['banda'] -and $_['canal'] -eq $me['canal'] -and $_['ap'] -and $_['ap'] -ne $me['ap'] } | ForEach-Object { $_['ap'] } | Sort-Object -Unique).Count
        }
    }
    return [ordered]@{ connected = $connected; access_points = $aps; notes = $notes.ToArray() }
}

# ============================================================================
# MODULO NA-5: DEPENDENCIAS EXTERNAS (solo software libre, via winget)
# ============================================================================
function NA-DefaultTools {
    return @(
        @{ id = 'nmap'; name = 'Nmap'; description = 'Escaner de red: descubrimiento de hosts, puertos, servicios y SO.'; check = @('nmap')
           paths = @('C:\Program Files (x86)\Nmap\nmap.exe', 'C:\Program Files\Nmap\nmap.exe'); winget = 'Insecure.Nmap'; license = 'Nmap Public Source License (libre y gratuita, codigo abierto)' },
        @{ id = 'tshark'; name = 'Wireshark (tshark)'; description = 'Captura y analisis de paquetes por linea de comandos.'; check = @('tshark')
           paths = @('C:\Program Files\Wireshark\tshark.exe'); winget = 'WiresharkFoundation.Wireshark'; license = 'GPL-2.0 (software libre)' },
        @{ id = 'iperf3'; name = 'iperf3'; description = 'Medicion de ancho de banda entre dos equipos.'; check = @('iperf3')
           paths = @(); winget = 'ar51an.iPerf3'; license = 'BSD-3-Clause (software libre)' }
    )
}

function NA-Catalog {
    $cat = [ordered]@{}
    foreach ($t in @(NA-DefaultTools)) { $cat[$t.id] = $t }
    foreach ($t in @($script:NA_State.Tools)) { if ($t -and $t['id']) { $cat[$t['id']] = $t } }
    return $cat
}

function NA-ResolveTool($ident) {
    $k = ([string]$ident).Trim()
    if (-not $k) { return $null }
    foreach ($t in (NA-Catalog).Values) {
        foreach ($n in @($t['id'], $t['winget'], $t['name'])) { if ($n -and ([string]$n -ieq $k)) { return $t } }
    }
    if ($k -match '^[A-Za-z0-9][A-Za-z0-9\-_]*(\.[A-Za-z0-9][A-Za-z0-9\-_+]*)+$') {
        return @{ id = $k; name = $k; winget = $k; check = @(); paths = @(); dynamic = $true; description = 'Paquete de winget' }
    }
    return $null
}

function NA-WingetPath { $c = Get-Command winget -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { return $c.Source }; return $null }
function NA-WingetOk { return [bool](NA-WingetPath) }

function NA-RefreshPath {
    try {
        $all = @([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';'
        $env:Path = (($all -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
    } catch {}
}

function NA-FindTool($t) {
    foreach ($n in @($t['check'])) {
        if ($n) { $c = Get-Command $n -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { return $c.Source } }
    }
    foreach ($p in @($t['paths'])) { if ($p -and (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($p)))) { return $p } }
    $links = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\WinGet\Links'
    foreach ($n in @($t['check'])) { if ($n) { $c = Join-Path $links ($n + '.exe'); if (Test-Path -LiteralPath $c) { return $c } } }
    if ($t['dynamic'] -and (NA-WingetOk)) {
        try {
            $r = NA-RunProc -File (NA-WingetPath) -ArgList @('list', '--id', $t['winget'], '--exact', '--accept-source-agreements') -TimeoutSec 60
            if ($r.ExitCode -eq 0 -and $r.StdOut -match [regex]::Escape($t['winget'])) { return '(instalado con winget)' }
        } catch {}
    }
    return $null
}

function NA-LicenseCheck($t) {
    if (-not $t['dynamic']) { $l = $t['license']; if (-not $l) { $l = 'libre' }; return @{ Ok = $true; Text = $l } }
    try {
        $r = NA-RunProc -File (NA-WingetPath) -ArgList @('show', '--id', $t['winget'], '--exact', '--source', 'winget', '--accept-source-agreements') -TimeoutSec 60
    } catch { return @{ Ok = $false; Text = "no se pudo consultar ($($_.Exception.Message))" } }
    $m = [regex]::Match($r.StdOut, '(?im)^\s*(?:License|Licencia)\s*:\s*(.+)$')
    $lic = 'desconocida'
    if ($m.Success) { $lic = $m.Groups[1].Value.Trim() }
    $oss = '\b(MIT|Apache|L?GPL|AGPL|BSD|MPL|ISC|Unlicense|Zlib|CC0|OFL|PSF|Artistic|Mozilla Public|GNU|Open[- ]Source|Public Domain)\b'
    return @{ Ok = [bool]($m.Success -and ($lic -match $oss)); Text = $lic }
}

function NA-InstallCmdLine($t) {
    return @('install', '-e', '--id', $t['winget'], '--source', 'winget', '--silent', '--accept-package-agreements', '--accept-source-agreements')
}

function NA-InstallTool($t) {
    if (-not (NA-WingetOk)) { return @{ Ok = $false; Msg = 'winget no esta disponible (instala "App Installer" desde Microsoft Store o instala la herramienta a mano).' } }
    $script:NA_Abort = $false
    NA-Emit ('winget ' + ((NA-InstallCmdLine $t) -join ' '))
    $variants = @((NA-InstallCmdLine $t),
        @('install', '--id', $t['winget'], '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements'),
        @('install', '--id', $t['winget'], '--accept-package-agreements', '--accept-source-agreements'))
    $r = $null; $vi = 0
    foreach ($v in $variants) {
        $vi++
        if ($vi -gt 1) { NA-Emit ('winget ' + ($v -join ' ')) }
        $r = NA-RunProc -File (NA-WingetPath) -ArgList $v -TimeoutSec 900
        NA-RefreshPath
        if (NA-FindTool $t) { return @{ Ok = $true; Msg = "$($t['name']) instalado." } }
        if (($r.StdOut + $r.StdErr) -notmatch 'verbose|nowarn|disable-interactivity|--proxy') { break }
    }
    $all = ($r.StdOut + "`n" + $r.StdErr).Trim()
    $lines = @($all -split "\r?\n" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*(-\w?,?--|--)\w' })
    $m = (($lines | Select-Object -First 6) -join ' | ')
    if ($m.Length -gt 500) { $m = $m.Substring(0, 500) }
    if (-not $m) { $m = 'La instalacion no termino correctamente.' }
    $m = "winget codigo $($r.ExitCode): $m"
    return @{ Ok = $false; Msg = $m }
}

function NA-MissingTools($a) {
    $out = New-Object System.Collections.ArrayList
    foreach ($i in @($a['requires'])) { if ($i) { $t = NA-ResolveTool $i; if ($t -and -not (NA-FindTool $t)) { [void]$out.Add(@{ Tool = $t; Hard = $true }) } } }
    foreach ($i in @($a['optional_requires'])) { if ($i) { $t = NA-ResolveTool $i; if ($t -and -not (NA-FindTool $t)) { [void]$out.Add(@{ Tool = $t; Hard = $false }) } } }
    return $out.ToArray()
}

function NA-OfferInstall($t, [string]$NeededBy, [bool]$Hard = $true) {
    $lic = NA-LicenseCheck $t
    $lines = @("$($t['name']) - $($t['description'])")
    if ($NeededBy) { $kind = 'opcional'; if ($Hard) { $kind = 'obligatoria' }; $lines += "La necesita: $NeededBy ($kind)" }
    $lines += "Licencia: $($lic.Text)"
    $lines += 'Origen: winget, repositorio comunitario oficial de Microsoft (solo software libre)'
    $lines += ('Comando: winget ' + ((NA-InstallCmdLine $t) -join ' '))
    NA-Panel 'FALTA UNA HERRAMIENTA' $lines 'Yellow'
    if (-not $lic.Ok) { NA-Info 'Solo instalo software libre; instalalo manualmente si lo deseas.' 'Yellow'; return $false }
    if (-not (NA-Confirm 'Instalar ahora automaticamente?' $true)) { return $false }
    NA-Info "Instalando $($t['name'])..." 'DarkGray'
    $r = NA-InstallTool $t
    $col = 'Red'; if ($r.Ok) { $col = 'Green' }
    NA-Info $r.Msg $col
    return [bool]$r.Ok
}

function NA-InstallByName([string]$Name) {
    $t = NA-ResolveTool $Name
    if (-not $t) {
        if (-not (NA-WingetOk)) { return 'winget no esta disponible; no puedo buscar ni instalar paquetes.' }
        if ($Name -match '[^\w .+-]') { return 'Nombre de paquete no valido.' }
        $r = NA-RunProc -File (NA-WingetPath) -ArgList @('search', $Name, '--source', 'winget', '--accept-source-agreements') -TimeoutSec 60
        foreach ($l in @(($r.StdOut.Trim() -split "\r?\n") | Select-Object -First 25)) { Write-Host $l }
        $id = NA-Ask 'Id exacto del paquete a instalar (Enter = cancelar): '
        if ($id) { $t = NA-ResolveTool $id }
        if (-not $t) { return 'Instalacion cancelada: no se eligio ningun paquete.' }
    }
    if (NA-FindTool $t) { NA-Info "$($t['name']) ya esta instalado." 'Green'; return "$($t['name']) ya estaba instalado." }
    if (NA-OfferInstall $t $null $true) { return "$($t['name']) instalado." }
    return "$($t['name']) NO se instalo."
}

function NA-InferRequires($spec) {
    $req = New-Object System.Collections.ArrayList
    foreach ($r in @($spec['requires'])) { if (($r -is [string]) -and (NA-ResolveTool $r)) { [void]$req.Add($r) } }
    $known = @($req | ForEach-Object { (NA-ResolveTool $_)['id'] })
    $cmd = [string]$spec['command']
    foreach ($t in (NA-Catalog).Values) {
        if ($known -contains $t['id']) { continue }
        foreach ($n in @($t['check'])) {
            if ($n -and ($cmd -match ('(?<![\w.-])' + [regex]::Escape($n) + '(?:\.exe)?(?![\w-])'))) { [void]$req.Add($t['id']); break }
        }
    }
    if ($req.Count -gt 0) { $spec['requires'] = $req.ToArray() } else { $spec.Remove('requires') }
    return $spec
}

# ============================================================================
# MODULO NA-6: REGISTRO DE ACCIONES (defaults en codigo + Custom/Overrides/Deleted en el estado)
# ============================================================================
$script:NA_NameRe = '^[a-z][a-z0-9_]{2,40}$'
$script:NA_Reserved = @('unknown_action', 'list_models', 'switch_model', 'install_tool', 'select_interface')
$script:NA_Forbidden = '[;&|`<>$\r\n"''(){}%^]'
$script:NA_TargetParams = @('target', 'targets', 'network', 'host', 'ip', 'cidr', 'range')

function NA-Prop([string]$Type, [string]$Desc) { return [ordered]@{ type = $Type; description = $Desc } }
function NA-Schema($props, [string[]]$req = @()) {
    if ($null -eq $props) { $props = [ordered]@{} }
    return [ordered]@{ type = 'object'; properties = $props; required = @($req) }
}

function NA-DefaultActions {
    $net = NA-Prop 'string' 'Red en CIDR, p.ej. 192.168.1.0/24. Omitir para la red local detectada.'
    $l = New-Object System.Collections.ArrayList
    [void]$l.Add([ordered]@{ name = 'local_networks'; type = 'builtin'; function = 'NA-Fn-LocalNetworks'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Muestra las interfaces de red activas del equipo con su IP, mascara y red CIDR (red local).' })
    [void]$l.Add([ordered]@{ name = 'public_ip'; type = 'builtin'; function = 'NA-Fn-PublicIp'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Obtiene la IP o IPs publicas (IPv4 e IPv6) con las que sales a Internet.' })
    [void]$l.Add([ordered]@{ name = 'ping_sweep'; type = 'builtin'; function = 'NA-Fn-PingSweep'; risk = 'safe'; guard_targets = $true
        parameters = (NA-Schema ([ordered]@{ network = $net; timeout_ms = (NA-Prop 'integer' 'Timeout por host en ms (defecto 800)') }))
        description = 'Hace ping a todos los hosts de una red o rango CIDR (por defecto toda la red local) y lista los que responden con latencia, MAC y nombre.' })
    [void]$l.Add([ordered]@{ name = 'discover_network'; type = 'builtin'; function = 'NA-Fn-DiscoverNetwork'; risk = 'safe'; guard_targets = $true
        optional_requires = @('nmap'); parameters = (NA-Schema ([ordered]@{ network = $net }))
        description = 'Descubre los dispositivos activos de la red (IP, MAC, fabricante, nombre de host) usando nmap -sn, o ping+ARP si no hay nmap.' })
    [void]$l.Add([ordered]@{ name = 'scan_network_detailed'; type = 'builtin'; function = 'NA-Fn-ScanNetworkDetailed'; risk = 'confirm'; guard_targets = $true
        requires = @('nmap')
        parameters = (NA-Schema ([ordered]@{ network = $net; top_ports = (NA-Prop 'integer' 'Numero de puertos mas comunes a escanear (defecto 100)'); os_detection = (NA-Prop 'boolean' 'Detectar sistema operativo (requiere administrador). Defecto true.') }))
        description = 'Escaneo completo con nmap de todos los dispositivos de la red: puertos abiertos, servicios y versiones, sistema operativo, MAC y fabricante. Tarda varios minutos.' })
    [void]$l.Add([ordered]@{ name = 'port_scan'; type = 'builtin'; function = 'NA-Fn-PortScan'; risk = 'confirm'; guard_targets = $true
        optional_requires = @('nmap')
        parameters = (NA-Schema ([ordered]@{ target = (NA-Prop 'string' 'IP o nombre del host a escanear'); ports = (NA-Prop 'string' 'Puertos, p.ej. 1-1024 o 22,80,443 (defecto 1-1024)') }) @('target'))
        description = 'Escanea los puertos de un host concreto e identifica servicios y versiones (nmap si esta instalado).' })
    [void]$l.Add([ordered]@{ name = 'arp_table'; type = 'builtin'; function = 'NA-Fn-ArpTable'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Muestra la tabla ARP del equipo (IP y MAC de los vecinos recientes).' })
    [void]$l.Add([ordered]@{ name = 'wifi_info'; type = 'builtin'; function = 'NA-Fn-WifiInfo'; risk = 'safe'
        parameters = (NA-Schema ([ordered]@{ scan = (NA-Prop 'boolean' 'Incluir la lista de APs visibles (defecto true)') }))
        description = 'Wi-Fi: a que AP estas conectado (SSID, BSSID/MAC del AP, banda, canal, frecuencia, senal, estandar, seguridad, velocidades) y lista todos los APs/BSSID visibles para distinguir varios emitiendo a la vez. Solo Windows.' })
    [void]$l.Add([ordered]@{ name = 'list_interfaces'; type = 'builtin'; function = 'NA-Fn-ListInterfaces'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Lista las interfaces de red activas (nombre, tipo Wi-Fi/Ethernet, IP) y cual esta seleccionada para las pruebas.' })
    [void]$l.Add([ordered]@{ name = 'check_tools'; type = 'builtin'; function = 'NA-Fn-CheckTools'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Comprueba que herramientas estan disponibles (nmap, PowerShell, permisos de administrador).' })
    [void]$l.Add([ordered]@{ name = 'traceroute'; type = 'command'; shell = 'cmd'; command = 'tracert -d -h 20 {host}'; risk = 'safe'; timeout = 180
        parameters = (NA-Schema ([ordered]@{ host = (NA-Prop 'string' 'IP o nombre de host destino') }) @('host'))
        description = 'Traza la ruta de red hasta un host (tracert).' })
    [void]$l.Add([ordered]@{ name = 'dns_lookup'; type = 'command'; shell = 'powershell'; risk = 'safe'
        command = 'Resolve-DnsName -Name {name} | Format-Table -AutoSize | Out-String -Width 200'
        parameters = (NA-Schema ([ordered]@{ name = (NA-Prop 'string' 'Nombre de dominio a resolver') }) @('name'))
        description = 'Resuelve un nombre DNS (registros A/AAAA por defecto).' })
    [void]$l.Add([ordered]@{ name = 'ipconfig_all'; type = 'command'; shell = 'cmd'; command = 'ipconfig /all'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Muestra la configuracion IP completa del equipo (adaptadores, gateway, DNS, DHCP).' })
    [void]$l.Add([ordered]@{ name = 'listening_ports'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-NetTCPConnection -State Listen | Sort-Object LocalPort | Select-Object LocalAddress,LocalPort,OwningProcess,@{n=''Process'';e={(Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName}} | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Lista los puertos TCP en escucha en este equipo con el proceso propietario.' })
    [void]$l.Add([ordered]@{ name = 'test_port'; type = 'command'; shell = 'powershell'; risk = 'safe'
        command = 'Test-NetConnection -ComputerName {host} -Port {port} -WarningAction SilentlyContinue | Format-List ComputerName,RemoteAddress,RemotePort,TcpTestSucceeded | Out-String -Width 200'
        parameters = (NA-Schema ([ordered]@{ host = (NA-Prop 'string' 'IP o nombre del host'); port = (NA-Prop 'integer' 'Puerto TCP') }) @('host', 'port'))
        description = 'Comprueba si un puerto TCP concreto esta abierto en un host (Test-NetConnection).' })
    $h = NA-Prop 'string' 'IP o nombre de host'
    [void]$l.Add([ordered]@{ name = 'ping_host'; type = 'command'; shell = 'cmd'; command = 'ping -n 4 {host}'; risk = 'safe'; timeout = 60
        parameters = (NA-Schema ([ordered]@{ host = $h }) @('host'))
        description = 'Hace ping (4 paquetes) a un host y muestra perdida y latencia.' })
    [void]$l.Add([ordered]@{ name = 'path_mtu'; type = 'command'; shell = 'powershell'; risk = 'safe'; timeout = 90
        command = '$m=0; foreach($s in 1472,1452,1400,1372,1300,1200,1000,576){ $r=& ping.exe -n 1 -f -l $s {host} 2>&1 | Out-String; if($r -match "TTL="){ $m=$s+28; break } }; if($m){ "MTU de ruta aprox: $m (payload $($m-28))" } else { "No se pudo determinar (host no responde o bloquea ICMP)" }'
        parameters = (NA-Schema ([ordered]@{ host = $h }) @('host'))
        description = 'Estima el MTU de la ruta hacia un host con ping sin fragmentar.' })
    [void]$l.Add([ordered]@{ name = 'active_connections'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-NetTCPConnection -State Established | Sort-Object RemoteAddress | Select-Object LocalAddress,LocalPort,RemoteAddress,RemotePort,@{n=''Process'';e={(Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName}} | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Lista las conexiones TCP establecidas del equipo con el proceso que las abre.' })
    [void]$l.Add([ordered]@{ name = 'routing_table'; type = 'command'; shell = 'cmd'; command = 'route print -4'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Muestra la tabla de rutas IPv4 (gateway por defecto, rutas estaticas).' })
    [void]$l.Add([ordered]@{ name = 'gateway_check'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null); timeout = 60
        command = 'Get-NetRoute -DestinationPrefix 0.0.0.0/0 | Sort-Object RouteMetric | ForEach-Object { $g=$_.NextHop; $p=Test-Connection -ComputerName $g -Count 2 -ErrorAction SilentlyContinue; [pscustomobject]@{Interface=(Get-NetAdapter -InterfaceIndex $_.ifIndex -ErrorAction SilentlyContinue).Name;Gateway=$g;Metric=$_.RouteMetric;Responde=[bool]$p;'' ms''=if($p){[int](($p|Measure-Object ResponseTime -Average).Average)}else{''-''}} } | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Comprueba los gateways por defecto: interfaz, metrica y si responden a ping.' })
    [void]$l.Add([ordered]@{ name = 'dns_servers'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object { $_.ServerAddresses } | Select-Object InterfaceAlias,@{n=''DNS'';e={$_.ServerAddresses -join '', ''}} | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Muestra los servidores DNS configurados en cada interfaz.' })
    [void]$l.Add([ordered]@{ name = 'dns_lookup_server'; type = 'command'; shell = 'powershell'; risk = 'safe'
        command = 'Resolve-DnsName -Name {name} -Server {server} | Format-Table -AutoSize | Out-String -Width 200'
        parameters = (NA-Schema ([ordered]@{ name = (NA-Prop 'string' 'Dominio a resolver'); server = (NA-Prop 'string' 'IP del servidor DNS a usar, p.ej. 1.1.1.1') }) @('name', 'server'))
        description = 'Resuelve un dominio contra un servidor DNS concreto (para comparar resoluciones).' })
    [void]$l.Add([ordered]@{ name = 'reverse_dns'; type = 'command'; shell = 'powershell'; risk = 'safe'
        command = 'Resolve-DnsName -Name {ip} -Type PTR | Format-Table -AutoSize | Out-String -Width 200'
        parameters = (NA-Schema ([ordered]@{ ip = (NA-Prop 'string' 'Direccion IP') }) @('ip'))
        description = 'Resolucion DNS inversa (PTR) de una IP.' })
    [void]$l.Add([ordered]@{ name = 'http_check'; type = 'command'; shell = 'powershell'; risk = 'safe'; timeout = 40
        command = '$sw=[Diagnostics.Stopwatch]::StartNew(); try { $r=Invoke-WebRequest -Uri {url} -Method Head -UseBasicParsing -TimeoutSec 20; "Estado: $($r.StatusCode) $($r.StatusDescription)  Tiempo: $($sw.ElapsedMilliseconds) ms"; "Servidor: $($r.Headers[''Server''])" } catch { "Error: $($_.Exception.Message)  Tiempo: $($sw.ElapsedMilliseconds) ms" }'
        parameters = (NA-Schema ([ordered]@{ url = (NA-Prop 'string' 'URL completa, p.ej. https://example.com') }) @('url'))
        description = 'Comprueba si una URL web responde (codigo HTTP, tiempo, servidor).' })
    [void]$l.Add([ordered]@{ name = 'internet_check'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null); timeout = 60
        command = 'foreach($x in @(@(''1.1.1.1'',443),@(''8.8.8.8'',53))){ $c=New-Object Net.Sockets.TcpClient; $ok=$false; try { $a=$c.BeginConnect($x[0],$x[1],$null,$null); $ok=$a.AsyncWaitHandle.WaitOne(2500) -and $c.Connected } catch {}; $c.Close(); ($x[0].PadRight(10) + ''TCP/'' + $x[1] + '': '' + $(if($ok){''OK''}else{''FALLA''})) }; try { $d=Resolve-DnsName example.com -Type A -ErrorAction Stop | Where-Object IPAddress | Select-Object -First 1; ''DNS       example.com -> '' + $d.IPAddress + '': OK'' } catch { ''DNS       FALLA: '' + $_.Exception.Message }'
        description = 'Diagnostico rapido de Internet: conectividad TCP a IPs publicas y resolucion DNS.' })
    [void]$l.Add([ordered]@{ name = 'adapters_status'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-NetAdapter | Select-Object Name,Status,LinkSpeed,MacAddress,InterfaceDescription | Format-Table -AutoSize | Out-String -Width 220'
        description = 'Lista todos los adaptadores de red: estado, velocidad de enlace y MAC.' })
    [void]$l.Add([ordered]@{ name = 'adapter_traffic'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-NetAdapterStatistics | Select-Object Name,@{n=''RX_MB'';e={[math]::Round($_.ReceivedBytes/1MB,1)}},@{n=''TX_MB'';e={[math]::Round($_.SentBytes/1MB,1)}},ReceivedUnicastPackets,SentUnicastPackets | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Trafico acumulado (MB y paquetes recibidos/enviados) por adaptador.' })
    [void]$l.Add([ordered]@{ name = 'firewall_status'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-NetFirewallProfile | Select-Object Name,Enabled,DefaultInboundAction,DefaultOutboundAction | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Estado del Firewall de Windows por perfil (dominio, privado, publico).' })
    [void]$l.Add([ordered]@{ name = 'wifi_profiles'; type = 'command'; shell = 'cmd'; command = 'netsh wlan show profiles'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Lista las redes Wi-Fi guardadas en este equipo.' })
    [void]$l.Add([ordered]@{ name = 'smb_shares'; type = 'command'; shell = 'powershell'; risk = 'safe'; parameters = (NA-Schema $null)
        command = 'Get-SmbShare | Select-Object Name,Path,Description | Format-Table -AutoSize | Out-String -Width 200'
        description = 'Lista los recursos compartidos SMB de este equipo.' })
    [void]$l.Add([ordered]@{ name = 'wake_on_lan'; type = 'command'; shell = 'powershell'; risk = 'confirm'
        command = '$mac=("{mac}" -replace "[-:]","");$b=[byte[]](,0xFF*6)+([byte[]]($mac -split "(?<=\G..)(?=.)" | ForEach-Object {[Convert]::ToByte($_,16)})*16);$u=New-Object Net.Sockets.UdpClient;$u.EnableBroadcast=$true;[void]$u.Send($b,$b.Length,"255.255.255.255",9);$u.Close();"Paquete magic enviado a {mac}"'
        parameters = (NA-Schema ([ordered]@{ mac = (NA-Prop 'string' 'MAC del equipo, p.ej. AA-BB-CC-DD-EE-FF') }) @('mac'))
        description = 'Envia un paquete Wake-on-LAN (magic packet) a una MAC.' })
    [void]$l.Add([ordered]@{ name = 'flush_dns'; type = 'command'; shell = 'cmd'; command = 'ipconfig /flushdns'; risk = 'confirm'; parameters = (NA-Schema $null)
        description = 'Vacia la cache DNS local.' })
    [void]$l.Add([ordered]@{ name = 'list_files'; type = 'builtin'; function = 'NA-Fn-ListFiles'; risk = 'safe'; parameters = (NA-Schema $null)
        description = 'Lista los archivos de referencia que el usuario cargo (listados, inventarios, excel, csv, txt...) con sus hojas y columnas.' })
    [void]$l.Add([ordered]@{ name = 'read_file'; type = 'builtin'; function = 'NA-Fn-ReadFile'; risk = 'safe'
        parameters = (NA-Schema ([ordered]@{ file = (NA-Prop 'string' 'Nombre (o parte) del archivo'); sheet = (NA-Prop 'string' 'Hoja (opcional)'); start = (NA-Prop 'integer' 'Primera fila a leer (defecto 1)'); count = (NA-Prop 'integer' 'Numero de filas (defecto 20, max 60)') }) @('file'))
        description = 'Lee filas de un archivo de referencia cargado (columnas y valores) para entender su estructura o ver su contenido.' })
    [void]$l.Add([ordered]@{ name = 'search_files'; type = 'builtin'; function = 'NA-Fn-SearchFiles'; risk = 'safe'
        parameters = (NA-Schema ([ordered]@{ query = (NA-Prop 'string' 'Palabras, nombre, IP, SSID o MAC a buscar (las MAC se comparan sin importar el formato)'); file = (NA-Prop 'string' 'Limitar a un archivo (opcional)'); max_rows = (NA-Prop 'integer' 'Maximo de filas (defecto 15)') }) @('query'))
        description = 'Busca texto, IP, nombre o MAC en los archivos de referencia cargados y devuelve las filas completas con todas sus columnas.' })
    [void]$l.Add([ordered]@{ name = 'lookup_connected_ap'; type = 'builtin'; function = 'NA-Fn-LookupConnectedAp'; risk = 'safe'
        parameters = (NA-Schema ([ordered]@{ scan = (NA-Prop 'boolean' 'Hacer un escaneo Wi-Fi nuevo (defecto true)') }))
        description = 'Averigua a que AP Wi-Fi esta conectado el equipo (escanea) y lo busca en el listado/archivo de APs que cargo el usuario cruzando por MAC/BSSID; devuelve la fila del listado con nombre, ubicacion, IP, etc. Usala para "a que AP de mi listado estoy conectado".' })
    [void]$l.Add([ordered]@{ name = 'meraki_find_ap'; type = 'builtin'; function = 'NA-Fn-MerakiFindAp'; risk = 'safe'
        parameters = (NA-Schema ([ordered]@{ scan = (NA-Prop 'boolean' 'Hacer un escaneo Wi-Fi nuevo (defecto true)') }))
        description = 'Identifica el AP Wi-Fi al que esta conectado el equipo consultando la API de Meraki Dashboard por BSSID: devuelve nombre, serial y red del AP en Meraki. Requiere API key (el usuario la da con /meraki).' })
    return $l.ToArray()
}

function NA-ClonePlain($o) { return (NA-ToHash (ConvertTo-Json -InputObject $o -Depth 20 -Compress | ConvertFrom-Json)) }

function NA-LoadActions {
    $acts = [ordered]@{}
    foreach ($d in (NA-DefaultActions)) {
        if (@($script:NA_State.Deleted) -contains $d.name) { continue }
        $a = $d
        $ov = $script:NA_State.Overrides
        if ($ov -and $ov.Contains($d.name) -and $ov[$d.name].Contains('risk')) { $a['risk'] = $ov[$d.name]['risk'] }
        $acts[$d.name] = $a
    }
    foreach ($c in @($script:NA_State.Custom)) {
        if (-not $c) { continue }
        try { $acts[$c['name']] = NA-ValidateAction $c } catch { Write-Host "[NetAgent] accion ignorada ($($c['name'])): $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    $script:NA_Actions = $acts
}

function NA-Placeholders([string]$cmd) {
    return @([regex]::Matches($cmd, '\{(\w+)\}') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
}

function NA-EnsureParams($a) {
    if (-not $a['parameters']) { $a['parameters'] = NA-Schema $null }
    $p = $a['parameters']
    if (-not $p['properties']) { $p['properties'] = [ordered]@{} }
    if ($null -eq $p['required']) { $p['required'] = @() }
    $p['required'] = @($p['required'])
    foreach ($ph in (NA-Placeholders ([string]$a['command']))) {
        if (-not $p['properties'].Contains($ph)) { $p['properties'][$ph] = NA-Prop 'string' $ph }
    }
    return $a
}

function NA-ValidateAction($a) {
    if (-not $a['name']) { throw "Falta 'name'" }
    if ($null -eq $a['description']) { $a['description'] = '' }
    if (([string]$a['name']) -cnotmatch $script:NA_NameRe -or $script:NA_Reserved -contains $a['name']) { throw 'Nombre invalido (minusculas, numeros y _; 3-41 caracteres)' }
    if ($a['type'] -eq 'builtin') {
        if (-not (Get-Command ([string]$a['function']) -ErrorAction SilentlyContinue)) { throw "Funcion nativa desconocida: $($a['function'])" }
    } elseif ($a['type'] -eq 'command') {
        if (-not $a['command']) { throw "Falta 'command'" }
        if (-not $a['shell']) { $a['shell'] = 'powershell' }
        if ($a['shell'] -notin @('powershell', 'cmd')) { throw "'shell' debe ser powershell o cmd" }
    } else { throw "'type' debe ser 'builtin' o 'command'" }
    foreach ($key in 'requires', 'optional_requires') {
        if ($a.Contains($key)) { foreach ($x in @($a[$key])) { if (-not (($x -is [string]) -and (NA-ResolveTool $x))) { throw "'$key' debe contener herramientas validas (id del catalogo o id de winget)" } } }
    }
    $a = NA-EnsureParams $a
    foreach ($ph in (NA-Placeholders ([string]$a['command']))) { if (-not $a['parameters']['properties'].Contains($ph)) { throw "El comando usa {$ph} pero no esta en parameters" } }
    if (-not $a['risk']) { $a['risk'] = 'confirm' }
    if (-not $a['timeout']) { $a['timeout'] = 120 }
    return $a
}

function NA-Coerce([string]$type, $v) {
    switch ($type) {
        'integer' { return [int][double]$v }
        'number' { return [double]$v }
        'boolean' { if ($v -is [bool]) { return $v }; return ([string]$v).Trim().ToLower() -in @('1', 'true', 'si', 'yes') }
        default { return [string]$v }
    }
}

function NA-CleanArgs($a, $argsIn) {
    $props = $a['parameters']['properties']
    $clean = [ordered]@{}
    if ($argsIn) {
        foreach ($k in $argsIn.Keys) {
            if (-not $props.Contains($k)) { continue }
            $v = $argsIn[$k]
            if ($null -eq $v -or "$v" -eq '') { continue }
            $t = 'string'; if ($props[$k]['type']) { $t = $props[$k]['type'] }
            $clean[$k] = NA-Coerce $t $v
        }
    }
    $missing = @(@($a['parameters']['required']) | Where-Object { $_ -and -not $clean.Contains($_) })
    if ($missing.Count -gt 0) { throw ('Faltan parametros: ' + ($missing -join ', ')) }
    return $clean
}

function NA-RenderCommand($a, $clean) {
    $props = $a['parameters']['properties']
    $vals = @{}
    foreach ($k in $props.Keys) {
        $v = ''
        if ($clean -and $clean.Contains($k)) { $v = [string]$clean[$k] } elseif ($props[$k]['default']) { $v = [string]$props[$k]['default'] }
        $v = $v.Trim()
        if ($v -match $script:NA_Forbidden) { throw "Valor no permitido en '$k' (caracteres especiales de shell): $v" }
        $vals[$k] = $v
    }
    $ev = [System.Text.RegularExpressions.MatchEvaluator]({ param($m) if ($vals.ContainsKey($m.Groups[1].Value)) { $vals[$m.Groups[1].Value] } else { $m.Value } }.GetNewClosure())
    return [regex]::Replace([string]$a['command'], '\{(\w+)\}', $ev)
}

function NA-Preview($a, $argsIn) {
    try {
        $clean = NA-CleanArgs $a $argsIn
        if ($a['type'] -eq 'builtin') { return ($a['function'] + ' ' + (ConvertTo-Json -InputObject $clean -Compress)) }
        return "[$($a['shell'])] " + (NA-RenderCommand $a $clean)
    } catch { return "(no se puede previsualizar: $($_.Exception.Message))" }
}

function NA-NeedsConfirm($a, $argsIn) {
    if ($a['risk'] -ne 'safe') { return $true }
    if ($a['guard_targets'] -and $argsIn) {
        foreach ($k in $argsIn.Keys) {
            if ($script:NA_TargetParams -contains $k -and $argsIn[$k] -and -not (NA-IsPrivateTarget ([string]$argsIn[$k]))) { return $true }
        }
    }
    return $false
}

function NA-ExecAction($a, $argsIn) {
    $script:NA_Abort = $false
    $clean = NA-CleanArgs $a $argsIn
    if ($a['type'] -eq 'builtin') {
        NA-Emit ("funcion nativa: $($a['function']) " + (ConvertTo-Json -InputObject $clean -Compress))
        $splat = @{}
        foreach ($k in $clean.Keys) { $splat[$k] = $clean[$k] }
        return (& $a['function'] @splat)
    }
    $to = 120; if ($a['timeout'] -and [int]$a['timeout'] -gt 0) { $to = [int]$a['timeout'] }
    return (NA-RunShell (NA-RenderCommand $a $clean) $a['shell'] $to)
}


function NA-AddAction($a) {
    $a = NA-ValidateAction $a
    $script:NA_State.Deleted = @($script:NA_State.Deleted | Where-Object { $_ -ne $a['name'] })
    $script:NA_State.Custom = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -ne $a['name'] }) + @($a)
    $script:NA_Actions[$a['name']] = $a
    NA-SaveState
}

function NA-RemoveAction([string]$n) {
    if (-not $script:NA_Actions.Contains($n)) { throw "No existe la accion '$n'" }
    $script:NA_Actions.Remove($n)
    $script:NA_State.Custom = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -ne $n })
    if (NA-IsDefaultName $n) { $script:NA_State.Deleted = @($script:NA_State.Deleted) + @($n) }
    NA-SaveState
}

function NA-SetRisk([string]$n, [string]$lvl) {
    $a = $script:NA_Actions[$n]
    $a['risk'] = $lvl
    if (NA-IsDefaultName $n) {
        if (-not $script:NA_State.Overrides) { $script:NA_State.Overrides = [ordered]@{} }
        $script:NA_State.Overrides[$n] = [ordered]@{ risk = $lvl }
    } else {
        foreach ($c in @($script:NA_State.Custom)) { if ($c -and $c['name'] -eq $n) { $c['risk'] = $lvl } }
    }
    NA-SaveState
}

$script:NA_Titles = @{
    'local_networks' = 'Local networks (IP and mask)'
    'public_ip' = 'Public IP'
    'ping_sweep' = 'Ping sweep of a network'
    'discover_network' = 'Discover devices on the network'
    'scan_network_detailed' = 'Detailed network scan (nmap)'
    'port_scan' = 'Scan the ports of a host'
    'arp_table' = 'ARP table'
    'wifi_info' = 'Wi-Fi: connected AP, BSSID and signal'
    'list_interfaces' = 'Network interfaces'
    'check_tools' = 'Check network tools (nmap, tshark...)'
    'traceroute' = 'Trace the route to a host'
    'dns_lookup' = 'Resolve a name (DNS)'
    'ipconfig_all' = 'Full IP configuration'
    'listening_ports' = 'Ports listening on this PC'
    'test_port' = 'Test a TCP port'
    'ping_host' = 'Ping a host'
    'path_mtu' = 'Path MTU to a host'
    'active_connections' = 'Active connections'
    'routing_table' = 'Routing table'
    'gateway_check' = 'Check the default gateway'
    'dns_servers' = 'DNS servers in use'
    'dns_lookup_server' = 'Resolve a name using a given DNS server'
    'reverse_dns' = 'Reverse DNS (IP to name)'
    'http_check' = 'Check a web address (HTTP)'
    'internet_check' = 'Is there Internet?'
    'adapters_status' = 'Network adapters status'
    'adapter_traffic' = 'Adapter traffic'
    'firewall_status' = 'Windows Firewall status'
    'wifi_profiles' = 'Saved Wi-Fi profiles'
    'smb_shares' = 'Shared folders (SMB)'
    'wake_on_lan' = 'Wake a PC (Wake on LAN)'
    'flush_dns' = 'Flush the DNS cache'
    'list_files' = 'List the files of a folder'
    'read_file' = 'Read a text file'
    'search_files' = 'Search text in files'
    'lookup_connected_ap' = 'Find the connected AP in my list'
    'meraki_find_ap' = 'Find an AP in Meraki'
}

$script:NA_DefNames = $null
function NA-IsDefaultName([string]$n) {
    if ($null -eq $script:NA_DefNames) { $script:NA_DefNames = @(NA-DefaultActions | ForEach-Object { [string]$_.name }) }
    return ($script:NA_DefNames -contains $n)
}
function NA-TitleOf($a) {
    if ($a['title']) { return [string]$a['title'] }
    $n = [string]$a['name']
    if ($script:NA_Titles.ContainsKey($n)) { return [string]$script:NA_Titles[$n] }
    $h = $n -replace '_', ' '
    return ($h.Substring(0, 1).ToUpper() + $h.Substring(1))
}
# Description for humans and for the AI; without one it is derived from what the action does.
function NA-DescOf($a) {
    if ($a['description']) { return [string]$a['description'] }
    if ($a['command']) { $c = ([string]$a['command']) -replace '\s+', ' '; if ($c.Length -gt 220) { $c = $c.Substring(0, 220) + '...' }; return "Runs ($($a['shell'])): $c" }
    if ($a['function']) { return "Runs the built-in function $($a['function'])." }
    return [string]$a['name']
}
function NA-KindOf([string]$n) {
    $cu = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -eq $n }).Count -gt 0
    $df = NA-IsDefaultName $n
    if ($cu -and $df) { return 'modified' }
    if ($cu) { return 'custom' }
    return 'default'
}
function NA-GroupRank([string]$g) { $i = [array]::IndexOf(@($script:NA_Groups.Keys), $g); if ($i -lt 0) { return 99 }; return $i }
# Actions ordered by group, then title.
function NA-SortedActions {
    return @($script:NA_Actions.Values | Sort-Object @{ Expression = { NA-GroupRank (NA-GroupOf $_['name']) } }, @{ Expression = { (NA-TitleOf $_).ToLowerInvariant() } })
}
function NA-ParamsToText($a) {
    $props = $a['parameters']['properties']; $req = @($a['parameters']['required'])
    $l = @(); if ($props) { foreach ($k in @($props.Keys)) { $p = $props[$k]; $ty = [string]$p['type']; if (-not $ty) { $ty = 'string' }; $rq = $(if ($req -contains $k) { 'required' } else { 'optional' }); $l += ("{0} | {1} | {2} | {3}" -f $k, $ty, $rq, [string]$p['description']) } }
    return ($l -join "`n")
}
function NA-ParamsFromText([string]$Txt, $Existing = $null) {
    $props = [ordered]@{}; $req = @()
    foreach ($ln in @(([string]$Txt) -split "`r?`n")) {
        if (-not $ln.Trim()) { continue }
        $f = @($ln -split '\|', 4 | ForEach-Object { $_.Trim() })
        if ($f[0] -cnotmatch '^[a-z][a-z0-9_]{0,30}$') { throw "Parameter name not valid: '$($f[0])' (lowercase, digits and _)." }
        $ty = $(if ($f.Count -gt 1 -and $f[1] -in @('string', 'integer', 'number', 'boolean')) { $f[1] } else { 'string' })
        $p = [ordered]@{}
        if ($Existing -and $Existing.Contains($f[0])) { foreach ($k in @($Existing[$f[0]].Keys)) { $p[$k] = $Existing[$f[0]][$k] } }
        $p['type'] = $ty
        $p['description'] = $(if ($f.Count -gt 3) { ConvertTo-SafeText $f[3] 200 } else { '' })
        $props[$f[0]] = $p
        if ($f.Count -gt 2 -and $f[2] -match '^(?i:required|req|yes|true|1|\*)$') { $req += $f[0] }
    }
    return @{ props = $props; req = $req }
}
# Creates or modifies an action. Editing a built-in one stores a modified copy under the same name (Reset restores it).
function NA-ActionSave($Spec, [string]$Orig = '') {
    $base = $null; if ($Orig -and $script:NA_Actions.Contains($Orig)) { $base = $script:NA_Actions[$Orig] }
    $a = [ordered]@{}
    if ($base) { foreach ($k in @($base.Keys)) { $a[$k] = $base[$k] } } else { $a['type'] = 'command' }
    $name = ([string]$Spec['name']).Trim()
    if (-not $name) { $name = $Orig }
    if ($Orig -and (NA-IsDefaultName $Orig) -and $name -ne $Orig) { throw 'A built-in action keeps its name: duplicate it to use another one.' }
    if ($name -ne $Orig -and $script:NA_Actions.Contains($name)) { throw "An action called '$name' already exists." }
    $a['name'] = $name
    $ti = ConvertTo-SafeText ([string]$Spec['title']) 80
    if ($ti) { $a['title'] = $ti } else { $a.Remove('title') }
    $a['description'] = ConvertTo-SafeText ([string]$Spec['description']) 400
    $rk = [string]$Spec['risk']; if ($rk -in @('safe', 'confirm')) { $a['risk'] = $rk }
    if ($a['type'] -eq 'command') {
        $sh = [string]$Spec['shell']; if ($sh -in @('powershell', 'cmd')) { $a['shell'] = $sh } elseif (-not $a['shell']) { $a['shell'] = 'powershell' }
        $cm = [regex]::Replace([string]$Spec['command'], '[\x00-\x08\x0B\x0C\x0E-\x1F]', '').Trim()
        if ($cm.Length -gt 4000) { throw 'The command is too long (4000 characters max).' }
        $a['command'] = $cm
        $to = 0; if ([int]::TryParse([string]$Spec['timeout'], [ref]$to) -and $to -ge 5 -and $to -le 3600) { $a['timeout'] = $to }
    }
    if ($null -ne $Spec['params']) {
        $ex = $(if ($base -and $base['parameters']) { $base['parameters']['properties'] } else { $null })
        $pp = NA-ParamsFromText ([string]$Spec['params']) $ex
        $a['parameters'] = NA-Schema $pp.props $pp.req
    }
    if ($a['type'] -eq 'command') { $a = NA-EnsureParams $a }
    if ($Orig -and $Orig -ne $name) { $script:NA_State.Custom = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -ne $Orig }); if ($script:NA_Actions.Contains($Orig)) { $script:NA_Actions.Remove($Orig) } }
    NA-AddAction $a
    return $name
}
function NA-ActionDuplicate([string]$Name, [string]$NewName) {
    if (-not $script:NA_Actions.Contains($Name)) { throw "No existe la accion '$Name'" }
    if ($script:NA_Actions.Contains($NewName)) { throw "An action called '$NewName' already exists." }
    $c = NA-ClonePlain $script:NA_Actions[$Name]
    $c['name'] = $NewName
    $c['title'] = (NA-TitleOf $script:NA_Actions[$Name]) + ' (copy)'
    if (-not $c['description']) { $c['description'] = NA-DescOf $script:NA_Actions[$Name] }
    NA-AddAction $c
}
# Drops the modified copy of a built-in action (back to the original) / brings back deleted built-ins.
function NA-ActionReset([string]$Name) {
    if (-not (NA-IsDefaultName $Name)) { throw "'$Name' is not a built-in action." }
    $script:NA_State.Custom = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -ne $Name })
    $script:NA_State.Deleted = @(@($script:NA_State.Deleted) | Where-Object { $_ -ne $Name })
    NA-SaveState; NA-LoadActions
}
function NA-RestoreDeleted {
    $script:NA_State.Deleted = @()
    NA-SaveState; NA-LoadActions
}

function NA-ToolsSchema {
    $t = New-Object System.Collections.ArrayList
    foreach ($a in $script:NA_Actions.Values) {
        [void]$t.Add([ordered]@{ type = 'function'; function = [ordered]@{ name = $a['name']; description = (NA-DescOf $a); parameters = $a['parameters'] } })
    }
    return $t.ToArray()
}

# ============================================================================
# MODULO NA-7: CLIENTE OLLAMA (/api/chat con tools nativas + fallback JSON)
# ============================================================================
$script:NA_Http = $null
$script:NA_NativeTools = $true
$script:NA_Meta = $null

function NA-Http {
    if ($null -eq $script:NA_Http) {
        try { Add-Type -AssemblyName System.Net.Http } catch {}
        $h = New-Object System.Net.Http.HttpClient
        $h.Timeout = [TimeSpan]::FromSeconds(900)
        $script:NA_Http = $h
    }
    return $script:NA_Http
}

function NA-WaitTask($task) {
    $t0 = [datetime]::UtcNow
    try {
        while (-not $task.Wait(150)) { Show-BusyTick 'Waiting for the AI model' $t0; if (NA-CheckCancel) { throw 'Cancelado por el usuario' } }
    } catch { Clear-BusyLine; throw $_.Exception.GetBaseException() }
    Clear-BusyLine
    if ($task.IsFaulted) { throw $task.Exception.GetBaseException() }
}

function NA-OllamaUrl { return ([string]$script:NA_State.Config.Url).TrimEnd('/') }

function NA-OllamaModels {
    $c = NA-Http
    try {
        $t = $c.GetAsync((NA-OllamaUrl) + '/api/tags')
        NA-WaitTask $t
        $resp = $t.Result
        $b = $resp.Content.ReadAsByteArrayAsync(); NA-WaitTask $b
        if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode)" }
        $o = NA-ToHash ([Text.Encoding]::UTF8.GetString($b.Result) | ConvertFrom-Json)
        return @(@($o['models']) | Where-Object { $_ } | ForEach-Object { [string]$_['name'] })
    } catch { throw "Sin conexion con Ollama ($(NA-OllamaUrl)): $($_.Exception.Message)" }
}

function NA-OllamaPost($payload) {
    $json = ConvertTo-Json -InputObject $payload -Depth 20 -Compress
    $c = NA-Http
    $body = New-Object System.Net.Http.StringContent($json, (New-Object System.Text.UTF8Encoding($false)), 'application/json')
    try {
        $t = $c.PostAsync((NA-OllamaUrl) + '/api/chat', $body); NA-WaitTask $t
        $resp = $t.Result
        $b = $resp.Content.ReadAsByteArrayAsync(); NA-WaitTask $b
    } catch {
        if ($_.Exception.Message -like 'Cancelado*') { throw }
        throw "Sin conexion con Ollama ($(NA-OllamaUrl)): $($_.Exception.Message)"
    }
    $txt = [Text.Encoding]::UTF8.GetString($b.Result)
    if (-not $resp.IsSuccessStatusCode) { $m = $txt; if ($m.Length -gt 300) { $m = $m.Substring(0, 300) }; throw "HTTP $([int]$resp.StatusCode): $m" }
    $o = NA-ToHash ($txt | ConvertFrom-Json)
    if ($o['message']) { return $o['message'] }
    return [ordered]@{ role = 'assistant'; content = '' }
}

function NA-Chat($messages, $tools = $null, [bool]$JsonMode = $false) {
    $payload = [ordered]@{ model = $script:NA_State.Config.Model; messages = @($messages); stream = $false; options = [ordered]@{ temperature = 0.2 } }
    if ($JsonMode) { $payload['format'] = 'json' }
    if ($tools -and $script:NA_NativeTools) {
        try { $p2 = [ordered]@{}; foreach ($k in $payload.Keys) { $p2[$k] = $payload[$k] }; $p2['tools'] = @($tools); return (NA-OllamaPost $p2) }
        catch { if ($_.Exception.Message -notlike '*does not support tools*') { throw }; $script:NA_NativeTools = $false }
    }
    if ($tools) { return (NA-ChatPromptTools $messages $tools) }
    return (NA-OllamaPost $payload)
}

function NA-ChatPromptTools($messages, $tools) {
    $spec = (@($tools) | ForEach-Object { "- $($_.function.name): $($_.function.description) | parametros: " + (ConvertTo-Json -InputObject $_.function.parameters.properties -Depth 10 -Compress) }) -join "`n"
    $instr = "`n`nHERRAMIENTAS DISPONIBLES:`n" + $spec + "`n`nResponde SIEMPRE con un unico JSON. Para usar una herramienta: {`"tool`":`"nombre`",`"args`":{...}}. Para responder al usuario: {`"answer`":`"texto`"}. Una herramienta por turno."
    $msgs = New-Object System.Collections.ArrayList
    foreach ($m in $messages) {
        if ($m.role -eq 'system') { [void]$msgs.Add([ordered]@{ role = 'system'; content = $m.content + $instr }) }
        elseif ($m.role -eq 'tool') { [void]$msgs.Add([ordered]@{ role = 'user'; content = "[Resultado de $($m.tool_name)]`n$($m.content)" }) }
        elseif ($m.role -eq 'assistant' -and $m.tool_calls) {
            $fn = @($m.tool_calls)[0].function
            [void]$msgs.Add([ordered]@{ role = 'assistant'; content = (ConvertTo-Json -InputObject ([ordered]@{ tool = $fn.name; args = $fn.arguments }) -Depth 10 -Compress) })
        } else { [void]$msgs.Add([ordered]@{ role = $m.role; content = [string]$m.content }) }
    }
    $msg = NA-OllamaPost ([ordered]@{ model = $script:NA_State.Config.Model; messages = $msgs.ToArray(); stream = $false; format = 'json'; options = [ordered]@{ temperature = 0.2 } })
    $raw = [string]$msg['content']
    $data = $null
    try { $data = NA-ToHash ($raw | ConvertFrom-Json) } catch { return [ordered]@{ role = 'assistant'; content = $raw } }
    if ($data -is [System.Collections.IDictionary]) {
        if ($data['tool']) {
            $ar = $data['args']; if (-not $ar) { $ar = [ordered]@{} }
            return [ordered]@{ role = 'assistant'; content = ''; tool_calls = @([ordered]@{ function = [ordered]@{ name = [string]$data['tool']; arguments = $ar } }) }
        }
        if ($data['answer']) { return [ordered]@{ role = 'assistant'; content = [string]$data['answer'] } }
    }
    return [ordered]@{ role = 'assistant'; content = $raw }
}

function NA-ChatJson([string]$System, [string]$User) {
    $m = NA-Chat @([ordered]@{ role = 'system'; content = $System }, [ordered]@{ role = 'user'; content = $User }) $null $true
    return (NA-ToHash ([string]$m['content'] | ConvertFrom-Json))
}
# ============================================================================
# MODULO NA-10: ARCHIVOS DE REFERENCIA (txt, csv, tsv, xlsx, docx, json, log...)
#   El usuario carga listados (inventario de APs, equipos, IPs...) y el agente los
#   consulta con herramientas: list_files / read_file / search_files / lookup_connected_ap.
#   Se leen en el momento (cache por fecha) para que los cambios del archivo se vean.
# ============================================================================
$script:NA_FileCache = @{}
$script:NA_ActiveFiles = $null   # null = todos; si no, solo estos (el ultimo archivo cargado)
$script:NA_MaxRows = 200000
$script:NA_MacRx = '(?i)(?<![0-9a-f])(?:[0-9a-f]{2}(?:[:\-][0-9a-f]{2}){5}|[0-9a-f]{4}(?:\.[0-9a-f]{4}){2}|[0-9a-f]{12})(?![0-9a-f])'

function NA-ReadText([string]$p) {
    $b = [IO.File]::ReadAllBytes($p)
    if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return [Text.Encoding]::Unicode.GetString($b, 2, $b.Length - 2) }
    if ($b.Length -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { return [Text.Encoding]::BigEndianUnicode.GetString($b, 2, $b.Length - 2) }
    $s = 0; if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $s = 3 }
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($b, $s, $b.Length - $s) }
    catch { return [Text.Encoding]::GetEncoding(28591).GetString($b) }
}

function NA-SplitCsvLine([string]$line, [string]$d) {
    if ($line.IndexOf('"') -lt 0) { return ,($line.Split($d[0])) }
    $f = New-Object System.Collections.ArrayList
    $sb = New-Object System.Text.StringBuilder
    $q = $false
    for ($i = 0; $i -lt $line.Length; $i++) {
        $c = $line[$i]
        if ($q) {
            if ($c -eq '"') { if ($i + 1 -lt $line.Length -and $line[$i + 1] -eq '"') { [void]$sb.Append('"'); $i++ } else { $q = $false } }
            else { [void]$sb.Append($c) }
        } elseif ($c -eq '"') { $q = $true }
        elseif ($c -eq $d[0]) { [void]$f.Add($sb.ToString()); [void]$sb.Clear() }
        else { [void]$sb.Append($c) }
    }
    [void]$f.Add($sb.ToString())
    return ,$f.ToArray()
}

function NA-DetectDelim([string[]]$lines) {
    $best = $null; $bestN = 0
    $sample = @($lines | Where-Object { $_.Trim() } | Select-Object -First 20)
    if ($sample.Count -lt 2) { return $null }
    foreach ($d in @(';', "`t", ',', '|')) {
        $counts = @{}
        foreach ($l in $sample) { $n = ($l.Length - $l.Replace($d, '').Length); if ($counts.ContainsKey($n)) { $counts[$n]++ } else { $counts[$n] = 1 } }
        foreach ($k in $counts.Keys) {
            if ($k -ge 1 -and ($counts[$k] / $sample.Count) -ge 0.7 -and $k -gt $bestN) { $best = $d; $bestN = $k }
        }
    }
    return $best
}

function NA-NewSheet([string]$name, $rowsAll) {
    # rowsAll: lista de string[]; la primera fila con >=2 celdas no vacias (o la primera) es la cabecera
    $rows = @($rowsAll)
    $hi = 0
    for ($i = 0; $i -lt [Math]::Min(15, $rows.Count); $i++) {
        $ne = @($rows[$i] | Where-Object { "$_".Trim() }).Count
        if ($ne -ge 2) { $hi = $i; break }
    }
    $hdr = @(); $data = New-Object System.Collections.ArrayList
    if ($rows.Count -gt 0) {
        $seen = @{}
        $raw = @($rows[$hi])
        for ($c = 0; $c -lt $raw.Count; $c++) {
            $h = "$($raw[$c])".Trim(); if (-not $h) { $h = 'col' + ($c + 1) }
            if ($seen.ContainsKey($h)) { $seen[$h]++; $h = $h + '_' + $seen[$h] } else { $seen[$h] = 1 }
            $hdr += $h
        }
        for ($i = $hi + 1; $i -lt $rows.Count; $i++) {
            if (@($rows[$i] | Where-Object { "$_".Trim() }).Count -gt 0) { [void]$data.Add($rows[$i]) }
        }
    }
    return [ordered]@{ name = $name; headers = $hdr; rows = $data }
}

function NA-TextSheet([string]$text, [string]$name = 'datos') {
    $lines = @($text -split "\r?\n")
    $d = NA-DetectDelim $lines
    if ($d) {
        $all = New-Object System.Collections.ArrayList
        foreach ($l in $lines) { if ($l.Trim()) { [void]$all.Add((NA-SplitCsvLine $l $d)) } if ($all.Count -ge $script:NA_MaxRows) { break } }
        return (NA-NewSheet $name $all)
    }
    return (NA-TextSheetLines $text $name)
}

function NA-ColIndex([string]$ref) {
    $n = 0
    foreach ($ch in $ref.ToCharArray()) { if ($ch -ge 'A' -and $ch -le 'Z') { $n = $n * 26 + ([int]$ch - 64) } elseif ($ch -ge 'a' -and $ch -le 'z') { $n = $n * 26 + ([int]$ch - 96) } else { break } }
    return ($n - 1)
}

function NA-ZipText($zip, [string]$entry) {
    $e = $zip.GetEntry($entry)
    if (-not $e) { return $null }
    $sr = New-Object IO.StreamReader($e.Open(), [Text.Encoding]::UTF8)
    try { return $sr.ReadToEnd() } finally { $sr.Close() }
}

function NA-ReadXlsx([string]$p) {
    try { Add-Type -AssemblyName System.IO.Compression } catch {}
    $fs = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Read)
    try {
        $dec = { param($s) [Net.WebUtility]::HtmlDecode($s) }
        $shared = @()
        $sx = NA-ZipText $zip 'xl/sharedStrings.xml'
        if ($sx) {
            $sl = New-Object System.Collections.ArrayList
            foreach ($m in [regex]::Matches($sx, '(?s)<si\b[^>]*?(?:/>|>(.*?)</si>)')) {
                $t = ''
                $inner = $m.Groups[1].Value -replace '(?s)<rPh\b.*?</rPh>', ''
                foreach ($tm in [regex]::Matches($inner, '(?s)<t\b[^>]*>(.*?)</t>')) { $t += $tm.Groups[1].Value }
                [void]$sl.Add((& $dec $t))
            }
            $shared = $sl.ToArray()
        }
        $wb = NA-ZipText $zip 'xl/workbook.xml'
        $rels = NA-ZipText $zip 'xl/_rels/workbook.xml.rels'
        if (-not $wb) { throw 'No es un .xlsx valido (falta xl/workbook.xml)' }
        $relMap = @{}
        if ($rels) { foreach ($m in [regex]::Matches($rels, '<Relationship\b[^>]*>')) { $id = [regex]::Match($m.Value, '\bId="([^"]*)"').Groups[1].Value; $tg = [regex]::Match($m.Value, '\bTarget="([^"]*)"').Groups[1].Value; if ($id) { $relMap[$id] = $tg } } }
        $sheets = New-Object System.Collections.ArrayList
        $idx = 0
        foreach ($m in [regex]::Matches($wb, '<sheet\b[^>]*>')) {
            $idx++
            $nm = & $dec ([regex]::Match($m.Value, '\bname="([^"]*)"').Groups[1].Value)
            $rid = [regex]::Match($m.Value, '\br:id="([^"]*)"').Groups[1].Value
            $tg = $relMap[$rid]; if (-not $tg) { $tg = "worksheets/sheet$idx.xml" }
            if ($tg.StartsWith('/')) { $path = $tg.TrimStart('/') } else { $path = 'xl/' + $tg }
            $e = $zip.GetEntry($path)
            if (-not $e) { continue }
            $rd = [Xml.XmlReader]::Create($e.Open())
            $rowsAll = New-Object System.Collections.ArrayList
            try {
                $ok = $rd.Read()
                while ($ok) {
                    if ($rd.NodeType -eq [Xml.XmlNodeType]::Element -and $rd.LocalName -eq 'row') {
                        $rx = $rd.ReadOuterXml()
                        $vals = @{}; $max = -1
                        foreach ($cm in [regex]::Matches($rx, '(?s)<c\b([^>]*?)(?:/>|>(.*?)</c>)')) {
                            $at = $cm.Groups[1].Value; $in = $cm.Groups[2].Value
                            $ref = [regex]::Match($at, '\br="([A-Za-z]+)\d*"').Groups[1].Value
                            if (-not $ref) { continue }
                            $ci = NA-ColIndex $ref
                            $ty = [regex]::Match($at, '\bt="([^"]*)"').Groups[1].Value
                            $v = ''
                            if ($ty -eq 'inlineStr') { foreach ($tm in [regex]::Matches($in, '(?s)<t\b[^>]*>(.*?)</t>')) { $v += $tm.Groups[1].Value }; $v = & $dec $v }
                            else {
                                $vm = [regex]::Match($in, '(?s)<v>(.*?)</v>')
                                if ($vm.Success) {
                                    $raw = $vm.Groups[1].Value
                                    if ($ty -eq 's') { $k = [int]$raw; if ($k -lt $shared.Count) { $v = $shared[$k] } }
                                    elseif ($ty -eq 'b') { if ($raw -eq '1') { $v = 'TRUE' } else { $v = 'FALSE' } }
                                    else { $v = & $dec $raw }
                                }
                            }
                            $vals[$ci] = $v
                            if ($ci -gt $max) { $max = $ci }
                        }
                        if ($max -ge 0) {
                            $arr = New-Object string[] ($max + 1)
                            for ($i = 0; $i -le $max; $i++) { if ($vals.ContainsKey($i)) { $arr[$i] = [string]$vals[$i] } else { $arr[$i] = '' } }
                            [void]$rowsAll.Add($arr)
                            if ($rowsAll.Count -ge $script:NA_MaxRows) { break }
                        }
                        $ok = -not $rd.EOF
                        continue
                    }
                    $ok = $rd.Read()
                }
            } finally { $rd.Close() }
            [void]$sheets.Add((NA-NewSheet $nm $rowsAll))
        }
        return $sheets.ToArray()
    } finally { $zip.Dispose(); $fs.Dispose() }
}

function NA-ReadDocx([string]$p) {
    try { Add-Type -AssemblyName System.IO.Compression } catch {}
    $fs = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Read)
    try {
        $x = NA-ZipText $zip 'word/document.xml'
        if (-not $x) { throw 'No es un .docx valido' }
        $x = $x -replace '</w:tc>', "`t" -replace '</w:tr>', "`n" -replace '</w:p>', "`n" -replace '<w:tab/>', "`t" -replace '<w:br/>', "`n"
        $x = [regex]::Replace($x, '<[^>]+>', '')
        return [Net.WebUtility]::HtmlDecode($x)
    } finally { $zip.Dispose(); $fs.Dispose() }
}

function NA-LoadFile([string]$path) {
    $full = (Resolve-Path -LiteralPath $path -ErrorAction Stop).ProviderPath
    $fi = Get-Item -LiteralPath $full
    $key = "$($fi.LastWriteTimeUtc.Ticks)/$($fi.Length)"
    $c = $script:NA_FileCache[$full]
    if ($c -and $c.key -eq $key) { return $c.data }
    $ext = $fi.Extension.ToLower()
    $sheets = @()
    switch ($ext) {
        { $_ -in '.xlsx', '.xlsm' } { $sheets = @(NA-ReadXlsx $full) }
        '.xls' { throw 'Formato .xls antiguo no soportado: guardalo como .xlsx o .csv.' }
        '.docx' { $sheets = @(NA-TextSheet (NA-ReadDocx $full) 'documento') }
        { $_ -in '.pdf', '.zip', '.exe', '.dll', '.png', '.jpg', '.jpeg', '.gif', '.doc', '.pptx' } { throw "Formato $ext no soportado (usa txt, csv, tsv, xlsx, docx, json, log...)." }
        default {
            $t = NA-ReadText $full
            if ($t.IndexOf([char]0) -ge 0) { throw 'Parece un archivo binario; no se puede leer como texto.' }
            if ($ext -eq '.json') { try { $t = ConvertTo-Json -InputObject ($t | ConvertFrom-Json) -Depth 20 } catch {} ; $sheets = @(NA-TextSheetLines $t 'json') }
            else { $sheets = @(NA-TextSheet $t 'datos') }
        }
    }
    $data = [ordered]@{ path = $full; name = $fi.Name; sheets = $sheets }
    $script:NA_FileCache[$full] = @{ key = $key; data = $data }
    return $data
}

function NA-TextSheetLines([string]$text, [string]$name) {
    $rows = New-Object System.Collections.ArrayList
    foreach ($l in ($text -split "\r?\n")) { if ($l.Trim()) { [void]$rows.Add(@($l.TrimEnd())) } if ($rows.Count -ge $script:NA_MaxRows) { break } }
    return [ordered]@{ name = $name; headers = @('texto'); rows = $rows }
}

function NA-FilesLoaded([switch]$All) {
    $out = New-Object System.Collections.ArrayList
    $act = @($script:NA_ActiveFiles | Where-Object { $_ })
    foreach ($p in @($script:NA_State.Files)) {
        if (-not $p) { continue }
        if (-not $All -and $act.Count -gt 0 -and $act -notcontains $p) { continue }
        try { [void]$out.Add((NA-LoadFile ([string]$p))) } catch { NA-Info "Archivo no disponible: $p ($($_.Exception.Message))" 'Yellow' }
    }
    return ,$out.ToArray()
}

function NA-ColKinds($sheet) {
    $out = New-Object System.Collections.ArrayList
    $n = [Math]::Min(200, $sheet.rows.Count)
    for ($i = 0; $i -lt $sheet.headers.Count; $i++) {
        $h = NA-Norm $sheet.headers[$i]
        $vals = New-Object System.Collections.ArrayList
        for ($r = 0; $r -lt $n; $r++) { $row = $sheet.rows[$r]; if ($i -lt $row.Count -and "$($row[$i])".Trim()) { [void]$vals.Add("$($row[$i])".Trim()) } }
        $kind = 'otro'
        if ($vals.Count -gt 0) {
            $mc = 0; $ic = 0
            foreach ($v in $vals) { if ((NA-MacsIn $v).Count -gt 0) { $mc++ } elseif ($v -match '^\d{1,3}(\.\d{1,3}){3}$') { $ic++ } }
            if ($mc / $vals.Count -ge 0.5) { $kind = 'MAC' } elseif ($ic / $vals.Count -ge 0.5) { $kind = 'IP' }
        }
        if ($kind -eq 'otro') {
            if ($h -match 'serial|serie|^sn$') { $kind = 'serie' }
            elseif ($h -match 'mac|bssid') { $kind = 'mac_sin_datos' }
            elseif ($h -match '(^|[ _.-])ip([ _.-]|$)|lan|direccion ip|ip address') { $kind = 'ip_sin_datos' }
            elseif ($h -match 'ubicaci|location|sala|planta|floor|site|edific|building|zona|address|direcci|lugar') { $kind = 'ubicacion' }
            elseif ($h -match 'model') { $kind = 'modelo' }
            elseif ($h -match 'status|estado') { $kind = 'estado' }
            elseif ($h -match 'tag|etiqueta') { $kind = 'etiquetas' }
            elseif ($h -match 'note|nota|coment|descrip') { $kind = 'notas' }
            elseif ($h -match 'fecha|date|created|updated|alta') { $kind = 'fecha' }
            elseif ($h -match 'name|nombre|hostname|device|equipo|^ap$') { $kind = 'nombre' }
        }
        [void]$out.Add(@{ name = $sheet.headers[$i]; kind = $kind; filled = $vals.Count })
    }
    return ,$out.ToArray()
}

function NA-ColKindsText($sheet, [int]$Max = 30) {
    $ck = NA-ColKinds $sheet
    return ((@($ck) | Select-Object -First $Max | ForEach-Object { "$($_.name)=$($_.kind)" }) -join ', ')
}

function NA-FileUse([string]$q) {
    $files = @($script:NA_State.Files | Where-Object { $_ })
    if (-not $q -or $q -match '^(?i)tod[oa]s?$') { $script:NA_ActiveFiles = $null; NA-Info 'Se consultan TODOS los archivos cargados.' 'Green'; return }
    $t = $null
    if ($q -match '^\d+$' -and [int]$q -ge 1 -and [int]$q -le $files.Count) { $t = $files[[int]$q - 1] }
    else { $t = $files | Where-Object { (NA-Norm (Split-Path $_ -Leaf)).Contains((NA-Norm $q)) } | Select-Object -First 1 }
    if (-not $t) { throw 'No encuentro ese archivo (/archivos).' }
    $script:NA_ActiveFiles = @($t)
    NA-Info "Archivo activo: $(Split-Path $t -Leaf)" 'Green'
}

function NA-RowDict($sheet, $row) {
    $d = [ordered]@{}
    for ($i = 0; $i -lt $row.Count; $i++) {
        $v = "$($row[$i])".Trim()
        if ($v -eq '') { continue }
        $k = if ($i -lt $sheet.headers.Count) { $sheet.headers[$i] } else { 'col' + ($i + 1) }
        $d[$k] = $v
    }
    return $d
}

function NA-FilePick($files, [string]$q) {
    if (-not $q) { return @($files) }
    $n = NA-Norm $q
    $m = @($files | Where-Object { (NA-Norm $_.name) -eq $n })
    if ($m.Count -eq 0) { $m = @($files | Where-Object { (NA-Norm $_.name).Contains($n) }) }
    return $m
}

function NA-FileAdd([string]$raw) {
    $p = $raw.Trim().Trim('"').Trim("'")
    $p = [Environment]::ExpandEnvironmentVariables($p)
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "No existe el archivo: $p" }
    $d = NA-LoadFile $p
    $files = @($script:NA_State.Files | Where-Object { $_ })
    if ($files -notcontains $d.path) { $script:NA_State.Files = $files + @($d.path); NA-SaveState }
    $rows = @($d.sheets | ForEach-Object { [ordered]@{ hoja = $_.name; filas = $_.rows.Count; columna_tipo = (NA-ColKindsText $_ 14) } })
    $script:NA_ActiveFiles = @($d.path)
    try { $script:NA_History.Clear() } catch {}
    NA-Panel "ARCHIVO CARGADO Y ACTIVO: $($d.name)" (@("Ruta: $($d.path)") + (NA-ColTable $rows @()) + @('Las consultas usan solo este archivo (/usar todos para usar todos; conversacion anterior reiniciada).')) 'Green'
    return $d
}

function NA-FileRemove([string]$q) {
    $files = @($script:NA_State.Files | Where-Object { $_ })
    $t = $null
    if ($q -match '^\d+$' -and [int]$q -ge 1 -and [int]$q -le $files.Count) { $t = $files[[int]$q - 1] }
    else { $t = $files | Where-Object { (NA-Norm (Split-Path $_ -Leaf)).Contains((NA-Norm $q)) } | Select-Object -First 1 }
    if (-not $t) { throw "No encuentro ese archivo en la lista (/archivos)." }
    $script:NA_State.Files = @($files | Where-Object { $_ -ne $t })
    NA-SaveState
    NA-Info "Quitado: $t" 'Green'
}

function NA-FilesShow {
    $files = @($script:NA_State.Files | Where-Object { $_ })
    if ($files.Count -eq 0) { NA-Info 'No hay archivos cargados. Usa /archivo <ruta> (o pega la ruta del archivo).' 'Yellow'; return }
    $rows = @(); $i = 0
    $act = @($script:NA_ActiveFiles | Where-Object { $_ })
    foreach ($p in $files) {
        $i++
        try { $d = NA-LoadFile $p; foreach ($s in $d.sheets) { $mk = ''; if ($act.Count -eq 0 -or $act -contains $p) { $mk = '*' }; $rows += [ordered]@{ activo = $mk; n = $i; archivo = $d.name; hoja = $s.name; filas = $s.rows.Count; columnas = (NA-ColKindsText $s 10) } } }
        catch { $rows += [ordered]@{ activo = ''; n = $i; archivo = (Split-Path $p -Leaf); hoja = ''; filas = ''; columnas = "ERROR: $($_.Exception.Message)" } }
    }
    NA-Panel 'ARCHIVOS DE REFERENCIA (* = activo en las consultas)' (NA-ColTable $rows @()) 'Cyan'
}

function NA-FilesContext {
    $files = NA-FilesLoaded
    if ($files.Count -eq 0) { return '' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("`nARCHIVO(S) DE REFERENCIA ACTIVO(S) (el usuario los cargo; ignora archivos o resultados de turnos anteriores que no sean estos). Tipos de columna detectados: MAC/IP = sirven para identificar un AP o equipo por red; el resto son datos a devolver:")
    foreach ($d in $files) {
        foreach ($s in $d.sheets) {
            [void]$sb.AppendLine(("- {0} | hoja '{1}' | {2} filas | columnas: {3}" -f $d.name, $s.name, $s.rows.Count, (NA-ColKindsText $s 25)))
            foreach ($r in @($s.rows | Select-Object -First 2)) { $j = (ConvertTo-Json -InputObject (NA-RowDict $s $r) -Compress); if ($j.Length -gt 300) { $j = $j.Substring(0, 300) + '...' }; [void]$sb.AppendLine("    ej: $j") }
        }
        if ($sb.Length -gt 3500) { break }
    }
    return $sb.ToString()
}

# ---- MAC helpers -----------------------------------------------------------
function NA-MacKey([string]$m) { return (($m -replace '[^0-9A-Fa-f]', '').ToLower()) }

function NA-MacsIn([string]$text) {
    $o = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($text, $script:NA_MacRx)) { $k = NA-MacKey $m.Value; if ($k.Length -eq 12 -and $o -notcontains $k) { [void]$o.Add($k) } }
    return ,$o.ToArray()
}

function NA-MacBytes([string]$k) { return @(0..5 | ForEach-Object { [Convert]::ToInt32($k.Substring($_ * 2, 2), 16) }) }

# devuelve @{ level = 3|2|1|0 ; delta = n }  3=exacta 2=mismo bloque 1=parcial
function NA-MacRel([string]$a, [string]$b) {
    if ($a -eq $b) { return @{ level = 3; delta = 0 } }
    $x = NA-MacBytes $a; $y = NA-MacBytes $b
    $d = [Math]::Abs($x[5] - $y[5])
    if ($x[1] -eq $y[1] -and $x[2] -eq $y[2] -and $x[3] -eq $y[3] -and $x[4] -eq $y[4] -and $d -le 63) { return @{ level = 2; delta = $d } }
    $d2 = [Math]::Abs(($x[4] * 256 + $x[5]) - ($y[4] * 256 + $y[5]))
    if (($x[0] -band 0xFC) -eq ($y[0] -band 0xFC) -and $x[1] -eq $y[1] -and $x[2] -eq $y[2] -and $x[3] -eq $y[3] -and $d2 -le 255) { return @{ level = 2; delta = $d2 } }
    if ($x[3] -eq $y[3] -and $x[4] -eq $y[4] -and (($x[5] -shr 4) -eq ($y[5] -shr 4))) { return @{ level = 1; delta = $d } }
    return @{ level = 0; delta = $d }
}

function NA-Origin($d, $s, [int]$n) { return "$($d.name) > $($s.name), fila $n" }

function NA-AddData($dst, $src) {
    foreach ($k in $src.Keys) {
        $kk = $k; $i = 2
        while ($dst.Contains($kk)) { $kk = $k + '_' + $i; $i++ }
        $dst[$kk] = $src[$k]
    }
}

# ---- Acciones --------------------------------------------------------------
function NA-Fn-ListFiles {
    $files = @(NA-FilesLoaded)
    if ($files.Count -eq 0) { return [ordered]@{ archivos = @(); notes = @('No hay archivos cargados. El usuario debe usar /archivo <ruta> o pegar la ruta del archivo.') } }
    $rows = @()
    foreach ($d in $files) { foreach ($s in $d.sheets) { $rows += [ordered]@{ archivo = $d.name; hoja = $s.name; filas = $s.rows.Count; columnas = ($s.headers -join ', ') } } }
    return [ordered]@{ archivos = $rows }
}

function NA-Fn-ReadFile {
    param([string]$file, [string]$sheet, [int]$start = 1, [int]$count = 20)
    $files = @(NA-FilesLoaded)
    $m = @(NA-FilePick $files $file)
    if ($m.Count -eq 0) { throw "Archivo no encontrado. Cargados: $((@($files | ForEach-Object { $_.name })) -join ', ')" }
    $d = $m[0]
    $s = $d.sheets | Select-Object -First 1
    if ($sheet) { $s2 = @($d.sheets | Where-Object { (NA-Norm $_.name).Contains((NA-Norm $sheet)) }); if ($s2.Count -gt 0) { $s = $s2[0] } }
    if (-not $s) { throw 'El archivo no tiene hojas/datos.' }
    if ($start -lt 1) { $start = 1 }
    if ($count -lt 1) { $count = 20 }; if ($count -gt 60) { $count = 60 }
    $res = [ordered]@{ archivo = $d.name; hoja = $s.name; columnas = ($s.headers -join ', '); filas_totales = $s.rows.Count; desde = $start }
    $n = 0
    for ($i = $start - 1; $i -lt $s.rows.Count -and $n -lt $count; $i++, $n++) {
        $e = [ordered]@{ fila = ($i + 1) }; NA-AddData $e (NA-RowDict $s $s.rows[$i]); $res["f$($i + 1)"] = $e
    }
    return $res
}

function NA-Fn-SearchFiles {
    param([string]$query, [string]$file, [int]$max_rows = 15)
    if (-not $query) { throw 'Falta query' }
    if ($max_rows -lt 1) { $max_rows = 15 }; if ($max_rows -gt 40) { $max_rows = 40 }
    $files = @(NA-FilePick (NA-FilesLoaded) $file)
    if ($files.Count -eq 0) { throw 'No hay archivos cargados (o el nombre no coincide). Usa list_files.' }
    $toks = @(($query -split '\s+') | Where-Object { $_ })
    $tk = @($toks | ForEach-Object { $t = [ordered]@{ txt = (NA-Norm $_); mac = $null }; $mk = NA-MacsIn $_; if ($mk.Count -eq 1) { $t.mac = $mk[0] }; $t })
    $hits = New-Object System.Collections.ArrayList
    foreach ($d in $files) {
        foreach ($s in $d.sheets) {
            for ($i = 0; $i -lt $s.rows.Count; $i++) {
                $row = $s.rows[$i]
                $txt = NA-Norm ($row -join ' | ')
                $macs = $null
                $score = 0
                foreach ($t in $tk) {
                    $ok = $txt.Contains($t.txt)
                    if (-not $ok -and $t.mac) { if ($null -eq $macs) { $macs = NA-MacsIn ($row -join ' ') }; $ok = ($macs -contains $t.mac) }
                    if ($ok) { $score++ }
                }
                if ($score -gt 0) { [void]$hits.Add(@{ score = $score; d = $d; s = $s; i = $i }) }
            }
        }
    }
    $all = @($hits | Where-Object { $_.score -eq $tk.Count })
    $mode = 'todas las palabras'
    if ($all.Count -eq 0 -and $tk.Count -gt 1) { $all = @($hits | Sort-Object { -$_.score }); $mode = 'alguna palabra (ordenado por coincidencias)' }
    $res = [ordered]@{ consulta = $query; criterio = $mode; total_coincidencias = $all.Count }
    $n = 0
    foreach ($h in ($all | Select-Object -First $max_rows)) {
        $n++
        $e = [ordered]@{ origen = (NA-Origin $h.d $h.s ($h.i + 1)) }
        NA-AddData $e (NA-RowDict $h.s $h.s.rows[$h.i])
        $res["coincidencia_$n"] = $e
    }
    if ($all.Count -eq 0) { $res['notes'] = @('Sin coincidencias. Prueba con otras palabras, parte de la MAC o una IP.') }
    elseif ($all.Count -gt $max_rows) { $res['notes'] = @("Mostrando $max_rows de $($all.Count). Afina la busqueda.") }
    return $res
}

$script:NA_MerakiKey = $null
$script:NA_MerakiBase = 'https://api.meraki.com/api/v1'

function NA-MerakiKey {
    if ($script:NA_MerakiKey) { return $script:NA_MerakiKey }
    $e = $env:MERAKI_DASHBOARD_API_KEY
    if (-not $e) { try { $e = [Environment]::GetEnvironmentVariable('MERAKI_DASHBOARD_API_KEY', 'User') } catch {} }
    return $e
}

function NA-MerakiSetKey([string]$arg) {
    if ($arg -match '^[A-Za-z0-9]{20,}$') { $script:NA_MerakiKey = $arg; NA-Info 'API key de Meraki recibida (solo en memoria esta sesion).' 'Green'; return }
    if ($arg -match '^(?i)(borrar|olvidar|clear|off)$') { $script:NA_MerakiKey = $null; NA-Info 'API key de Meraki olvidada (la variable de entorno, si existe, sigue vigente).' 'Green'; return }
    NA-CtrlC $false
    try {
        $sec = Read-Host 'API key de Meraki Dashboard (solo en memoria; no se guarda ni se muestra)' -AsSecureString
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $k = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    } finally { NA-CtrlC $true }
    if ($k -and $k.Trim()) { $script:NA_MerakiKey = $k.Trim(); NA-Info 'API key guardada solo para esta sesion. Ya se usa para identificar APs por BSSID.' 'Green' }
    else { NA-Info 'Sin cambios.' 'Yellow' }
}

function NA-MerakiGet([string]$path) {
    $key = NA-MerakiKey
    if (-not $key) { throw 'No hay API key de Meraki (usa /meraki o define MERAKI_DASHBOARD_API_KEY).' }
    $h = @{ 'X-Cisco-Meraki-API-Key' = [string]$key; 'Accept' = 'application/json' }
    for ($t = 0; $t -lt 4; $t++) {
        try { return (Invoke-RestMethod -Uri ($script:NA_MerakiBase + $path) -Headers $h -Method Get -TimeoutSec 60 -UserAgent 'ITToolBox-NetAgent') }
        catch {
            $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($code -eq 429) { Start-Sleep -Seconds 2; continue }
            if ($code -in 401, 403) { throw "Meraki rechazo la API key (HTTP $code): invalida o sin permisos." }
            throw
        }
    }
    throw 'Meraki: demasiadas peticiones (HTTP 429), reintenta en unos segundos.'
}

function NA-MerakiQuery($bssids) {
    $orgs = @(NA-MerakiGet '/organizations')
    $q = '?hideDisabled=false&perPage=100&' + ((@($bssids) | ForEach-Object { 'bssids[]=' + [Uri]::EscapeDataString((([string]$_ -replace '(..)(?=.)', '$1:').ToLower())) }) -join '&')
    $found = New-Object System.Collections.ArrayList
    foreach ($o in $orgs) {
        try { $r = NA-MerakiGet ("/organizations/$($o.id)/wireless/ssids/statuses/byDevice" + $q) } catch { NA-Info "Meraki org $($o.name): $($_.Exception.Message)" 'Yellow'; continue }
        foreach ($it in @($r.items)) {
            if (-not $it) { continue }
            $bs = @(@($it.basicServiceSets) | Where-Object { $_ -and ($bssids -contains (NA-MacKey ([string]$_.bssid))) } | ForEach-Object { "$($_.bssid) ($($_.ssid.name), $($_.radio.band) GHz, canal $($_.radio.channel))" })
            [void]$found.Add([ordered]@{ nombre = [string]$it.name; serial = [string]$it.serial; red = [string]$it.network.name; organizacion = [string]$o.name; bssid_coincidentes = ($bs -join '; ') })
        }
    }
    return ,$found.ToArray()
}

# ---- Consolas de gestion de APs (/api) ---------------------------------------
$script:NA_Consoles = @(
    @{ n = 1;  id = 'meraki';   name = 'Cisco Meraki Dashboard';           vendors = 'meraki|cisco';            access = 'API key (nube)';                       ready = $true }
    @{ n = 2;  id = 'unifi';    name = 'Ubiquiti UniFi Network';           vendors = 'ubiquiti|unifi';          access = 'controlador local / Cloud Key / UniFi OS'; ready = $false }
    @{ n = 3;  id = 'aruba';    name = 'HPE Aruba Central / Instant';      vendors = 'aruba|hewlett|hpe';       access = 'API de Aruba Central (OAuth)';         ready = $false }
    @{ n = 4;  id = 'omada';    name = 'TP-Link Omada Controller';         vendors = 'tp-?link|omada';          access = 'controlador local / Omada Cloud';      ready = $false }
    @{ n = 5;  id = 'ruckus';   name = 'Ruckus SmartZone / RUCKUS One';    vendors = 'ruckus|commscope|arris';  access = 'API del controlador';                  ready = $false }
    @{ n = 6;  id = 'catalyst'; name = 'Cisco Catalyst Center / WLC 9800'; vendors = 'cisco';                   access = 'API del controlador (RESTCONF/DNAC)';  ready = $false }
    @{ n = 7;  id = 'mist';     name = 'Juniper Mist';                     vendors = 'juniper|mist';            access = 'API token (nube)';                     ready = $false }
    @{ n = 8;  id = 'fortinet'; name = 'Fortinet FortiGate / FortiLAN';    vendors = 'fortinet';                access = 'API del FortiGate';                    ready = $false }
    @{ n = 9;  id = 'nebula';   name = 'Zyxel Nebula';                     vendors = 'zyxel';                   access = 'API key (nube)';                       ready = $false }
    @{ n = 10; id = 'extreme';  name = 'ExtremeCloud IQ (Extreme/Aerohive)'; vendors = 'extreme|aerohive';      access = 'API (nube)';                           ready = $false }
    @{ n = 11; id = 'cambium';  name = 'Cambium cnMaestro';                vendors = 'cambium';                 access = 'API (nube/local)';                     ready = $false }
    @{ n = 12; id = 'mikrotik'; name = 'MikroTik CAPsMAN';                 vendors = 'mikrotik|routerboard';    access = 'RouterOS API / REST';                  ready = $false }
)

function NA-MacColon([string]$k) { return ($k.Substring(0, 2) + ':' + $k.Substring(2, 2) + ':' + $k.Substring(4, 2) + ':' + $k.Substring(6, 2) + ':' + $k.Substring(8, 2) + ':' + $k.Substring(10, 2)).ToUpper() }

# Fabricante probable del AP a partir de sus BSSID (OUI de nmap si esta instalado)
function NA-ApVendor($group) {
    $res = @{ vendor = ''; how = ''; text = ''; consoles = '' }
    try { [void](NA-Oui '00:00:00:00:00:00') } catch {}
    if (-not $script:NA_Oui -or $script:NA_Oui.Count -eq 0) {
        $res.text = 'desconocido (instala nmap para resolver fabricantes: /instalar nmap)'
    } else {
        $cnt = @{}
        foreach ($g in $group) {
            $v = NA-Oui (NA-MacColon $g); $how = 'OUI'
            if (-not $v) { $b0 = [Convert]::ToInt32($g.Substring(0, 2), 16) -band 0xFD; $v = NA-Oui (NA-MacColon (('{0:x2}' -f $b0) + $g.Substring(2))); $how = 'OUI (MAC virtual)' }
            if ($v) { if (-not $cnt.ContainsKey($v)) { $cnt[$v] = @{ n = 0; how = $how } }; $cnt[$v].n++ }
        }
        if ($cnt.Count -eq 0) {
            $tail = ([string]$group[0]).Substring(2, 4).ToUpper()
            $vs = @{}
            foreach ($k in $script:NA_Oui.Keys) { if ($k.Substring(2, 4) -eq $tail) { $vs[$script:NA_Oui[$k]] = 1 } }
            if ($vs.Count -eq 1) { $v = @($vs.Keys)[0]; $cnt[$v] = @{ n = 1; how = 'octetos 2-3 del OUI (MAC virtual, probable)' } }
        }
        if ($cnt.Count -gt 0) {
            $top = @($cnt.Keys | Sort-Object { -$cnt[$_].n })[0]
            $res.vendor = $top; $res.how = $cnt[$top].how; $res.text = "$top ($($cnt[$top].how))"
        } else { $res.text = 'no identificado en la lista OUI' }
    }
    $m = @($script:NA_Consoles | Where-Object { $res.vendor -and $res.vendor -match $_.vendors })
    if ($m.Count -gt 0) { $res.consoles = (($m | ForEach-Object { "/api $($_.n) = $($_.name)" }) -join '; ') }
    return $res
}

function NA-ApiShow {
    NA-Info 'Detectando el AP conectado (escaneo Wi-Fi, ~5 s)...' 'DarkGray'
    $g = NA-ConnectedGroup $true
    if ($g.error) { NA-Info $g.error 'Yellow'; return }
    $v = NA-ApVendor $g.group
    $lines = @("SSID: $($g.c['ssid'])   BSSID: $($g.c['bssid_ap'])   $($g.c['banda']) canal $($g.c['canal'])", "Fabricante probable del AP: $($v.text)")
    if ($v.consoles) { $lines += "Consola(s) a la que suele conectarse: $($v.consoles)" } else { $lines += 'Consola probable: no deducible; elige abajo la que uses.' }
    NA-Panel 'AP CONECTADO Y CONSOLA DE GESTION' $lines 'Cyan'
    $rows = @($script:NA_Consoles | ForEach-Object { $st = 'aun no disponible'; if ($_.ready) { $st = 'DISPONIBLE' }; $mk = ''; if ($v.vendor -and $v.vendor -match $_.vendors) { $mk = '<- probable' }; [ordered]@{ comando = "/api $($_.n)"; consola = $_.name; acceso = $_.access; estado = $st; nota = $mk } })
    NA-Panel 'INTEGRACIONES (identifican el AP exacto en su consola)' (NA-ColTable $rows @()) 'DarkCyan'
}

function NA-ApiRun([int]$n) {
    $c = $script:NA_Consoles | Where-Object { $_.n -eq $n } | Select-Object -First 1
    if (-not $c) { NA-Info 'Numero no valido (ver /api).' 'Red'; return }
    if (-not $c.ready) { NA-Info "La integracion con $($c.name) todavia no esta implementada. Si es tu consola, pidelo y se anade." 'Yellow'; return }
    switch ($c.id) {
        'meraki' {
            if (-not (NA-MerakiKey)) { NA-MerakiSetKey ''; if (-not (NA-MerakiKey)) { return } }
            $f = NA-FilesLoaded
            if ($f.Count -gt 0) { $r = NA-Fn-LookupConnectedAp } else { $r = NA-Fn-MerakiFindAp }
            NA-ResultPanel 'identificacion via Meraki' $r $null
        }
    }
}

# Datos del AP conectado y del resto de BSSID del mismo AP fisico
function NA-ConnectedGroup([bool]$scan = $true) {
    $w = NA-Fn-WifiInfo -scan $scan
    if (-not $w['connected']) { return @{ w = $w; error = 'El equipo no esta conectado a ningun AP Wi-Fi.' } }
    $c = $w['connected']
    $cb = NA-MacKey ([string]$c['bssid_ap'])
    if ($cb.Length -ne 12) { throw 'No se pudo obtener el BSSID del AP conectado.' }
    $group = New-Object System.Collections.ArrayList; [void]$group.Add($cb)
    $label = $null
    $mine = @($w['access_points'] | Where-Object { (NA-MacKey ([string]$_['bssid'])) -eq $cb } | Select-Object -First 1)
    if ($mine.Count -gt 0) {
        $label = $mine[0]['ap']
        if ($label) { foreach ($a in $w['access_points']) { if ($a['ap'] -eq $label) { $k = NA-MacKey ([string]$a['bssid']); if ($k.Length -eq 12 -and $group -notcontains $k) { [void]$group.Add($k) } } } }
    }
    return @{ w = $w; c = $c; cb = $cb; group = $group; label = $label }
}

function NA-FileRowsBySerial($files, [string]$serial) {
    $out = New-Object System.Collections.ArrayList
    $rx = '(?i)(?<![0-9a-z])' + [regex]::Escape($serial) + '(?![0-9a-z])'
    foreach ($d in $files) { foreach ($s in $d.sheets) { for ($i = 0; $i -lt $s.rows.Count; $i++) {
        if (($s.rows[$i] -join ' | ') -match $rx) { [void]$out.Add(@{ d = $d; s = $s; i = $i }) }
    } } }
    return ,$out.ToArray()
}

function NA-Fn-MerakiFindAp {
    param([bool]$scan = $true)
    if (-not (NA-MerakiKey)) { throw 'Falta la API key de Meraki: el usuario debe usar /meraki (solo memoria) o definir MERAKI_DASHBOARD_API_KEY.' }
    $g = NA-ConnectedGroup $scan
    if ($g.error) { return [ordered]@{ error = $g.error; notes = $g.w['notes'] } }
    $r = NA-MerakiQuery @($g.group)
    $res = [ordered]@{ ap_conectado = [ordered]@{ ssid = $g.c['ssid']; bssid_ap = $g.c['bssid_ap']; banda = $g.c['banda']; canal = $g.c['canal'] } }
    if ($r.Count -eq 0) { $res['notes'] = @('Meraki no conoce ningun AP con esos BSSID (el AP puede no ser Meraki, o estar en otra organizacion a la que la API key no tiene acceso).'); return $res }
    $n = 0; foreach ($d in $r) { $n++; $res["ap_meraki_$n"] = $d }
    $files = NA-FilesLoaded
    if ($files.Count -gt 0) {
        $k = 0
        foreach ($d in $r) { foreach ($hit in (NA-FileRowsBySerial $files $d.serial)) { $k++; $e = [ordered]@{ origen = (NA-Origin $hit.d $hit.s ($hit.i + 1)); via = "serial $($d.serial)" }; NA-AddData $e (NA-RowDict $hit.s $hit.s.rows[$hit.i]); $res["fila_archivo_$k"] = $e } }
        if ($k -eq 0) { $res['notes'] = @('El AP esta identificado en Meraki, pero su serial no aparece en el archivo activo.') }
    }
    return $res
}

function NA-Fn-LookupConnectedAp {
    param([bool]$scan = $true)
    $files = NA-FilesLoaded
    if ($files.Count -eq 0) { throw 'No hay archivos cargados. Usa /archivo <ruta> con tu listado de APs.' }
    $g = NA-ConnectedGroup $scan
    if ($g.error) { return [ordered]@{ error = $g.error; notes = $g.w['notes'] } }
    $w = $g.w; $c = $g.c; $cb = $g.cb; $group = $g.group; $label = $g.label
    $fmt = { param($k) ($k.Substring(0, 2) + ':' + $k.Substring(2, 2) + ':' + $k.Substring(4, 2) + ':' + $k.Substring(6, 2) + ':' + $k.Substring(8, 2) + ':' + $k.Substring(10, 2)).ToUpper() }
    $ap = [ordered]@{ ssid = $c['ssid']; bssid_ap = $c['bssid_ap']; etiqueta_interna = "$label (solo una etiqueta de este programa, NO es el nombre real del AP)"; banda = $c['banda']; canal = $c['canal']; senal_pct = $c['senal_pct']; fabricante_ap = $c['fabricante_ap']; bssid_comparados = (($group | ForEach-Object { & $fmt $_ }) -join ', ') }
    $vd = NA-ApVendor $group
    $ap['fabricante_probable'] = $vd.text
    if ($vd.consoles) { $ap['consola_probable'] = $vd.consoles }
    $res = [ordered]@{ ap_conectado = $ap }

    # --- 1) cruce por MAC ---
    $cands = New-Object System.Collections.ArrayList
    $sample = New-Object System.Collections.ArrayList
    $hasMacCol = $false; $hasIpCol = $false
    foreach ($d in $files) {
        foreach ($s in $d.sheets) {
            foreach ($ck in (NA-ColKinds $s)) { if ($ck.kind -eq 'MAC') { $hasMacCol = $true }; if ($ck.kind -eq 'IP') { $hasIpCol = $true } }
            for ($i = 0; $i -lt $s.rows.Count; $i++) {
                $macs = NA-MacsIn ($s.rows[$i] -join ' | ')
                if ($macs.Count -eq 0) { continue }
                if ($sample.Count -lt 3) { foreach ($m in $macs) { if ($sample.Count -lt 3 -and $sample -notcontains $m) { [void]$sample.Add($m) } } }
                $best = $null
                foreach ($m in $macs) { foreach ($g in $group) {
                    $r = NA-MacRel $m $g
                    if ($r.level -gt 0 -and ($null -eq $best -or $r.level -gt $best.level -or ($r.level -eq $best.level -and $r.delta -lt $best.delta))) { $best = @{ level = $r.level; delta = $r.delta; mac = $m; bssid = $g } }
                } }
                if ($best) { [void]$cands.Add(@{ b = $best; d = $d; s = $s; i = $i; via = 'MAC' }) }
            }
        }
    }

    # --- 2) cruce por IP deducida de la tabla ARP (la MAC del AP cableado se parece a sus BSSID) ---
    $strong = @($cands | Where-Object { $_.b.level -ge 2 }).Count
    $arpIps = New-Object System.Collections.ArrayList
    if ($strong -eq 0 -and $hasIpCol) {
        try {
            $arp = NA-Arp
            foreach ($ip in $arp.Keys) {
                $k = NA-MacKey ([string]$arp[$ip]); if ($k.Length -ne 12) { continue }
                foreach ($g in $group) { $r = NA-MacRel $k $g; if ($r.level -ge 1) { [void]$arpIps.Add(@{ ip = [string]$ip; mac = $k; bssid = $g; level = $r.level; delta = $r.delta }); break } }
            }
        } catch {}
        foreach ($ai in $arpIps) {
            $rx = '(?<![\d.])' + [regex]::Escape($ai.ip) + '(?![\d.])'
            foreach ($d in $files) { foreach ($s in $d.sheets) { for ($i = 0; $i -lt $s.rows.Count; $i++) {
                if (($s.rows[$i] -join ' | ') -match $rx) { [void]$cands.Add(@{ b = @{ level = [Math]::Min(3, $ai.level + 1); delta = $ai.delta; mac = $ai.mac; bssid = $ai.bssid }; d = $d; s = $s; i = $i; via = "IP $($ai.ip) deducida por ARP" }) }
            } } }
        }
    }

    # --- 3) API de Meraki Dashboard: BSSID -> AP exacto (si hay API key) ---
    $strong = @($cands | Where-Object { $_.b.level -ge 2 }).Count
    if ($strong -eq 0 -and (NA-MerakiKey)) {
        try {
            $mr = NA-MerakiQuery @($group)
            if ($mr.Count -gt 0) {
                $res['ap_meraki'] = $mr[0]
                $any = $false
                foreach ($m in $mr) {
                    if (-not $m.serial) { continue }
                    foreach ($hit in (NA-FileRowsBySerial $files $m.serial)) { $any = $true; [void]$cands.Add(@{ b = @{ level = 3; delta = 0; mac = $cb; bssid = $cb }; d = $hit.d; s = $hit.s; i = $hit.i; via = "API Meraki: serial $($m.serial) (nombre en Meraki: $($m.nombre))" }) }
                }
                if (-not $any) { $res['notes'] = @('Meraki identifica el AP (ver ap_meraki) pero su serial no aparece en el archivo cargado.') }
            }
        } catch { $res['notes'] = @("API de Meraki: $($_.Exception.Message)") }
    }
    if ($cands.Count -eq 0) {
        $kinds = @(); foreach ($d in $files) { foreach ($s in $d.sheets) { $kinds += "$($d.name) > $($s.name): $(NA-ColKindsText $s 30)" } }
        $res['diagnostico_archivo'] = ($kinds -join ' || ')
        $why = New-Object System.Collections.ArrayList
        if (-not $hasMacCol -and -not $hasIpCol) { [void]$why.Add('El archivo NO tiene columnas con MAC ni IP de los AP, asi que no se puede contrastar con el AP conectado: el escaneo Wi-Fi solo aporta BSSID (MAC), SSID, canal y senal, y esos datos no estan en el archivo. Dile al usuario que necesita una columna con la MAC (o BSSID) o la IP del AP, y que datos del archivo SI podria darle (nombre, serie, etc.) si se identifica el AP por otra via.') }
        elseif ($hasMacCol) { [void]$why.Add('El archivo tiene columna MAC pero ninguna se parece a los BSSID de este AP: puede que este AP no figure en el listado, o que use otra MAC distinta (MAC virtual).') }
        else { [void]$why.Add('El archivo tiene IPs pero ninguna corresponde a un equipo de la tabla ARP cuya MAC se parezca a los BSSID del AP (el AP puede estar en otra subred o no estar en la cache ARP: prueba antes ping_sweep).') }
        [void]$why.Add('Si el AP lo gestiona una consola (Meraki, UniFi, Aruba...), el usuario puede escribir /api para ver el fabricante detectado y las integraciones, y /api <n> para identificar el AP exacto en la consola.')
        $res['notes'] = $why.ToArray()
        if ($sample.Count -gt 0) { $res['ejemplo_macs_en_archivo'] = (($sample | ForEach-Object { & $fmt $_ }) -join ', ') }
        return $res
    }
    $top = ($cands | ForEach-Object { $_.b.level } | Measure-Object -Maximum).Maximum
    $sel = @($cands | Where-Object { $_.b.level -eq $top } | Sort-Object { $_.b.delta } | Select-Object -First 5)
    $lvl = @{ 3 = 'ALTA'; 2 = 'MEDIA'; 1 = 'BAJA' }
    $why = @{ 3 = 'la MAC (o IP+MAC) del archivo coincide con un BSSID del AP'; 2 = 'MAC en el mismo bloque que los BSSID del AP (cambia solo el ultimo octeto; tipico MAC base vs BSSID por SSID/banda)'; 1 = 'solo coinciden los octetos 4-5 (OUI distinto, posible MAC virtual o cableada); verificar con otros datos' }
    $n = 0
    foreach ($h in $sel) {
        $n++
        $mot = $why[[int]$top]; if ([string]$h.via -like 'API Meraki*') { $mot = 'AP identificado por la API de Meraki a partir de sus BSSID y localizado en el archivo por su serial' }
        $e = [ordered]@{ confianza = $lvl[[int]$top]; motivo = $mot; via = $h.via; origen = (NA-Origin $h.d $h.s ($h.i + 1)); mac_comparada = (& $fmt $h.b.mac); bssid_comparado = (& $fmt $h.b.bssid) }
        NA-AddData $e (NA-RowDict $h.s $h.s.rows[$h.i])
        $res["coincidencia_$n"] = $e
    }
    if ($sel.Count -gt 1) { $res['notes'] = @("$($sel.Count) filas con el mismo nivel de confianza: puede haber varios candidatos; ordenadas por cercania de MAC.") }
    return $res
}

# Detecta rutas de archivo dentro de una frase (entre comillas o X:\...\x.ext), las carga y devuelve el resto del texto
function NA-ExtractFiles([string]$Line) {
    $rx = '(?i)"([^"]+\.\w{2,5})"|(?<![\w])((?:[A-Za-z]:|\\\\)[^\r\n"<>|*?]*?\.(?:txt|csv|tsv|xlsx|xlsm|docx|json|log|md))(?![\w])'
    $rest = $Line
    foreach ($m in [regex]::Matches($Line, $rx)) {
        $p = $m.Groups[1].Value; if (-not $p) { $p = $m.Groups[2].Value }
        $pe = [Environment]::ExpandEnvironmentVariables($p.Trim())
        if (Test-Path -LiteralPath $pe -PathType Leaf) {
            try { [void](NA-FileAdd $pe); $rest = $rest.Replace($m.Value, ' ') } catch { NA-Info $_.Exception.Message 'Red' }
        }
    }
    if ($rest -ne $Line) { $rest = ($rest -replace '(?i)(?:^|\s)/archivos?(?=\s|$)', ' ' -replace '\s+', ' ').Trim() }
    return $rest
}

$script:NA_ConsoleWords = @(
    @{ n = 1; rx = '(?i)meraki' }, @{ n = 2; rx = '(?i)unifi|ubiquiti' }, @{ n = 3; rx = '(?i)aruba' }, @{ n = 4; rx = '(?i)omada|tp-?link' },
    @{ n = 5; rx = '(?i)ruckus' }, @{ n = 6; rx = '(?i)catalyst|wlc|dnac' }, @{ n = 7; rx = '(?i)\bmist\b|juniper' }, @{ n = 8; rx = '(?i)forti' },
    @{ n = 9; rx = '(?i)nebula|zyxel' }, @{ n = 10; rx = '(?i)extreme|aerohive' }, @{ n = 11; rx = '(?i)cambium' }, @{ n = 12; rx = '(?i)mikrotik' }
)

function NA-ConsoleFromText([string]$t) {
    foreach ($c in $script:NA_ConsoleWords) { if ($t -match $c.rx) { return [int]$c.n } }
    return 0
}

# Detecta "/api [n] <clave>" dentro de la frase: guarda la clave solo en memoria, la quita del texto (no llega al modelo) y devuelve el resto
function NA-ExtractApiKey([string]$Line) {
    $m = [regex]::Match($Line, '(?i)/api\s+(?:(\d{1,2})\s+)?([A-Za-z0-9_\-]{20,})')
    if (-not $m.Success) { return $Line }
    $key = $m.Groups[2].Value
    $rest = ($Line.Remove($m.Index, $m.Length) -replace '\s+', ' ').Trim()
    $n = 0
    if ($m.Groups[1].Success) { $n = [int]$m.Groups[1].Value }
    if ($n -eq 0) { $n = NA-ConsoleFromText $rest }
    if ($n -eq 0 -and $key -match '^[0-9a-fA-F]{40}$') { $n = 1 }
    if ($n -eq 1) {
        $script:NA_MerakiKey = $key
        NA-Info 'API key de Meraki detectada en la frase: solo en memoria, no se envia al modelo ni se guarda.' 'Green'
    } elseif ($n -gt 1) {
        NA-Info 'Esa consola aun no tiene integracion; la clave se descarta (no se guarda).' 'Yellow'
        return $rest
    } else {
        NA-Info 'Clave detectada pero no se que consola es: indica la consola (p.ej. "meraki") o usa /api <n> <clave>. Se descarta.' 'Yellow'
        return $rest
    }
    if (-not $rest -or $rest -match '^(?i)(?:de\s+)?(?:esta\s+)?(?:consola|meraki)?\s*$') { NA-ApiRun 1; return '' }
    return $rest
}

# ============================================================================
# MODULO NA-8: APRENDIZAJE (investigar en la web o que el usuario ensene)
# ============================================================================
$script:NA_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124 Safari/537.36'
$script:NA_SpecPrompt = @'
Eres experto en administracion de sistemas Windows y redes. Define UNA accion ejecutable que cumpla el objetivo del usuario.
Responde SOLO con un JSON con estas claves:
{"name":"snake_case","description":"que hace (espanol, una frase)","shell":"powershell|cmd","command":"comando con marcadores {param}","parameters":{"type":"object","properties":{"param":{"type":"string","description":"..."}},"required":["param"]},"timeout":120,"requires":["nmap"]}
"requires" (opcional): programas que NO vienen con Windows y que usa el comando; solo software libre/open source: ids del catalogo (nmap, tshark, iperf3) o ids de winget (Publisher.Package). Omitelo si todo viene con Windows.
Reglas: debe funcionar en Windows 10/11 (nmap solo si es imprescindible); solo lectura/diagnostico salvo que el objetivo exija otra cosa; usa {param} para valores variables (los valores nunca llevaran comillas ni ; & | ` < > $); nada destructivo; salida legible (usa Format-Table/Out-String -Width 200 en PowerShell).
'@

function NA-WebSearch([string]$Query, [int]$N = 4) {
    $r = Invoke-WebRequest -UseBasicParsing -Uri 'https://html.duckduckgo.com/html/' -Method Post -Body @{ q = $Query } -UserAgent $script:NA_UA -TimeoutSec 15
    $urls = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches([string]$r.Content, 'class="result__a"[^>]*href="([^"]+)"|href="([^"]+)"[^>]*class="result__a"')) {
        $h = $m.Groups[1].Value; if (-not $h) { $h = $m.Groups[2].Value }
        $h = [Net.WebUtility]::HtmlDecode($h)
        if ($h -match 'uddg=([^&]+)') { $h = [Uri]::UnescapeDataString($Matches[1]) } elseif ($h.StartsWith('//')) { $h = 'https:' + $h }
        if ($h.StartsWith('http') -and -not $urls.Contains($h)) { [void]$urls.Add($h) }
        if ($urls.Count -ge $N) { break }
    }
    return $urls.ToArray()
}

function NA-CleanHtml([string]$h) {
    $h = [regex]::Replace($h, '(?is)<(script|style|noscript|svg|nav|footer|header)[^>]*>.*?</\1>', ' ')
    $h = [regex]::Replace($h, '(?s)<[^>]+>', ' ')
    return ([regex]::Replace([Net.WebUtility]::HtmlDecode($h), '\s+', ' ')).Trim()
}

function NA-FetchText([string]$Url, [int]$Limit = 2000) {
    $r = Invoke-WebRequest -UseBasicParsing -Uri $Url -UserAgent $script:NA_UA -TimeoutSec 12
    $h = [string]$r.Content
    if ($h.Length -gt 400000) { $h = $h.Substring(0, 400000) }
    $code = (([regex]::Matches($h, '(?is)<pre[^>]*>(.*?)</pre>') | ForEach-Object { NA-CleanHtml $_.Groups[1].Value }) -join ' | ')
    if ($code.Length -gt 1500) { $code = $code.Substring(0, 1500) }
    $t = NA-CleanHtml $h
    if ($t.Length -gt $Limit) { $t = $t.Substring(0, $Limit) }
    if ($code) { return "[bloques de codigo] $code`n$t" }
    return $t
}

function NA-MakeSpec([string]$Goal, [string]$Extra) {
    $err = $null
    $user = "Objetivo: $Goal`n`n$Extra"
    for ($i = 0; $i -lt 2; $i++) {
        try {
            $spec = NA-ChatJson $script:NA_SpecPrompt $user
            $spec['type'] = 'command'; $spec['risk'] = 'confirm'
            $spec = NA-InferRequires $spec
            if ($script:NA_Actions.Contains([string]$spec['name'])) { $spec['name'] = [string]$spec['name'] + '_2' }
            return (NA-ValidateAction $spec)
        } catch { $err = $_.Exception.Message; $user += "`nError: $err. Devuelve el JSON completo corregido." }
    }
    throw "El modelo no produjo una definicion valida: $err"
}

function NA-Research([string]$Goal) {
    $q = $Goal
    try {
        $x = NA-ChatJson 'Devuelve JSON {"query":"..."} con una busqueda web breve en ingles para encontrar el comando de Windows (PowerShell/cmd/nmap) que logra el objetivo.' $Goal
        if ($x['query']) { $q = [string]$x['query'] }
    } catch {}
    NA-Info "Buscando en la web: $q"
    $docs = New-Object System.Collections.ArrayList
    foreach ($u in @(NA-WebSearch $q | Select-Object -First 3)) {
        try { $t = NA-FetchText $u } catch { continue }
        if ($t) { [void]$docs.Add(@{ Url = $u; Text = $t }); NA-Info "  leido: $u" }
    }
    if ($docs.Count -eq 0) { throw 'No se pudo leer ninguna pagina' }
    $ctx = (@($docs | ForEach-Object { "### $($_.Url)`n$($_.Text)" }) -join "`n`n")
    return @{ Spec = (NA-MakeSpec $Goal ("Informacion encontrada en la web:`n" + $ctx)); Sources = @($docs | ForEach-Object { $_.Url }) }
}

function NA-Teach([string]$Goal) {
    NA-Info 'Escribe el comando. Usa {nombre} para valores variables, p.ej.: nmap -sn {red}'
    $cmd = NA-Ask 'Comando: '
    if (-not $cmd) { return $null }
    $sh = 'powershell'; if ((NA-Ask 'Shell [Enter=PowerShell / c=cmd]: ').ToLower().StartsWith('c')) { $sh = 'cmd' }
    $spec = [ordered]@{}
    try {
        $spec = NA-ChatJson 'Devuelve JSON {"name":"snake_case","description":"una frase en espanol","parameters":{"type":"object","properties":{},"required":[]}} describiendo este comando EXACTO (no lo modifiques). Un parametro por cada marcador {x}.' "Objetivo: $Goal`nComando ($sh): $cmd"
    } catch { $spec = [ordered]@{} }
    $spec['type'] = 'command'; $spec['shell'] = $sh; $spec['command'] = $cmd; $spec['risk'] = 'confirm'
    $spec = NA-EnsureParams $spec
    $spec = NA-InferRequires $spec
    while (([string]$spec['name']) -cnotmatch $script:NA_NameRe -or $script:NA_Reserved -contains $spec['name']) { $spec['name'] = NA-Ask 'Nombre corto de la accion (minusculas y _): ' }
    if (-not $spec['description']) { $spec['description'] = NA-Ask 'Descripcion breve: ' }
    if ($script:NA_Actions.Contains([string]$spec['name'])) { $spec['name'] = [string]$spec['name'] + '_2' }
    return (NA-ValidateAction $spec)
}

function NA-Review($spec, $Sources = @()) {
    while ($true) {
        $lines = @($spec['description'], "[$($spec['shell'])] $($spec['command'])")
        if ($spec['requires']) { $lines += 'requiere (se ofrecera instalar): ' + (@($spec['requires']) -join ', ') }
        $props = $spec['parameters']['properties']
        if ($props.Count -gt 0) { $lines += 'parametros: ' + ((@($props.Keys) | ForEach-Object { "$_ ($($props[$_]['description']))" }) -join ', ') }
        foreach ($s in @($Sources)) { $lines += "fuente: $s" }
        NA-Panel "ACCION PROPUESTA: $($spec['name'])" $lines 'Yellow'
        $op = (NA-Ask '[p]robar  [g]uardar  [e]ditar comando  [c]ancelar > ').ToLower()
        if ($op.StartsWith('p')) {
            $av = [ordered]@{}
            foreach ($k in $props.Keys) { $av[$k] = NA-Ask "  ${k}: " }
            try { NA-ResultPanel $spec['name'] (NA-ExecAction $spec $av) $null } catch { NA-Info "Error: $($_.Exception.Message)" 'Red' }
        } elseif ($op.StartsWith('g')) {
            NA-AddAction $spec
            NA-Info "Accion '$($spec['name'])' guardada (pedira confirmacion al ejecutarse; /riesgo $($spec['name']) safe para ejecutarla sin preguntar)." 'Green'
            return $spec
        } elseif ($op.StartsWith('e')) {
            $new = NA-Ask 'Nuevo comando (usa {param}): '
            if ($new) {
                $spec['command'] = $new
                $spec = NA-EnsureParams $spec
                $spec = NA-InferRequires $spec
                try { [void](NA-ValidateAction $spec) } catch { NA-Info $_.Exception.Message 'Red' }
            }
        } else { return $null }
    }
}

function NA-HandleUnknown([string]$Goal) {
    NA-Panel 'NO TENGO ESA ACCION' @($Goal, '[1] Investigar en la web como hacerlo', '[2] Te lo explico yo (me das el comando)', '[3] Cancelar') 'Yellow'
    $op = NA-Ask 'Elige > '
    $spec = $null; $src = @()
    if ($op -eq '1') {
        try { $r = NA-Research $Goal; $spec = $r.Spec; $src = $r.Sources }
        catch {
            if ($_.Exception.Message -like 'Cancelado*') { throw }
            NA-Info "La investigacion fallo: $($_.Exception.Message)" 'Red'
            if (NA-Confirm 'Prefieres ensenarme tu el comando?') { $spec = NA-Teach $Goal }
        }
    } elseif ($op -eq '2') { $spec = NA-Teach $Goal }
    else { return 'CANCELADO: el usuario no quiere crear la accion. Indica que no puedes hacerlo.' }
    if (-not $spec) { return 'No se creo ninguna accion.' }
    $saved = NA-Review $spec $src
    if ($saved) { return "Accion '$($saved['name'])' creada y disponible ($($saved['description'])). Llamala ahora con los parametros adecuados para cumplir el objetivo." }
    return 'El usuario descarto la accion propuesta.'
}

# ============================================================================
# MODULO NA-9: AGENTE (bucle LLM <-> acciones, comandos, atajos)
# ============================================================================
$script:NA_System = @'
Eres NetAgent, un agente local de administracion de red en Windows. Ejecutas acciones mediante herramientas.
Reglas:
- Para obtener datos usa SIEMPRE una herramienta; nunca inventes resultados.
- Para usar una herramienta LLAMALA (tool call). No escribas "Ejecutando ..." ni describas lo que harias: el sistema solo ejecuta llamadas reales. Nunca pongas resultados de ejemplo o plantillas.
- Elige la herramienta que mejor encaje con lo pedido. Si el usuario no indica rango de red, no pases 'network' (se usa la red local detectada).
- Si NINGUNA herramienta permite cumplir lo pedido, llama a `unknown_action` con el objetivo en `goal`; no improvises ni prometas lo imposible.
- Para ver o cambiar el modelo LLM usa `list_models` / `switch_model`. Para elegir la interfaz de red de las pruebas (o todas) usa `select_interface`; `list_interfaces` las muestra.
- Si una accion necesita un programa que falta, el sistema ofrece instalarlo solo (unicamente software libre via winget). Para instalar una herramienta a peticion del usuario usa `install_tool`.
- Los resultados ya se muestran al usuario en pantalla: responde con un resumen breve en espanol, destacando lo relevante, sin repetir tablas.
- El usuario puede cargar archivos de referencia (listado/inventario de APs, equipos, IPs...). Si pregunta por 'mi listado/inventario/archivo', o a que elemento de su listado corresponde algo (p.ej. el AP Wi-Fi al que esta conectado), usa `lookup_connected_ap` (escanea y cruza por MAC/BSSID) o `search_files`/`read_file`/`list_files`. Interpreta tu las columnas (nombre, ubicacion, IP, modelo, planta...) y presenta los datos del registro encontrado. Indica siempre la confianza de la coincidencia; si es BAJA o MEDIA dilo y propon verificarlo. Nunca inventes datos que no esten en el archivo.
- 'AP1', 'AP2'... son etiquetas internas de este programa (orden por senal), NO nombres reales de APs. El nombre real de un AP solo puede salir de un archivo de referencia; si no hay coincidencia, dilo claramente y explica que datos faltan en el archivo (p.ej. columna con MAC o IP del AP).
- Si el archivo no permite identificar el AP, explica que el AP suele estar gestionado por una consola (segun fabricante) y sugiere al usuario escribir /api.
- Los archivos cargados mas recientemente son los activos; no uses datos de archivos o respuestas anteriores que no sean los activos.
- Solo operas sobre la red del propio usuario.
'@

function NA-MetaTools {
    function MT($n, $d, $props, $req) { return [ordered]@{ type = 'function'; function = [ordered]@{ name = $n; description = $d; parameters = (NA-Schema $props $req) } } }
    return @(
        (MT 'unknown_action' 'Usala cuando NINGUNA accion disponible sirve para lo que pide el usuario. El programa le ofrecera investigar en la web o que el te ensene como hacerlo.' ([ordered]@{ goal = (NA-Prop 'string' 'Que quiere lograr el usuario, descrito con claridad') }) @('goal')),
        (MT 'list_models' 'Lista los modelos LLM instalados en el servidor Ollama y cual esta en uso.' $null @()),
        (MT 'switch_model' "Cambia el modelo LLM que usa este agente (nombre completo o parcial, p.ej. 'qwen' o 'llama3.1:8b')." ([ordered]@{ name = (NA-Prop 'string' 'Nombre del modelo') }) @('name')),
        (MT 'select_interface' "Elige la interfaz de red con la que se hacen las pruebas (nombre, numero, 'wifi', 'ethernet') o 'todas' para usar todas las interfaces activas." ([ordered]@{ name = (NA-Prop 'string' "Nombre/tipo de interfaz o 'todas'") }) @('name')),
        (MT 'install_tool' 'Instala una herramienta de software libre (nmap, tshark/Wireshark, iperf3 u otra por nombre/id de winget). Pide confirmacion al usuario y comprueba la licencia.' ([ordered]@{ name = (NA-Prop 'string' 'Nombre o id de la herramienta') }) @('name'))
    )
}

$script:NA_Help = @(
    'Escribe lo que quieras hacer en lenguaje natural. Ejemplos:',
    '  "haz un ping a toda la red" | "que IPs publicas tengo" | "descubre mi red" | "a que AP wifi estoy conectado"',
    '  "a que AP de mi listado estoy conectado" (con un archivo cargado) | "busca 10.1.2.3 en mi archivo"',
    '  wifi   (atajo sin IA: AP conectado, MAC de emision, seguridad, velocidad y todos los BSSID del mismo SSID)',
    '  "cambia de modelo a qwen" | "que modelos hay" | "cambia el servidor a 192.168.1.50:11434"',
    '',
    'Comandos:',
    '  /rapido                  menu de acciones y presets SIN IA (numerado, con parametros guiados)',
    '  /acciones                lista las acciones disponibles',
    '  /anadir                  ensenarme una accion nueva (tu das el comando)',
    '  /borrar <nombre>         elimina una accion',
    '  /riesgo <nombre> safe|confirm   ejecutar sin preguntar / preguntando siempre',
    '  /modelos  /modelo [nombre]  /url <host:11434>',
    '  /interfaz [nombre|n|wifi|todas]   interfaz de red para las pruebas (sin argumento: menu; 0 = todas)',
    '  /archivo <ruta>          carga un archivo de referencia (txt, csv, xlsx, docx, json...); tambien vale pegar la ruta',
    '  /archivos  /quitar <n>   lista / quita archivos cargados; /usar <n|todos> elige cual se consulta (el ultimo cargado es el activo)',
    '  /api                     detecta el fabricante del AP conectado y su consola; /api <n|meraki> identifica el AP en la consola; /api <n> <clave> o "...segun la consola meraki /api <clave>" da la key directamente (solo memoria)',
    '  /meraki [borrar]         API key de Meraki Dashboard (solo memoria; tambien la pide /api 1)',
    '  /herramientas            herramientas externas (nmap, tshark...) y su estado',
    '  /instalar <nombre>       instala una herramienta libre con winget (pide confirmacion)',
    '  /detalle on|off          muestra tambien los datos exactos que recibe el modelo',
    '  /config   /nuevo   /selftest',
    '  /salir (o "sal", "cierra el programa")  cierra NetAgent y mata todos sus procesos (nmap, ping, PowerShell...)',
    '  Ctrl+C durante una accion: la cancela y mata sus procesos; en el prompt: sale.',
    '',
    'Cada paso se etiqueta: DECISION DEL MODELO -> ejecuta (comando real) -> RESULTADO -> RESPUESTA.'
)

$script:NA_ReSwitch = '^\s*(?:c[a\u00e1]mbiate|cambia(?:r)?|usa(?:r)?|pon(?:er)?|selecciona(?:r)?)\s+(?:de\s+|al\s+|el\s+|a\s+)*(?:modelo|llm|model)\s*(?:a|por|:|=)?\s*(\S+)\s*$'
$script:NA_ReSwitch2 = '^\s*(?:cambia(?:r)?(?:\s+a)?|usa(?:r)?|pon(?:er)?)\s+(?:el\s+|al\s+)?(\S+)\s*$'
$script:NA_ReList = '(?:qu[e\u00e9]|cu[a\u00e1]les|lista(?:r)?|muestra(?:me)?|ver)\b.*\bmodelos?\b|\bmodelos\s+disponibles'
$script:NA_ReExit = '^\s*(?:/?salir|/?exit|/?quit|/?cerrar|(?:sal|salte|cierra|termina|finaliza|apaga|acaba)(?:\s+(?:el\s+)?(?:programa|todo|agente|netagent))?)\s*[.!]*\s*$'
$script:NA_ReIface = '^\s*(?:usa(?:r)?|cambia(?:r)?(?:\s+a|\s+de)?|pon(?:er)?|selecciona(?:r)?|prueba(?:s)?\s+(?:con|en)|trabaja(?:r)?\s+con)\s+(?:la\s+|el\s+|de\s+)*(?:interfaz|adaptador|tarjeta)(?:\s+de\s+red)?\s*(?:a|por|:|=)?\s*(.*)$'
$script:NA_ReIfaceAll = '^\s*(?:usa(?:r)?|prueba(?:s)?\s+(?:con|en)|trabaja(?:r)?\s+con)\s+todas\s+las\s+(?:interfaces|tarjetas|redes)\s*[.!]*$'
$script:NA_ReIfaceList = '(?:qu[e\u00e9]|cu[a\u00e1]les|lista(?:r)?|muestra(?:me)?|ver)\b.*\binterfaces?\b'
$script:NA_ReInstall = '^\s*instala(?:r)?(?:me)?\s+(?:la\s+herramienta\s+|el\s+programa\s+)?(\S+)\s*$'
$script:NA_ReUrl = '^\s*(?:cambia(?:r)?|usa(?:r)?|conecta(?:te)?)\s+(?:de\s+|al\s+|el\s+|a\s+)*(?:servidor|ollama|url)\s*(?:a|por|:|=)?\s*(\S+)\s*$'

$script:NA_ReFileLoad = '^\s*(?:carga(?:r)?|usa(?:r)?|a(?:\u00f1|n)ade|lee(?:r)?|abre|importa(?:r)?)\s+(?:el\s+|mi\s+)?(?:archivo|fichero|documento|listado|excel|csv)\s*(?:de\s+)?(.+)$'
$script:NA_History = New-Object System.Collections.ArrayList

function NA-CtrlC([bool]$On) { try { [Console]::TreatControlCAsInput = $On } catch {} }

function NA-FuzzyModel($models, [string]$q) {
    $q = $q.Trim().Trim('''"').ToLower()
    if (-not $q) { return @{ One = $null; Many = @() } }
    $ex = @($models | Where-Object { $_.ToLower() -eq $q })
    if ($ex.Count -gt 0) { return @{ One = $ex[0]; Many = @() } }
    foreach ($mode in 1, 2) {
        $c = @($models | Where-Object { if ($mode -eq 1) { $_.ToLower().StartsWith($q) } else { $_.ToLower().Contains($q) } })
        if ($c.Count -eq 1) { return @{ One = $c[0]; Many = @() } }
        if ($c.Count -gt 1) { return @{ One = $null; Many = $c } }
    }
    return @{ One = $null; Many = @() }
}

function NA-ModelsTable($models) {
    $i = 0
    $lines = @($models | ForEach-Object { $i++; $mark = ' '; if ($_ -eq $script:NA_State.Config.Model) { $mark = '*' }; '{0} {1,2}. {2}' -f $mark, $i, $_ })
    NA-Panel "MODELOS EN $(NA-OllamaUrl)  (* = en uso)" $lines 'Cyan'
}

# Ollama base URL + model of the active AI provider (Modo IA), or $null. Works for an Ollama provider
# and for an OpenAI v1 provider pointing to Ollama (/v1 is stripped; NetAgent checks /api/tags).
function NA-AiProviderUrl {
    try {
        if ($null -eq $script:AI_State) { AI-LoadState }
        $p = AI-ActiveProvider
        if (-not $p -or -not $p.Url) { return $null }
        return @{ Url = [string](AI-OllamaBase $p); Model = [string]$p.Model; Name = [string]$p.Name }
    } catch { return $null }
}

function NA-SetupLlm([bool]$Force = $false, [bool]$Interactive = $true) {
    $cfg = $script:NA_State.Config
    $triedAi = $false
    while ($true) {
        try { $models = @(NA-OllamaModels) }
        catch {
            if ($_.Exception.Message -like 'Cancelado*') { throw }
            if (-not $triedAi) {
                $triedAi = $true
                $ap = NA-AiProviderUrl
                if ($ap -and $ap.Url -and $ap.Url -ne ([string]$cfg.Url).TrimEnd('/')) {
                    NA-Info "Usando el proveedor de IA activo '$($ap.Name)': $($ap.Url)" 'Cyan'
                    $cfg.Url = $ap.Url
                    if ($ap.Model) { $cfg.Model = $ap.Model }
                    continue
                }
            }
            NA-Info $_.Exception.Message 'Red'
            if (-not $Interactive) { throw }
            $nu = NA-Ask "URL de Ollama (ej. 192.168.1.50:11434) o 'q' para salir: "
            if ($nu -eq 'q') { throw 'Salida solicitada' }
            if ($nu) { if ($nu.StartsWith('http')) { $cfg.Url = $nu } else { $cfg.Url = 'http://' + $nu } }
            continue
        }
        if ($models.Count -eq 0) { throw 'Ollama no tiene modelos. Ejecuta, por ejemplo: ollama pull qwen2.5:7b' }
        if (($Force -or $models -notcontains $cfg.Model) -and $Interactive) {
            NA-ModelsTable $models
            $ch = NA-Ask 'Elige modelo (numero o nombre; debe soportar herramientas): '
            $n = 0
            if ([int]::TryParse($ch, [ref]$n) -and $n -ge 1 -and $n -le $models.Count) { $cfg.Model = $models[$n - 1] }
            else { $f = NA-FuzzyModel $models $ch; if ($f.One) { $cfg.Model = $f.One } else { $cfg.Model = $models[0] } }
        } elseif ($models -notcontains $cfg.Model) { $cfg.Model = $models[0] }
        $script:NA_NativeTools = $true
        NA-SaveState
        return
    }
}

function NA-ListModels {
    try { $models = @(NA-OllamaModels) } catch { return "ERROR: $($_.Exception.Message)" }
    NA-ModelsTable $models
    return "Modelos: $($models -join ', '). En uso: $($script:NA_State.Config.Model)"
}

function NA-SwitchModel([string]$Query) {
    try { $models = @(NA-OllamaModels) } catch { return "ERROR: $($_.Exception.Message)" }
    $f = NA-FuzzyModel $models $Query
    if ($f.One) {
        $script:NA_State.Config.Model = $f.One; $script:NA_NativeTools = $true; NA-SaveState
        NA-Info "Modelo cambiado a: $($f.One)" 'Green'
        return "Modelo cambiado a $($f.One)."
    }
    if ($f.Many.Count -gt 0) { $msg = "'$Query' es ambiguo: $($f.Many -join ', ')" } else { $msg = "No existe '$Query'. Disponibles: $($models -join ', ')" }
    NA-Info $msg 'Yellow'
    return $msg
}

function NA-SwitchUrl([string]$Url) {
    if ($Url.StartsWith('http')) { $script:NA_State.Config.Url = $Url } else { $script:NA_State.Config.Url = 'http://' + $Url }
    NA-SetupLlm $true $true
}

function NA-IfaceMenu([bool]$ListOnly = $false) {
    $rows = @(NA-IfaceList)
    $i = 0
    $lines = @($rows | ForEach-Object { $i++; $m = ' '; if ($_['sel']) { $m = '*' }; '{0} {1,2}. {2}  [{3}]  {4}' -f $m, $i, $_['interfaz'], $_['tipo'], $_['ip'] })
    $cur = $script:NA_State.Config.Iface; if (-not $cur) { $cur = 'todas' }
    NA-Panel "INTERFACES ACTIVAS (seleccionada: $cur)" (@(' 0. TODAS las interfaces') + $lines) 'Cyan'
    if ($ListOnly) { return }
    $ch = NA-Ask 'Elige (numero o nombre; 0 = todas; Enter = sin cambios): '
    if ($ch) { [void](NA-SelectIface $ch) }
}

function NA-Shortcut([string]$Line) {
    $pp = $Line.Trim()
    if ($pp -match $script:NA_ReFileLoad) { $pp = $Matches[1].Trim() }
    $pq = $pp.Trim('"').Trim("'")
    if ($pq.Length -gt 3 -and $pq.Length -lt 400 -and $pq -match '^(?:[A-Za-z]:\\|\\\\|%|~|/)' -and $pq -notmatch '[|<>*?]' -and (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($pq)) -PathType Leaf)) {
        try { [void](NA-FileAdd $pq) } catch { NA-Info $_.Exception.Message 'Red' }
        return $true
    }
    if ($Line.Length -gt 90) { return $false }
    if ($Line -match '^\s*(?:wifi|wi-fi|wlan|ap|mi ap|info(?:rmacion)? (?:del |de )?(?:ap|wifi|wi-fi))\s*$') { try { [void](NA-Dispatch 'wifi_info' @{}) } catch { NA-Info $_.Exception.Message 'Red' }; return $true }
    if ($Line -match $script:NA_ReIfaceAll) { [void](NA-SelectIface 'todas'); return $true }
    if ($Line -match $script:NA_ReIface) { $q = $Matches[1]; if (-not $q.Trim()) { NA-IfaceMenu } else { [void](NA-SelectIface $q) }; return $true }
    if ($Line -match $script:NA_ReIfaceList) { NA-IfaceMenu $true; return $true }
    if ($Line -match $script:NA_ReInstall) { [void](NA-InstallByName $Matches[1]); return $true }
    if ($Line -match $script:NA_ReUrl) { NA-SwitchUrl $Matches[1]; return $true }
    if ($Line -match $script:NA_ReSwitch) { [void](NA-SwitchModel $Matches[1]); return $true }
    if ($Line -match $script:NA_ReList) { [void](NA-ListModels); return $true }
    if ($Line -match $script:NA_ReSwitch2) {
        $q = $Matches[1]
        try { $f = NA-FuzzyModel @(NA-OllamaModels) $q } catch { return $false }
        if ($f.One) { [void](NA-SwitchModel $f.One); return $true }
    }
    return $false
}

function NA-Compact($result, [int]$Limit = 7000) {
    $s = ConvertTo-Json -InputObject $result -Depth 8 -Compress
    if ($s.Length -le $Limit) { return $s }
    return $s.Substring(0, $Limit) + '...[truncado]'
}

function NA-Dispatch([string]$Name, $argsIn) {
    switch ($Name) {
        'unknown_action' { return (NA-HandleUnknown ([string]$argsIn['goal'])) }
        'list_models' { return (NA-ListModels) }
        'switch_model' { return (NA-SwitchModel ([string]$argsIn['name'])) }
        'install_tool' { return (NA-InstallByName ([string]$argsIn['name'])) }
        'select_interface' { return (NA-SelectIface ([string]$argsIn['name'])) }
    }
    $a = $script:NA_Actions[$Name]
    if (-not $a) { return "ERROR: la accion '$Name' no existe. Disponibles: $(@($script:NA_Actions.Keys) -join ', ')" }
    foreach ($mt in @(NA-MissingTools $a)) {
        if ($script:NA_Web) { if ($mt.Hard) { return "FALTA la herramienta '$($mt.Tool['name'])', necesaria para '$Name'. Instalala desde NetAgent (/instalar $($mt.Tool['id']))." }; continue }
        if (-not (NA-OfferInstall $mt.Tool "la accion '$Name'" $mt.Hard) -and $mt.Hard) {
            return "FALTA la herramienta '$($mt.Tool['name'])', necesaria para '$Name'; el usuario no la instalo o fallo. Informa de ello y sugiere instalarla (p. ej. diciendo `"instala $($mt.Tool['id'])`")."
        }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ((NA-NeedsConfirm $a $argsIn) -and -not $script:NA_AutoYes) {
            NA-Panel "CONFIRMACION: $Name" @((NA-Preview $a $argsIn)) 'Red'
            NA-CtrlC $false
            $ok = NA-Confirm "Ejecutar '$Name'?"
            NA-CtrlC $true
            if (-not $ok) { NA-Info 'Cancelado por el usuario.' 'Yellow'; return 'CANCELADO por el usuario.' }
        }
        $result = NA-ExecAction $a $argsIn
    } catch {
        if ($_.Exception.Message -like 'Cancelado*') { NA-KillAll; $script:NA_Abort = $false; NA-Info 'Interrumpido por el usuario: procesos de la accion terminados.' 'Yellow'; return 'INTERRUMPIDO por el usuario.' }
        NA-Info "Error: $($_.Exception.Message)" 'Red'
        return "ERROR: $($_.Exception.Message)"
    }
    NA-ResultPanel $Name $result $sw.Elapsed.TotalSeconds
    $out = NA-Compact $result
    if (($result -is [System.Collections.IDictionary]) -and ($result.Contains('hosts') -or $out.Length -gt 7000)) {
        try {
            $dir = Join-Path $script:NA_DataDir 'reports'
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $f = Join-Path $dir ("{0}_{1:yyyyMMdd_HHmmss}.json" -f $Name, (Get-Date))
            [IO.File]::WriteAllText($f, (ConvertTo-Json -InputObject $result -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
            NA-Info "Informe completo guardado: $f"
        } catch {}
    }
    if ($script:NA_State.Config.Detail) { NA-Panel 'LO QUE RECIBE EL MODELO' @($out) 'DarkGray' }
    return $out
}

function NA-Trim {
    $idx = @(); for ($i = 0; $i -lt $script:NA_History.Count; $i++) { if ($script:NA_History[$i].role -eq 'user') { $idx += $i } }
    $keep = [int]$script:NA_State.Config.HistoryTurns
    if ($idx.Count -gt $keep) { $script:NA_History.RemoveRange(0, $idx[$idx.Count - $keep]) }
}

function NA-ForcedTool([string]$Text) {
    $t = NA-Norm $Text
    if (-not ($t -match '\bap\b|punto de acceso|wi-?fi|access point' -and $t -match 'conectad|estoy|usando|me conecto')) { return $null }
    if ($t -match 'consola|meraki|dashboard|nube|cloud') { return @{ name = 'meraki_find_ap'; args = [ordered]@{ scan = $true } } }
    $f = NA-FilesLoaded
    if ($f.Count -gt 0 -and $t -match 'nombre|cual|que|donde|ubicaci|datos|info|serie|serial|ip|segun|lista|listado|archivo|inventario|contrasta|compar') {
        return @{ name = 'lookup_connected_ap'; args = [ordered]@{ scan = $true } }
    }
    return $null
}

# Small models often WRITE the tool instead of calling it ("Ejecutando `discover_network`...", a JSON
# {"tool":..} or a template "[Aqui se presentaria ...]"). This turns that text into a real call (required
# parameters taken from the user's request when possible) or returns a nudge to ask again properly.
function NA-RescueToolText([string]$Content, [string]$UserText) {
    if ([string]::IsNullOrWhiteSpace($Content)) { return $null }
    $names = @($script:NA_Actions.Keys)
    $name = $null; $args0 = $null
    $js = $Content.Trim(); $fm = [regex]::Match($js, '(?s)```(?:json)?\s*(\{.*?\})\s*```'); if ($fm.Success) { $js = $fm.Groups[1].Value }
    if ($js.StartsWith('{') -and $js.EndsWith('}')) {
        try {
            $o = NA-ToHash ($js | ConvertFrom-Json)
            foreach ($k in 'tool', 'name', 'function', 'action') { if ($o.Contains($k) -and ($names -contains [string]$o[$k])) { $name = [string]$o[$k]; break } }
            foreach ($k in 'args', 'arguments', 'parameters', 'params') { if ($o.Contains($k) -and $o[$k] -is [System.Collections.IDictionary]) { $args0 = $o[$k]; break } }
        } catch { }
    }
    if (-not $name) {
        $verb = [regex]::Matches($Content, '(?i)(ejecut\w*|lanz\w*|usar\w*|uso|utiliz\w*|llam\w*|running|executing|calling|using|run)\s+(la\s+(herramienta|accion)\s+)?[`''"]?([a-z][a-z0-9_]{2,})[`''"]?')
        foreach ($m in $verb) { $cand = $m.Groups[4].Value; if ($names -contains $cand) { $name = $cand } }
    }
    if (-not $name) {
        $bt = @([regex]::Matches($Content, '`([a-z][a-z0-9_]{2,})`') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $names -contains $_ } | Select-Object -Unique)
        if ($bt.Count -eq 1) { $name = $bt[0] }
    }
    $fake = $Content -match '(?i)\[(aqu(i|\u00ed) se (presentar|mostrar)|here (would|will)|resultados? de ejemplo|insert)'
    if (-not $name) {
        if ($fake) { return @{ Nudge = 'No inventes ni pongas plantillas de resultados: llama a la herramienta adecuada (tool call) y resume solo lo que devuelva.' } }
        return $null
    }
    $act = $script:NA_Actions[$name]
    $req = @(); try { $req = @($act['parameters']['required'] | Where-Object { $_ }) } catch { }
    $a = [ordered]@{}; if ($args0) { foreach ($k in $args0.Keys) { $a[$k] = $args0[$k] } }
    $ip = [regex]::Match($UserText, '\b(\d{1,3}(\.\d{1,3}){3}(/\d{1,2})?)\b')
    $port = [regex]::Match($UserText, '(?i)\bpuerto\s+(\d{1,5})\b|\bport\s+(\d{1,5})\b|:(\d{1,5})\b')
    $dom = [regex]::Match($UserText, '(?i)\b((?:[a-z0-9-]+\.)+[a-z]{2,})\b')
    foreach ($p in $req) {
        if ($a.Contains($p)) { continue }
        if ($p -match '(?i)target|host|ip|address|addr|network|subnet|cidr|range|red') { if ($ip.Success) { $a[$p] = $ip.Groups[1].Value } elseif ($dom.Success -and $p -match '(?i)host|target') { $a[$p] = $dom.Groups[1].Value } }
        elseif ($p -match '(?i)port|puerto') { $pv = @($port.Groups[1].Value, $port.Groups[2].Value, $port.Groups[3].Value) | Where-Object { $_ } | Select-Object -First 1; if ($pv) { $a[$p] = [int]$pv } }
        elseif ($p -match '(?i)domain|name|url|hostname|dominio') { if ($dom.Success) { $a[$p] = $(if ($p -match '(?i)url') { 'https://' + $dom.Groups[1].Value } else { $dom.Groups[1].Value }) } }
    }
    $miss = @($req | Where-Object { -not $a.Contains($_) })
    if ($miss.Count) { return @{ Nudge = "Llama a la herramienta '$name' como tool call con sus parametros ($($miss -join ', ')); no la describas en texto ni inventes resultados." } }
    return @{ Call = @{ name = $name; args = $a } }
}

# Big tool lists confuse small models: send only the actions related to the request (+ the meta tools).
function NA-RelevantTools([string]$Text, $Tools) {
    $all = @($Tools)
    if ($all.Count -le 16) { return $all }
    $norm = { param($s) (([string]$s).ToLowerInvariant().Normalize([Text.NormalizationForm]::FormD) -replace '\p{Mn}', '') }
    $words = @((& $norm $Text) -split '[^a-z0-9]+' | Where-Object { $_.Length -ge 3 } | ForEach-Object { if ($_.Length -gt 5) { $_.Substring(0, 5) } else { $_ } } | Select-Object -Unique)
    $syn = @{ 'escan' = 'scan discover sweep'; 'dispo' = 'discover devices hosts'; 'equip' = 'discover hosts devices'; 'busca' = 'discover scan'; 'puert' = 'port'; 'wifi' = 'wifi'; 'ip' = 'ip public'; 'publi' = 'public'; 'ruta' = 'route traceroute'; 'dns' = 'dns'; 'inter' = 'interface adapter internet'; 'veloc' = 'iperf traffic'; 'firew' = 'firewall'; 'compa' = 'smb shares' }
    $extra = @(); foreach ($w in $words) { if ($syn.ContainsKey($w)) { $extra += ($syn[$w] -split ' ') } }
    $keys = @($words + $extra | Select-Object -Unique)
    $scored = foreach ($t in $all) {
        $hay = (& $norm ("$($t.function.name)" -replace '_', ' ')) + ' ' + (& $norm ([string]$t.function.description))
        $sc = 0; foreach ($k in $keys) { if ($hay.Contains($k)) { $sc++ } }
        if ($t.function.name -eq 'unknown_action') { $sc += 100 }
        [pscustomobject]@{ T = $t; S = $sc }
    }
    $hit = @($scored | Where-Object { $_.S -gt 0 } | Sort-Object S -Descending | Select-Object -First 12 | ForEach-Object { $_.T })
    if ($hit.Count -lt 2) { return $all }
    return $hit
}

function NA-AgentAsk([string]$Text) {
    $n = $script:NA_History.Count
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $model = $script:NA_State.Config.Model
    [void]$script:NA_History.Add([ordered]@{ role = 'user'; content = $Text })
    $tools = @(NA-RelevantTools $Text @(NA-ToolsSchema)) + @(NA-MetaTools)
    $rescues = 0
    $script:NA_Abort = $false
    try {
        $fc = NA-ForcedTool $Text
        if ($fc) {
            NA-Panel 'DECISION AUTOMATICA' @("accion: $($fc.name)", 'motivo: pregunta sobre el AP conectado con un archivo de referencia cargado') 'Blue'
            [void]$script:NA_History.Add([ordered]@{ role = 'assistant'; content = ''; tool_calls = @([ordered]@{ function = [ordered]@{ name = $fc.name; arguments = $fc.args } }) })
            $fo = NA-Dispatch $fc.name $fc.args
            [void]$script:NA_History.Add([ordered]@{ role = 'tool'; tool_name = $fc.name; content = [string]$fo })
        }
        for ($step = 0; $step -lt [int]$script:NA_State.Config.MaxSteps; $step++) {
            NA-Info "  ... $model esta pensando (Ctrl+C cancela)"
            $msgs = @([ordered]@{ role = 'system'; content = ($script:NA_System + (NA-FilesContext)) }) + @($script:NA_History)
            $msg = NA-Chat $msgs $tools
            $calls = @($msg['tool_calls'] | Where-Object { $_ })
            $entry = [ordered]@{ role = 'assistant'; content = [string]$msg['content'] }
            if ($calls.Count -gt 0) { $entry['tool_calls'] = $calls }
            [void]$script:NA_History.Add($entry)
            if ($calls.Count -eq 0 -and $rescues -lt 2) {
                $rs = NA-RescueToolText ([string]$entry.content) $Text
                if ($rs) {
                    $rescues++
                    if ($rs.Call) {
                        NA-Info "  (el modelo escribio la accion '$($rs.Call.name)' en vez de llamarla: se ejecuta)" 'DarkGray'
                        $entry['content'] = ''
                        $calls = @([ordered]@{ function = [ordered]@{ name = $rs.Call.name; arguments = $rs.Call.args } })
                        $entry['tool_calls'] = $calls
                    } else {
                        [void]$script:NA_History.Add([ordered]@{ role = 'user'; content = $rs.Nudge })
                        continue
                    }
                }
            }
            if ($calls.Count -eq 0) {
                $c = $entry.content; if (-not $c) { $c = '(sin respuesta)' }
                NA-Panel "RESPUESTA DE $model" @($c) 'Green'
                NA-Info ('  {0} - {1:N1}s - {2} paso(s)' -f $model, $sw.Elapsed.TotalSeconds, ($step + 1))
                return
            }
            if ($entry.content) { NA-Panel "COMENTARIO DE $model" @($entry.content) 'DarkCyan' }
            foreach ($c in $calls) {
                $fn = $c['function']
                $name = [string]$fn['name']; $ar = $fn['arguments']
                if ($ar -is [string]) { try { $ar = NA-ToHash ($ar | ConvertFrom-Json) } catch { $ar = @{} } }
                if (-not $ar) { $ar = [ordered]@{} }
                $desc = ''; if ($script:NA_Actions.Contains($name)) { $desc = $script:NA_Actions[$name]['description'] }
                $aj = ConvertTo-Json -InputObject $ar -Compress -Depth 6
                NA-Panel "DECISION DEL MODELO ($model)" @("accion: $name", "parametros: $aj", $desc) 'Blue'
                $out = NA-Dispatch $name $ar
                [void]$script:NA_History.Add([ordered]@{ role = 'tool'; tool_name = $name; content = [string]$out })
            }
        }
        NA-Info 'Limite de pasos alcanzado.' 'Yellow'
    } catch {
        if ($script:NA_History.Count -gt $n) { $script:NA_History.RemoveRange($n, $script:NA_History.Count - $n) }
        throw
    } finally { NA-Trim }
}

function NA-ReplCommand([string]$Line) {
    $rest = ''
    $cmd = $Line.Substring(1)
    $sp = $cmd.IndexOf(' ')
    if ($sp -ge 0) { $rest = $cmd.Substring($sp + 1).Trim(); $cmd = $cmd.Substring(0, $sp) }
    $cmd = $cmd.ToLower()
    $na_alias = @{ help = 'ayuda'; actions = 'acciones'; add = 'anadir'; delete = 'borrar'; risk = 'riesgo'; tools = 'herramientas'; install = 'instalar'; file = 'archivo'; files = 'archivos'; use = 'usar'; remove = 'quitar'; models = 'modelos'; interface = 'interfaz'; detail = 'detalle'; new = 'nuevo' }
    if ($na_alias.ContainsKey($cmd)) { $cmd = $na_alias[$cmd] }
    switch ($cmd) {
        'ayuda' { NA-Panel 'AYUDA' $script:NA_Help 'Cyan' }
        { $_ -in 'rapido', 'quick', 'menu' } { NA-QuickMenu }
        'acciones' {
            $rows = @($script:NA_Actions.Values | ForEach-Object { $d = [string]$_['description']; if ($d.Length -gt 80) { $d = $d.Substring(0, 80) }; [ordered]@{ accion = $_['name']; tipo = $_['type']; riesgo = $_['risk']; descripcion = $d } })
            NA-Panel "$($rows.Count) ACCIONES" (NA-ColTable $rows @()) 'Cyan'
        }
        { $_ -in 'anadir', ('a' + [char]0xF1 + 'adir') } { $s = NA-Teach ''; if ($s) { [void](NA-Review $s) } }
        'borrar' { try { NA-RemoveAction $rest; NA-Info "Accion '$rest' eliminada." 'Green' } catch { NA-Info $_.Exception.Message 'Red' } }
        'riesgo' {
            $p = $rest -split '\s+'
            if ($p.Count -ge 2 -and $script:NA_Actions.Contains($p[0]) -and $p[1] -in 'safe', 'confirm') { NA-SetRisk $p[0] $p[1]; NA-Info "'$($p[0])' ahora es '$($p[1])'." 'Green' }
            else { NA-Info 'Uso: /riesgo <nombre> safe|confirm' 'Red' }
        }
        'herramientas' {
            $rows = @((NA-Catalog).Values | ForEach-Object { $p = NA-FindTool $_; $st = 'no instalada'; if ($p) { $st = "instalada: $p" }; [ordered]@{ id = $_['id']; herramienta = $_['name']; licencia = $_['license']; estado = $st } })
            NA-Panel 'HERRAMIENTAS EXTERNAS (solo software libre, via winget)' (NA-ColTable $rows @()) 'Cyan'
        }
        'instalar' { if ($rest) { [void](NA-InstallByName $rest) } else { NA-Info 'Uso: /instalar <nombre>' 'Red' } }
        'archivo' { if ($rest) { try { [void](NA-FileAdd $rest) } catch { NA-Info $_.Exception.Message 'Red' } } else { NA-Info 'Uso: /archivo <ruta>  (txt, csv, tsv, xlsx, docx, json, log...)' 'Red' } }
        'archivos' { NA-FilesShow }
        'api' { try {
            if ($rest -match '^\d+$') { NA-ApiRun ([int]$rest) }
            elseif ($rest -and (NA-ConsoleFromText $rest) -gt 0) { NA-ApiRun (NA-ConsoleFromText $rest) }
            elseif ($rest -match '^[A-Za-z0-9_\-]{20,}$') { [void](NA-ExtractApiKey "/api $rest") }
            else { NA-ApiShow } } catch { NA-Info $_.Exception.Message 'Red' } }
        'meraki' { try { NA-MerakiSetKey $rest } catch { NA-Info $_.Exception.Message 'Red' } }
        'usar' { try { NA-FileUse $rest } catch { NA-Info $_.Exception.Message 'Red' } }
        'quitar' { if ($rest) { try { NA-FileRemove $rest } catch { NA-Info $_.Exception.Message 'Red' } } else { NA-Info 'Uso: /quitar <n|nombre>  (ver /archivos)' 'Red' } }
        'modelos' { [void](NA-ListModels) }
        'interfaz' { if ($rest) { [void](NA-SelectIface $rest) } else { NA-IfaceMenu } }
        'interfaces' { NA-IfaceMenu $true }
        'modelo' { if ($rest) { [void](NA-SwitchModel $rest) } else { NA-SetupLlm $true $true } }
        'url' { if ($rest) { NA-SwitchUrl $rest } else { Write-Host (NA-OllamaUrl) } }
        'detalle' {
            if ($rest) { $script:NA_State.Config.Detail = ($rest.ToLower() -in 'on', 'si', 's', '1', 'true') } else { $script:NA_State.Config.Detail = -not $script:NA_State.Config.Detail }
            NA-SaveState
            NA-Info "Detalle $(if ($script:NA_State.Config.Detail) { 'activado' } else { 'desactivado' })." 'Green'
        }
        'config' { Write-Host (ConvertTo-Json -InputObject $script:NA_State.Config -Depth 4) }
        'nuevo' { $script:NA_History.Clear(); NA-Info 'Conversacion reiniciada.' 'Green' }
        'selftest' { [void](NA-SelfTest) }
        default { NA-Info 'Comando desconocido. /ayuda' 'Red' }
    }
}

function NA-Banner {
    $adm = 'no'; if (NA-IsAdmin) { $adm = 'si' }
    $nm = 'no'; if (NA-FindNmap) { $nm = 'si' }
    $ifs = $script:NA_State.Config.Iface; if (-not $ifs) { $ifs = 'todas' }
    NA-Panel "NETAGENT $($script:NA_Version)" @("Modelo : $($script:NA_State.Config.Model)", "Ollama : $(NA-OllamaUrl)", "Interfaz: $ifs   Acciones: $($script:NA_Actions.Count)   Admin: $adm   nmap: $nm", '/ayuda comandos | /salir cierra todo | Ctrl+C cancela la accion en curso') 'Cyan'
}

# ============================================================================
# AUTOTEST (sin red ni Ollama): valida parsers, plantillas y utilidades
# ============================================================================
function NA-SelfTest {
    $script:NA_TestFail = 0
    function T([string]$n, $cond) {
        $ok = $false; try { $ok = [bool]$cond } catch {}
        if ($ok) { Write-Host "  [OK]   $n" -ForegroundColor Green } else { Write-Host "  [FALLO] $n" -ForegroundColor Red; $script:NA_TestFail++ }
    }
    Write-Host 'NetAgent autotest' -ForegroundColor Cyan
    $c = NA-ParseCidr '192.168.1.0/24'
    T 'ParseCidr /24' ($c.Size -eq 256)
    T 'IsPrivateIp 10.1.2.3' (NA-IsPrivateIp (NA-IpToUInt '10.1.2.3'))
    T 'IsPrivateIp 8.8.8.8 = false' (-not (NA-IsPrivateIp (NA-IpToUInt '8.8.8.8')))
    T 'UIntToIp roundtrip' ((NA-UIntToIp (NA-IpToUInt '172.16.5.9')) -eq '172.16.5.9')
    T 'Freq canal 36 = 5180' ((NA-Freq 36 '5 GHz') -eq 5180)
    T 'Freq canal 6 = 2437' ((NA-Freq 6 '2.4 GHz') -eq 2437)
    $es = "Nombre : Wi-Fi`nDescripci$([char]0xF3)n : Intel AX200`nDirecci$([char]0xF3)n f$([char]0xED)sica : aa-bb-cc-dd-ee-ff`nEstado : conectado`nSSID : Casa`nBSSID : 12:34:56:78:9a:bc`nTipo de radio : 802.11ax`nBanda : 5 GHz`nCanal : 36`nSe$([char]0xF1)al : 90%`n"
    $i = @(NA-ParseIfaces $es)
    T 'ParseIfaces ES' ($i.Count -eq 1 -and $i[0]['ssid'] -eq 'Casa' -and $i[0]['bssid'] -eq '12:34:56:78:9a:bc' -and $i[0]['channel'] -eq '36')
    $en = "SSID 1 : Casa`n    Network type : Infrastructure`n    Authentication : WPA2-Personal`n    BSSID 1 : 12:34:56:78:9a:bc`n         Signal : 80%`n         Radio type : 802.11ax`n         Band : 5 GHz`n         Channel : 36`n    BSSID 2 : 12:34:56:78:9a:bd`n         Signal : 60%`n         Band : 2.4 GHz`n         Channel : 6`n"
    $n = @(NA-ParseNets $en)
    T 'ParseNets EN (2 BSSID)' ($n.Count -eq 2 -and $n[0]['ssid'] -eq 'Casa' -and $n[1]['channel'] -eq '6' -and $n[0]['auth'] -eq 'WPA2-Personal')
    $ap = @(NA-ParseIfaces "Name : Wi-Fi`nGUID : 11111111-2222-3333-4444-555555555555`nState : connected`nSSID : Casa`nAP BSSID : 12:34:56:78:9a:bc`n")
    T 'ParseIfaces AP BSSID + GUID' ($ap.Count -eq 1 -and $ap[0]['bssid'] -eq '12:34:56:78:9a:bc' -and $ap[0]['guid'] -eq '11111111-2222-3333-4444-555555555555')
    $e = NA-WifiEnrich $n[0] '12:34:56:78:9a:bc'
    T 'WifiEnrich conectado/dBm' ($e['conectado'] -eq '*' -and $e['senal_dbm_aprox'] -eq -60 -and $e['frecuencia_mhz'] -eq 5180)
    $t = [ordered]@{ name = 'prueba_x'; description = 'x'; type = 'command'; shell = 'cmd'; command = 'ping {host}'; parameters = (NA-Schema ([ordered]@{ host = (NA-Prop 'string' 'h') }) @('host')) }
    $t = NA-ValidateAction $t
    T 'RenderCommand' ((NA-RenderCommand $t ([ordered]@{ host = '10.0.0.1' })) -eq 'ping 10.0.0.1')
    $bad = $false; try { [void](NA-RenderCommand $t ([ordered]@{ host = '1.1.1.1; calc' })) } catch { $bad = $true }
    T 'Anti-inyeccion' $bad
    T 'Faltan parametros' ((@(try { NA-CleanArgs $t ([ordered]@{}) } catch { 'err' }) -join '') -eq 'err')
    T 'Acciones por defecto validas' ((@(NA-DefaultActions | ForEach-Object { NA-ValidateAction (NA-ClonePlain $_) }).Count) -eq @(NA-DefaultActions).Count)
    T 'Catalogo nmap' ((NA-ResolveTool 'nmap')['winget'] -eq 'Insecure.Nmap')
    T 'InferRequires' ((NA-InferRequires ([ordered]@{ command = 'nmap -sn {r}' }))['requires'] -contains 'nmap')
    T 'ToHash JSON' ((NA-ToHash ('{"a":{"b":[1,2]}}' | ConvertFrom-Json))['a']['b'].Count -eq 2)
    T 'Render dict' ((NA-Render ([ordered]@{ a = 1; rows = @([ordered]@{ x = 1 }) })).Count -gt 1)
    T 'Fuzzy modelo' ((NA-FuzzyModel @('qwen2.5:7b', 'llama3.1:8b') 'qwen').One -eq 'qwen2.5:7b')
    T 'Regex interfaz' (('usa la interfaz wifi' -match $script:NA_ReIface) -and $Matches[1] -eq 'wifi')
    T 'Regex todas interfaces' ('usa todas las interfaces' -match $script:NA_ReIfaceAll)
    T 'Regex salir' ('cierra el programa' -match $script:NA_ReExit)
    T 'Regex cambio modelo' (('cambia de modelo a qwen' -match $script:NA_ReSwitch) -and $Matches[1] -eq 'qwen')
    $csv = "Nombre;Ubicacion;MAC;IP`n""AP, Sala 1"";Planta 1;90-B8-32-27-0E-58;10.0.0.5`nAP-Taller;Nave;e0cb.bc22.0c60;10.0.0.6`n"
    $sh = NA-TextSheet $csv 'csv'
    T 'CSV ; con comillas' ($sh.headers.Count -eq 4 -and $sh.rows.Count -eq 2 -and $sh.rows[0][0] -eq 'AP, Sala 1')
    T 'MACs en texto' ((NA-MacsIn 'x 90-B8-32-27-0E-58 y e0cb.bc22.0c60 z').Count -eq 2)
    T 'MacRel exacta/bloque/parcial' ((NA-MacRel '90b832270e58' '90b832270e58').level -eq 3 -and (NA-MacRel '90b832270e58' '90b832270e5a').level -eq 2 -and (NA-MacRel 'e0cbbc220c60' 'e253ad220c66').level -eq 1 -and (NA-MacRel 'e0cbbc220c60' '112233445566').level -eq 0)
    try {
        Add-Type -AssemblyName System.IO.Compression
        $tx = Join-Path ([IO.Path]::GetTempPath()) ('na_t_' + [guid]::NewGuid().ToString('N') + '.xlsx')
        $zf = [IO.File]::Open($tx, [IO.FileMode]::Create)
        $za = New-Object IO.Compression.ZipArchive($zf, [IO.Compression.ZipArchiveMode]::Create)
        $add = { param($n, $c) $en = $za.CreateEntry($n); $w = New-Object IO.StreamWriter($en.Open(), (New-Object Text.UTF8Encoding($false))); $w.Write($c); $w.Close() }
        & $add 'xl/workbook.xml' '<workbook xmlns="x" xmlns:r="r"><sheets><sheet name="APs" sheetId="1" r:id="rId1"/></sheets></workbook>'
        & $add 'xl/_rels/workbook.xml.rels' '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>'
        & $add 'xl/sharedStrings.xml' '<sst><si><t>Nombre</t></si><si><t>MAC</t></si><si><t>Sala &amp; Co</t></si><si><r><t>E2:53:AD:22:0C:60</t></r></si></sst>'
        & $add 'xl/worksheets/sheet1.xml' '<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row><row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>42</v></c><c r="C2" t="s"><v>3</v></c></row></sheetData></worksheet>'
        $za.Dispose(); $zf.Dispose()
        $xs = @(NA-ReadXlsx $tx)
        Remove-Item -LiteralPath $tx -Force -ErrorAction SilentlyContinue
        T 'Lector xlsx (hojas, compartidas, columnas vacias)' ($xs.Count -eq 1 -and $xs[0].name -eq 'APs' -and $xs[0].rows.Count -eq 1 -and $xs[0].rows[0][0] -eq 'Sala & Co' -and $xs[0].rows[0][1] -eq '42' -and $xs[0].rows[0][2] -eq 'E2:53:AD:22:0C:60' -and $xs[0].headers[2] -eq 'MAC')
    } catch { T "Lector xlsx: $($_.Exception.Message)" $false }
    $ck = NA-ColKinds (NA-TextSheet "name;serial_number;tags;notes;status`nAP-1;Q2AB-1;a;b;online`nAP-2;Q2AB-2;;;offline`n" 'x')
    T 'Tipos de columna (sin MAC/IP)' ((@($ck | Where-Object { $_.kind -in 'MAC', 'IP' })).Count -eq 0 -and ($ck | Where-Object { $_.name -eq 'serial_number' }).kind -eq 'serie' -and ($ck | Where-Object { $_.name -eq 'name' }).kind -eq 'nombre')
    $ck2 = NA-ColKinds (NA-TextSheet "name;mac;lan_ip`nAP-1;e0:cb:bc:22:0c:60;10.0.0.5`nAP-2;aa:bb:cc:dd:ee:01;10.0.0.6`n" 'x')
    T 'Tipos de columna (MAC/IP)' (($ck2 | Where-Object { $_.name -eq 'mac' }).kind -eq 'MAC' -and ($ck2 | Where-Object { $_.name -eq 'lan_ip' }).kind -eq 'IP')
    $r = NA-RunShell 'Write-Output hola' 'powershell' 30
    T 'RunShell powershell' ($r.stdout -eq 'hola')
    if ($script:NA_TestFail -eq 0) { Write-Host 'Autotest: TODO OK' -ForegroundColor Green } else { Write-Host "Autotest: $($script:NA_TestFail) fallo(s)" -ForegroundColor Red }
    return ($script:NA_TestFail -eq 0)
}

# ============================================================================
# PUNTO DE ENTRADA
# ============================================================================
# ============================================================================
# NetAgent WITHOUT AI: predefined actions + presets (saved action + values)
# ============================================================================
$script:NA_Web = $false
$script:NA_AutoYes = $false
$script:NA_Groups = [ordered]@{
    'Local network'              = @('local_networks', 'public_ip', 'list_interfaces', 'adapters_status', 'adapter_traffic', 'ipconfig_all', 'routing_table', 'gateway_check', 'arp_table')
    'Wi-Fi'                  = @('wifi_info', 'wifi_profiles', 'lookup_connected_ap', 'meraki_find_ap')
    'Discovery'         = @('ping_sweep', 'discover_network', 'scan_network_detailed', 'port_scan', 'wake_on_lan')
    'Diagnostics'            = @('ping_host', 'traceroute', 'path_mtu', 'test_port', 'http_check', 'internet_check')
    'DNS'                    = @('dns_lookup', 'dns_lookup_server', 'reverse_dns', 'dns_servers', 'flush_dns')
    'Connections and security' = @('listening_ports', 'active_connections', 'firewall_status', 'smb_shares')
    'Files'               = @('list_files', 'read_file', 'search_files')
}

function NA-GroupOf([string]$Name) {
    foreach ($g in $script:NA_Groups.Keys) { if ($script:NA_Groups[$g] -contains $Name) { return $g } }
    return 'Other'
}

function NA-BuiltinPresets {
    return @(
        [ordered]@{ name = 'Mi Wi-Fi: AP, BSSID y senal'; action = 'wifi_info'; args = [ordered]@{}; builtin = $true },
        [ordered]@{ name = 'Hay internet?'; action = 'internet_check'; args = [ordered]@{}; builtin = $true },
        [ordered]@{ name = 'Mis IPs publicas'; action = 'public_ip'; args = [ordered]@{}; builtin = $true },
        [ordered]@{ name = 'Equipos vivos de mi red'; action = 'ping_sweep'; args = [ordered]@{}; builtin = $true },
        [ordered]@{ name = 'Ping a 8.8.8.8'; action = 'ping_host'; args = [ordered]@{ host = '8.8.8.8' }; builtin = $true },
        [ordered]@{ name = 'Resolver google.com'; action = 'dns_lookup'; args = [ordered]@{ name = 'google.com' }; builtin = $true }
    )
}

# All presets: built-in first, then the user's (a user preset with the same name wins).
function NA-AllPresets {
    $user = @(@($script:NA_State.Presets) | Where-Object { $_ -and $_['name'] -and $_['action'] })
    $names = @($user | ForEach-Object { [string]$_['name'] })
    $l = @(NA-BuiltinPresets | Where-Object { $names -notcontains $_['name'] -and $script:NA_Actions.Contains($_['action']) })
    return @($l) + @($user | Where-Object { $script:NA_Actions.Contains([string]$_['action']) })
}

function NA-PresetSave([string]$Name, [string]$Action, $ArgsIn) {
    $n = ConvertTo-SafeText $Name 40
    if (-not $n) { throw 'El preset necesita un nombre.' }
    if (-not $script:NA_Actions.Contains($Action)) { throw "La accion '$Action' no existe." }
    $h = [ordered]@{}
    if ($ArgsIn) { foreach ($k in @($ArgsIn.Keys)) { if ($null -ne $ArgsIn[$k] -and "$($ArgsIn[$k])" -ne '') { $h[[string]$k] = [string]$ArgsIn[$k] } } }
    $script:NA_State.Presets = @(@($script:NA_State.Presets) | Where-Object { $_ -and $_['name'] -ne $n }) + @([ordered]@{ name = $n; action = $Action; args = $h })
    NA-SaveState
    return $n
}

function NA-PresetDelete([string]$Name) {
    $before = @($script:NA_State.Presets).Count
    $script:NA_State.Presets = @(@($script:NA_State.Presets) | Where-Object { $_ -and $_['name'] -ne $Name })
    if (@($script:NA_State.Presets).Count -eq $before) { throw "No hay un preset propio llamado '$Name'." }
    NA-SaveState
}

# Asks the parameters of an action one by one (ENTER = default / skip, ! = cancel). Returns $null when cancelled.
function NA-QuickArgs($a, $Defaults = $null) {
    $props = $a['parameters']['properties']
    $req = @($a['parameters']['required'])
    $o = [ordered]@{}
    if ($null -eq $props -or $props.Count -eq 0) { return $o }
    Write-Host '  (ENTER = valor por defecto / omitir,  ! = cancelar)' -ForegroundColor DarkGray
    foreach ($k in $props.Keys) {
        $p = $props[$k]
        $d = ''
        if ($Defaults -and $Defaults.Contains($k)) { $d = [string]$Defaults[$k] } elseif ($p['default']) { $d = [string]$p['default'] }
        $isReq = $req -contains $k
        $en = ''; if ($p['enum']) { $en = ' (' + (@($p['enum']) -join '|') + ')' }
        while ($true) {
            $suf = ''; if ($d) { $suf = " [$d]" } elseif (-not $isReq) { $suf = ' [opcional]' }
            Write-Host ("  {0}{1}{2}" -f $k, $en, $suf) -ForegroundColor Yellow
            if ($p['description']) { Write-Host ("    " + [string]$p['description']) -ForegroundColor DarkGray }
            $v = ([string](Read-Host '  >')).Trim()
            if ($v -eq '!') { return $null }
            if ($v -eq '') { $v = $d }
            if ($v -eq '' -and $isReq) { Write-Host '    Obligatorio.' -ForegroundColor Red; continue }
            break
        }
        if ($v -ne '') { $o[$k] = $v }
    }
    return $o
}

function NA-QuickRun([string]$Name, $ArgsIn) {
    NA-CtrlC $true
    try { [void](NA-Dispatch $Name $ArgsIn) }
    catch {
        if ($_.Exception.Message -like 'Cancelado*') { NA-KillAll; $script:NA_Abort = $false; NA-Info 'Interrumpido.' 'Yellow' }
        else { NA-Info "Error: $($_.Exception.Message)" 'Red' }
    }
    finally { NA-CtrlC $false; $script:NA_Abort = $false }
}

function NA-QuickMenu {
    $filter = ''
    while ($true) {
        Show-Header
        Show-PageTitle 'NETAGENT - ACCIONES RAPIDAS (sin IA)'
        $pre = @(NA-AllPresets)
        $all = @(NA-SortedActions)
        if ($filter) { $f = $filter.ToLower(); $all = @($all | Where-Object { ((NA-TitleOf $_) + ' ' + [string]$_['name'] + ' ' + (NA-DescOf $_)).ToLower().Contains($f) }) }
        if ($pre.Count -gt 0 -and -not $filter) {
            Write-Host '  PRESETS  (P1, P2... para ejecutar)' -ForegroundColor Cyan
            for ($i = 0; $i -lt $pre.Count; $i++) {
                $p = $pre[$i]; $ar = ''
                if ($p['args'] -and $p['args'].Count) { $ar = '  ' + ((@($p['args'].Keys) | ForEach-Object { "$_=$($p['args'][$_])" }) -join ' ') }
                $tag = ''; if (-not $p['builtin']) { $tag = ' *' }
                Write-Host ("   P{0,-3}{1}{2}" -f ($i + 1), $p['name'], $tag) -ForegroundColor Green -NoNewline
                Write-Host ("  -> {0}{1}" -f (NA-TitleOf $script:NA_Actions[[string]$p['action']]), $ar) -ForegroundColor DarkGray
            }
            Write-Host '   (* = tuyo, D<n> lo borra)' -ForegroundColor DarkGray
            Write-Host ''
        }
        $list = New-Object System.Collections.ArrayList
        $groups = [ordered]@{}
        foreach ($a in $all) { $g = NA-GroupOf $a['name']; if (-not $groups.Contains($g)) { $groups[$g] = New-Object System.Collections.ArrayList }; [void]$groups[$g].Add($a) }
        foreach ($g in (@($script:NA_Groups.Keys) + 'Other')) {
            if (-not $groups.Contains($g)) { continue }
            Write-Host ("  {0}" -f $g.ToUpper()) -ForegroundColor Cyan
            foreach ($a in $groups[$g]) {
                [void]$list.Add($a)
                $rk = ''; if ($a['risk'] -ne 'safe') { $rk = ' [!]' }
                $kd = ''; $kk = NA-KindOf $a['name']; if ($kk -ne 'default') { $kd = " ($kk)" }
                Write-Host ("   {0,3}  {1}" -f $list.Count, (NA-TitleOf $a)) -ForegroundColor Yellow -NoNewline
                Write-Host ("{0}{1}" -f $kd, $rk) -ForegroundColor DarkGray
            }
        }
        if ($list.Count -eq 0) { Write-Host '  Nada coincide con el filtro.' -ForegroundColor Yellow }
        Write-Host ''
        Write-Host '  [n] ejecutar accion  [Pn] preset  [Dn] borrar preset  [texto] filtrar  [L] quitar filtro  [A] opciones avanzadas  [V] volver   ([!] = pide confirmacion)' -ForegroundColor DarkGray
        $in = ([string](Read-Host '  >')).Trim()
        if ($in -eq '') { continue }
        if ($in -match '^(?i:v|0|salir|exit)$') { return }
        if ($in -match '^(?i:l)$') { $filter = ''; continue }
        if ($in -match '^(?i:a)$') { NA-AdvMenu; continue }
        $a = $null; $pv = $null; $fromPreset = $null
        if ($in -match '^(?i:p)(\d+)$') {
            $ix = [int]$Matches[1] - 1
            if ($ix -ge 0 -and $ix -lt $pre.Count) { $fromPreset = $pre[$ix]; $a = $script:NA_Actions[[string]$fromPreset['action']]; $pv = $fromPreset['args'] }
        } elseif ($in -match '^(?i:d)(\d+)$') {
            $ix = [int]$Matches[1] - 1
            if ($ix -ge 0 -and $ix -lt $pre.Count -and -not $pre[$ix]['builtin']) {
                if (NA-Confirm "Borrar el preset '$($pre[$ix]['name'])'?") { try { NA-PresetDelete ([string]$pre[$ix]['name']) } catch { NA-Info $_.Exception.Message 'Red'; Start-Sleep -Seconds 1 } }
            } else { NA-Info 'Solo se pueden borrar tus presets (marcados con *).' 'Yellow'; Start-Sleep -Seconds 1 }
            continue
        } elseif ($in -match '^\d+$') {
            $ix = [int]$in - 1
            if ($ix -ge 0 -and $ix -lt $list.Count) { $a = $list[$ix] }
        } else { $filter = $in; continue }
        if (-not $a) { NA-Info 'Opcion no valida.' 'Yellow'; Start-Sleep -Seconds 1; continue }
        Write-Host ''
        Write-Host ("  {0}" -f (NA-TitleOf $a)) -ForegroundColor Cyan
        Write-Host ("  {0}" -f (NA-DescOf $a)) -ForegroundColor DarkGray
        $ask = $true
        if ($fromPreset) {
            if ($pv -and $pv.Count) { Write-Host ('  Valores del preset: ' + ((@($pv.Keys) | ForEach-Object { "$_=$($pv[$_])" }) -join '  ')) -ForegroundColor Gray }
            $r = ([string](Read-Host '  ENTER = ejecutar, E = cambiar valores, ! = cancelar')).Trim()
            if ($r -eq '!') { continue }
            $ask = ($r -match '^(?i:e)$')
        }
        if ($ask) { $av = NA-QuickArgs $a $pv; if ($null -eq $av) { continue } } else { $av = $pv }
        NA-QuickRun $a['name'] $av
        if ($ask -and $av -and $av.Count -gt 0) {
            if (NA-Confirm 'Guardar estos valores como preset?') {
                $dn = ([string](Read-Host ("  Nombre del preset [" + $(if ($fromPreset) { $fromPreset['name'] } else { $a['name'] }) + ']'))).Trim()
                if (-not $dn) { $dn = $(if ($fromPreset) { [string]$fromPreset['name'] } else { [string]$a['name'] }) }
                try { [void](NA-PresetSave $dn $a['name'] $av); NA-Info "Preset '$dn' guardado." 'Green' } catch { NA-Info $_.Exception.Message 'Red' }
            }
        }
        [void](Read-Host '  ENTER para continuar')
    }
}

# ---- Advanced options: create / edit / duplicate / delete actions (console) ----
function NA-AskField([string]$Label, [string]$Cur, [bool]$Multi = $false) {
    $sfx = ''; if ($Cur) { $sfx = " [$Cur]" }
    $v = ([string](Read-Host ("  $Label$sfx (ENTER = keep)"))).Trim()
    if ($v -eq '') { return $Cur }
    if ($v -eq '-') { return '' }
    return $v
}
function NA-EditActionConsole([string]$Orig) {
    $base = $null; if ($Orig) { $base = $script:NA_Actions[$Orig] }
    $isNew = -not $base
    $type = 'command'; if ($base) { $type = [string]$base['type'] }
    Write-Host ''
    Write-Host ($(if ($isNew) { '  NEW ACTION' } else { "  EDIT: $(NA-TitleOf $base)" })) -ForegroundColor Cyan
    Write-Host '  (ENTER keeps the value, - empties it, ! cancels at the name)' -ForegroundColor DarkGray
    $spec = [ordered]@{}
    $nm = $Orig
    if ($isNew -or -not (NA-IsDefaultName $Orig)) { $nm = NA-AskField 'Internal name (lowercase, digits, _)' $Orig; if ($nm -eq '!') { return } }
    $spec['name'] = $nm
    $spec['title'] = NA-AskField 'Title (what the user sees)' $(if ($base) { NA-TitleOf $base } else { '' })
    $spec['description'] = NA-AskField 'Description (what it does; the AI uses it)' $(if ($base) { [string]$base['description'] } else { '' })
    $spec['risk'] = NA-AskField 'Risk (safe | confirm)' $(if ($base) { [string]$base['risk'] } else { 'confirm' })
    if ($type -eq 'command') {
        $spec['shell'] = NA-AskField 'Shell (powershell | cmd)' $(if ($base) { [string]$base['shell'] } else { 'powershell' })
        Write-Host '  Use {name} placeholders in the command: each one becomes a parameter.' -ForegroundColor DarkGray
        $spec['command'] = NA-AskField 'Command' $(if ($base) { [string]$base['command'] } else { '' })
        $spec['timeout'] = NA-AskField 'Timeout in seconds' $(if ($base -and $base['timeout']) { [string]$base['timeout'] } else { '120' })
    } else { Write-Host "  Built-in code ($($base['function'])): it cannot be edited; duplicate it to change title, description, risk or parameters." -ForegroundColor DarkGray }
    # parameters: keep the existing ones, add the new placeholders, then offer to describe them
    $tmp = [ordered]@{ type = $type; command = [string]$spec['command']; parameters = $(if ($base) { NA-ClonePlain $base['parameters'] } else { $null }) }
    $tmp = NA-EnsureParams $tmp
    $ptxt = NA-ParamsToText $tmp
    if ($ptxt) {
        Write-Host '  Parameters (name | type | required | description):' -ForegroundColor Gray
        foreach ($l in ($ptxt -split "`n")) { Write-Host "    $l" -ForegroundColor DarkGray }
        if (NA-Confirm 'Edit the parameters?') {
            $out = @()
            foreach ($l in ($ptxt -split "`n")) {
                $f = @($l -split '\|', 4 | ForEach-Object { $_.Trim() })
                $d = NA-AskField "  $($f[0]) - description" $f[3]
                $rq = $(if (NA-Confirm "  Is $($f[0]) required?" ($f[2] -eq 'required')) { 'required' } else { 'optional' })
                $out += "$($f[0]) | $($f[1]) | $rq | $d"
            }
            $ptxt = $out -join "`n"
        }
    }
    $spec['params'] = $ptxt
    try { $n2 = NA-ActionSave $spec $Orig; NA-Info "Saved: $n2" 'Green' } catch { NA-Info "Not saved: $($_.Exception.Message)" 'Red' }
    Start-Sleep -Milliseconds 800
}
function NA-AdvMenu {
    while ($true) {
        Show-Header
        Show-PageTitle 'NETAGENT - ADVANCED OPTIONS'
        Write-Host '  Create, edit, duplicate or delete actions. They are saved in the app, exported and imported with the NetAgent settings, and the AI can use them.' -ForegroundColor DarkGray
        Write-Host ''
        $list = @(NA-SortedActions)
        for ($i = 0; $i -lt $list.Count; $i++) {
            $kk = NA-KindOf $list[$i]['name']; $kd = ''; if ($kk -ne 'default') { $kd = " ($kk)" }
            Write-Host ("   {0,3}  {1}" -f ($i + 1), (NA-TitleOf $list[$i])) -ForegroundColor Yellow -NoNewline
            Write-Host ("{0}  [{1}]" -f $kd, $list[$i]['name']) -ForegroundColor DarkGray
        }
        $dl = @($script:NA_State.Deleted).Count
        Write-Host ''
        Write-Host ("  [N] new  [E n] edit  [C n] duplicate  [D n] delete  [R n] restore the original  [A] bring back deleted built-ins ($dl)  [V] back") -ForegroundColor DarkGray
        $in = ([string](Read-Host '  >')).Trim()
        if ($in -eq '' ) { continue }
        if ($in -match '^(?i:v|0)$') { return }
        if ($in -match '^(?i:n)$') { NA-EditActionConsole ''; continue }
        if ($in -match '^(?i:a)$') { NA-RestoreDeleted; continue }
        if ($in -match '^(?i:([ecdr])\s*(\d+))$') {
            $cmd = $Matches[1].ToLower(); $ix = [int]$Matches[2] - 1
            if ($ix -lt 0 -or $ix -ge $list.Count) { NA-Info 'Not valid.' 'Yellow'; Start-Sleep -Seconds 1; continue }
            $nm = [string]$list[$ix]['name']
            try {
                switch ($cmd) {
                    'e' { NA-EditActionConsole $nm }
                    'c' {
                        $new = ([string](Read-Host "  Internal name of the copy [${nm}_copy]")).Trim(); if (-not $new) { $new = "${nm}_copy" }
                        NA-ActionDuplicate $nm $new; NA-Info "Copy created: $new (edit it to change what it does)." 'Green'; Start-Sleep -Seconds 1
                    }
                    'd' { if (NA-Confirm "Delete '$(NA-TitleOf $list[$ix])'?") { NA-RemoveAction $nm } }
                    'r' { NA-ActionReset $nm; NA-Info 'Original restored.' 'Green'; Start-Sleep -Seconds 1 }
                }
            } catch { NA-Info $_.Exception.Message 'Red'; Start-Sleep -Seconds 2 }
            continue
        }
        NA-Info 'Not valid.' 'Yellow'; Start-Sleep -Seconds 1
    }
}

# Catalog for the web interface (actions with their parameters + presets).
function NA-WebCatalog {
    if ($null -eq $script:NA_State) { NA-LoadState }
    if ($null -eq $script:NA_Actions) { NA-LoadActions }
    $acts = @(foreach ($a in @($script:NA_Actions.Values)) {
        $props = $a['parameters']['properties']; $req = @($a['parameters']['required'])
        [ordered]@{
            name = [string]$a['name']; title = (NA-TitleOf $a); group = (NA-GroupOf $a['name']); risk = [string]$a['risk']; description = (NA-DescOf $a)
            kind = (NA-KindOf $a['name']); type = [string]$a['type']; shell = [string]$a['shell']; command = [string]$a['command']; fn = [string]$a['function']; timeout = $(if ($a['timeout']) { [int]$a['timeout'] } else { 120 }); rawDesc = [string]$a['description']; paramsText = (NA-ParamsToText $a)
            props = @(foreach ($k in @($props.Keys)) { $p = $props[$k]; [ordered]@{ name = [string]$k; type = [string]$p['type']; description = [string]$p['description']; enum = @(@($p['enum']) | Where-Object { $_ } | ForEach-Object { [string]$_ }); required = ($req -contains $k) } })
        }
    })
    $pres = @(foreach ($p in @(NA-AllPresets)) { [ordered]@{ name = [string]$p['name']; action = [string]$p['action']; args = $p['args']; builtin = [bool]$p['builtin'] } })
    $acts = @($acts | Sort-Object @{ Expression = { NA-GroupRank $_.group } }, @{ Expression = { ([string]$_.title).ToLowerInvariant() } })
    return [ordered]@{ actions = $acts; presets = $pres }
}

function Invoke-NetAgent {
    [CmdletBinding()]
    param([string]$Once, [string]$Url, [string]$Model, [switch]$SelfTest, [switch]$NoAI)
    NA-LoadState
    NA-LoadActions
    if ($SelfTest) { return (NA-SelfTest) }
    if ($NoAI) { try { NA-QuickMenu } finally { NA-KillAll }; return }
    if ($Url) { if ($Url.StartsWith('http')) { $script:NA_State.Config.Url = $Url } else { $script:NA_State.Config.Url = 'http://' + $Url } }
    if ($Model) { $script:NA_State.Config.Model = $Model }
    $script:NA_Abort = $false
    $script:NA_History.Clear()
    try {
        NA-CtrlC $false
        try { NA-SetupLlm $false ([string]::IsNullOrEmpty($Once)) } catch { NA-Info $_.Exception.Message 'Red'; return }
        if ($Once) { NA-CtrlC $true; try { NA-AgentAsk $Once } catch { NA-Info $_.Exception.Message 'Red' }; return }
        NA-Banner
        if (-not $script:NA_State.Config.NmapAsked -and -not (NA-FindNmap)) {
            $script:NA_State.Config.NmapAsked = $true; NA-SaveState
            [void](NA-OfferInstall (NA-ResolveTool 'nmap') 'descubrimiento y escaneos detallados' $false)
        }
        while ($true) {
            NA-CtrlC $false
            Write-Host ''
            $line = NA-Ask 'tu> '
            if ($null -eq $line) { break }
            if (-not $line) { continue }
            if ($line -match $script:NA_ReExit) { break }
            NA-CtrlC $true
            try {
                $line = NA-ExtractApiKey $line
                if (-not $line) { continue }
                $line = NA-ExtractFiles $line
                if (-not $line -or $line -match '^(?i)(?:de\s+)?(?:esta\s+)?(?:lista|listado|archivo|fichero)?\s*$') { continue }
                if ($line.StartsWith('/')) { NA-ReplCommand $line }
                elseif (-not (NA-Shortcut $line)) { NA-AgentAsk $line }
            } catch {
                if ($_.Exception.Message -like 'Cancelado*') { NA-KillAll; $script:NA_Abort = $false; NA-Info 'Interrumpido.' 'Yellow' }
                else { NA-Info "Error: $($_.Exception.Message)" 'Red' }
            }
            $script:NA_Abort = $false
        }
    } finally {
        NA-CtrlC $false
        NA-KillAll
        $script:NA_Abort = $false
        NA-Info 'NetAgent cerrado (procesos hijos terminados).'
    }
}

# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
# ============================================================================
