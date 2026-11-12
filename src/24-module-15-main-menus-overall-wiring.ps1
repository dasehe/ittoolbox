# ============================================================================
# MODULE 15: MAIN MENUS - OVERALL WIRING
#
# Show-InstallAppsMenu   -> install submenu (selection / category / pack)
# Show-UninstallAppsMenu -> uninstall submenu (selection / pack)
# Show-CatalogDataMenu   -> Catalog (apps, categories, packs); Show-DataSyncMenu -> data and sync
# Show-NetAgentMenu / Show-ServicesMenu / Show-SettingsMenu / Show-AIMenu -> see Module 14f / 14e
# Show-MainMenu          -> the script's root menu
# ============================================================================

# -----------------------------------------------------------------------------
# INSTALL SUBMENU
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# UNINSTALL SUBMENU
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# MANAGEMENT PANEL
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# MAIN MENU (script root)
# -----------------------------------------------------------------------------
# ============================================================================
# ITTOOLBOX SETTINGS (main menu [S]) + STARTUP SYNC
# At start-up ITToolBox can compare the chosen sections (Apps, Scripts, Wake on LAN) with
# a source and either ASK you (full preview + confirmation, the same flow as a manual
# sync) or, in Auto mode, apply the SAFE changes by itself. Auto never removes anything,
# never applies apps that download installers or run remote scripts, and never applies
# script code: those always open the normal review. Auto only runs for https, local files
# or localhost; any other source falls back to asking.
# ============================================================================

# Source text for a section. Mode "Shared": ONE source for every section (the shared one, or
# the default catalog source). Mode "Section": each section uses its own source, or the
# default catalog source when it has none.
function Get-StartupSourceText {
    param([string]$Section)
    $s = $script:SyncSettings
    if ($s.StartupSourceMode -eq "Section") {
        $own = switch ($Section) { "Apps" { $s.StartupAppsUrl } "Scripts" { $s.StartupScriptsUrl } "WoL" { $s.StartupWolUrl } }
        if ($own) { return $own }
        return $s.DefaultUrl
    }
    if ($s.StartupSource) { return $s.StartupSource }
    return $s.DefaultUrl
}

# Short, human reason why a startup source did not answer.
function Get-StartupFailText {
    param([hashtable]$Src, [bool]$GotBytes)
    if ($GotBytes) { return "the source did not return valid JSON" }
    if ($Src.Kind -eq "File") { return "the file was not found or could not be read" }
    $u = $null
    if ([Uri]::TryCreate($Src.Value, [UriKind]::Absolute, [ref]$u)) {
        $hp = "$($u.Host):$($u.Port)"
        if (@("127.0.0.1", "localhost", "::1", "[::1]") -contains $u.Host) { return "the local server ($hp) is not running" }
        return "no answer from $hp"
    }
    return "the source does not answer"
}

# True when a source is safe for unattended (Auto) changes: https, a local file, or localhost.
function Test-AutoSafeSource {
    param([hashtable]$Src)
    if ($Src.Kind -eq "File") { return $true }
    $u = $null
    if (-not [Uri]::TryCreate($Src.Value, [UriKind]::Absolute, [ref]$u)) { return $false }
    if ($u.Scheme -eq "https") { return $true }
    return (@("127.0.0.1", "localhost", "::1", "[::1]") -contains $u.Host)
}

function Confirm-StartupReview {
    param([string]$Text)
    Write-Host "   $Text" -ForegroundColor Yellow
    return ((Read-Host "   Open the preview now? [Y/n]").Trim().ToUpper() -ne "N")
}

function Invoke-StartupApps {
    param([hashtable]$Src, $E, [bool]$Auto)
    $cat = ConvertFrom-CatalogObject -Json $E.Json
    if (-not $cat.Ok) { Write-Host "   Apps: not a usable catalog ($($cat.Error))" -ForegroundColor DarkYellow; return }
    if (-not ($cat.HasApps -or $cat.HasLists)) { Write-Host "   Apps: that source has no apps or packs." -ForegroundColor DarkGray; return }
    $plan = Get-CatalogPlan -Catalog $cat
    $nN = @($plan.NewApps).Count; $nC = @($plan.ChangedApps).Count; $pN = @($plan.NewPacks).Count; $pC = @($plan.ChangedPacks).Count
    if (($nN + $nC + $pN + $pC) -eq 0) { Write-Host "   Apps: up to date." -ForegroundColor Green; return }
    $sum = "apps +$nN new ~$nC changed | packs +$pN new ~$pC changed"
    if (-not $Auto) {
        Write-Host "   Apps: $sum" -ForegroundColor Yellow
        if (Confirm-StartupReview "The catalog differs from this PC.") { [void](Invoke-CatalogSync -Source $Src) }
        return
    }
    # Auto: only entries with no risk tag (no download, no remote script, no plain http)
    $okNew = @($plan.NewApps     | Where-Object { -not (Get-AppRiskTag $_) })
    $okChg = @($plan.ChangedApps | Where-Object { -not (Get-AppRiskTag $_.Remote) })
    $okPn  = @($plan.NewPacks     | Where-Object { $pk = $_; @($pk.Apps | Where-Object { Get-AppRiskTag $_ }).Count -eq 0 })
    $okPc  = @($plan.ChangedPacks | Where-Object { $pk = $_.Remote; @($pk.Apps | Where-Object { Get-AppRiskTag $_ }).Count -eq 0 })
    $review = ($nN - $okNew.Count) + ($nC - $okChg.Count) + ($pN - $okPn.Count) + ($pC - $okPc.Count)
    $applied = $okNew.Count + $okChg.Count + $okPn.Count + $okPc.Count
    if ($applied -gt 0) {
        Invoke-CatalogApply -Act @{ AddApps = $okNew; UpdateApps = $okChg; DeleteApps = @(); AddPacks = $okPn
                                    ReplacePacks = @($okPc | ForEach-Object { $_.Remote }); DeletePacks = @() }
        $a = $true; $l = $true
        if ($okNew.Count + $okChg.Count -gt 0) { $a = Save-AppsToScript }
        if ($okPn.Count + $okPc.Count -gt 0)   { $l = Save-ListsToScript }
        $script:SyncSettings.LastUrl  = $Src.Value
        $script:SyncSettings.LastSync = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        if ($review -eq 0) { $script:SyncSettings.LastHash = $E.Hash }
        [void](Save-SyncConfigToScript)
        Write-Host "   Apps: applied automatically - apps +$($okNew.Count) ~$($okChg.Count) | packs +$($okPn.Count) ~$($okPc.Count)$(if (-not ($a -and $l)) { '  [saving failed]' })" -ForegroundColor Green
    }
    if ($review -gt 0) {
        if (Confirm-StartupReview "$review item(s) download installers / run scripts / use plain http and need your review.") { [void](Invoke-CatalogSync -Source $Src) }
    }
}

function Invoke-StartupWol {
    param([hashtable]$Src, $E, [bool]$Auto)
    $p = ConvertFrom-WolObject -Json $E.Json
    if (-not $p.Ok -or -not $p.HasWol) { Write-Host "   WoL: that source has no Wake on LAN data." -ForegroundColor DarkGray; return }
    $pl = Get-WolImportPlan -P $p
    $n = @($pl.NewD).Count + @($pl.ChgD).Count + @($pl.NewP).Count + @($pl.ChgP).Count
    if ($n -eq 0) { Write-Host "   WoL: up to date." -ForegroundColor Green; return }
    $sum = "devices +$(@($pl.NewD).Count) new ~$(@($pl.ChgD).Count) changed | packs +$(@($pl.NewP).Count) new ~$(@($pl.ChgP).Count) changed"
    $fits = (@($script:WolDevices).Count + @($pl.NewD).Count -le $WOL_MAX_DEVICES) -and (@($script:WolPacks).Count + @($pl.NewP).Count -le $WOL_MAX_PACKS)
    if (-not $Auto -or -not $fits) {
        Write-Host "   WoL: $sum" -ForegroundColor Yellow
        if (Confirm-StartupReview "Wake on LAN data differs from this PC.") { [void](Invoke-WolImport -Source $Src) }
        return
    }
    $dropped = Invoke-WolApply -AddD $pl.NewD -UpdD $pl.ChgD -AddP $pl.NewP -UpdP $pl.ChgP
    if (Save-WolToScript) { Write-Host "   WoL: applied automatically - $sum" -ForegroundColor Green }
    else { Write-Host "   WoL: applied in memory, saving failed." -ForegroundColor Yellow }
    if ($dropped -gt 0) { Write-Host "   WoL: $dropped pack member(s) pointed to unknown devices and were left out." -ForegroundColor DarkYellow }
}

function Invoke-StartupScripts {
    param([hashtable]$Src, $E)
    $p = ConvertFrom-ScriptsObject -Json $E.Json
    if (-not $p.Ok -or -not $p.HasScripts) { Write-Host "   Scripts: that source has no scripts section." -ForegroundColor DarkGray; return }
    $local = @{}
    foreach ($x in $script:Scripts) { $local[$x.Name.ToLowerInvariant()] = $x }
    $new = 0; $chg = 0
    foreach ($r in $p.Scripts) {
        $k = $r.Name.ToLowerInvariant()
        if (-not $local.ContainsKey($k)) { $new++ }
        elseif (@(Get-ScriptDiff -L $local[$k] -R $r).Count -gt 0) { $chg++ }
    }
    if (($new + $chg) -eq 0) { Write-Host "   Scripts: up to date." -ForegroundColor Green; return }
    Write-Host "   Scripts: +$new new ~$chg changed (script code is never applied without your review)" -ForegroundColor Yellow
    if (Confirm-StartupReview "The script library differs from the source.") { [void](Invoke-ScriptsImport -Source $Src) }
}

# Runs at start-up (and from Settings -> test). -Force ignores the ON/OFF switch.
# ----------------------------------------------------------------------------
# AUTO-START of the local server at startup (Settings). Only when a startup source
# points to THIS PC; DDNS / internet / other LAN hosts are just synced normally.
# ----------------------------------------------------------------------------
function Get-LocalIPv4 {
    $r = @()
    try {
        foreach ($n in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($n.OperationalStatus -ne 'Up') { continue }
            foreach ($a in $n.GetIPProperties().UnicastAddresses) {
                if ($a.Address.AddressFamily -eq 'InterNetwork') { $r += $a.Address.ToString() }
            }
        }
    } catch { }
    return @($r | Select-Object -Unique)
}

# $true if the host name/IP is this PC (loopback, own name, own NIC IP, name resolving to one,
# or listed in Settings "treat as local").
function Test-LocalSyncHost {
    param([string]$HostName)
    $h = "$HostName".Trim().Trim('[', ']').ToLowerInvariant()
    if (-not $h) { return $false }
    if ($h -eq 'localhost' -or $h -eq '::1' -or $h -match '^127\.') { return $true }
    $own = @("$env:COMPUTERNAME".ToLowerInvariant())
    try { $own += [System.Net.Dns]::GetHostEntry('').HostName.ToLowerInvariant() } catch { }
    if ($own -contains $h -or $own -contains "$h.") { return $true }
    foreach ($x in @("$($script:SyncSettings.StartupLocalHosts)" -split '[,;\s]+' | Where-Object { $_ })) {
        if ($x.ToLowerInvariant() -eq $h) { return $true }
    }
    $ips = @(Get-LocalIPv4)
    if ($ips -contains $h) { return $true }
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($h, [ref]$ip)) {
        try {
            foreach ($a in [System.Net.Dns]::GetHostAddresses($h)) { if ($a.AddressFamily -eq 'InterNetwork' -and $ips -contains $a.ToString()) { return $true } }
        } catch { }
    }
    return $false
}

# Non-interactive server start (no prompts). Returns $true on success; state in $script:HttpSrv.

# Local sources among the selected sections: @{ Sec; Host; Port; Rel } (Rel = file path inside the served folder).
function Get-LocalStartupSources {
    param([string[]]$Secs)
    $r = @()
    foreach ($sec in $Secs) {
        $src = Resolve-CatalogSource (Get-StartupSourceText $sec)
        if (-not $src -or $src.Kind -ne "Url") { continue }
        $u = [Uri]$src.Value
        if (-not (Test-LocalSyncHost $u.Host)) { continue }
        $rel = [Uri]::UnescapeDataString($u.AbsolutePath).TrimStart('/')
        $r += @{ Sec = $sec; Host = $u.Host; Port = $u.Port; Rel = $rel; Loop = ($u.Host -match '^(localhost|127\.|\[?::1)') }
    }
    return $r
}

function Invoke-StartupLocalServe {
    param([string[]]$Secs)
    $s = $script:SyncSettings
    if (-not $s.StartupServeEnabled) { return }
    $loc = @(Get-LocalStartupSources $Secs)
    if ($loc.Count -eq 0) { return }                       # remote source: normal sync
    $ports = @($loc | ForEach-Object { $_.Port } | Select-Object -Unique)
    if ($ports.Count -gt 1) { Write-Host "   Local server: sections use different local ports ($($ports -join ', ')); one server only - not started." -ForegroundColor DarkYellow; return }
    $port = [int]$ports[0]
    $st = Get-HttpSrvState
    if ($st -and $st.Port -eq $port) { return }            # already ours
    if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) { return }   # something already serves it
    $dir = "$($s.StartupServeDir)"
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
        Write-Host "   Local server: the folder to share is not set or not found - configure it in Settings > Sync at startup." -ForegroundColor DarkYellow; return
    }
    $missing = @($loc | Where-Object { -not (Test-Path -LiteralPath (Join-Path $dir $_.Rel) -PathType Leaf) } | ForEach-Object { "$($_.Sec): $($_.Rel)" })
    if ($missing.Count -gt 0) { Write-Host "   Local server: file(s) not found in $dir -> $($missing -join '; ') - not started." -ForegroundColor DarkYellow; return }
    $lan = [bool](@($loc | Where-Object { -not $_.Loop }).Count)
    if (Start-HttpSrvQuiet -Dir $dir -Port $port -Lan $lan) {
        Write-Host "   Local server started on port $port ($dir)$(if ($lan) { ' - LAN access: check the firewall' })." -ForegroundColor Green
    } else { Write-Host "   Local server: could not start on port $port." -ForegroundColor DarkYellow }
}

function Invoke-StartupSync {
    param([switch]$Force)
    $s = $script:SyncSettings
    if (-not $Force -and -not $s.StartupEnabled) { return }
    if ([string]::IsNullOrEmpty($ScriptPath)) { return }
    $secs = @()
    if ($s.StartupApps)    { $secs += "Apps" }
    if ($s.StartupScripts) { $secs += "Scripts" }
    if ($s.StartupWol)     { $secs += "WoL" }
    if ($secs.Count -eq 0) { Write-Host " Startup sync is ON but no section is selected (Settings)." -ForegroundColor DarkYellow; return }

    Write-Host " Startup sync [$($s.StartupMode)]: $($secs -join ', ')" -ForegroundColor Cyan
    try { Invoke-StartupLocalServe -Secs $secs } catch { Write-Host "   Local server: $($_.Exception.Message)" -ForegroundColor DarkYellow }
    $oldT = $script:CATALOG_TIMEOUT_SEC
    $script:CATALOG_TIMEOUT_SEC = 6          # never keep the menu waiting
    try {
        # one download per distinct source, even when several sections use it
        $groups = [ordered]@{}
        foreach ($sec in $secs) {
            $src = Resolve-CatalogSource (Get-StartupSourceText $sec)
            if (-not $src) { Write-Host "   $sec : the configured source is not valid." -ForegroundColor DarkYellow; continue }
            if (-not $groups.Contains($src.Value)) { $groups[$src.Value] = @{ Src = $src; Sections = @() } }
            $groups[$src.Value].Sections += $sec
        }
        foreach ($g in @($groups.Values)) {
            $src = $g.Src
            $b = Get-CatalogBytes -Source $src -Quiet
            $e = @{ Json = $null; Hash = "" }
            if ($null -ne $b -and $b.Length -gt 0) {
                $txt = Convert-BytesToText $b; $first = $txt.TrimStart()
                if ($first.Length -gt 0 -and ($first[0] -eq '{' -or $first[0] -eq '[')) { try { $e.Json = $txt | ConvertFrom-Json } catch { } }
                $e.Hash = Get-Sha256Hex -Bytes $b
            }
            if ($null -eq $e.Json) {
                Write-Host ("   {0} : skipped - {1}" -f ($g.Sections -join ", "), (Get-StartupFailText -Src $src -GotBytes ($null -ne $b -and $b.Length -gt 0))) -ForegroundColor DarkYellow
                continue
            }
            $auto = ($s.StartupMode -eq "Auto") -and (Test-AutoSafeSource $src)
            if ($s.StartupMode -eq "Auto" -and -not $auto) { Write-Host "   $($g.Sections -join ', ') : plain http source - Auto not allowed, will ask." -ForegroundColor DarkYellow }
            foreach ($sec in $g.Sections) {
                switch ($sec) {
                    "Apps"    { Invoke-StartupApps    -Src $src -E $e -Auto $auto }
                    "Scripts" { Invoke-StartupScripts -Src $src -E $e }
                    "WoL"     { Invoke-StartupWol     -Src $src -E $e -Auto $auto }
                }
            }
        }
    }
    finally { $script:CATALOG_TIMEOUT_SEC = $oldT }
    Start-Sleep -Seconds 1
}

# Asks for a source. Returns $null (cancelled), "" (use the fallback) or the source text.
function Read-StartupSource {
    param([string]$Title, [string]$ClearText)
    Write-Host ""
    Write-Host " $Title" -ForegroundColor Cyan
    Write-Host " Type a URL (https:// recommended) or a file path. F = browse for a file," -ForegroundColor Gray
    Write-Host " C = $ClearText. ENTER = cancel." -ForegroundColor Gray
    $t = (Read-Host " Source").Trim()
    if ($t -eq "") { return $null }
    if ($t.ToUpper() -eq "C") { return "" }
    if ($t.ToUpper() -eq "F") { $t = Show-OpenFileDialog -Title "Select a JSON"; if (-not $t) { return $null } }
    $r = Resolve-CatalogSource $t
    if (-not $r) { Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"; Wait-KeyPress; return $null }
    if ($r.Kind -eq "Url" -and -not $r.Secure) { Show-Message "Plain HTTP: Auto mode will only run unattended for localhost; otherwise it asks." "Warning"; Start-Sleep -Seconds 1 }
    return $r.Value
}

function Show-StartupSyncSettings {
    do {
        $s = $script:SyncSettings
        Show-Header
        Show-PageTitle "SETTINGS - SYNC AT STARTUP"
        $onOff = { param($b) if ($b) { "[x]" } else { "[ ]" } }
        Write-Host " Startup sync : $(if ($s.StartupEnabled) { 'ON' } else { 'OFF' })" -ForegroundColor $(if ($s.StartupEnabled) { 'Green' } else { 'DarkGray' })
        Write-Host " Mode         : $($s.StartupMode)  $(if ($s.StartupMode -eq 'Ask') { '(preview + confirm, like a manual sync)' } else { '(applies safe changes by itself)' })" -ForegroundColor White
        Write-Host " Sections     : $(& $onOff $s.StartupApps) Apps   $(& $onOff $s.StartupScripts) Scripts   $(& $onOff $s.StartupWol) Wake on LAN" -ForegroundColor White
        Write-Host " Source mode  : $(if ($s.StartupSourceMode -eq 'Section') { 'a DIFFERENT file per section' } else { 'ONE shared file for all sections' })" -ForegroundColor White
        if ($s.StartupSourceMode -ne 'Section') {
            Write-Host "   Shared file : $(if ($s.StartupSource) { $s.StartupSource } else { '(default source) ' + $s.DefaultUrl })" -ForegroundColor Gray
        }
        Write-Host " Source used by each section:" -ForegroundColor White
        foreach ($sec in @("Apps", "Scripts", "WoL")) {
            $on  = switch ($sec) { "Apps" { $s.StartupApps } "Scripts" { $s.StartupScripts } "WoL" { $s.StartupWol } }
            $own = switch ($sec) { "Apps" { $s.StartupAppsUrl } "Scripts" { $s.StartupScriptsUrl } "WoL" { $s.StartupWolUrl } }
            $eff = Get-StartupSourceText $sec
            $how = if ($s.StartupSourceMode -eq 'Section') { if ($own) { "own" } else { "default source" } } else { if ($s.StartupSource) { "shared" } else { "default source" } }
            Write-Host ("   {0,-8} {1} {2}   ({3})" -f $sec, $(if ($on) { "->" } else { "--" }), $(if ($on) { $eff } else { "(off)" }), $(if ($on) { $how } else { "section not selected" })) -ForegroundColor $(if ($on) { 'Cyan' } else { 'DarkGray' })
        }
        $lh = @(Get-LocalStartupSources @(@(if ($s.StartupApps) { "Apps" }; if ($s.StartupScripts) { "Scripts" }; if ($s.StartupWol) { "WoL" }) | Where-Object { $_ }))
        Write-Host " Local server : auto-start $(if ($s.StartupServeEnabled) { 'ON' } else { 'OFF' }) | folder: $(if ($s.StartupServeDir) { $s.StartupServeDir } else { '(not set)' }) | $(if ($lh.Count) { 'a source is LOCAL (port ' + $lh[0].Port + ')' } else { 'sources are remote/none' })" -ForegroundColor $(if ($s.StartupServeEnabled) { 'Green' } else { 'DarkGray' })
        Write-Host ""
        Write-Host "   [1] Turn startup sync $(if ($s.StartupEnabled) { 'OFF' } else { 'ON' })" -ForegroundColor Green
        Write-Host "   [2] Choose sections (Apps / Scripts / Wake on LAN)" -ForegroundColor Cyan
        Write-Host "   [3] Mode: Ask  <->  Auto" -ForegroundColor Cyan
        Write-Host "   [4] Source mode: ONE shared file  <->  a different file per section" -ForegroundColor Yellow
        Write-Host "   [5] $(if ($s.StartupSourceMode -eq 'Section') { 'Set the source of a section' } else { 'Set the shared source' })" -ForegroundColor Yellow
        Write-Host "   [6] Run the startup sync now (test)" -ForegroundColor Magenta
        Write-Host "   [7] Auto-start local server when a source is this PC: $(if ($s.StartupServeEnabled) { 'turn OFF' } else { 'turn ON' })" -ForegroundColor Green
        Write-Host "   [8] Folder to share (Windows folder picker)" -ForegroundColor Cyan
        Write-Host "   [9] Extra names to treat as this PC (e.g. a DDNS pointing here): $(if ($s.StartupLocalHosts) { $s.StartupLocalHosts } else { '(none)' })" -ForegroundColor Cyan
        Show-PageFooter "[1-9] Choose`n[V] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            "7" { $s.StartupServeEnabled = -not $s.StartupServeEnabled; [void](Save-SyncConfigToScript) }
            "8" { $d = Show-FolderDialog -Title "Folder to share at startup (contains the JSON files to sync)"; if ($d) { $s.StartupServeDir = $d; [void](Save-SyncConfigToScript) } }
            "9" { $v = Read-Host " Names/IPs separated by comma (ENTER = clear)"; $s.StartupLocalHosts = (ConvertTo-SafeText $v 300); [void](Save-SyncConfigToScript) }
            "1" { $s.StartupEnabled = -not $s.StartupEnabled; [void](Save-SyncConfigToScript) }
            "2" {
                while ($true) {
                    Show-Header; Show-PageTitle "SETTINGS - SECTIONS TO SYNC AT STARTUP"
                    Write-Host "   [1] $(& $onOff $s.StartupApps) Apps and packs" -ForegroundColor White
                    Write-Host "   [2] $(& $onOff $s.StartupScripts) PowerShell scripts  (code is always reviewed by you)" -ForegroundColor White
                    Write-Host "   [3] $(& $onOff $s.StartupWol) Wake on LAN devices and packs" -ForegroundColor White
                    Write-Host "   [A] All    [N] None" -ForegroundColor Gray
                    Show-PageFooter "[1-3] Toggle`n[A] All  [N] None`n[V] Done"
                    $k = (Read-Host).Trim().ToUpper()
                    if ($k -eq "V" -or $k -eq "") { break }
                    switch ($k) {
                        "1" { $s.StartupApps = -not $s.StartupApps }
                        "2" { $s.StartupScripts = -not $s.StartupScripts }
                        "3" { $s.StartupWol = -not $s.StartupWol }
                        "A" { $s.StartupApps = $true; $s.StartupScripts = $true; $s.StartupWol = $true }
                        "N" { $s.StartupApps = $false; $s.StartupScripts = $false; $s.StartupWol = $false }
                    }
                }
                [void](Save-SyncConfigToScript)
            }
            "3" {
                if ($s.StartupMode -eq "Ask") {
                    Write-Host ""
                    Write-Host " AUTO applies by itself: new/changed apps and packs that are plain Winget/Store" -ForegroundColor Gray
                    Write-Host " entries, and Wake on LAN devices/packs. It never removes anything and never" -ForegroundColor Gray
                    Write-Host " applies installers, remote scripts or script code: those still open the review." -ForegroundColor Gray
                    if ((Read-Host " Switch to Auto? [y/N]").Trim().ToUpper() -eq "Y") { $s.StartupMode = "Auto" }
                } else { $s.StartupMode = "Ask" }
                [void](Save-SyncConfigToScript)
            }
            "4" {
                $s.StartupSourceMode = $(if ($s.StartupSourceMode -eq "Section") { "Shared" } else { "Section" })
                [void](Save-SyncConfigToScript)
            }
            "5" {
                if ($s.StartupSourceMode -ne "Section") {
                    $v = Read-StartupSource -Title "SHARED SOURCE (one JSON used by every selected section)" -ClearText "use the default catalog source"
                    if ($null -ne $v) { $s.StartupSource = $v; [void](Save-SyncConfigToScript) }
                } else {
                    Write-Host ""
                    Write-Host "   [1] Apps   [2] Scripts   [3] Wake on LAN" -ForegroundColor White
                    $n = (Read-Host " Section [1-3 / ENTER = cancel]").Trim()
                    if ($n -match '^[1-3]$') {
                        $v = Read-StartupSource -Title "SOURCE FOR $(@('Apps','Scripts','Wake on LAN')[[int]$n - 1])" -ClearText "use the default catalog source"
                        if ($null -ne $v) {
                            switch ($n) { "1" { $s.StartupAppsUrl = $v } "2" { $s.StartupScriptsUrl = $v } "3" { $s.StartupWolUrl = $v } }
                            [void](Save-SyncConfigToScript)
                        }
                    }
                }
            }
            "6" { Show-Header; Show-PageTitle "STARTUP SYNC - TEST"; Invoke-StartupSync -Force; Wait-KeyPress }
            "V" { return }
        }
    } while ($true)
}



