# ============================================================================
# MODULE 15b: WEB UI (browser interface built into the script - nothing to install)
#
# Start   : .\ITToolBox.ps1 -UI [-Port 8765] [-Lan] [-NoBrowser]
#           or main menu [W], or the usage-mode screen at startup, or Settings > Start mode = Web UI.
# Engine  : System.Net.HttpListener (.NET, present in Windows PowerShell 5.1 and PowerShell 7+).
#           No Python, no Node, no modules. The page (HTML/CSS/JS) is embedded below as one string.
# Threads : a LISTENER runspace answers the browser (page, state snapshot, task log, answers) and
#           queues every operation for the MAIN thread, which runs the SAME engine functions as the
#           classic menus (Install-App, Save-AppsToScript, Invoke-CatalogSync ...). Nothing is
#           re-implemented: the UI is another front-end on top of the existing code.
# Tasks   : long operations run as tasks. Their console output (Write-Host colours, winget,
#           progress) is captured live, and every Read-Host of the classic code is BRIDGED to the
#           browser (Read-Host / Clear-Host / Out-Host / Write-Progress proxies, active only while
#           the Web UI runs). That is why every classic menu also works in the browser.
# Auto    : the page is generated from /api/state: apps, packs, scripts, WoL, settings, the AI action
#           registry (forms generated from each action's schema) and the list of classic menus. When
#           the script gains an app, an action or a menu, the UI shows it without any change here.
# Security: binds to 127.0.0.1 by default (-Lan = all interfaces + Windows firewall rule). A random
#           token in the first URL becomes an HttpOnly SameSite=Strict cookie; POST requests also need
#           the X-ITB header and a matching Origin; the Host header is checked (DNS rebinding);
#           strict Content-Security-Policy. Risky operations keep their own confirmations.
# Pure ASCII, PS 5.1 and 7+. Internal prefix: functions UI-*, variables $script:UI_*.
# ============================================================================

$script:UI_Version    = '1.17.0'
$script:UI_Sync       = $null       # synchronized hashtable shared with the listener runspace
$script:UI_Job        = $null       # task running on the main thread
$script:UI_JobActive  = $false      # prompts / screen clears / output are bridged to the browser
$script:UI_QuickOp    = $false      # a quick request runs: interactive prompts are refused
$script:UI_Res        = $null       # result of the running operation (UI-Result)
$script:UI_Ops        = $null       # operation table (UI-BuildOps)
$script:UI_StopAfter  = $false
$script:UI_Seq        = 0
$script:UI_Port       = 0
$script:UI_Lan        = $false
$script:UI_Url        = ''
$script:UI_Started    = ''
$script:UI_AiReady    = $false
$script:UI_LastProg   = [datetime]::MinValue
$script:UI_ProgLast   = @{}
$script:UI_CancelText = 'Cancelado por el usuario (cancelled by the user).'   # starts with 'Cancelado': NetAgent re-throws it
$script:UI_Cli        = @{ UI = $false; Port = 0; Lan = $null; NoBrowser = $false; SelfTest = $false }

# ---- command line ------------------------------------------------------------
# -UI | -Web | --ui | /ui   -Port N | -Port:N   -Lan   -NoBrowser   -UISelfTest
function UI-ParseCli {
    param([object[]]$CliArgs)
    $o = @{ UI = $false; Port = 0; Lan = $null; NoBrowser = $false; SelfTest = $false }
    $list = @(@($CliArgs) | ForEach-Object { [string]$_ })
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = $list[$i].Trim()
        if ($a -match '^(?i)(-{1,2}|/)(ui|web|webui|gui)$') { $o.UI = $true }
        elseif ($a -match '^(?i)(-{1,2}|/)(ui)?port$') {
            if ($i + 1 -lt $list.Count -and $list[$i + 1] -match '^\d{2,5}$') { $o.Port = [int]$list[$i + 1]; $i++ }
        }
        elseif ($a -match '^(?i)(-{1,2}|/)(ui)?port[:=](\d{2,5})$') { $o.Port = [int]$Matches[3] }
        elseif ($a -match '^(?i)(-{1,2}|/)lan$') { $o.Lan = $true }
        elseif ($a -match '^(?i)(-{1,2}|/)nobrowser$') { $o.NoBrowser = $true }
        elseif ($a -match '^(?i)(-{1,2}|/)(uiselftest|uitest)$') { $o.SelfTest = $true }
    }
    if ($o.Port -lt 1 -or $o.Port -gt 65535) { $o.Port = 0 }
    if ($o.Port -gt 0 -or $null -ne $o.Lan -or $o.NoBrowser) { $o.UI = $true }
    return $o
}

# ---- settings files (data folder\services) -----------------------------------
function UI-CfgFile   { return (Join-Path (Get-SvcDir) 'webui.json') }
function UI-PrefsFile { return (Join-Path (Get-SvcDir) 'webui-prefs.json') }

function UI-GetServerCfg {
    $c = @{ Port = 8765; Lan = $false; OpenBrowser = $true }
    $f = UI-CfgFile
    if (Test-Path -LiteralPath $f) {
        try {
            $j = [System.IO.File]::ReadAllText($f) | ConvertFrom-Json
            $p = 0; if ([int]::TryParse([string]$j.Port, [ref]$p) -and $p -ge 1024 -and $p -le 65535) { $c.Port = $p }
            $c.Lan = ([string]$j.Lan -eq 'True')
            if ($null -ne $j.OpenBrowser) { $c.OpenBrowser = ([string]$j.OpenBrowser -ne 'False') }
        } catch { }
    }
    return $c
}

function UI-SaveServerCfg {
    param($C)
    $o = [ordered]@{ Port = [int]$C.Port; Lan = [bool]$C.Lan; OpenBrowser = [bool]$C.OpenBrowser }
    [System.IO.File]::WriteAllText((UI-CfgFile), (ConvertTo-Json -InputObject $o), (New-Object System.Text.UTF8Encoding($false)))
}

# Interface preferences chosen in the browser (theme, accent, density...). Only known keys and simple values.
$script:UI_PrefKeys = @('theme', 'accent', 'density', 'font', 'collapsed', 'startPage', 'confirmInstall', 'autoClose', 'wolRefresh', 'termKeep', 'termTs', 'termFont', 'lang', 'view', 'showActions', 'termView')
function UI-CleanPrefs {
    param($P)
    $o = @{}
    if ($P -isnot [System.Collections.IDictionary]) { return $o }
    foreach ($k in $script:UI_PrefKeys) {
        if (-not $P.Contains($k)) { continue }
        $v = $P[$k]
        if ($v -is [bool]) { $o[$k] = $v }
        elseif ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) { $o[$k] = [double]$v }
        elseif ($null -ne $v) { $o[$k] = (ConvertTo-SafeText $v 40) }
    }
    return $o
}
function UI-GetPrefs {
    $f = UI-PrefsFile
    if (-not (Test-Path -LiteralPath $f)) { return @{} }
    try { return (UI-CleanPrefs (UI-ToHash ([System.IO.File]::ReadAllText($f) | ConvertFrom-Json))) } catch { return @{} }
}
function UI-SavePrefs {
    param($P)
    [System.IO.File]::WriteAllText((UI-PrefsFile), (ConvertTo-Json -InputObject (UI-CleanPrefs $P) -Compress), (New-Object System.Text.UTF8Encoding($false)))
}

# ---- small helpers ------------------------------------------------------------
# PSCustomObject (ConvertFrom-Json) -> plain hashtables / arrays, recursively.
function UI-ToHash {
    param($o)
    if ($null -eq $o) { return $null }
    if ($o -is [string] -or $o -is [ValueType]) { return $o }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = UI-ToHash $p.Value }
        return $h
    }
    if ($o -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in @($o.Keys)) { $h[[string]$k] = UI-ToHash $o[$k] }
        return $h
    }
    if ($o -is [System.Collections.IEnumerable]) {
        $l = New-Object System.Collections.ArrayList
        foreach ($x in $o) { [void]$l.Add((UI-ToHash $x)) }
        return , $l.ToArray()
    }
    return $o
}
function UI-Json { param($o, [int]$Depth = 12) return (ConvertTo-Json -InputObject $o -Depth $Depth -Compress) }
# Windows PowerShell 5.1 can serialize some arrays as {"value":[...],"Count":n}: removing its System.Array
# type data (the usual fix; Count stays an intrinsic member) makes ConvertTo-Json write plain arrays.
function UI-FixJsonArrays { if ($PSVersionTable.PSVersion.Major -lt 6) { try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { } } }
function UI-Result { param($x) $script:UI_Res = $x }
function UI-Str { param($v, [int]$Max = 1000) return (ConvertTo-SafeText $v $Max) }
function UI-Arr { param($v) return @(@($v) | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [string]$_ }) }
function UI-Bool { param($v) return ($v -eq $true -or "$v" -match '^(?i:true|1|yes|on)$') }
function UI-Persist { return [bool]($ScriptPath -and (Test-Path -LiteralPath $ScriptPath)) }
function UI-CheckCancel { if ($script:UI_Job -and $script:UI_Job.Cancel) { throw $script:UI_CancelText } }
function UI-FindApp { param([string]$Id) return (@($script:AppsConfig | Where-Object { $_.ID -ieq $Id }) | Select-Object -First 1) }
function UI-FindPack { param([string]$Name) return (@($script:AppLists | Where-Object { $_.Name -ieq $Name }) | Select-Object -First 1) }
function UI-FindScript { param([string]$Name) return (@($script:Scripts | Where-Object { $_.Name -ieq $Name }) | Select-Object -First 1) }
# A failed save is an error only when the script file exists (console mode keeps changes in memory).
function UI-Saved { param($Ok, [string]$What) if (-not $Ok -and (UI-Persist)) { throw "Could not save $What to the script (see the log)." } }

function UI-NewToken {
    $b = New-Object byte[] 24
    $r = [System.Security.Cryptography.RandomNumberGenerator]::Create(); $r.GetBytes($b); $r.Dispose()
    return (([BitConverter]::ToString($b)) -replace '-', '').ToLowerInvariant()
}

# ---- state snapshot (served by the listener without touching the main thread) --------------
function UI-AppOut {
    param($a)
    $pr = if ($a.Prereq) { $a.Prereq } else { @{ Type = 'None'; ID = ''; Params = '' } }
    $risk = ''; try { $risk = [string](Get-AppRiskTag $a) } catch { }
    return [ordered]@{
        Name = "$($a.Name)"; ID = "$($a.ID)"; Type = "$($a.Type)"; Category = "$($a.Category)"; Params = "$($a.Params)"
        Prereq = [ordered]@{ Type = "$($pr.Type)"; ID = "$($pr.ID)"; Params = "$($pr.Params)"; Sha256 = "$($pr.Sha256)" }
        Description = "$($a.Description)"
        Sha256 = "$($a.Sha256)"; UninstallMatch = "$($a.UninstallMatch)"
        Risk = $risk
    }
}

function UI-Try { param([scriptblock]$Sb, $Default = $null) try { return (& $Sb) } catch { return $Default } }

# ---- Windows helpers ----------------------------------------------------------------------
function UI-TempDir { if ($env:TEMP) { return $env:TEMP } return [System.IO.Path]::GetTempPath() }
function UI-WingetOk { return [bool](Get-Command winget -ErrorAction SilentlyContinue) }
function UI-PortInUse {
    param([int]$Port)
    try { if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) } } catch { }
    $l = $null
    try { $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port); $l.Start(); return $false } catch { return $true } finally { if ($l) { try { $l.Stop() } catch { } } }
}
function UI-StopTree {
    param([int]$ProcId)
    try { & taskkill.exe /PID $ProcId /T /F 2>&1 | Out-Null } catch { }
    try { $p = Get-Process -Id $ProcId -ErrorAction SilentlyContinue; if ($p -and -not $p.HasExited) { $p.Kill() } } catch { }
}

$script:UI_Menus = @(
    @('Show-InstallAppsMenu', 'Software'), @('Show-UninstallAppsMenu', 'Software'), @('Invoke-WingetUpgradeAll', 'Software'), @('Show-CatalogDataMenu', 'Software'),
    @('Show-CategoryMenu', 'Software'), @('Show-PackManagementMenu', 'Software'),
    @('Show-NetAgentMenu', 'Tools'), @('Show-FleetMenu', 'Tools'), @('Show-FleetAgentMenu', 'Tools'), @('Show-WolMenu', 'Tools'), @('Show-ScriptsMenu', 'Tools'), @('Show-AIMenu', 'Tools'),
    @('AI-ManageProviders', 'Tools'), @('AI-Start', 'Tools'), @('Invoke-NetAgent', 'Tools'),
    @('Show-DataSyncMenu', 'System'), @('Show-SyncMenu', 'System'), @('Show-DataTransferMenu', 'System'), @('Show-ServicesMenu', 'System'), @('Show-HttpServerMenu', 'System'),
    @('Show-SettingsMenu', 'System'), @('Show-LanguageMenu', 'System'), @('Show-StartupSyncSettings', 'System'), @('Show-PinnedCertsMenu', 'System')
)
function UI-MenuAllowed { param([string]$Id) return [bool](@($script:UI_Menus | Where-Object { $_[0] -eq $Id }).Count -and (Get-Command -Name $Id -CommandType Function -ErrorAction SilentlyContinue)) }

function UI-BuildState {
    $o = [ordered]@{ seq = $script:UI_Seq }
    $o.meta = UI-Try {
        [ordered]@{
            version = $SCRIPT_VERSION; uiVersion = $script:UI_Version; platform = 'WINDOWS'
            ps = "$($PSVersionTable.PSVersion)"; edition = "$($PSVersionTable.PSEdition)"; admin = [bool](UI-Try { AI-IsAdmin } $false)
            machine = [string]$env:COMPUTERNAME; user = [Environment]::UserName; scriptPath = $(if ($ScriptPath) { "$ScriptPath" } else { '' })
            persist = (UI-Persist); pkgMgr = 'winget'; pkgOk = (UI-WingetOk); started = $script:UI_Started
        }
    } @{ version = $SCRIPT_VERSION }
    $o.apps = @(UI-Try { foreach ($a in @($script:AppsConfig)) { UI-AppOut $a } } @())
    $o.categories = @(UI-Try {
        $cnt = @{}; foreach ($a in @($script:AppsConfig)) { $k = "$($a.Category)"; if ($cnt.ContainsKey($k)) { $cnt[$k]++ } else { $cnt[$k] = 1 } }
        foreach ($c in @(Get-Categories)) { [ordered]@{ Name = [string]$c; Count = $(if ($cnt.ContainsKey("$c")) { [int]$cnt["$c"] } else { 0 }) } } } @())
    $o.packs = @(UI-Try { foreach ($p in @($script:AppLists)) { [ordered]@{ Name = "$($p.Name)"; Apps = @(foreach ($a in @($p.Apps)) { UI-AppOut $a }) } } } @())
    $o.scripts = @(UI-Try {
        foreach ($s in @($script:Scripts)) {
            [ordered]@{ Name = "$($s.Name)"; Category = "$($s.Category)"; Engine = "$($s.Engine)"; Source = "$($s.Source)"; Url = "$($s.Url)"; Params = "$($s.Params)"
                Description = "$($s.Description)"; Lines = $(if ($s.Source -eq 'Url') { 0 } else { @(([string]$s.Code) -split "`n").Count }) }
        } } @())
    $o.wol = UI-Try {
        $live = @{}
        foreach ($k in @($script:WolLive.Keys)) { $v = $script:WolLive[$k]; $live[[string]$k] = @{ Online = $v.Online; Via = [string]$v.Via; IP = [string]$v.IP } }
        [ordered]@{
            devices = @(foreach ($d in @($script:WolDevices)) { [ordered]@{ Name = "$($d.Name)"; MAC = "$($d.MAC)"; Broadcast = "$($d.Broadcast)"; Port = [int]$d.Port; IP = "$($d.IP)" } })
            packs   = @(foreach ($p in @($script:WolPacks)) { [ordered]@{ Name = "$($p.Name)"; Devices = @(@($p.Devices) | ForEach-Object { [string]$_ }) } })
            live    = $live
        }
    } @{ devices = @(); packs = @(); live = @{} }
    $o.sync = UI-Try {
        $s = $script:SyncSettings; $x = [ordered]@{}
        foreach ($k in @('DefaultUrl', 'LastUrl', 'LastSync', 'LastHash', 'StartupMode', 'StartupSourceMode', 'StartupSource', 'StartupAppsUrl', 'StartupScriptsUrl', 'StartupWolUrl', 'StartupServeDir', 'StartupLocalHosts')) { $x[$k] = [string]$s[$k] }
        foreach ($k in @('StartupEnabled', 'StartupApps', 'StartupScripts', 'StartupWol', 'StartupServeEnabled')) { $x[$k] = [bool]$s[$k] }
        $x.RecentUrls = @(@($s.RecentUrls) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $x.PinnedCerts = @(@($s.PinnedCerts) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $x.BuiltinUrl = $BUILTIN_CATALOG_URL
        $x
    } @{}
    $o.svc = UI-Try {
        $c = Get-SvcConfig; $h = Get-HttpSrvState
        $http = @{ Running = $false }
        if ($h) {
            $isDef = ($script:SyncSettings.DefaultUrl -like "$($h.Base)*") -or ($script:SyncSettings.DefaultUrl -like "$($h.LanBase)*")
            $http = [ordered]@{ Running = $true; Pid = [int]$h.Proc.Id; Port = [int]$h.Port; Dir = [string]$h.Dir; Lan = [bool]$h.Lan; Base = [string]$h.Base; LanBase = [string]$h.LanBase; Adopted = [bool]$h.Adopted; IsDefault = [bool]$isDef }
        }
        [ordered]@{ config = [ordered]@{ Dir = [string]$c.Dir; Port = [int]$c.Port; Lan = [bool]$c.Lan; AutoStart = [bool]$c.AutoStart; KeepAlive = [bool]$c.KeepAlive }; http = $http }
    } @{ config = @{}; http = @{ Running = $false } }
    $o.ai = UI-Try {
        if ($null -eq $script:AI_State) { AI-LoadState }
        $st = $script:AI_State
        [ordered]@{
            lang = [string]$st.Lang; startupMode = [string]$st.StartupMode; active = [string]$st.Active; historyCount = [int]$script:AI_History.Count
            providers = @(foreach ($p in @($st.Providers)) { if ($p) { [ordered]@{ Name = [string]$p.Name; Type = [string]$p.Type; Url = [string]$p.Url; Model = [string]$p.Model; Active = ([string]$p.Name -eq [string]$st.Active); HasKey = [bool]([string]$p.KeyEnc -or $script:AI_Keys.ContainsKey([string]$p.Name)) } } })
        }
    } @{ lang = 'en-US'; providers = @() }
    $o.netagent = UI-Try {
        if ($null -eq $script:NA_State) { NA-LoadState }
        # the module is loaded on demand (netagent.load, a task that may run in a separate process and
        # leaves a verified copy in the cache): pick up a local copy here, never download from this thread
        $want = Get-NetAgentPref; if (-not $want) { $want = Get-NetAgentLastTag }
        if (-not $script:NA_Loaded -or ($want -and $want -ne $script:NA_ModuleTag)) { [void](Use-NetAgent -Quiet -LocalOnly -Force) }
        $mod = [ordered]@{ tag = [string]$script:NA_ModuleTag; trust = [string]$script:NA_ModuleTrust; pref = (Get-NetAgentPref) }
        if (-not $script:NA_Loaded) { return [ordered]@{ loaded = $false; module = $mod; error = [string]$script:NA_LoadError; url = [string]$script:NA_State.Config.Url; model = [string]$script:NA_State.Config.Model; actions = @(); presets = @(); deleted = @($script:NA_State.Deleted).Count } }
        $cat = NA-WebCatalog
        # module texts are English (older modules: Spanish): show them in the UI language
        if ($script:AI_TrActive) {
            foreach ($a in @($cat.actions)) {
                try { $a.description = AI-Tr ([string]$a.description) } catch { }
                foreach ($p in @($a.props)) { try { $p.description = AI-Tr ([string]$p.description) } catch { } }
            }
            foreach ($p in @($cat.presets)) { if ($p.builtin) { try { $p.name = AI-Tr ([string]$p.name) } catch { } } }
        }
        [ordered]@{ loaded = $true; module = $mod; error = ''; url = [string]$script:NA_State.Config.Url; model = [string]$script:NA_State.Config.Model; actions = $cat.actions; presets = $cat.presets; deleted = @($script:NA_State.Deleted).Count }
    } @{ loaded = $false; error = ''; url = ''; model = ''; actions = @(); presets = @(); deleted = 0 }
    $o.actions = @(UI-Try {
        if ($null -eq $script:AI_Actions) { AI-BuildActions }
        foreach ($k in @($script:AI_Actions.Keys)) {
            $d = $script:AI_Actions[$k]
            [ordered]@{
                name = [string]$d.name; group = [string]$d.group; risk = [string]$d.risk; description = [string]$d.description
                props = @(foreach ($pn in @($d.props.Keys)) {
                    $sp = $d.props[$pn]
                    [ordered]@{ name = [string]$pn; type = [string]$sp.type; description = [string]$sp.description; enum = @(@($sp.enum) | Where-Object { $_ } | ForEach-Object { [string]$_ }); required = (@($d.required) -contains $pn) }
                })
            }
        } } @())
    $o.menus = @(foreach ($m in $script:UI_Menus) { if (Get-Command -Name $m[0] -CommandType Function -ErrorAction SilentlyContinue) { [ordered]@{ id = $m[0]; group = $m[1] } } })
    $o.webui = UI-Try {
        $c = UI-GetServerCfg
        $urls = @()
        if ($script:UI_Lan) { $urls = @(@(Get-LocalIPv4) | Where-Object { $_ -and $_ -notlike '127.*' } | ForEach-Object { if ($script:UI_HttpsPort -gt 0) { "https://$($_):$($script:UI_HttpsPort)/" } else { "http://$($_):$($script:UI_Port)/" } }) }
        [ordered]@{ Port = [int]$c.Port; Lan = [bool]$c.Lan; OpenBrowser = [bool]$c.OpenBrowser; Running = [int]$script:UI_Port; lanUrls = $urls }
    } @{}
    $o.ui = UI-GetPrefs
    $o.remoteCount = UI-Try { @(Get-FleetPcs).Count + @(Get-FleetCreds).Count } 0
    return $o
}

function UI-PublishState {
    if ($script:UI_IsWorker) { return }
    $script:UI_Seq++
    $json = $null
    try { $json = UI-Json (UI-BuildState) }
    catch { $json = UI-Json @{ seq = $script:UI_Seq; error = $_.Exception.Message; meta = @{ version = $SCRIPT_VERSION } } }
    if ($script:UI_Sync) { $script:UI_Sync.State = $json; $script:UI_Sync.Seq = $script:UI_Seq }
}

# ---- task log --------------------------------------------------------------------------
function UI-JobAdd {
    param($Job, [string]$Text, [string]$Color = '', [bool]$NoNewLine = $false, [string]$Kind = '')
    if ($null -eq $Job) { return }
    if ($Job.Log.Count -ge 60000) {
        if (-not $Job.Truncated) { $Job.Truncated = $true; [void]$Job.Log.Add(@{ t = '... (output truncated)'; c = 'Yellow'; n = 0; k = 'warn' }) }
        return
    }
    [void]$Job.Log.Add(@{ t = $Text; c = $Color; n = $(if ($NoNewLine) { 1 } else { 0 }); k = $Kind })
}

# Console output (native programs) may carry carriage-return progress and spinners: keep the last frame.
function UI-CleanLine {
    param([string]$s)
    if ($s.Contains("`r")) { $parts = @($s -split "`r" | Where-Object { $_.Trim() }); $s = if ($parts.Count) { $parts[$parts.Count - 1] } else { '' } }
    $s = [regex]::Replace($s, '\x1b\[[0-9;?]*[A-Za-z]', '')
    return [regex]::Replace($s, '[\x00-\x08\x0B-\x1F\x7F]', '')
}

function UI-OnRecord {
    param($Job, $r)
    if ($null -eq $r) { return }
    if ($r -is [System.Management.Automation.InformationRecord]) {
        $m = $r.MessageData
        if ($m -is [System.Management.Automation.HostInformationMessage]) {
            $fc = ''; if ($null -ne $m.ForegroundColor) { $fc = [string]$m.ForegroundColor }
            UI-JobAdd $Job ([string]$m.Message) $fc ([bool]$m.NoNewLine)
        } else { UI-JobAdd $Job ([string]$m) }
        return
    }
    if ($r -is [System.Management.Automation.ErrorRecord])   { UI-JobAdd $Job ([string]$r) '' $false 'err'; return }
    if ($r -is [System.Management.Automation.WarningRecord]) { UI-JobAdd $Job ('WARNING: ' + $r.Message) '' $false 'warn'; return }
    if ($r -is [System.Management.Automation.VerboseRecord] -or $r -is [System.Management.Automation.DebugRecord]) { UI-JobAdd $Job ([string]$r.Message) 'DarkGray'; return }
    if ($r -is [string]) {
        $t = UI-CleanLine $r
        if ($t -match '^\s*[-\\|/]\s*$') { return }
        UI-JobAdd $Job $t
        return
    }
    foreach ($l in @(($r | Out-String -Stream -Width 220))) { UI-JobAdd $Job (UI-CleanLine ([string]$l)) }
}

function UI-NewJob {
    param([string]$Op, [string]$Title)
    $id = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $j = [hashtable]::Synchronized(@{
        Id = $id; Op = $Op; Title = $Title; State = 'running'; Prompt = $null; Answer = $null; Cancel = $false; Result = $null; Error = ''
        Log = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); Truncated = $false; CancelReads = 0
        Started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'); Ended = ''
    })
    $jobs = $script:UI_Sync.Jobs
    $jobs[$id] = $j
    if ($jobs.Count -gt 20) {
        $old = @(@($jobs.Keys) | Where-Object { $jobs[$_].State -ne 'running' } | Sort-Object { $jobs[$_].Started } | Select-Object -First ($jobs.Count - 20))
        foreach ($k in $old) { $jobs.Remove($k) }
    }
    return $j
}

# Runs a task on the main thread with its output captured. The state is published BEFORE the task
# is marked finished, so the browser reloads fresh data when it sees the end.
function UI-RunJob {
    param($Job, $Op, $A)
    $script:UI_Job = $Job; $script:UI_JobActive = $true; $script:UI_Res = $null
    UI-EnsureHooks
    $final = 'done'
    try {
        & { & $Op.Do $A } *>&1 | ForEach-Object { UI-OnRecord $Job $_ }
        $Job.Result = $script:UI_Res
        if ($Job.Cancel) { $final = 'cancelled' }
    } catch {
        $msg = $_.Exception.Message
        $Job.Error = $msg
        $final = $(if ($Job.Cancel -or $msg -eq $script:UI_CancelText) { 'cancelled' } else { 'error' })
    } finally {
        $script:UI_JobActive = $false; $script:UI_Job = $null; $Job.Prompt = $null
        $Job.Ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        try { UI-PublishState } catch { }
        $Job.State = $final
    }
}

function UI-RunQuick {
    param($Op, $A)
    $script:UI_QuickOp = $true; $script:UI_Res = $null
    $tmp = @{ Log = (New-Object System.Collections.ArrayList); Truncated = $false }
    try {
        & { & $Op.Do $A } *>&1 | ForEach-Object { UI-OnRecord $tmp $_ }
        return @{ ok = $true; result = $script:UI_Res; log = @($tmp.Log) }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message; log = @($tmp.Log) }
    } finally { $script:UI_QuickOp = $false }
}

# ---- bridges (installed as global proxies while the Web UI runs) ---------------------------
function UI-AskBrowser {
    param($Job, [string]$Text, [bool]$Secure)
    if ($Job.Cancel -or $script:UI_Sync.Stop) { return (UI-CancelAnswer $Job $Text) }
    $pid2 = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $Job.Answer = $null
    $Job.Prompt = @{ id = $pid2; text = $Text; secret = $Secure }
    $ans = $null
    while ($true) {
        $ans = $Job.Answer
        if ($null -ne $ans) { break }
        if ($Job.Cancel -or $script:UI_Sync.Stop) { $Job.Prompt = $null; return (UI-CancelAnswer $Job $Text) }
        UI-Pump
        Start-Sleep -Milliseconds 80
    }
    $Job.Prompt = $null; $Job.Answer = $null
    $v = [string]$ans
    $shown = $(if ($Secure) { '********' } else { $v })
    UI-JobAdd $Job ($(if ($Text) { $Text + ': ' } else { '' }) + $shown) '' $false 'echo'
    if ($Secure) { return (ConvertTo-SecureString -String $v -AsPlainText -Force) }
    return $v
}

# Text the user sees for the pending question: the Read-Host prompt, or (Write-Host -NoNewline + Read-Host,
# the NetAgent style) the last lines written to the task log.
function UI-PromptContext {
    param($Job, [string]$Text)
    $parts = @()
    if ($Text) { $parts += $Text }
    $n = $Job.Log.Count
    $lg = @()
    for ($i = [Math]::Max(0, $n - 40); $i -lt $n; $i++) { if ($Job.Log[$i].k -ne 'prog') { $lg += [string]$Job.Log[$i].t } }
    if ($lg.Count -gt 14) { $lg = @($lg[($lg.Count - 14)..($lg.Count - 1)]) }
    $parts += $lg
    return ($parts -join "`n")
}

# After a cancel request the task must end FAST. Only an answer that clearly leaves the current screen is
# given ('q' / '/salir' when the screen offers them, 'V' for a menu with [V], ENTER when ENTER = cancel /
# back); any other question, or a third question after the cancel, aborts the task right away. The
# exception text starts with 'Cancelado' (NetAgent re-throws it) and repeated questions do not wait.
function UI-CancelAnswer {
    param($Job, [string]$Text)
    $Job.CancelReads = [int]$Job.CancelReads + 1
    if ($Job.CancelReads -gt 30) { Start-Sleep -Milliseconds 250 }   # a loop that swallows the abort: no CPU spin
    if ($Job.CancelReads -gt 3) { throw $script:UI_CancelText }
    $ctx = UI-PromptContext $Job $Text
    $tail = (@($ctx -split "`n") | Select-Object -Last 4) -join "`n"
    if ($tail -match "(?i)'q'") { $a = 'q' }
    elseif ($tail -match '(?i)(^|\s)/(salir|exit|quit)\b') { $a = '/salir' }
    elseif ($ctx -match '\[V\]') { $a = 'V' }
    elseif ($tail -match '(?i)ENTER\s*=\s*(cancel|back|go back|skip|volver|cancelar|omitir)') { $a = '' }
    else { throw $script:UI_CancelText }
    UI-JobAdd $Job "  (cancel) -> answered '$a'" 'DarkGray'
    return $a
}

function UI-ReadHostImpl {
    param($Prompt, [bool]$Secure)
    $txt = $(if ($null -ne $Prompt) { [string]$Prompt } else { '' })
    if ($script:AI_TrActive -and $txt) { try { $txt = AI-Tr $txt } catch { } }
    if ($script:UI_JobActive -and $script:UI_Job) { return (UI-AskBrowser $script:UI_Job $txt $Secure) }
    if ($script:UI_QuickOp) { throw 'This operation needs an answer: run it as a task.' }
    $a = @{}
    if ($txt) { $a.Prompt = $txt }
    if ($Secure) { $a.AsSecureString = $true }
    return (Microsoft.PowerShell.Utility\Read-Host @a)
}
function UI-ClearImpl {
    if ($script:UI_JobActive -and $script:UI_Job) { [void]$script:UI_Job.Log.Add(@{ t = ''; c = ''; n = 0; k = 'clear' }); return }
    if ($global:ITB_OrigClearHost) { & $global:ITB_OrigClearHost } else { try { [Console]::Clear() } catch { } }
}
function UI-OutHostImpl {
    param($o)
    if ($script:UI_JobActive -or $script:UI_QuickOp) { foreach ($l in @(($o | Out-String -Stream -Width 220))) { Write-Host (UI-CleanLine ([string]$l)) }; return }
    $o | Microsoft.PowerShell.Core\Out-Host
}
function UI-ProgressImpl {
    param([string]$Activity, [string]$Status, [int]$Percent, [bool]$Completed, [int]$Id = 0)
    if ($script:UI_JobActive -and $script:UI_Job) {
        # Structured progress for the task panel bar (log entry of kind 'prog', never shown as text).
        # Throttled to ~3 updates/s per bar, except completion and percentage changes.
        if ($null -eq $script:UI_ProgLast) { $script:UI_ProgLast = @{} }
        $key = [string]$Id; $now = [datetime]::UtcNow
        $prev = $script:UI_ProgLast[$key]
        if (-not $Completed -and $prev -and ($now - $prev.T).TotalMilliseconds -lt 330 -and $prev.P -eq $Percent) { return }
        $script:UI_ProgLast[$key] = @{ T = $now; P = $Percent }
        if ($Completed) { [void]$script:UI_ProgLast.Remove($key) }
        $o = [ordered]@{ id = $Id; a = [string]$Activity; s = [string]$Status; p = $Percent; e = [bool]$Completed }
        UI-JobAdd $script:UI_Job (ConvertTo-Json -InputObject $o -Compress) '' $false 'prog'
        return
    }
    if ($script:UI_QuickOp) { return }
    $a = @{ Activity = $(if ($Activity) { $Activity } else { ' ' }) }
    if ($Status) { $a.Status = $Status }
    if ($Percent -ge 0) { $a.PercentComplete = [Math]::Min(100, $Percent) }
    if ($Completed) { $a.Completed = $true }
    Microsoft.PowerShell.Utility\Write-Progress @a
}

# Global proxies. With no hook (Web UI not running) each one behaves exactly like the original
# (Read-Host keeps the translation of the prompt, see AI-ApplyLanguage).
function UI-DefineGlobalProxies {
    try {
        $cur = Get-Command -Name Clear-Host -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cur -and -not $global:ITB_OrigClearHost -and $cur.ScriptBlock.ToString() -notmatch 'ITB_ClearHook') { $global:ITB_OrigClearHost = $cur.ScriptBlock }
    } catch { }
    function global:Read-Host {
        [CmdletBinding()]
        param([Parameter(Position = 0)][object]$Prompt, [switch]$AsSecureString)
        if ($global:ITB_ReadHostHook) { return (& $global:ITB_ReadHostHook $Prompt ([bool]$AsSecureString)) }
        $a = @{}
        if ($AsSecureString) { $a.AsSecureString = $true }
        if ($null -ne $Prompt) { $a.Prompt = $(if ($Prompt -is [string] -and $global:AI_TrHook) { & $global:AI_TrHook $Prompt } else { $Prompt }) }
        Microsoft.PowerShell.Utility\Read-Host @a
    }
    function global:Clear-Host {
        if ($global:ITB_ClearHook) { & $global:ITB_ClearHook; return }
        if ($global:ITB_OrigClearHost) { & $global:ITB_OrigClearHost } else { try { [Console]::Clear() } catch { } }
    }
    function global:Out-Host {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline = $true)][psobject]$InputObject, [switch]$Paging)
        begin {
            $hk = $global:ITB_OutHostHook
            if (-not $hk) {
                $wc = $ExecutionContext.InvokeCommand.GetCommand('Microsoft.PowerShell.Core\Out-Host', [System.Management.Automation.CommandTypes]::Cmdlet)
                $sp = { & $wc @PSBoundParameters }.GetSteppablePipeline($MyInvocation.CommandOrigin)
                $sp.Begin($PSCmdlet)
            }
        }
        process { if ($hk) { & $hk $InputObject } else { $sp.Process($_) } }
        end { if (-not $hk) { $sp.End() } }
    }
    function global:Write-Progress {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string]$Activity, [Parameter(Position = 1)][string]$Status, [Parameter(Position = 2)][int]$Id, [int]$PercentComplete = -1,
              [int]$SecondsRemaining = -1, [string]$CurrentOperation, [int]$ParentId = -1, [switch]$Completed, [int]$SourceId)
        if ($global:ITB_ProgressHook) { & $global:ITB_ProgressHook $Activity $Status $PercentComplete ([bool]$Completed) $Id; return }
        Microsoft.PowerShell.Utility\Write-Progress @PSBoundParameters
    }
}

# Re-installs the proxies if something replaced them (AI-ApplyLanguage removes its own on a language change).
function UI-EnsureHooks {
    $need = $true
    try { if (Test-Path 'function:global:Read-Host') { $need = ((Get-Item 'function:global:Read-Host').ScriptBlock.ToString() -notmatch 'ITB_ReadHostHook') } } catch { }
    if (-not $need) { try { $need = -not (Test-Path 'function:global:Write-Progress') } catch { } }
    if ($need) { UI-DefineGlobalProxies }
}

function UI-SetHooks {
    param([bool]$On)
    if ($On) {
        $global:ITB_ReadHostHook = { param($p, $s) UI-ReadHostImpl $p $s }
        $global:ITB_ClearHook    = { UI-ClearImpl }
        $global:ITB_OutHostHook  = { param($o) UI-OutHostImpl $o }
        $global:ITB_ProgressHook = { param($a, $s, $pc, $c, $i) UI-ProgressImpl $a $s $pc $c ([int]$i) }
        UI-EnsureHooks
    } else {
        $global:ITB_ReadHostHook = $null; $global:ITB_ClearHook = $null; $global:ITB_OutHostHook = $null; $global:ITB_ProgressHook = $null
    }
}

# ---- firewall (Windows, LAN mode only) ------------------------------------------------------
function UI-FirewallOpen {
    param([int]$Port, [string]$Name)
    try {
        if (-not (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue)) { return $false }
        $dn = "$Name (TCP $Port)"
        if (-not (Get-NetFirewallRule -DisplayName $dn -ErrorAction SilentlyContinue)) {
            [void](New-NetFirewallRule -DisplayName $dn -Group 'ITToolBox' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Domain, Private -ErrorAction Stop)
        }
        return $true
    } catch { return $false }
}
function UI-FirewallClose {
    param([int]$Port, [string]$Name)
    try { if (Get-Command Remove-NetFirewallRule -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -DisplayName "$Name (TCP $Port)" -ErrorAction SilentlyContinue } } catch { }
}

# ---- HTTPS for LAN mode (v4.15.0) ------------------------------------------------------------
# In LAN mode the Web UI keeps plain HTTP ONLY on 127.0.0.1 (this PC, workers) and serves the
# network over HTTPS on the next free port, with a self-signed certificate created once in
# LocalMachine\My ("ITToolBox Web UI", 2 years, host name + IPs) and bound with netsh http
# sslcert for the life of the interface. The console shows the certificate SHA-256 so other
# PCs can check it when the browser warns about the self-signed certificate.
$script:UI_SslAppId = '{6f1c2a2e-7b1d-4c49-9d4e-1b7c3e5a9a41}'
function UI-GetLanCert {
    $now = Get-Date
    $c = @(Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -eq 'ITToolBox Web UI' -and $_.NotAfter -gt $now.AddDays(14) -and $_.HasPrivateKey } | Sort-Object NotAfter -Descending) | Select-Object -First 1
    if ($c) { return $c }
    $dns = @("$env:COMPUTERNAME", 'localhost'); try { $fq = [System.Net.Dns]::GetHostEntry('').HostName; if ($fq -and $dns -notcontains $fq) { $dns += $fq } } catch { }
    $san = '2.5.29.17={text}' + ((@($dns | ForEach-Object { "DNS=$_" }) + @(@(Get-LocalIPv4) | Where-Object { $_ } | ForEach-Object { "IPAddress=$_" })) -join '&')
    return (New-SelfSignedCertificate -Subject "CN=$env:COMPUTERNAME ITToolBox Web UI" -FriendlyName 'ITToolBox Web UI' -CertStoreLocation Cert:\LocalMachine\My `
        -TextExtension @($san) -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy NonExportable -NotAfter $now.AddYears(2) -ErrorAction Stop)
}
function UI-SslBind {
    param([int]$Port, [string]$Thumb)
    & netsh http delete sslcert ipport=0.0.0.0:$Port 2>&1 | Out-Null
    $o = & netsh http add sslcert ipport=0.0.0.0:$Port certhash=$Thumb appid=$($script:UI_SslAppId) certstorename=MY 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "netsh http add sslcert failed: $($o.Trim())" }
}
function UI-SslUnbind { param([int]$Port) try { & netsh http delete sslcert ipport=0.0.0.0:$Port 2>&1 | Out-Null } catch { } }
function UI-CertSha256 { param($Cert) try { return (-join ([System.Security.Cryptography.SHA256]::Create().ComputeHash($Cert.RawData) | ForEach-Object { $_.ToString('X2') })) -replace '(..)(?!$)', '$1:' } catch { return '' } }

function UI-OpenBrowser {
    param([string]$Url)
    try {
        try { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList "`"$Url`"" | Out-Null }
        catch { Start-Process -FilePath $Url | Out-Null }
        return $true
    } catch { return $false }
}

# ---- operations (the only things the browser can ask for) ------------------------------------
# Job = $true : runs as a task (log + prompts in the browser). Mut = $true : state republished after it.
# Web ops that need the on-demand NetAgent module (Module 14d) load it first or fail with the reason.
function UI-NeedNetAgent { if (-not (Use-NetAgent -Quiet)) { throw $script:NA_LoadError } }
function UI-Op { param([string]$Name, [bool]$Job, [bool]$Mut, [string]$Title, [scriptblock]$Do) $script:UI_Ops[$Name] = @{ Name = $Name; Job = $Job; Mut = $Mut; Title = $Title; Do = $Do } }

function UI-BuildOps {
    $script:UI_Ops = @{}
    Sync-FleetWol

    UI-Op 'state' $false $false 'Refresh' { param($a) UI-PublishState; UI-Result 'ok' }

    # ---------------- install / uninstall ----------------
    UI-Op 'app.install' $true $true 'Install' {
        param($a)
        $list = @(foreach ($i in (UI-Arr $a.ids)) { $x = UI-FindApp $i; if ($x) { $x } })
        if ($list.Count -eq 0) { throw 'No app selected.' }
        Show-PageTitle "INSTALLING $($list.Count) APPLICATION(S)"
        Invoke-AppBatch -Verb Install -Apps $list -Before { UI-CheckCancel }
    }
    UI-Op 'app.uninstall' $true $true 'Uninstall' {
        param($a)
        $list = @(foreach ($i in (UI-Arr $a.ids)) { $x = UI-FindApp $i; if ($x) { $x } })
        if ($list.Count -eq 0) { throw 'No app selected.' }
        Show-PageTitle "UNINSTALLING $($list.Count) APPLICATION(S)"
        Invoke-AppBatch -Verb Uninstall -Apps $list -Before { UI-CheckCancel }
    }
    UI-Op 'category.install' $true $true 'Install category' {
        param($a)
        $c = UI-Str $a.name 60
        $list = @($script:AppsConfig | Where-Object { $_.Category -eq $c })
        if ($list.Count -eq 0) { throw "Category '$c' has no apps." }
        Show-PageTitle "INSTALLING CATEGORY: $c  ($($list.Count) apps)"
        Invoke-AppBatch -Verb Install -Apps $list -Before { UI-CheckCancel }
    }
    UI-Op 'pack.install' $true $true 'Install pack' {
        param($a)
        $p = UI-FindPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        Show-PageTitle "INSTALLING PACK: $($p.Name)"
        Invoke-AppBatch -Verb Install -Apps @($p.Apps) -Before { UI-CheckCancel }
    }
    UI-Op 'pack.uninstall' $true $true 'Uninstall pack' {
        param($a)
        $p = UI-FindPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        Show-PageTitle "UNINSTALLING PACK: $($p.Name)"
        Invoke-AppBatch -Verb Uninstall -Apps @($p.Apps) -Before { UI-CheckCancel }
    }
    UI-Op 'app.status' $true $false 'Check installed' {
        param($a)
        $map = @{}
        $list = @($script:AppsConfig)
        $wl = ''
        if (UI-WingetOk) {
            Write-Host ' Reading the list of installed packages (winget list)...' -ForegroundColor Cyan
            $prev = $null
            try { $prev = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            try { $wl = (@(Invoke-Busy -Label "Reading installed apps (winget list)" -Script { & winget list --accept-source-agreements --disable-interactivity 2>&1 | Out-String -Width 500 }) -join "") }
            finally { if ($prev) { try { [Console]::OutputEncoding = $prev } catch { } } }
        }
        foreach ($x in $list) {
            UI-CheckCancel
            if ($x.Type -eq 'Winget' -or $x.Type -eq 'MSStore') { $map[$x.ID] = [bool]($wl -match ('(?im)(^|\s)' + [regex]::Escape($x.ID) + '(\s|$)')) }
            else { $map[$x.ID] = [bool](AI-InstalledInRegistry $x.Name) }
        }
        Write-Host (" {0} of {1} app(s) installed." -f @($map.Values | Where-Object { $_ }).Count, $map.Count) -ForegroundColor Green
        UI-Result $map
    }

    # ---------------- updates ----------------
    UI-Op 'upgrades.list' $true $false 'Pending updates' {
        param($a)
        Write-Host ' Reading pending upgrades...' -ForegroundColor Cyan
        $rows = @(Get-PendingWingetUpgrades | ForEach-Object { @{ Name = [string]$_.Name; Id = [string]$_.Id } })
        Write-Host " $($rows.Count) pending." -ForegroundColor Gray
        UI-Result $rows
    }
    UI-Op 'upgrades.all' $true $true 'Update all' {
        param($a)
        if (-not (UI-WingetOk)) { throw 'winget is not available.' }
        Write-Host ' Running: winget upgrade --all --include-unknown --silent' -ForegroundColor Cyan
        Show-Progress -Activity 'Updating all apps' -Status 'winget upgrade --all' -Id 2
        try { & winget upgrade --all --include-unknown --silent --accept-source-agreements --accept-package-agreements } finally { Complete-Progress -Id 2 }
        $rc = $LASTEXITCODE
        Write-ItbHistory -Action 'Update all' -Result (Get-ExitResult $rc) -Code $rc
        Show-Message "Update pass finished (winget exit code $rc)." $(if ($rc -eq 0) { 'Success' } else { 'Warning' })
        Write-Host " User-scope apps that fail as Administrator: use 'Second pass without admin'." -ForegroundColor DarkGray
    }
    UI-Op 'upgrades.force' $true $true 'Force-install' {
        param($a)
        $fl = @(UI-Arr $a.ids); $fi = 0
        foreach ($id in $fl) {
            UI-CheckCancel
            $fi++; Show-Progress -Activity 'Force-installing' -Status ("{0}/{1}: {2}" -f $fi, $fl.Count, $id) -Percent ([int](($fi - 1) * 100 / [Math]::Max(1, $fl.Count))) -Id 2
            if ($id -notmatch '^[A-Za-z0-9][\w.+\-]*$') { Show-Message "Invalid winget ID: $id" 'Error'; continue }
            Write-Host " Force-installing $id..." -ForegroundColor Cyan
            & winget install --id $id --exact --force --silent --accept-source-agreements --accept-package-agreements
            $fRc = $LASTEXITCODE; Write-ItbHistory -Action 'Force install' -App @{ Name = $id; ID = $id; Type = 'Winget' } -Result (Get-ExitResult $fRc) -Code $fRc; $global:LASTEXITCODE = $fRc
            Show-Message "${id}: winget exit code $LASTEXITCODE." $(if ($LASTEXITCODE -eq 0) { 'Success' } else { 'Warning' })
        }
        Complete-Progress -Id 2
    }
    UI-Op 'upgrades.user' $true $false 'Second pass without admin' { param($a) Start-UserScopeUpgrade }

    # ---------------- catalog ----------------
    UI-Op 'winget.search' $true $false 'Search' {
        param($a)
        $q = UI-Str $a.q 100
        if (-not $q) { throw 'Type a search term.' }
        UI-Result @(Search-Winget -SearchTerm $q | ForEach-Object { @{ Name = [string]$_.Name; ID = [string]$_.ID; Source = [string]$_.Source; Desc = [string]$_.Desc } })
    }
    # ---------------- history / inventory / scheduled tasks / remote (Module 9b) ----------------
    UI-Op 'history.list' $false $false 'History' {
        param($a)
        $rows = @(Get-ItbHistory -Last 300 -Filter (UI-Str $a.filter 100))
        [array]::Reverse($rows)
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Date = "$($_.Date)"; Computer = "$($_.Computer)"; User = "$($_.User)"; Source = "$($_.Source)"; Action = "$($_.Action)"; Name = "$($_.Name)"; ID = "$($_.ID)"; Result = "$($_.Result)"; Code = "$($_.Code)"; Detail = "$($_.Detail)" } }); file = (Get-HistoryFile) }
    }
    UI-Op 'history.export' $false $false 'Export history' { param($a) UI-Result (Export-ItbHistoryCsv) }
    UI-Op 'history.clear' $false $true 'Clear history' { param($a) Remove-Item -LiteralPath (Get-HistoryFile) -Force -ErrorAction SilentlyContinue; Show-Message 'History cleared.' 'Success'; UI-Result 'ok' }
    UI-Op 'inventory.run' $true $false 'Inventory report' {
        param($a)
        if (@($script:AppsConfig).Count -eq 0) { throw 'The catalog is empty.' }
        $rows = @(Get-AppInventory)
        $r = Export-AppInventory -Rows $rows
        Write-ItbHistory -Action 'Inventory' -Result 'OK' -Detail ("{0} apps, {1} installed, {2} updates" -f $r.Total, $r.Installed, $r.Updates)
        Show-Message ("{0} catalog app(s): {1} installed, {2} with updates." -f $r.Total, $r.Installed, $r.Updates) 'Success'
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Category = $_.Category; Name = $_.Name; ID = $_.ID; Type = $_.Type; Installed = $_.Installed; Version = $_.Version; Update = $_.Update } }); csv = $r.Csv; html = $r.Html; total = $r.Total; installed = $r.Installed; updates = $r.Updates }
    }
    UI-Op 'file.open' $false $false 'Open file' {
        param($a)
        $f = UI-Str $a.path 500
        $root = (Get-ItbRoot).TrimEnd('\') + '\'
        if (-not $f.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $f)) { throw 'Only ITToolBox reports and logs can be opened.' }
        Start-Process -FilePath $f | Out-Null; UI-Result 'ok'
    }
    UI-Op 'tasks.list' $false $false 'Scheduled tasks' { param($a) UI-Result @{ tasks = @(Get-ItbTasks | ForEach-Object { [ordered]@{ Name = $_.Name; State = $_.State; Next = $_.Next; Last = $_.Last; Result = $_.Result; Who = $_.Who } }); kinds = $(if (Test-ItbOrchestrator) { $script:ItbTaskKinds } else { $k2 = [ordered]@{}; foreach ($kk in $script:ItbTaskKinds.Keys) { if ($kk -ne 'Wake') { $k2[$kk] = $script:ItbTaskKinds[$kk] } }; $k2 }); pcs = @(Get-FleetPcs | ForEach-Object { "$($_.Name)" }) } }
    UI-Op 'tasks.save' $false $true 'Save scheduled task' {
        param($a)
        $wk = @(); if ((UI-Str $a.kind 20) -eq 'Wake') { $wk = @(ConvertTo-ComputerList (UI-Str $a.pcs 4000)) }
        $n = Register-ItbTask -Pcs $wk -Kind (UI-Str $a.kind 20) -Every $(if ((UI-Str $a.every 10) -eq 'Weekly') { 'Weekly' } else { 'Daily' }) -At (UI-Str $a.at 5) -Day $(if ($a.day) { UI-Str $a.day 10 } else { 'Sunday' }) -RunAs $(if ((UI-Str $a.runas 10) -eq 'System') { 'System' } else { 'User' })
        Show-Message "Task '$n' saved." 'Success'; UI-Result $n
    }
    UI-Op 'tasks.delete' $false $true 'Delete scheduled task' { param($a) Unregister-ItbTask (UI-Str $a.name 80); Show-Message 'Deleted.' 'Success'; UI-Result 'ok' }
    UI-Op 'tasks.run' $false $false 'Run scheduled task' { param($a) Start-ItbTask (UI-Str $a.name 80); Show-Message 'Started in the background.' 'Success'; UI-Result 'ok' }
    UI-Op 'fleet.list' $false $false 'Remote Box' {
        param($a)
        Sync-FleetWol
        $o = @{ pcs = @(Get-FleetPcs | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Target = "$($_.Target)"; Ip = "$($_.Ip)"; Version = "$($_.Version)"; OS = "$($_.OS)"; WinRM = [bool]$_.WinRM; Group = "$($_.Group)"; LastSeen = "$($_.LastSeen)"; Manual = [bool]$_.Manual; Mac = "$($_.Mac)"; Cred = "$($_.Cred)"; InWol = [bool]($_.Mac -and (Get-WolDeviceByMac (ConvertTo-WolMac "$($_.Mac)"))) } }); guide = @(Get-FleetGuideLines); role = (Get-ItbRole); creds = @(Get-FleetCreds | ForEach-Object { [ordered]@{ Name = $_.Name; User = $_.User; Pcs = @($_.Pcs); Note = $_.Note } }) }
        $o.interval = Get-FleetCheckSec; $o.localVersion = "$SCRIPT_VERSION"
        if ($a.agent -ne $false) { $o.agent = Get-ItbAgentStatus }
        UI-Result $o
    }
    UI-Op 'role.set' $false $true 'Remote Box role' {
        param($a)
        $e = Set-ItbOrchestrator ([bool]$a.orchestrator); if ($e) { throw $e }
        UI-Result (Get-ItbRole)
    }
    UI-Op 'fleet.discover' $false $true 'Discover PCs' {
        param($a)
        Assert-ItbOrchestrator
        $f = @(Find-ItbPcs -Group (UI-Str $a.group 64) -Extra @((UI-Str $a.extra 500)) -Seconds 3)
        UI-Result @{ found = @($f | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Ip = "$($_.Ip)"; Version = "$($_.Version)" } }) }
    }
    UI-Op 'fleet.interval' $false $true 'Agent check interval' {
        param($a)
        Assert-ItbOrchestrator
        $e = Set-FleetCheckSec $a.sec; if ($e) { throw $e }
        UI-Result @{ sec = (Get-FleetCheckSec) }
    }
    UI-Op 'fleet.agents' $false $false 'Agent check' {
        param($a)
        Assert-ItbOrchestrator
        $nm = @(UI-Arr $a.names | ForEach-Object { "$_" })
        $up = @(Test-FleetAgents -Names $nm -Seconds 1)
        $reach = @(Test-FleetReach -Names $nm) + $up | Select-Object -Unique
        UI-Result @{ live = @($up); up = @($reach) }
    }
    UI-Op 'fleet.pccred' $false $true 'Default credential of a PC' {
        param($a)
        Assert-ItbOrchestrator
        $e = Set-FleetPcCred -Name (UI-Str $a.name 253) -Cred (UI-Str $a.cred 40); if ($e) { throw $e }
        UI-Result 'ok'
    }
    UI-Op 'fleet.add' $false $true 'Add PCs' {
        param($a)
        Assert-ItbOrchestrator
        $n = 0; foreach ($x in @(ConvertTo-ComputerList (UI-Str $a.names 2000))) { Add-FleetPc $x; $n++ }
        if ($n -eq 0) { throw 'No valid computer names.' }
        UI-Result $n
    }
    UI-Op 'fleet.forget' $false $true 'Remove PCs' { param($a) Remove-FleetPc -Names @(UI-Arr $a.names | ForEach-Object { "$_" }); UI-Result 'ok' }
    UI-Op 'fleet.test' $true $false 'Test connection' {
        param($a)
        Assert-ItbOrchestrator
        $pcs = @(foreach ($n in (UI-Arr $a.names)) { $x = "$n".Trim(); if ($x -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$') { $x } })
        if ($pcs.Count -eq 0) { throw 'No PC selected.' }
        Show-PageTitle 'TEST CONNECTION (WinRM)'
        Initialize-FleetClient -Targets $pcs
        $rows = @(foreach ($p in $pcs) {
            $r = Test-FleetPc -Computer $p -Credential (Resolve-FleetAuthFor -Computer $p -Auth (UI-Str $a.auth 800))
            if ($r.Ok) { Write-Host ("  [OK] {0}" -f $p) -ForegroundColor Green } else { Write-Host ("  [X]  {0}: {1}" -f $p, $r.Detail) -ForegroundColor Red; if ($r.Hint) { Write-Host ("       {0}" -f $r.Hint) -ForegroundColor Yellow } }
            [ordered]@{ Computer = $p; Ok = $r.Ok; Detail = $r.Detail; Hint = $r.Hint }
        })
        UI-Result @{ rows = $rows }
    }
    UI-Op 'fleet.wol' $false $true 'Add PCs to Wake on LAN' {
        param($a)
        Assert-ItbOrchestrator
        $rows = @(foreach ($n in (UI-Arr $a.names)) { $e = Add-FleetPcToWol -Name "$n"; [ordered]@{ Name = "$n"; Ok = (-not $e); Detail = $(if ($e) { "$e" } else { 'in Wake on LAN' }) } })
        if ($rows.Count -eq 0) { throw 'No PC selected.' }
        UI-Result @{ rows = $rows }
    }
    UI-Op 'fleet.wake' $false $false 'Wake PCs' {
        param($a)
        Assert-ItbOrchestrator
        $rows = @(Invoke-FleetWake -Names @(UI-Arr $a.names))
        if ($rows.Count -eq 0) { throw 'No PC selected.' }
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Mac = "$($_.Mac)"; Ok = ($_.Sent -gt 0); Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'cred.save' $false $true 'Save credential' {
        param($a)
        Assert-ItbOrchestrator
        $pw = $null; if ("$($a.password)") { $pw = ConvertTo-SecureString -String "$($a.password)" -AsPlainText -Force }
        $e = Set-FleetCred -Name (UI-Str $a.name 40) -User (UI-Str $a.user 128) -Password $pw -Pcs @((UI-Str $a.pcs 2000) -split '[,;\s]+' | Where-Object { $_ }) -Note (UI-Str $a.note 80)
        if ($e) { throw $e }
        UI-Result 'ok'
    }
    UI-Op 'cred.delete' $false $true 'Delete credential' {
        param($a)
        Assert-ItbOrchestrator
        Remove-FleetCred -Names @(UI-Arr $a.names); UI-Result 'ok'
    }
    UI-Op 'local.list' $false $false 'Local files' {
        param($a)
        UI-Result (Get-ItbLocalList (UI-Str $a.path 1000))
    }
    UI-Op 'rfs.list' $false $false 'Remote files' {
        param($a)
        Assert-ItbOrchestrator
        $au = UI-Str $a.auth 60; if ($au -ieq 'ask') { throw "'Another user' is only available in the console explorer." }
        UI-Result (Invoke-FleetFs -Computer (UI-Str $a.pc 253) -Op List -Path (UI-Str $a.path 1000) -Auth $au)
    }
    UI-Op 'rfs.read' $false $false 'Read remote file' {
        param($a)
        Assert-ItbOrchestrator
        $au = UI-Str $a.auth 60; if ($au -ieq 'ask') { throw "'Another user' is only available in the console explorer." }
        UI-Result (Invoke-FleetFs -Computer (UI-Str $a.pc 253) -Op ReadText -Path (UI-Str $a.path 1000) -Auth $au)
    }
    UI-Op 'rfs.act' $false $false 'Remote file change' {
        param($a)
        Assert-ItbOrchestrator
        $au = UI-Str $a.auth 60; if ($au -ieq 'ask') { throw "'Another user' is only available in the console explorer." }
        $op = switch (UI-Str $a.op 12) { 'Mkdir' { 'Mkdir' } 'NewFile' { 'NewFile' } 'WriteText' { 'WriteText' } 'Rename' { 'Rename' } 'Delete' { 'Delete' } default { throw 'Unknown operation.' } }
        $arg = if ($op -eq 'WriteText') { "$($a.arg)" } else { UI-Str $a.arg 255 }
        if ($op -eq 'WriteText' -and $arg.Length -gt 5242880) { throw 'Content too large (max 5 MB).' }
        UI-Result (Invoke-FleetFs -Computer (UI-Str $a.pc 253) -Op $op -Path (UI-Str $a.path 1000) -Arg $arg -Auth $au)
    }
    UI-Op 'rfs.get' $true $false 'Download remote file' {
        param($a)
        Assert-ItbOrchestrator
        $au = UI-Str $a.auth 60; if ($au -ieq 'ask') { throw "'Another user' is only available in the console explorer." }
        Show-PageTitle 'DOWNLOAD FROM REMOTE PC'
        $e = Receive-FleetFile -Computer (UI-Str $a.pc 253) -RemotePath (UI-Str $a.path 1000) -LocalDir (UI-Str $a.dir 500) -Auth $au
        if ($e) { throw $e }
        Show-Message 'Download finished.' 'Success'
    }
    UI-Op 'fleet.send' $true $false 'Send files' {
        param($a)
        Assert-ItbOrchestrator
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000)); if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        $paths = @((UI-Str $a.paths 8000) -split "[`r`n;]+" | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ })
        $dest = UI-Str $a.dest 260
        if ($paths.Count -eq 0) { throw 'Give at least one file or folder path (on this PC).' }
        if (-not (Test-FleetDestPath "$dest\")) { throw 'Destination must be an absolute path on the remote PC (C:\Folder or \\server\share).' }
        Show-PageTitle ("SEND {0} ITEM(S) TO {1} PC(S)" -f $paths.Count, $pcs.Count)
        $rows = @(Send-FleetFiles -Computers $pcs -Paths $paths -Dest $dest -Auth (UI-Str $a.auth 800))
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Result = (Get-ExitResult $_.Code); Code = "$($_.Code)"; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'fleet.get' $true $false 'Get files' {
        param($a)
        Assert-ItbOrchestrator
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000)); if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        $paths = @((UI-Str $a.paths 8000) -split "[`r`n;]+" | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ })
        $dir = UI-Str $a.dir 500
        if ($paths.Count -eq 0) { throw 'Give at least one remote file or folder path.' }
        if (-not $dir) { throw 'Give the local destination folder.' }
        foreach ($q in $paths) { if (-not (Test-FleetDestPath $q)) { throw "Remote path must be absolute (C:\Folder or \\server\share): $q" } }
        Show-PageTitle ("GET {0} ITEM(S) FROM {1} PC(S)" -f $paths.Count, $pcs.Count)
        $rows = @(Receive-FleetFiles -Computers $pcs -RemotePaths $paths -LocalDir $dir -Auth (UI-Str $a.auth 800))
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Result = (Get-ExitResult $_.Code); Code = "$($_.Code)"; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'fleet.update' $true $false 'Update agents' {
        param($a)
        Assert-ItbOrchestrator
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000)); if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        Show-PageTitle ("UPDATE ITTOOLBOX ON {0} PC(S)" -f $pcs.Count)
        $rows = @(Update-FleetAgents -Computers $pcs -Force:([bool]$a.force) -Auth (UI-Str $a.auth 800))
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Result = (Get-ExitResult $_.Code); Code = "$($_.Code)"; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'fleet.power' $true $false 'Remote power' {
        param($a)
        Assert-ItbOrchestrator
        $act = switch (UI-Str $a.action 12) { 'Restart' { 'Restart' } 'Cancel' { 'Cancel' } default { 'Shutdown' } }
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000)); if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        $d = 0; if ($act -ne 'Cancel' -and (UI-Str $a.delay 12)) { $d = ConvertTo-DelaySeconds (UI-Str $a.delay 12); if ($d -lt 0) { throw 'Invalid time (use 30s, 30m, 2h, 1d or HH:mm).' } }
        Show-PageTitle ("REMOTE {0}: {1} PC(S)" -f $act.ToUpper(), $pcs.Count)
        $rows = @(Invoke-FleetPower -Computers $pcs -Action $act -DelaySec $d -Message (UI-Str $a.message 200) -Force:([bool]$a.force) -Auth (UI-Str $a.auth 800))
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Result = (Get-ExitResult $_.Code); Code = "$($_.Code)"; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'agent.enable' $true $true 'Agent mode ON' {
        param($a)
        Show-PageTitle 'PREPARE THIS PC TO RECEIVE ORDERS'
        $log = @(Enable-ItbAgent -Group (UI-Str $a.group 64) -AllowFrom (UI-Str $a.allow 200) -Workgroup:([bool]$a.workgroup))
        UI-Result @{ ok = (@($log | Where-Object { -not $_.Ok }).Count -eq 0); steps = @($log | ForEach-Object { [ordered]@{ Step = "$($_.Step)"; Ok = [bool]$_.Ok; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'agent.disable' $true $true 'Agent mode OFF' {
        param($a)
        Show-PageTitle 'AGENT MODE OFF'
        $log = @(Disable-ItbAgent -DisableRemoting:([bool]$a.remoting))
        UI-Result @{ ok = (@($log | Where-Object { -not $_.Ok }).Count -eq 0); steps = @($log | ForEach-Object { [ordered]@{ Step = "$($_.Step)"; Ok = [bool]$_.Ok; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'agent.stop' $true $true 'Agent service stop' {
        param($a)
        Show-PageTitle 'STOP THE AGENT SERVICE'
        $log = @(Stop-ItbAgentService)
        UI-Result @{ ok = (@($log | Where-Object { -not $_.Ok }).Count -eq 0); steps = @($log | ForEach-Object { [ordered]@{ Step = "$($_.Step)"; Ok = [bool]$_.Ok; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'agent.start' $true $true 'Agent service start' {
        param($a)
        Show-PageTitle 'START THE AGENT SERVICE'
        $log = @(Start-ItbAgentService)
        UI-Result @{ ok = (@($log | Where-Object { -not $_.Ok }).Count -eq 0); steps = @($log | ForEach-Object { [ordered]@{ Step = "$($_.Step)"; Ok = [bool]$_.Ok; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'remote.deploy' $true $false 'Remote deployment' {
        param($a)
        Assert-ItbOrchestrator
        $verb = switch (UI-Str $a.verb 12) { 'Uninstall' { 'Uninstall' } 'UpgradeAll' { 'UpgradeAll' } default { 'Install' } }
        $list = @(foreach ($i in (UI-Arr $a.ids)) { $x = UI-FindApp $i; if ($x) { $x } })
        if ($verb -eq 'Install') { foreach ($pn in (UI-Arr $a.packs)) { $pk = UI-FindPack $pn; if ($pk) { $list += @($pk.Apps) } } }
        $seen = @{}; $list = @($list | Where-Object { $_ -and -not $seen["$($_.Name)".ToLowerInvariant()]++ })
        $scr = @(); if ($verb -eq 'Install') { $scr = @(foreach ($n in (UI-Arr $a.scripts)) { $x = UI-FindScript $n; if ($x) { $x } }) }
        if ($list.Count -eq 0 -and $scr.Count -eq 0 -and $verb -ne 'UpgradeAll') { throw 'Nothing selected (apps, packs or scripts).' }
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000))
        if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        Show-PageTitle ("REMOTE {0}: {1} APP(S), {2} SCRIPT(S) ON {3} PC(S)" -f $verb.ToUpper(), $list.Count, $scr.Count, $pcs.Count)
        $au = UI-Str $a.auth 60
        $rows = @()
        if ($list.Count -gt 0 -or $verb -eq 'UpgradeAll') { $rows += @(Invoke-RemoteDeploy -Computers $pcs -Apps $list -Verb $verb -Auth $au) }
        if ($scr.Count -gt 0) { $rows += @(Invoke-RemoteScripts -Computers $pcs -Scripts $scr -Auth $au) }
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Result = (Get-ExitResult $_.Code); Code = "$($_.Code)"; Detail = "$($_.Detail)" } }) }
    }
    UI-Op 'fleet.inventory' $true $false 'Check installed apps' {
        param($a)
        Assert-ItbOrchestrator
        $pcs = @(ConvertTo-ComputerList (UI-Str $a.computers 4000))
        if ($pcs.Count -eq 0) { throw 'No valid computer names.' }
        $apps = @(foreach ($i in (UI-Arr $a.ids)) { $x = UI-FindApp $i; if ($x) { $x } })
        if ((UI-Arr $a.ids).Count -gt 0 -and $apps.Count -eq 0) { throw 'None of the apps was found in the catalog.' }
        if ($apps.Count -eq 0) { $apps = @($script:AppsConfig) }
        if ($apps.Count -eq 0) { throw 'The catalog is empty.' }
        Show-PageTitle ("CHECK INSTALLED APPS: {0} APP(S) ON {1} PC(S)" -f $apps.Count, $pcs.Count)
        $rows = @(Invoke-FleetInventory -Computers $pcs -Apps $apps -Auth (UI-Str $a.auth 800))
        UI-Result @{ rows = @($rows | ForEach-Object { [ordered]@{ Computer = "$($_.Computer)"; Name = "$($_.Name)"; Installed = "$($_.Installed)"; Version = "$($_.Version)"; Detail = "$($_.Detail)" } }); csv = "$script:FleetInventoryCsv" }
    }
    UI-Op 'download.sha256' $true $false 'Compute SHA-256' {
        param($a)
        $u = UI-Str $a.url 1000
        if ($u -notmatch '^https?://\S+$') { throw 'The URL must start with http:// or https://' }
        $h = Get-UrlSha256 -Url $u
        if (-not $h) { throw 'Could not download the file to compute its hash.' }
        UI-Result $h
    }
    UI-Op 'winget.verify' $true $false 'Verify ID' {
        param($a)
        $id = UI-Str $a.id 200
        $n = Test-WingetId -Id $id
        if (-not $n) { throw "No exact package found for '$id'." }
        UI-Result @{ name = [string]$n; description = $(if ($script:WingetLastInfo) { [string]$script:WingetLastInfo.Description } else { '' }) }
    }
    UI-Op 'app.save' $true $true 'Save app' {
        param($a)
        $new = ConvertTo-CanonicalApp -a $a.app
        if ([string]::IsNullOrWhiteSpace($new.Name)) { throw 'The name is empty.' }
        $err = Test-AppEntry -App $new
        if ($err) { throw "Invalid app: $err." }
        $origId = UI-Str $a.orig 1000
        $orig = $null
        if ($origId) { $orig = UI-FindApp $origId; if (-not $orig) { throw "App '$origId' not found." } }
        $dup = @($script:AppsConfig | Where-Object { -not [object]::ReferenceEquals($_, $orig) -and $_.ID -ieq $new.ID })
        if ($dup.Count -gt 0) { throw "Another app already uses that ID / URL ('$($dup[0].Name)')." }
        foreach ($u in @(Get-AppScriptUrls $new)) {
            if ($orig -and (@(Get-AppScriptUrls $orig) -contains $u)) { continue }
            if (-not $script:ScriptTrustCache.ContainsKey($u)) { $script:ScriptTrustCache[$u] = [bool](Confirm-RemoteScriptTrust -Url $u) }
            if (-not $script:ScriptTrustCache[$u]) { throw 'Remote script not trusted - nothing was saved.' }
        }
        if ($orig) {
            $orig.Name = $new.Name; $orig.Category = $new.Category; $orig.ID = $new.ID; $orig.Type = $new.Type; $orig.Params = $new.Params
            $orig.Prereq = (Copy-Prereq $new.Prereq)
            $orig.Description = $new.Description
            $orig.Sha256 = $new.Sha256; $orig.UninstallMatch = $new.UninstallMatch
        } else { $script:AppsConfig += $new }
        UI-Saved (Save-AppsToScript) 'the apps'
        Show-Message "App '$($new.Name)' saved." 'Success'
        UI-Result @{ id = $new.ID }
    }
    UI-Op 'app.delete' $false $true 'Delete apps' {
        param($a)
        $ids = @(UI-Arr $a.ids | ForEach-Object { $_.ToLowerInvariant() })
        if ($ids.Count -eq 0) { throw 'No app selected.' }
        $script:AppsConfig = @($script:AppsConfig | Where-Object { $ids -notcontains $_.ID.ToLowerInvariant() })
        UI-Saved (Save-AppsToScript) 'the apps'
        UI-Result $ids.Count
    }
    UI-Op 'app.move' $false $true 'Move apps' {
        param($a)
        $cat = UI-Str $a.category 60
        if (-not $cat) { throw 'Choose a category.' }
        $ids = @(UI-Arr $a.ids | ForEach-Object { $_.ToLowerInvariant() })
        foreach ($x in @($script:AppsConfig)) { if ($ids -contains $x.ID.ToLowerInvariant()) { $x.Category = $cat } }
        UI-Saved (Save-AppsToScript) 'the apps'
        UI-Result $ids.Count
    }
    UI-Op 'category.add' $false $true 'New category' {
        param($a)
        $err = Add-Category (UI-Str $a.name 60)
        if ($err) { throw $err }
        UI-Result 1
    }
    UI-Op 'category.rename' $false $true 'Rename category' {
        param($a)
        $old = UI-Str $a.name 60; $nn = UI-Str $a.newName 60
        if (-not $nn) { throw 'The new name is empty.' }
        if ($nn -ceq $old) { UI-Result 0; return }
        if ($nn -ine $old -and @(Get-Categories | Where-Object { $_ -eq $nn }).Count -gt 0) { throw "A category named '$nn' already exists." }
        foreach ($x in @($script:AppsConfig)) { if ($x.Category -eq $old) { $x.Category = $nn } }
        foreach ($l in @($script:AppLists)) { foreach ($x in @($l.Apps)) { if ($x.Category -eq $old) { $x.Category = $nn } } }
        Rename-ExtraCategory $old $nn
        UI-Saved (Save-AppsToScript) 'the apps'
        UI-Saved (Save-ListsToScript) 'the packs'
        UI-Result 1
    }
    UI-Op 'category.delete' $false $true 'Delete category' {
        param($a)
        $c = UI-Str $a.name 60
        $in = @($script:AppsConfig | Where-Object { $_.Category -eq $c })
        if ($in.Count -eq 0) {
            if (@($script:ExtraCategories) -notcontains $c) { throw "Category '$c' not found." }
            Remove-ExtraCategory $c
            UI-Result 0; return
        }
        Remove-ExtraCategory $c
        if ([string]$a.mode -eq 'delete') {
            $ids = @($in | ForEach-Object { $_.ID })
            $script:AppsConfig = @($script:AppsConfig | Where-Object { $ids -notcontains $_.ID })
        } else {
            $t = UI-Str $a.target 60
            if (-not $t -or $t -eq $c) { throw 'Choose another category to move the apps to.' }
            foreach ($x in $in) { $x.Category = $t }
        }
        UI-Saved (Save-AppsToScript) 'the apps'
        UI-Result $in.Count
    }

    # ---------------- packs ----------------
    UI-Op 'pack.create' $false $true 'New pack' {
        param($a)
        $n = UI-Str $a.name 100
        if (-not $n) { throw 'The pack name is empty.' }
        if (UI-FindPack $n) { throw "A pack named '$n' already exists." }
        $script:AppLists += @{ Name = $n; Apps = @() }
        UI-Saved (Save-ListsToScript) 'the packs'
        UI-Result $n
    }
    UI-Op 'pack.rename' $false $true 'Rename pack' {
        param($a)
        $p = UI-FindPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        $nn = UI-Str $a.newName 100
        if (-not $nn) { throw 'The new name is empty.' }
        $o = UI-FindPack $nn
        if ($o -and -not [object]::ReferenceEquals($o, $p)) { throw "A pack named '$nn' already exists." }
        $p.Name = $nn
        UI-Saved (Save-ListsToScript) 'the packs'
        UI-Result $nn
    }
    UI-Op 'pack.delete' $false $true 'Delete pack' {
        param($a)
        $p = UI-FindPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        $script:AppLists = @($script:AppLists | Where-Object { -not [object]::ReferenceEquals($_, $p) })
        UI-Saved (Save-ListsToScript) 'the packs'
        UI-Result 1
    }
    UI-Op 'pack.setApps' $false $true 'Pack apps' {
        param($a)
        $p = UI-FindPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        $apps = @()
        foreach ($id in (UI-Arr $a.ids)) {
            $have = @(@($p.Apps) | Where-Object { $_.ID -ieq $id }) | Select-Object -First 1
            if ($have) { $apps += $have; continue }
            $c = UI-FindApp $id
            if ($c) { $apps += (Copy-App $c) }
        }
        $p.Apps = @($apps)
        UI-Saved (Save-ListsToScript) 'the packs'
        UI-Result $apps.Count
    }

    # ---------------- script library ----------------
    UI-Op 'script.get' $false $false 'Script code' {
        param($a)
        $s = UI-FindScript (UI-Str $a.name 120); if (-not $s) { throw 'Script not found.' }
        UI-Result ([string]$s.Code)
    }
    UI-Op 'script.save' $true $true 'Save script' {
        param($a)
        $s = ConvertTo-CanonicalScript $a.script
        $err = Test-ScriptEntry -S $s
        if ($err) { throw "Cannot save: $err." }
        $on = UI-Str $a.orig 120
        $orig = $null
        if ($on) { $orig = UI-FindScript $on; if (-not $orig) { throw "Script '$on' not found." } }
        $dup = @($script:Scripts | Where-Object { -not [object]::ReferenceEquals($_, $orig) -and $_.Name -ieq $s.Name })
        if ($dup.Count -gt 0) { throw 'Another script already uses that name.' }
        $changed = (-not $orig) -or ($orig.Source -ne $s.Source) -or ($orig.Url -ne $s.Url) -or ($orig.Code -cne $s.Code)
        if ($changed -and -not (Confirm-ScriptCodeTrust -S $s)) { throw 'Code not trusted - nothing was saved.' }
        if ($orig) { foreach ($k in @('Name', 'Category', 'Engine', 'Source', 'Url', 'Params', 'Description', 'Code')) { $orig[$k] = $s[$k] } }
        else { $script:Scripts += $s }
        UI-Saved (Save-ScriptsToScript) 'the scripts'
        Show-Message "Script '$($s.Name)' saved." 'Success'
        UI-Result $s.Name
    }
    UI-Op 'script.delete' $false $true 'Delete scripts' {
        param($a)
        $names = @(UI-Arr $a.names)
        $script:Scripts = @($script:Scripts | Where-Object { $n = $_.Name; -not @($names | Where-Object { $_ -ieq $n }).Count })
        UI-Saved (Save-ScriptsToScript) 'the scripts'
        UI-Result $names.Count
    }
    UI-Op 'script.run' $true $false 'Run scripts' {
        param($a)
        $eng = [string]$a.engine
        if (@('', '5.1', '7', 'Any') -notcontains $eng) { $eng = '' }
        foreach ($n in (UI-Arr $a.names)) {
            UI-CheckCancel
            $s = UI-FindScript $n
            if (-not $s) { Show-Message "Script not found: $n" 'Warning'; continue }
            [void](Invoke-LibraryScript -S $s -Engine $eng)
        }
    }
    UI-Op 'script.adhoc' $true $false 'Run code once' {
        param($a)
        $eng = [string]$a.engine; if (@('Any', '5.1', '7') -notcontains $eng) { $eng = 'Any' }
        $s = ConvertTo-CanonicalScript @{ Name = 'Ad hoc'; Category = 'Ad hoc'; Engine = $eng; Source = 'Embedded'; Url = ''; Params = [string]$a.params; Description = ''; Code = [string]$a.code }
        $err = Test-ScriptEntry -S $s
        if ($err) { throw "Cannot run: $err." }
        if (-not (Confirm-ScriptCodeTrust -S $s)) { throw 'Code not trusted - not run.' }
        [void](Invoke-LibraryScript -S $s)
    }

    # ---------------- Wake on LAN ----------------
    UI-Op 'wol.status' $false $true 'Device status' {
        param($a)
        $devs = @($script:WolDevices)
        $out = @{}
        if ($devs.Count -gt 0) {
            $pr = Start-WolProbe -Devices $devs
            $t0 = [datetime]::UtcNow
            while (-not (Test-WolProbeDone $pr) -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 5) { Start-Sleep -Milliseconds 120 }
            [void](Complete-WolProbe -Pr $pr -Devices $devs)
            if ($script:WolIpDirty) { [void](Save-WolToScript); $script:WolIpDirty = $false }
            foreach ($d in $devs) { $lv = $script:WolLive[$d.MAC]; if ($lv) { $out[[string]$d.MAC] = @{ Online = $lv.Online; Via = [string]$lv.Via; IP = [string]$lv.IP } } }
        }
        UI-Result $out
    }
    UI-Op 'wol.wake' $true $false 'Wake on LAN' {
        param($a)
        $devs = @(); $miss = @()
        foreach ($n in (UI-Arr $a.names)) { $d = Get-WolDevice $n; if ($d) { $devs += $d } else { $miss += $n } }
        Invoke-WolWake -Devices $devs -Missing $miss
    }
    UI-Op 'wol.wakeMac' $true $true 'Wake by MAC' {
        param($a)
        $mac = ConvertTo-WolMac $a.mac
        if (-not $mac) { throw 'Invalid MAC address.' }
        $bc = UI-Str $a.broadcast 45
        if (-not (Test-WolBroadcast $bc)) { throw "Invalid broadcast address '$bc'." }
        $port = 9; $pi = 0; if ([int]::TryParse([string]$a.port, [ref]$pi) -and $pi -ge 1 -and $pi -le 65535) { $port = $pi }
        $r = Send-WolPacket -Mac $mac -Broadcast $bc -Port $port
        if ($r.Sent -gt 0) { Show-Message "Magic packet sent to $mac ($($r.Routes) network(s), UDP $port)." 'Success' }
        else { Show-Message "Could not send the packet for $mac (no usable network?)." 'Error' }
        $nm = UI-Str $a.name 80
        if ($nm) { $err = Add-WolDevice -Name $nm -Mac $mac -Broadcast $bc -Port $port; if ($err) { Show-Message "Not saved: $err" 'Warning' } else { Show-Message "Saved as '$nm'." 'Success' } }
    }
    UI-Op 'wol.saveDevice' $false $true 'Save device' {
        param($a)
        $d = ConvertTo-CanonicalWolDevice $a.device
        $err = Test-WolDevice -D $d
        if ($err) { throw "Invalid device: $err." }
        $on = UI-Str $a.orig 80
        $orig = $null
        if ($on) { $orig = Get-WolDevice $on; if (-not $orig) { throw "Device '$on' not found." } }
        $sameName = Get-WolDevice $d.Name
        if ($sameName -and -not [object]::ReferenceEquals($sameName, $orig)) { throw "A device named '$($d.Name)' already exists." }
        $sameMac = Get-WolDeviceByMac $d.MAC
        if ($sameMac -and -not [object]::ReferenceEquals($sameMac, $orig)) { throw "That MAC is already saved as '$($sameMac.Name)'." }
        if ($orig) {
            if ($orig.Name -cne $d.Name) {
                foreach ($p in @($script:WolPacks)) { $p.Devices = @(@($p.Devices) | ForEach-Object { if ($_ -ieq $orig.Name) { $d.Name } else { $_ } }) }
            }
            foreach ($k in @('Name', 'MAC', 'Broadcast', 'Port', 'IP')) { $orig[$k] = $d[$k] }
        } else {
            if (@($script:WolDevices).Count -ge $WOL_MAX_DEVICES) { throw "Too many devices (limit $WOL_MAX_DEVICES)." }
            $script:WolDevices += $d
        }
        UI-Saved (Save-WolToScript) 'Wake on LAN'
        UI-Result $d.Name
    }
    UI-Op 'wol.addMany' $false $true 'Save devices' {
        param($a)
        $ok = 0
        foreach ($x in @($a.devices)) {
            if ($null -eq $x) { continue }
            $err = Add-WolDevice -Name ([string]$x.Name) -Mac ([string]$x.MAC) -Broadcast ([string]$x.Broadcast) -Port $x.Port -IP ([string]$x.IP)
            if ($err) { Show-Message "$($x.Name): $err" 'Warning' } else { $ok++ }
        }
        UI-Result $ok
    }
    UI-Op 'wol.deleteDevices' $false $true 'Delete devices' {
        param($a)
        $names = @(UI-Arr $a.names | ForEach-Object { $_.ToLowerInvariant() })
        $script:WolDevices = @($script:WolDevices | Where-Object { $names -notcontains $_.Name.ToLowerInvariant() })
        foreach ($p in @($script:WolPacks)) { $p.Devices = @(@($p.Devices) | Where-Object { $names -notcontains ([string]$_).ToLowerInvariant() }) }
        UI-Saved (Save-WolToScript) 'Wake on LAN'
        UI-Result $names.Count
    }
    UI-Op 'wol.savePack' $false $true 'Save device pack' {
        param($a)
        $p = ConvertTo-CanonicalWolPack @{ Name = $a.name; Devices = @(UI-Arr $a.devices) }
        if (-not $p.Name) { throw 'The pack name is empty.' }
        $p.Devices = @(foreach ($n in @($p.Devices)) { $d = Get-WolDevice $n; if ($d) { $d.Name } })
        $on = UI-Str $a.orig 100
        $orig = $null
        if ($on) { $orig = Get-WolPack $on; if (-not $orig) { throw "Pack '$on' not found." } }
        $same = Get-WolPack $p.Name
        if ($same -and -not [object]::ReferenceEquals($same, $orig)) { throw "A pack named '$($p.Name)' already exists." }
        if ($orig) { $orig.Name = $p.Name; $orig.Devices = @($p.Devices) }
        else {
            if (@($script:WolPacks).Count -ge $WOL_MAX_PACKS) { throw "Too many packs (limit $WOL_MAX_PACKS)." }
            $script:WolPacks += $p
        }
        UI-Saved (Save-WolToScript) 'Wake on LAN'
        UI-Result $p.Name
    }
    UI-Op 'wol.deletePack' $false $true 'Delete device pack' {
        param($a)
        $p = Get-WolPack (UI-Str $a.name 100); if (-not $p) { throw 'Pack not found.' }
        $script:WolPacks = @($script:WolPacks | Where-Object { -not [object]::ReferenceEquals($_, $p) })
        UI-Saved (Save-WolToScript) 'Wake on LAN'
        UI-Result 1
    }
    UI-Op 'wol.scan' $true $false 'Scan network' {
        param($a)
        $nets = @(Get-WolLocalNetworks)
        if ($nets.Count -eq 0) { throw 'No usable IPv4 network found.' }
        $found = @(Invoke-WolNetworkScan -Networks $nets)
        Write-Host " $($found.Count) device(s) found." -ForegroundColor Green
        UI-Result @($found | ForEach-Object { @{ IP = [string]$_.IP; MAC = [string]$_.MAC; Host = [string]$_.Host } })
    }

    # ---------------- data and sync ----------------
    UI-Op 'data.export' $false $false 'Export' {
        param($a)
        $secs = @(ConvertTo-DataSections @(UI-Arr $a.sections)); if ($secs.Count -eq 0) { $secs = $script:DataDefaultSections }
        $cnt = Get-DataCounts
        if (@($secs | Where-Object { $cnt[$_] -gt 0 }).Count -eq 0) { throw 'There is nothing to export in the chosen section(s).' }
        $json = (New-DataExportObject -Sections $secs -IncludeKeys:(UI-Bool $a.includeKeys)) | ConvertTo-Json -Depth 12
        UI-Result @{ name = (Get-DataExportDefaultName -Sections $secs); text = $json; info = (($secs | ForEach-Object { "$_ $($cnt[$_])" }) -join ', '); sha = (Get-Sha256Hex -Bytes ([System.Text.Encoding]::UTF8.GetBytes($json))) }
    }
    UI-Op 'data.import' $true $true 'Import' {
        param($a)
        $text = [string]$a.text
        if (-not $text.Trim()) { throw 'The file is empty.' }
        $tmp = Join-Path (UI-TempDir) ("ittoolbox_import_{0}.json" -f ([System.IO.Path]::GetRandomFileName() -replace '\.', ''))
        try {
            [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
            Write-Host " File: $(UI-Str $a.name 200)" -ForegroundColor Cyan
            [void](Invoke-DataImport -Source @{ Kind = 'File'; Value = $tmp; Secure = $true; Note = '' } -Sections @(UI-Arr $a.sections))
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
    UI-Op 'data.importServed' $true $true 'Import' {
        param($a)
        $s = Get-HttpSrvState; if (-not $s) { throw 'The HTTP server is not running.' }
        $src = Resolve-CatalogSource ($s.Base + [Uri]::EscapeDataString((UI-Str $a.name 260)))
        if (-not $src) { throw 'Invalid file.' }
        [void](Invoke-DataImport -Source $src)
    }
    UI-Op 'sync.run' $true $true 'Catalog sync' {
        param($a)
        $t = UI-Str $a.source 2000
        if (-not $t) { $t = $script:SyncSettings.DefaultUrl }
        $src = Resolve-CatalogSource $t
        if (-not $src) { throw 'Not a valid source. Use http(s)://... or a file path.' }
        [void](Invoke-CatalogSync -Source $src)
    }
    UI-Op 'sync.setDefault' $false $true 'Default source' {
        param($a)
        if (-not (Set-DefaultCatalogSource (UI-Str $a.url 2000))) { throw 'Not a valid source. Use http(s)://... or a file path.' }
        UI-Result $script:SyncSettings.DefaultUrl
    }
    UI-Op 'sync.resetDefault' $false $true 'Default source' {
        param($a)
        $loc = Get-LocalDefaultSource
        [void](Set-DefaultCatalogSource $loc.Url)
        if ($loc.Local -and -not $loc.Running) { Show-Message 'The local HTTP server is not running: start it in Services.' 'Warning' }
        UI-Result $script:SyncSettings.DefaultUrl
    }
    UI-Op 'sync.unpin' $false $true 'Remove pin' {
        param($a)
        $e = [string]$a.entry
        $script:SyncSettings.PinnedCerts = @(@($script:SyncSettings.PinnedCerts) | Where-Object { $_ -and $_ -ne $e })
        UI-Saved (Save-SyncConfigToScript) 'the settings'
        UI-Result 1
    }
    UI-Op 'sync.startupSave' $false $true 'Startup sync' {
        param($a)
        $s = $script:SyncSettings
        foreach ($k in @('StartupEnabled', 'StartupApps', 'StartupScripts', 'StartupWol', 'StartupServeEnabled')) { if ($a.ContainsKey($k)) { $s[$k] = (UI-Bool $a[$k]) } }
        if (@('Ask', 'Auto') -contains [string]$a.StartupMode) { $s.StartupMode = [string]$a.StartupMode }
        if (@('Shared', 'Section') -contains [string]$a.StartupSourceMode) { $s.StartupSourceMode = [string]$a.StartupSourceMode }
        foreach ($k in @('StartupSource', 'StartupAppsUrl', 'StartupScriptsUrl', 'StartupWolUrl')) { if ($a.ContainsKey($k)) { $s[$k] = (UI-Str $a[$k] 1000) } }
        if ($a.ContainsKey('StartupServeDir')) { $s.StartupServeDir = (UI-Str $a.StartupServeDir 500) }
        if ($a.ContainsKey('StartupLocalHosts')) { $s.StartupLocalHosts = (UI-Str $a.StartupLocalHosts 300) }
        UI-Saved (Save-SyncConfigToScript) 'the settings'
        UI-Result 1
    }
    UI-Op 'sync.startupRun' $true $true 'Startup sync' { param($a) Invoke-StartupSync -Force }

    # ---------------- HTTP server (native) ----------------
    UI-Op 'http.start' $false $true 'HTTP server' {
        param($a)
        if (Get-HttpSrvState) { throw 'The HTTP server is already running.' }
        $dir = (UI-Str $a.dir 500).Trim('"')
        if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { throw "Folder not found: $dir" }
        $port = 0; if (-not [int]::TryParse([string]$a.port, [ref]$port) -or $port -lt 1 -or $port -gt 65535) { throw 'Invalid port.' }
        if (UI-PortInUse -Port $port) { throw "Port $port is already in use." }
        if (-not (Start-HttpSrvCore -Dir $dir -Port $port -Lan (UI-Bool $a.lan))) { throw "The server did not answer on http://127.0.0.1:$port/." }
        UI-Result $port
    }
    UI-Op 'http.stop' $false $true 'HTTP server' { param($a) if (-not (Get-HttpSrvState)) { throw 'The HTTP server was not running.' }; Stop-HttpSrv -Quiet; UI-Result 1 }
    UI-Op 'http.kill' $false $true 'HTTP server' { param($a) UI-Result ([int](Invoke-HttpKill -All)) }
    UI-Op 'http.config' $false $true 'HTTP server' {
        param($a)
        $c = Get-SvcConfig
        if ($a.ContainsKey('autoStart')) { $c.AutoStart = (UI-Bool $a.autoStart) }
        if ($a.ContainsKey('keepAlive')) { $c.KeepAlive = (UI-Bool $a.keepAlive) }
        Save-SvcConfig $c
        UI-Result 1
    }
    UI-Op 'http.files' $false $false 'Served files' {
        param($a)
        $s = Get-HttpSrvState
        $dir = $(if ($s) { $s.Dir } else { (UI-Str $a.dir 500).Trim('"') })
        if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { throw "Folder not found: $dir" }
        $out = @(foreach ($f in @(Get-ServedCatalogs -Dir $dir)) { @{ Name = [string]$f.Name; Kinds = @($f.Kinds); Info = [string]$f.Info } })
        $out += @(foreach ($p in @(Get-ServedPs1 -Dir $dir)) { @{ Name = [string]$p.Name; Kinds = @('PowerShell'); Info = "$([math]::Max(1, [math]::Round($p.Length / 1KB))) KB" } })
        UI-Result $out
    }
    UI-Op 'http.openFolder' $false $false 'Open folder' {
        param($a)
        $s = Get-HttpSrvState; $c = Get-SvcConfig
        $d = $(if ($s) { $s.Dir } else { $c.Dir })
        if (-not $d -or -not (Test-Path -LiteralPath $d)) { throw 'No folder is configured.' }
        Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList "`"$d`"" | Out-Null
        UI-Result $d
    }
    UI-Op 'http.setDefault' $false $true 'Default source' {
        param($a)
        $s = Get-HttpSrvState; if (-not $s) { throw 'The HTTP server is not running.' }
        $leaf = [Uri]::EscapeDataString((UI-Str $a.name 260))
        $chk = $null
        try { $chk = Test-CatalogBytes -Bytes (Get-RemoteBytes -Url ($s.Base + $leaf) -MaxBytes $CATALOG_MAX_BYTES -TimeoutSec 10) }
        catch { $chk = @{ Ok = $false; Error = $_.Exception.Message } }
        if (-not $chk.Ok) { throw "The server does not serve a valid catalog: $($chk.Error)" }
        if ($null -eq $s.PrevDefault -and $script:SyncSettings.DefaultUrl -notlike "http://*:$($s.Port)/*") { $s.PrevDefault = $script:SyncSettings.DefaultUrl }
        [void](Set-DefaultCatalogSource $(if ($s.Lan) { $s.LanBase + $leaf } else { $s.Base + $leaf }))
        UI-Result $script:SyncSettings.DefaultUrl
    }

    # ---------------- AI, language, start mode ----------------
    UI-Op 'ai.chat' $true $true 'AI assistant' {
        param($a)
        $text = UI-Str $a.text 4000
        if (-not $text) { throw 'Empty message.' }
        if ($null -eq $script:AI_State) { AI-LoadState }
        if (-not $script:UI_AiReady) {
            # Web UI: no classic setup screens here; problems point to "AI providers and models"
            $ap = AI-ActiveProvider
            if (-not $ap) { throw 'No AI provider: add one in AI providers and models.' }
            if (-not $ap.Model) { throw "The provider '$($ap.Name)' has no model: choose one in AI providers and models." }
            $pr = AI-ProvPing $ap 6
            if (-not $pr.Ok) { throw "No connection to '$($ap.Name)' ($($ap.Url)): $($pr.Error). Check it in AI providers and models." }
            if (@($pr.Models) -notcontains [string]$ap.Model) { throw "The model '$($ap.Model)' is not on '$($ap.Name)'. Choose another one in AI providers and models." }
            if (-not (AI-Prepare)) { throw 'The AI assistant is not ready (no provider or model). Configure it in Settings > AI providers.' }
            $script:UI_AiReady = $true
        }
        AI-AgentTurn $text
    }
    # ---------------- AI providers (native forms of the Web UI) ----------------
    UI-Op 'ai.prov.models' $false $false 'List models' {
        param($a)
        if ($null -eq $script:AI_State) { AI-LoadState }
        $orig = AI-GetProvider (UI-Str $a.orig 60)
        $type = $(if ([string]$a.type -eq 'Ollama') { 'Ollama' } else { 'OpenAI' })
        $url = (UI-Str $a.url 300).TrimEnd('/')
        if ($url -notmatch '^https?://[^\s]+$') { throw 'Invalid URL: it must start with http:// or https://' }
        $key = [string]$a.key
        if ($key -and $url -match '^http://' -and -not (AI-IsLocalUrl $url)) { throw 'The API key is not sent over unencrypted HTTP to a remote machine. Use HTTPS.' }
        $p = [ordered]@{ Name = '__uitest'; Type = $type; Url = $url; Model = ''; KeyEnc = $(if ($orig -and -not $key) { [string]$orig.KeyEnc } else { '' }) }
        if ($key) { $script:AI_Keys['__uitest'] = $key } elseif ($orig -and $script:AI_Keys.ContainsKey($orig.Name)) { $script:AI_Keys['__uitest'] = $script:AI_Keys[$orig.Name] }
        try { $r = AI-ProvPing $p 6 } finally { [void]$script:AI_Keys.Remove('__uitest') }
        UI-Result ([ordered]@{ ok = [bool]$r.Ok; models = @($r.Models | Sort-Object); error = [string]$r.Error })
    }
    UI-Op 'ai.prov.save' $false $true 'Save AI provider' {
        param($a)
        if ($null -eq $script:AI_State) { AI-LoadState }
        $origName = UI-Str $a.orig 60
        $orig = $(if ($origName) { AI-GetProvider $origName } else { $null })
        if ($origName -and -not $orig) { throw "Provider '$origName' not found." }
        $nm = ConvertTo-SafeText (UI-Str $a.name 60) 60
        if (-not $nm) { throw 'The name is empty.' }
        $other = AI-GetProvider $nm
        if ($other -and (-not $orig -or $other.Name -ne $orig.Name)) { throw "A provider named '$nm' already exists." }
        $type = $(if ([string]$a.type -eq 'Ollama') { 'Ollama' } else { 'OpenAI' })
        $url = (UI-Str $a.url 300).TrimEnd('/')
        if ($url -notmatch '^https?://[^\s]+$') { throw 'Invalid URL: it must start with http:// or https://' }
        $key = [string]$a.key
        if ($key -and $url -match '^http://' -and -not (AI-IsLocalUrl $url)) { throw 'The API key is not sent over unencrypted HTTP to a remote machine. Use HTTPS or leave it empty.' }
        $keyEnc = $(if ($orig) { [string]$orig.KeyEnc } else { '' })
        if (UI-Bool $a.clearKey) { $keyEnc = '' }
        if ($key) { $keyEnc = AI-ProtectKey $key }
        $p = [ordered]@{ Name = $nm; Type = $type; Url = $url; Model = (ConvertTo-SafeText (UI-Str $a.model 120) 120); KeyEnc = $keyEnc }
        if ($orig) {
            $wasActive = ($script:AI_State.Active -eq $orig.Name)
            $script:AI_State.Providers = @(foreach ($x in @($script:AI_State.Providers)) { if ($x.Name -eq $orig.Name) { $p } else { $x } })
            if ($wasActive) { $script:AI_State.Active = $nm }
            if ($orig.Name -ne $nm -and $script:AI_Keys.ContainsKey($orig.Name)) { $script:AI_Keys[$nm] = $script:AI_Keys[$orig.Name]; [void]$script:AI_Keys.Remove($orig.Name) }
        } else {
            $script:AI_State.Providers = @(@($script:AI_State.Providers) + @($p))
        }
        if ($key) { $script:AI_Keys[$nm] = $key }
        if ((UI-Bool $a.activate) -or @($script:AI_State.Providers).Count -eq 1) { $script:AI_State.Active = $nm }
        AI-SaveState
        $script:UI_AiReady = $false
        UI-Result $nm
    }
    UI-Op 'ai.prov.remove' $false $true 'Remove AI provider' {
        param($a)
        if ($null -eq $script:AI_State) { AI-LoadState }
        $nm = UI-Str $a.name 60
        if (-not (AI-GetProvider $nm)) { throw "Provider '$nm' not found." }
        if (@($script:AI_State.Providers).Count -le 1) { throw 'At least one provider must remain.' }
        $script:AI_State.Providers = @($script:AI_State.Providers | Where-Object { $_.Name -ne $nm })
        [void]$script:AI_Keys.Remove($nm)
        if ($script:AI_State.Active -eq $nm) { $script:AI_State.Active = @($script:AI_State.Providers)[0].Name }
        AI-SaveState
        $script:UI_AiReady = $false
        UI-Result 1
    }
    UI-Op 'ai.prov.activate' $false $true 'Active AI provider' {
        param($a)
        if ($null -eq $script:AI_State) { AI-LoadState }
        $p = AI-GetProvider (UI-Str $a.name 60)
        if (-not $p) { throw 'Provider not found.' }
        $script:AI_State.Active = $p.Name
        AI-SaveState
        $script:UI_AiReady = $false
        UI-Result $p.Name
    }
    UI-Op 'netagent.llm' $false $true 'NetAgent model' {
        param($a)
        if ($null -eq $script:NA_State) { NA-LoadState }
        $url = (UI-Str $a.url 300).TrimEnd('/') -replace '/(api|v1)$', ''
        if ($url -notmatch '^https?://[^\s]+$') { throw 'Invalid URL: it must start with http:// or https://' }
        $script:NA_State.Config.Url = $url
        $script:NA_State.Config.Model = ConvertTo-SafeText (UI-Str $a.model 120) 120
        NA-SaveState
        UI-Result 1
    }
    UI-Op 'ai.reset' $false $false 'New conversation' { param($a) $script:AI_History.Clear(); UI-Result 1 }
    UI-Op 'ai.startupMode' $false $true 'Start mode' {
        param($a)
        $m = @('Ask', 'AI', 'Classic', 'UI', 'Agent') | Where-Object { $_ -ieq [string]$a.mode } | Select-Object -First 1
        if (-not $m) { throw 'Invalid start mode.' }
        if ($null -eq $script:AI_State) { AI-LoadState }
        $script:AI_State.StartupMode = $m
        AI-SaveState
        UI-Result $m
    }
    UI-Op 'lang.set' $false $true 'Language' {
        param($a)
        if ($null -eq $script:AI_State) { AI-LoadState }
        if (-not (AI-SetLanguage (UI-Str $a.lang 20))) { throw 'Invalid language code.' }
        UI-EnsureHooks
        UI-Result $script:AI_State.Lang
    }

    # ---------------- AI action registry (auto-generated forms) ----------------
    UI-Op 'action.plan' $false $false 'Plan' {
        param($a)
        if ($null -eq $script:AI_Actions) { AI-BuildActions }
        $name = [string]$a.name
        if (-not $script:AI_Actions.Contains($name)) { throw "Unknown action '$name'." }
        $def = $script:AI_Actions[$name]
        $v = AI-ValidateArgs $def $a.args
        if ($v.Error) { UI-Result @{ risk = [string]$def.risk; lines = @(); needs = @(); error = [string]$v.Error }; return }
        if (-not $def.plan) { UI-Result @{ risk = [string]$def.risk; lines = @(); needs = @(); error = '' }; return }
        $pl = & $def.plan $v.Args
        $risk = $(if ($pl.Risk) { [string]$pl.Risk } else { [string]$def.risk })
        UI-Result @{ risk = $risk; lines = @(@($pl.Lines) | ForEach-Object { [string]$_ }); needs = @(@($pl.Needs) | Where-Object { $_ } | ForEach-Object { [string]$_ }); error = [string]$pl.Error }
    }
    UI-Op 'action.run' $true $true 'Action' {
        param($a)
        if ($null -eq $script:AI_Actions) { AI-BuildActions }
        $name = [string]$a.name
        if (-not $script:AI_Actions.Contains($name)) { throw "Unknown action '$name'." }
        $def = $script:AI_Actions[$name]
        $v = AI-ValidateArgs $def $a.args
        if ($v.Error) { throw $v.Error }
        $ctx = $null
        if ($def.plan) {
            $pl = & $def.plan $v.Args
            if ($pl.Error) { throw [string]$pl.Error }
            $needs = @(@($pl.Needs) | Where-Object { $_ })
            if ($needs.Count -gt 0) { throw ('Missing information: ' + ($needs -join ' ')) }
            $ctx = $pl.Ctx
        }
        Write-Host " >> $name" -ForegroundColor Cyan
        $out = & $def.do $v.Args $ctx
        $txt = [string](@($out) -join "`n")
        foreach ($l in @($txt -split "`n")) { if ($l.Trim()) { Write-Host " $l" -ForegroundColor $(if ($l -match '^(ERROR|CANCELLED|BLOCKED)') { 'Yellow' } else { 'Gray' }) } }
        UI-Result $txt
    }

    # ---------------- classic menus in the browser ----------------
    UI-Op 'menu.run' $true $true 'Classic menu' {
        param($a)
        $id = [string]$a.id
        if (-not (UI-MenuAllowed $id)) { throw "Menu not available: $id" }
        if ($null -eq $script:AI_State) { AI-LoadState }
        & $id
    }

    UI-Op 'scriptsource.run' $true $true 'Script' {
        param($a)
        $m = @('Install', 'Uninstall', 'Run') | Where-Object { $_ -ieq [string]$a.mode } | Select-Object -First 1
        if (-not $m) { throw 'Invalid mode.' }
        Show-ScriptSourceMenu -Mode $m
    }
    UI-Op 'netagent.plan' $false $false 'NetAgent plan' {
        param($a)
        UI-NeedNetAgent
        $c = NA-WebCatalog
        $name = [string]$a.name
        if (-not $script:NA_Actions.Contains($name)) { throw "Unknown action '$name'." }
        $def = $script:NA_Actions[$name]
        $av = [ordered]@{}; if ($a.args -is [System.Collections.IDictionary]) { foreach ($k in @($a.args.Keys)) { $av[[string]$k] = $a.args[$k] } }
        try { [void](NA-CleanArgs $def $av) } catch { UI-Result @{ risk = [string]$def.risk; lines = @(); needs = @(); error = $_.Exception.Message }; return }
        $need = NA-NeedsConfirm $def $av
        $risk = 'safe'; if ($need) { $risk = 'confirm' }
        UI-Result @{ risk = $risk; lines = @([string](NA-Preview $def $av)); needs = @(); error = '' }
    }
    UI-Op 'netagent.run' $true $true 'NetAgent' {
        param($a)
        UI-NeedNetAgent
        [void](NA-WebCatalog)
        $name = [string]$a.name
        if (-not $script:NA_Actions.Contains($name)) { throw "Unknown action '$name'." }
        $def = $script:NA_Actions[$name]
        $av = [ordered]@{}; if ($a.args -is [System.Collections.IDictionary]) { foreach ($k in @($a.args.Keys)) { $av[[string]$k] = $a.args[$k] } }
        if ((NA-NeedsConfirm $def $av) -and $a.confirm -ne $true) { throw 'This action needs confirmation.' }
        $script:NA_Web = $true; $script:NA_AutoYes = $true
        try { [void](NA-Dispatch $name $av) } finally { $script:NA_Web = $false; $script:NA_AutoYes = $false; try { NA-KillAll } catch { } }
        UI-Result 1
    }
    UI-Op 'netagent.preset' $false $true 'NetAgent preset' {
        param($a)
        UI-NeedNetAgent
        [void](NA-WebCatalog)
        if ([string]$a.mode -eq 'delete') { NA-PresetDelete (UI-Str $a.name 40); UI-Result 1; return }
        $av = [ordered]@{}; if ($a.args -is [System.Collections.IDictionary]) { foreach ($k in @($a.args.Keys)) { $av[[string]$k] = $a.args[$k] } }
        [void](NA-PresetSave (UI-Str $a.name 40) (UI-Str $a.action 60) $av)
        UI-Result 1
    }
    UI-Op 'netagent.action' $false $true 'NetAgent action' {
        param($a)
        UI-NeedNetAgent
        [void](NA-WebCatalog)
        $m = [string]$a.mode
        $res = ''
        switch ($m) {
            'save' { $sp = [ordered]@{}; if ($a.spec -is [System.Collections.IDictionary]) { foreach ($k in @($a.spec.Keys)) { $sp[[string]$k] = $a.spec[$k] } }; $res = NA-ActionSave $sp ([string]$a.orig) }
            'delete' { NA-RemoveAction (UI-Str $a.name 60) }
            'duplicate' { NA-ActionDuplicate (UI-Str $a.name 60) (UI-Str $a.newName 60); $res = (UI-Str $a.newName 60) }
            'reset' { NA-ActionReset (UI-Str $a.name 60); $res = (UI-Str $a.name 60) }
            'restore' { NA-RestoreDeleted }
            default { throw 'Unknown mode.' }
        }
        UI-Result @{ ok = $true; name = [string]$res }
    }
    UI-Op 'netagent.selftest' $true $false 'NetAgent self-test' { param($a) UI-NeedNetAgent; [void](Invoke-NetAgent -SelfTest) }
    UI-Op 'netagent.load' $true $false 'NetAgent module' {
        param($a)
        $v = UI-Str $a.version 20
        if ($v -and $v -notmatch '^v\d+\.\d+\.\d+$') { throw 'Invalid version.' }
        [void](Use-NetAgent -Refresh -Force -Version $v)
        if (-not $script:NA_Loaded -or $script:NA_LoadError) { throw $(if ($script:NA_LoadError) { $script:NA_LoadError } else { 'NetAgent module not available.' }) }
        Write-Host "  NetAgent module $($script:NA_ModuleTag) ready ($($script:NA_ModuleTrust)): $($script:NA_ModulePath)" -ForegroundColor Green
    }
    UI-Op 'netagent.versions' $false $false 'NetAgent module versions' {
        param($a)
        $rows = @(Get-NetAgentTags -Max 3 -Refresh)
        UI-Result @{ pref = (Get-NetAgentPref); loaded = [string]$script:NA_ModuleTag; tags = @(foreach ($r in $rows) { [ordered]@{ tag = $r.Tag; latest = [bool]$r.Latest; known = [bool]$r.Known; own = [bool]$r.Own } }) }
    }
    UI-Op 'netagent.setVersion' $false $true 'NetAgent module version' {
        param($a)
        $v = UI-Str $a.version 20
        if ($v -and $v -notmatch '^v\d+\.\d+\.\d+$') { throw 'Invalid version.' }
        if ($null -eq $script:NA_State) { NA-LoadState }
        $script:NA_State.Config.ModuleVersion = $v
        NA-SaveState
        UI-Result 1
    }

    # ---------------- Web UI itself ----------------
    UI-Op 'ui.saveConfig' $false $false 'Interface' { param($a) UI-SavePrefs $a.cfg; UI-Result 1 }
    UI-Op 'ui.saveServer' $false $true 'Web UI' {
        param($a)
        $c = UI-GetServerCfg
        $p = 0; if ([int]::TryParse([string]$a.port, [ref]$p) -and $p -ge 1024 -and $p -le 65535) { $c.Port = $p }
        if ($a.ContainsKey('lan')) { $c.Lan = (UI-Bool $a.lan) }
        if ($a.ContainsKey('openBrowser')) { $c.OpenBrowser = (UI-Bool $a.openBrowser) }
        UI-SaveServerCfg $c
        UI-Result 1
    }
    UI-Op 'ui.pickFolder' $false $false 'Folder' {
        param($a)
        $d = Show-FolderDialog -Title 'Select a folder'
        UI-Result $(if ($d) { [string]$d } else { '' })
    }
    UI-Op 'ui.stop' $false $false 'Stop' { param($a) $script:UI_StopAfter = $true; UI-Result 1 }
}

# ---- request from the queue (main thread) ------------------------------------------------------
function UI-Reply {
    param($Ctx, [int]$Code, $Obj)
    try {
        $json = $(if ($Obj -is [string]) { $Obj } else { UI-Json $Obj })
        $b = [System.Text.Encoding]::UTF8.GetBytes($json)
        $r = $Ctx.Response
        $r.StatusCode = $Code
        $r.ContentType = 'application/json; charset=utf-8'
        $r.AddHeader('Cache-Control', 'no-store')
        $r.AddHeader('X-Content-Type-Options', 'nosniff')
        $r.ContentLength64 = $b.Length
        $r.OutputStream.Write($b, 0, $b.Length)
    } catch { } finally { try { $Ctx.Response.Close() } catch { } }
}

function UI-HandleItem {
    param($Item, [bool]$Nested = $false)
    $ctx = $Item.Ctx
    try {
        $req = $null
        try { $req = [string]$Item.Body | ConvertFrom-Json } catch { UI-Reply $ctx 400 @{ ok = $false; error = 'invalid JSON' }; return }
        $name = [string]$req.op
        $a = UI-ToHash $req.args
        if ($a -isnot [hashtable]) { $a = @{} }
        $op = $script:UI_Ops[$name]
        if (-not $op) { UI-Reply $ctx 404 @{ ok = $false; error = "unknown operation '$name'" }; return }
        $res = @(UI-OpRes $name $a)
        if ($op.Job -or $op.Mut) {
            $cf = UI-Conflict $res
            if ($cf) { UI-Reply $ctx 409 @{ ok = $false; error = 'busy'; job = $cf }; return }
        }
        if ($op.Job) {
            $job = UI-NewJob $name $(if ($op.Title) { $op.Title } else { $name })
            $script:UI_Sync.Running[$job.Id] = @{ Res = $res; Mut = [bool]$op.Mut; Worker = $false; Proc = $null }
            if ($Nested -or ($script:UI_MainOps -notcontains $name)) {
                if (UI-SpawnWorker $job $name $a) { UI-Reply $ctx 200 @{ ok = $true; job = $job.Id }; return }
                if ($Nested) {
                    $script:UI_Sync.Running.Remove($job.Id); $job.State = 'error'; $job.Error = 'busy'
                    $cur = $(if ($script:UI_Job) { $script:UI_Job.Id } else { '' })
                    UI-Reply $ctx 409 @{ ok = $false; error = 'busy'; job = $cur }; return
                }
            }
            UI-Reply $ctx 200 @{ ok = $true; job = $job.Id }
            try { UI-RunJob $job $op $a } finally { $script:UI_Sync.Running.Remove($job.Id) }
        } else {
            $sj = $script:UI_Job; $sa = $script:UI_JobActive
            if ($Nested) { $script:UI_Job = $null; $script:UI_JobActive = $false }
            try {
                UI-EnsureHooks
                $r = UI-RunQuick $op $a
                if ($op.Mut -and $r.ok) { UI-PublishState }
                $r.seq = $script:UI_Seq
                UI-Reply $ctx 200 $r
            } finally { if ($Nested) { $script:UI_Job = $sj; $script:UI_JobActive = $sa } }
        }
    } catch { UI-Reply $ctx 500 @{ ok = $false; error = $_.Exception.Message } }
}

# ---- parallel tasks (v4.15.0) ---------------------------------------------------------------
# Every long task runs in its OWN hidden PowerShell process (a "worker": this same script started with
# ITB_WORKER_JOB) that talks to this server over HTTP (/api/worker/*, private token). Several tasks
# run at once unless they touch the same things (resources below): two installs / updates never run
# together, NetAgent and an update do. The script file is written by one process at a time (mutex in
# Update-ScriptSection) and, when a worker changed data, this process reloads it before going on.
$script:UI_IsWorker = $false
$script:UI_MainOps = @('app.save', 'script.save', 'winget.verify', 'winget.search', 'app.status', 'upgrades.list', 'netagent.selftest', 'wol.wake', 'wol.wakeMac')

function UI-OpRes {
    param([string]$Name, $A)
    $all = @('all')
    switch -regex ($Name) {
        '^menu\.run$' {
            switch ([string]$A.id) {
                'Invoke-NetAgent' { return @('netagent') }
                'Show-NetAgentMenu' { return @('netagent') }
                'AI-Start' { return @('ai', 'pkg', 'apps', 'scripts', 'wol', 'cfg') }
                'Show-LanguageMenu' { return @('cfg') }
                'AI-ManageProviders' { return @('cfg') }
                default { return $all }
            }
        }
        '^action\.run$' { return $all }
        '^(app\.(install|uninstall)|category\.install|pack\.(install|uninstall)|upgrades\.(all|force|user)|script\.(run|adhoc)|scriptsource\.run)$' { return @('pkg') }
        '^(app\.(save|delete|move)|category\.(add|rename|delete)|pack\.(create|rename|delete|setApps))$' { return @('apps') }
        '^script\.(save|delete)$' { return @('scripts') }
        '^wol\.(status|wakeMac|saveDevice|addMany|deleteDevices|savePack|deletePack)$' { return @('wol') }
        '^(data\.import|data\.importServed|sync\.run|sync\.startupRun)$' { return @('apps', 'scripts', 'wol', 'cfg') }
        '^(sync\.(setDefault|resetDefault|unpin|startupSave)|ai\.prov\.(save|remove|activate)|ai\.startupMode|lang\.set|ui\.saveServer)$' { return @('cfg') }
        '^netagent\.llm$' { return @('netagent') }
        '^remote\.deploy$' { return @('remote') }
        '^(fleet|agent|role)\.' { return @('fleet') }
        '^tasks\.(save|delete|run)$' { return @('tasks') }
        '^inventory\.run$' { return @('inventory') }
        '^http\.(start|stop|kill|config|setDefault)$' { return @('http') }
        '^ai\.chat$' { return @('ai', 'pkg', 'apps', 'scripts', 'wol', 'cfg') }
    }
    return @()
}

# Id of a running task that uses any of these resources ('all' clashes with everything), or $null.
function UI-Conflict {
    param([string[]]$Res)
    if (-not @($Res).Count) { return $null }
    foreach ($id in @($script:UI_Sync.Running.Keys)) {
        $r = $script:UI_Sync.Running[$id]; if (-not $r) { continue }
        $o = @($r.Res)
        if ($o -contains 'all' -or $Res -contains 'all') { return $id }
        foreach ($x in $Res) { if ($o -contains $x) { return $id } }
    }
    return $null
}

function UI-SpawnWorker {
    param($Job, [string]$Name, $A)
    if (-not (UI-Persist)) { return $false }
    $Job.Spec = @{ op = $Name; args = $A }
    if ($Name -eq 'ai.chat') { $Job.Spec.hist = @($script:AI_History) }
    $Job.Worker = $true; $Job.WCount = 0
    $exe = (Get-Process -Id $PID).Path
    $old = @{}; foreach ($k in 'ITB_WORKER_JOB', 'ITB_WORKER_URL', 'ITB_WORKER_TOKEN') { $old[$k] = [Environment]::GetEnvironmentVariable($k) }
    try {
        $env:ITB_WORKER_JOB = $Job.Id; $env:ITB_WORKER_URL = "http://127.0.0.1:$($script:UI_Port)"; $env:ITB_WORKER_TOKEN = [string]$script:UI_Sync.WorkerToken
        $argText = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`""
        $p = $null
        try { $p = Start-Process -FilePath $exe -ArgumentList "-WindowStyle Hidden $argText" -WindowStyle Hidden -PassThru -ErrorAction Stop }
        catch { $p = Start-Process -FilePath $exe -ArgumentList $argText -PassThru -ErrorAction Stop -RedirectStandardOutput (Join-Path (UI-TempDir) "itb_w_$($Job.Id).out") -RedirectStandardError (Join-Path (UI-TempDir) "itb_w_$($Job.Id).err") }
        $r = $script:UI_Sync.Running[$Job.Id]; if ($r) { $r.Worker = $true; $r.Proc = $p }
        if ($p) { Register-ItbChild -ProcId $p.Id }
        UI-JobAdd $Job ' Starting a separate process for this task...' 'DarkGray'
        return $true
    } catch {
        UI-JobAdd $Job (' Could not start a separate process: ' + $_.Exception.Message) 'Yellow'
        return $false
    } finally { foreach ($k in $old.Keys) { [Environment]::SetEnvironmentVariable($k, $old[$k]) } }
}

# Reads the data blocks again from the script file (a worker may have changed them) and rebuilds memory.
function UI-ReloadData {
    if (-not (UI-Persist)) { return }
    try {
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$tk, [ref]$er)
        if ($er -and $er.Count) { return }
        $want = @('AppsConfig', 'CategoriesConfig', 'PredefinedLists', 'SyncConfig', 'ScriptsConfig', 'WolConfig', 'AI_StateJson', 'NA_StateJson')
        foreach ($st in @($ast.EndBlock.Statements)) {
            if ($st -isnot [System.Management.Automation.Language.AssignmentStatementAst]) { continue }
            if ($st.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            $vn = ([string]$st.Left.VariablePath.UserPath) -replace '^script:', ''
            if ($want -notcontains $vn) { continue }
            $val = . ([scriptblock]::Create("Write-Output -NoEnumerate (" + $st.Right.Extent.Text + "`n)"))
            Set-Variable -Scope Script -Name $vn -Value $val
        }
        Initialize-WolData
        Initialize-Data
        try { AI-LoadState } catch { }
        try { NA-LoadState } catch { }
    } catch { }
}

# Main thread: finishes the worker tasks that reported their end (reload + publish BEFORE the browser sees
# them finished), and watches dead / cancelled workers.

function UI-Housekeep {
    $sync = $script:UI_Sync
    if (-not $sync -or $sync.Running.Count -eq 0) { return }
    $fin = @(); $reload = $false
    foreach ($id in @($sync.Running.Keys)) {
        $r = $sync.Running[$id]; if (-not $r -or -not $r.Worker) { continue }
        $j = $sync.Jobs[$id]
        if (-not $j) { $sync.Running.Remove($id); continue }
        if (-not $j.Final) {
            $dead = $true; try { $dead = $r.Proc.HasExited } catch { }
            if ($dead) {
                try { Unregister-ItbChild -ProcId $r.Proc.Id } catch { }
                if (-not $r.DeadAt) { $r.DeadAt = [datetime]::UtcNow }
                elseif (([datetime]::UtcNow - $r.DeadAt).TotalSeconds -gt 3) { $j.Final = @{ state = $(if ($j.Cancel) { 'cancelled' } else { 'error' }); error = $(if ($j.Cancel) { $script:UI_CancelText } else { 'The task process ended unexpectedly.' }) } }
            } elseif ($j.Cancel) {
                if (-not $r.CancelAt) { $r.CancelAt = [datetime]::UtcNow }
                elseif (([datetime]::UtcNow - $r.CancelAt).TotalSeconds -gt 15) { UI-StopTree -ProcId $r.Proc.Id; $r.CancelAt = [datetime]::UtcNow.AddSeconds(60) }
            }
        }
        if ($j.Final) { $fin += $id; if ($r.Mut) { $reload = $true } }
    }
    if (-not $fin.Count -or $script:UI_JobActive) { return }   # never reload under a running main-thread task
    if ($reload) { UI-ReloadData }
    foreach ($id in $fin) {
        $j = $sync.Jobs[$id]; $f = $j.Final
        if ($f.extra -and $f.extra.hist -and $j.Op -eq 'ai.chat') {
            $script:AI_History.Clear()
            foreach ($m in @($f.extra.hist)) { if ($m) { [void]$script:AI_History.Add((UI-ToHash $m)) } }
        }
    }
    try { UI-PublishState } catch { }
    foreach ($id in $fin) {
        $j = $sync.Jobs[$id]; $f = $j.Final
        $j.Error = [string]$f.error; $j.Result = $f.result; $j.Prompt = $null
        $j.Ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
        $j.State = $(if ($f.state) { [string]$f.state } else { 'done' })
        $sync.Running.Remove($id)
    }
}

function UI-KillWorkers {
    if (-not $script:UI_Sync) { return }
    foreach ($id in @($script:UI_Sync.Running.Keys)) { $r = $script:UI_Sync.Running[$id]; if ($r -and $r.Worker -and $r.Proc) { try { if (-not $r.Proc.HasExited) { UI-StopTree -ProcId $r.Proc.Id } } catch { } } }
}

# While a main-thread task waits for an answer, other requests are still served (and new tasks started).
function UI-Pump {
    if ($script:UI_IsWorker -or -not $script:UI_Sync -or -not $script:UI_Sync.Queue) { return }
    $it = $null
    if ($script:UI_Sync.Queue.TryDequeue([ref]$it)) { UI-HandleItem $it $true }
    UI-Housekeep
}

# Worker process: runs ONE task and streams it to the main process (relay runspace), then exits.
$script:UI_RelayCode = @'
if ($PSVersionTable.PSVersion.Major -lt 6) { try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { } }
try { Add-Type -AssemblyName System.Net.Http } catch { }
$c = New-Object System.Net.Http.HttpClient
$c.Timeout = [TimeSpan]::FromSeconds(20)
$sent = 0; $fails = 0
while ($true) {
    $fin = [bool]$job.Done
    $lines = @(); $n = 0
    [System.Threading.Monitor]::Enter($job.Log.SyncRoot)
    try { $n = $job.Log.Count; if ($n -gt $sent) { $lines = $job.Log.GetRange($sent, [Math]::Min($n - $sent, 2000)).ToArray() } } finally { [System.Threading.Monitor]::Exit($job.Log.SyncRoot) }
    $p = $job.Prompt
    $body = @{ id = $jid; from = $sent; lines = @($lines); prompt = $p }
    if ($fin -and ($sent + $lines.Count) -ge $n) { $body.done = @{ state = [string]$job.State; error = [string]$job.Error; result = $job.Result; extra = $job.Extra } }
    try {
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "$url/api/worker/sync")
        [void]$req.Headers.TryAddWithoutValidation('X-ITB-W', $tok)
        $req.Content = New-Object System.Net.Http.StringContent((ConvertTo-Json -InputObject $body -Depth 14 -Compress), [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $c.SendAsync($req).GetAwaiter().GetResult()
        $r = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        $sent += $lines.Count; $fails = 0
        if ($r.cancel) { $job.Cancel = $true }
        if ($null -ne $r.answer -and $p -and [string]$r.answer.pid -eq [string]$p.id) { $job.Answer = [string]$r.answer.value }
        if ($body.done) { break }
    } catch {
        $fails++
        if ($fails -gt 60) { $job.Cancel = $true; if ($fin) { break } }
    }
    Start-Sleep -Milliseconds 250
}
'@

function UI-WorkerMain {
    $script:UI_IsWorker = $true
    $url = [string]$env:ITB_WORKER_URL; $tok = [string]$env:ITB_WORKER_TOKEN; $jid = [string]$env:ITB_WORKER_JOB
    foreach ($k in 'ITB_WORKER_JOB', 'ITB_WORKER_URL', 'ITB_WORKER_TOKEN') { [Environment]::SetEnvironmentVariable($k, $null) }
    UI-FixJsonArrays
    try { Add-Type -AssemblyName System.Net.Http } catch { }
    $spec = $null
    try {
        $c = New-Object System.Net.Http.HttpClient
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "$url/api/worker/start")
        [void]$req.Headers.TryAddWithoutValidation('X-ITB-W', $tok)
        $req.Content = New-Object System.Net.Http.StringContent((UI-Json @{ id = $jid }), [System.Text.Encoding]::UTF8, 'application/json')
        $spec = $c.SendAsync($req).GetAwaiter().GetResult().Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
    } catch { return }
    if (-not $spec -or -not $spec.ok) { return }
    try { AI-LoadState; AI-ApplyLanguage } catch { }
    try { NA-LoadState } catch { }
    if ($spec.hist) { $script:AI_History.Clear(); foreach ($m in @($spec.hist)) { if ($m) { [void]$script:AI_History.Add((UI-ToHash $m)) } } }
    $script:UI_Sync = [hashtable]::Synchronized(@{ Jobs = [hashtable]::Synchronized(@{}); Running = [hashtable]::Synchronized(@{}); Stop = $false; Busy = $false; JobId = ''; State = '{}'; Seq = 0; Queue = $null })
    UI-BuildOps
    $name = [string]$spec.op
    $op = $script:UI_Ops[$name]
    $a = UI-ToHash $spec.args; if ($a -isnot [hashtable]) { $a = @{} }
    $job = UI-NewJob $name $name
    $job.Done = $false; $job.Extra = $null
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $rs.SessionStateProxy.SetVariable('job', $job); $rs.SessionStateProxy.SetVariable('url', $url)
    $rs.SessionStateProxy.SetVariable('tok', $tok); $rs.SessionStateProxy.SetVariable('jid', $jid)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($script:UI_RelayCode)
    $h = $ps.BeginInvoke()
    UI-SetHooks $true
    try {
        if ($op) { UI-RunJob $job $op $a } else { $job.Error = "unknown operation '$name'"; $job.State = 'error' }
    } finally { UI-SetHooks $false }
    if ($name -eq 'ai.chat') { $job.Extra = @{ hist = @($script:AI_History) } }
    $job.Done = $true
    [void]$h.AsyncWaitHandle.WaitOne(20000)
    try { $ps.Dispose(); $rs.Close() } catch { }
}

# ---- listener runspace (only $sync is shared). It never runs ITToolBox code. -------------------
$script:UI_ListenerCode = @'
$ErrorActionPreference = 'Continue'
if ($PSVersionTable.PSVersion.Major -lt 6) { try { Remove-TypeData -TypeName System.Array -ErrorAction Stop } catch { } }
$port = [int]$sync.Port
$cname = 'itb' + $port
function W($ctx, [int]$code, [string]$body, [string]$ct, $extra) {
    try {
        $r = $ctx.Response
        $r.StatusCode = $code
        $r.ContentType = $(if ($ct) { $ct } else { 'application/json; charset=utf-8' })
        $r.AddHeader('Cache-Control', 'no-store')
        $r.AddHeader('X-Content-Type-Options', 'nosniff')
        $r.AddHeader('X-Frame-Options', 'DENY')
        $r.AddHeader('Referrer-Policy', 'no-referrer')
        $r.AddHeader('Content-Security-Policy', "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        if ($extra) { foreach ($k in @($extra.Keys)) { $r.AddHeader([string]$k, [string]$extra[$k]) } }
        $b = [System.Text.Encoding]::UTF8.GetBytes($body)
        $r.ContentLength64 = $b.Length
        if ($ctx.Request.HttpMethod -ne 'HEAD') { $r.OutputStream.Write($b, 0, $b.Length) }
    } catch { } finally { try { $ctx.Response.Close() } catch { } }
}
function J($o) { return (ConvertTo-Json -InputObject $o -Depth 10 -Compress) }
function Page([string]$title, [string]$text) {
    return '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>ITToolBox</title>' +
      '<body style="font:15px system-ui,Segoe UI,sans-serif;background:#0b0f14;color:#e6edf3;display:grid;place-items:center;min-height:90vh">' +
      '<div style="max-width:520px;padding:28px;border:1px solid #223040;border-radius:14px;background:#131a22"><h2 style="margin:0 0 8px">' + $title + '</h2><p style="color:#a7b4c2">' + $text + '</p></div>'
}
function Body($req) {
    if ($req.ContentLength64 -gt 16MB) { throw 'request too large' }
    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
}
function Authed($req) {
    $ck = [string]$req.Headers['Cookie']
    return ($ck -match ('(?:^|;\s*)' + $cname + '=' + $sync.Token + '(?:;|$)'))
}
function Handle($ctx) {
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath
    $m = $req.HttpMethod
    if (-not $sync.Lan) {
        $hh = ([string]$req.Headers['Host']).ToLowerInvariant()
        if ($hh -ne "127.0.0.1:$port" -and $hh -ne "localhost:$port") { W $ctx 403 (Page 'Forbidden' 'Invalid host.') 'text/html; charset=utf-8' $null; return }
    }
    if ($path -eq '/' -or $path -eq '/index.html') {
        $t = [string]$req.QueryString['t']
        if ($t) {
            if ($t -ceq $sync.Token) { W $ctx 302 '' 'text/plain' @{ 'Location' = '/'; 'Set-Cookie' = "$cname=$($sync.Token); Path=/; HttpOnly; SameSite=Strict$(if ($req.IsSecureConnection) { '; Secure' })" } }
            else { W $ctx 403 (Page 'Invalid link' 'This link is not valid. Use the link shown in the ITToolBox console.') 'text/html; charset=utf-8' $null }
            return
        }
        if (-not (Authed $req)) { W $ctx 401 (Page 'ITToolBox Web UI' 'Open the link shown in the ITToolBox console (it contains a one-time access key).') 'text/html; charset=utf-8' $null; return }
        W $ctx 200 $sync.Html 'text/html; charset=utf-8' $null
        return
    }
    if ($path -eq '/favicon.ico') { W $ctx 204 '' 'text/plain' $null; return }
    if ($path -like '/api/worker/*') {
        if ($m -ne 'POST' -or -not $sync.WorkerToken -or [string]$req.Headers['X-ITB-W'] -cne [string]$sync.WorkerToken) { W $ctx 403 '{"ok":false}' $null $null; return }
        $o = $null; try { $o = (Body $req) | ConvertFrom-Json } catch { }
        $j = $null; if ($o) { $j = $sync.Jobs[[string]$o.id] }
        if (-not $j -or -not $j.Worker) { W $ctx 200 '{"ok":false,"error":"task not found"}' $null $null; return }
        if ($path -eq '/api/worker/start') { W $ctx 200 (J @{ ok = $true; op = $j.Spec.op; args = $j.Spec.args; hist = $j.Spec.hist }) $null $null; return }
        if ($path -eq '/api/worker/sync') {
            $from = 0; [void][int]::TryParse([string]$o.from, [ref]$from); $ls = @($o.lines | Where-Object { $null -ne $_ })
            [System.Threading.Monitor]::Enter($j.Log.SyncRoot)
            try {
                $skip = [int]$j.WCount - $from; if ($skip -lt 0) { $skip = 0 }
                for ($i = $skip; $i -lt $ls.Count; $i++) { $x = $ls[$i]; [void]$j.Log.Add(@{ t = [string]$x.t; c = [string]$x.c; n = [int]$x.n; k = [string]$x.k }) }
                if (($from + $ls.Count) -gt [int]$j.WCount) { $j.WCount = $from + $ls.Count }
            } finally { [System.Threading.Monitor]::Exit($j.Log.SyncRoot) }
            $pr = $o.prompt; $ans = $null
            if ($pr -and [string]$pr.id -ne [string]$j.AnsweredPid) {
                if (-not $j.Prompt -or [string]$j.Prompt.id -ne [string]$pr.id) { $j.Answer = $null; $j.Prompt = @{ id = [string]$pr.id; text = [string]$pr.text; secret = [bool]$pr.secret } }
                if ($null -ne $j.Answer) { $ans = @{ pid = [string]$pr.id; value = [string]$j.Answer }; $j.Answer = $null; $j.AnsweredPid = [string]$pr.id; $j.Prompt = $null }
            } elseif (-not $pr) { $j.Prompt = $null }
            if ($o.done) { $j.Prompt = $null; $j.Final = @{ state = [string]$o.done.state; error = [string]$o.done.error; result = $o.done.result; extra = $o.done.extra } }
            W $ctx 200 (J @{ ok = $true; cancel = [bool]$j.Cancel; answer = $ans }) $null $null
            return
        }
        W $ctx 404 '{"ok":false}' $null $null; return
    }
    if (-not (Authed $req)) { W $ctx 401 '{"ok":false,"error":"unauthorized"}' $null $null; return }
    if ($m -eq 'GET') {
        if ($path -eq '/api/state') { W $ctx 200 ([string]$sync.State) $null $null; return }
        if ($path -eq '/api/ping') { $rk = @($sync.Running.Keys); W $ctx 200 (J @{ ok = $true; busy = [bool]($rk.Count -gt 0); job = [string]($rk | Select-Object -First 1); jobs = @($rk); seq = [int]$sync.Seq; stop = [bool]$sync.Stopping }) $null $null; return }
        if ($path -eq '/api/job') {
            $j = $sync.Jobs[[string]$req.QueryString['id']]
            if (-not $j) { W $ctx 200 '{"ok":false,"error":"task not found"}' $null $null; return }
            $from = 0; [void][int]::TryParse([string]$req.QueryString['from'], [ref]$from)
            $state = [string]$j.State
            $lines = @(); $cnt = 0; $take = 0
            [System.Threading.Monitor]::Enter($j.Log.SyncRoot)
            try {
                $cnt = $j.Log.Count
                if ($from -lt 0 -or $from -gt $cnt) { $from = $cnt }
                $take = [Math]::Min($cnt - $from, 3000)
                if ($take -gt 0) { $lines = $j.Log.GetRange($from, $take).ToArray() }
            } finally { [System.Threading.Monitor]::Exit($j.Log.SyncRoot) }
            if ($take -lt ($cnt - $from)) { $state = 'running' }
            $o = @{ ok = $true; id = $j.Id; op = $j.Op; title = $j.Title; state = $state; lines = @($lines); next = ($from + $take); prompt = $j.Prompt; error = [string]$j.Error; result = $null }
            if ($state -ne 'running') { $o.result = $j.Result }
            W $ctx 200 (J $o) $null $null
            return
        }
        W $ctx 404 '{"ok":false,"error":"not found"}' $null $null
        return
    }
    if ($m -ne 'POST') { W $ctx 405 '{"ok":false}' $null $null; return }
    if ([string]$req.Headers['X-ITB'] -ne '1') { W $ctx 403 '{"ok":false,"error":"missing header"}' $null $null; return }
    $org = [string]$req.Headers['Origin']
    if ($org -and $org -ne ($req.Url.Scheme + '://' + [string]$req.Headers['Host'])) { W $ctx 403 '{"ok":false,"error":"bad origin"}' $null $null; return }
    if ($path -eq '/api/job/answer' -or $path -eq '/api/job/cancel') {
        $o = $null; try { $o = (Body $req) | ConvertFrom-Json } catch { }
        $j = $null; if ($o) { $j = $sync.Jobs[[string]$o.id] }
        if (-not $j) { W $ctx 200 '{"ok":false,"error":"task not found"}' $null $null; return }
        if ($path -eq '/api/job/cancel') { $j.Cancel = $true; W $ctx 200 '{"ok":true}' $null $null; return }
        $p = $j.Prompt
        if ($p -and [string]$p.id -eq [string]$o.pid) { $j.Answer = [string]$o.value; W $ctx 200 '{"ok":true}' $null $null }
        else { W $ctx 200 '{"ok":false,"error":"no question pending"}' $null $null }
        return
    }
    if ($path -eq '/api/run') {
        $body = Body $req
        $sync.Queue.Enqueue(@{ Ctx = $ctx; Body = $body })
        return
    }
    W $ctx 404 '{"ok":false,"error":"not found"}' $null $null
}
function NewL([string[]]$pf) { $x = New-Object System.Net.HttpListener; foreach ($q in $pf) { $x.Prefixes.Add($q) }; $x.Start(); return $x }
$l = $null
try {
    if ($sync.Lan -and [int]$sync.HttpsPort -gt 0) { $l = NewL @("http://127.0.0.1:$port/", "https://+:$([int]$sync.HttpsPort)/") }
    elseif ($sync.Lan) { $l = NewL @("http://+:$port/") }
    else { try { $l = NewL @("http://127.0.0.1:$port/", "http://localhost:$port/") } catch { $l = NewL @("http://127.0.0.1:$port/") } }
    $sync.Ready = $true
} catch { $sync.Error = $_.Exception.Message; return }
try {
    while (-not $sync.Stop) {
        $ar = $l.BeginGetContext($null, $null)
        while (-not $ar.AsyncWaitHandle.WaitOne(250)) { if ($sync.Stop) { break } }
        if ($sync.Stop) { break }
        $ctx = $null
        try { $ctx = $l.EndGetContext($ar) } catch { continue }
        try { Handle $ctx } catch { try { W $ctx 500 (J @{ ok = $false; error = $_.Exception.Message }) $null $null } catch { } }
    }
} finally {
    $it = $null
    while ($sync.Queue.TryDequeue([ref]$it)) { try { W $it.Ctx 503 '{"ok":false,"error":"stopped"}' $null $null } catch { } }
    try { $l.Stop(); $l.Close() } catch { }
}
'@

# ---- start / main loop / stop -----------------------------------------------------------------
function UI-MainLoop {
    $sync = $script:UI_Sync
    $interactive = $false
    try { $interactive = -not [Console]::IsInputRedirected; $null = [Console]::KeyAvailable } catch { $interactive = $false }
    $item = $null
    while (-not $sync.Stop) {
        UI-Housekeep
        if ($sync.Queue.TryDequeue([ref]$item)) {
            UI-HandleItem $item
            $item = $null
            if ($script:UI_StopAfter) { break }
            continue
        }
        if ($interactive) {
            try {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::Q) { $sync.Stop = $true }
                    elseif ($k.Key -eq [ConsoleKey]::O) { [void](UI-OpenBrowser $script:UI_Url) }
                }
            } catch { $interactive = $false }
        }
        Start-Sleep -Milliseconds 40
    }
}

function UI-Banner {
    param([string]$Url, [bool]$Lan)
    Show-Header
    Show-PageTitle "WEB INTERFACE (browser)"
    Write-Host " Running on: " -NoNewline -ForegroundColor Gray
    Write-Host $Url -ForegroundColor Green
    if ($Lan) {
        $lp = $(if ($script:UI_HttpsPort -gt 0) { "https://{0}:$($script:UI_HttpsPort)" } else { "http://{0}:$($script:UI_Port)" })
        foreach ($ip in @(Get-LocalIPv4 | Where-Object { $_ -and $_ -notlike '127.*' })) { Write-Host ("   LAN: " + ($lp -f $ip) + "/?t=$($script:UI_Sync.Token)") -ForegroundColor Cyan }
        if ($script:UI_HttpsPort -gt 0) {
            Write-Host " LAN over HTTPS (self-signed certificate). When the browser warns, check this SHA-256:" -ForegroundColor Green
            Write-Host "   $($script:UI_CertFp)" -ForegroundColor Green
        } else { Write-Host " [!] LAN over plain HTTP: the access key travels unencrypted. Use it only on trusted networks." -ForegroundColor Yellow }
        Write-Host " [!] Other PCs can open the interface with the link (it contains the access key)." -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host " The link contains a one-time access key: keep it private." -ForegroundColor DarkGray
    Write-Host " Tasks and questions appear in the browser; this window only serves it." -ForegroundColor DarkGray
    Write-Host ""
    Write-Host " [O] Open the browser again    [Q] Stop the web interface and return to the menu" -ForegroundColor Yellow
}

# Starts the Web UI and blocks until it is stopped (browser button, Q or Ctrl+C). Returns $true when it ran.
function Start-WebUI {
    param([int]$Port = 0, [object]$Lan = $null, [switch]$NoBrowser)
    if ($script:UI_Sync) { Show-Message 'The web interface is already running.' 'Warning'; return $false }
    UI-FixJsonArrays
    $cfg = UI-GetServerCfg
    if ($Port -le 0) { $Port = [int]$cfg.Port }
    $useLan = $(if ($null -ne $Lan) { [bool]$Lan } else { [bool]$cfg.Lan })
    Show-Progress -Activity 'Starting the web interface' -Status 'Preparing the actions' -Percent 10 -Id 1
    if ($null -eq $script:AI_State) { try { AI-LoadState } catch { } }
    try { if ($null -eq $script:AI_Actions) { AI-BuildActions } } catch { }
    $tries = 0
    while ((UI-PortInUse -Port $Port) -and $tries -lt 25) { $Port++; $tries++ }
    if (UI-PortInUse -Port $Port) { Complete-Progress -Id 1; Show-Message "No free TCP port found near $Port." 'Error'; Wait-KeyPress; return $false }

    $sync = [hashtable]::Synchronized(@{
        Queue = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'); Html = $script:UI_Html; Token = (UI-NewToken); Port = $Port; Lan = $useLan
        Stop = $false; Stopping = $false; Ready = $false; Error = ''; Busy = $false; JobId = ''; State = '{}'; Seq = 0; Jobs = [hashtable]::Synchronized(@{}); Running = [hashtable]::Synchronized(@{}); WorkerToken = (UI-NewToken); HttpsPort = 0
    })
    $script:UI_Sync = $sync; $script:UI_Port = $Port; $script:UI_Lan = $useLan; $script:UI_StopAfter = $false
    $script:UI_HttpsPort = 0; $script:UI_CertFp = ''
    if ($useLan) {
        Show-Progress -Activity 'Starting the web interface' -Status 'HTTPS certificate for the LAN' -Percent 25 -Id 1
        try {
            $hp = $Port + 1; $tries2 = 0
            while ((UI-PortInUse -Port $hp) -and $tries2 -lt 25) { $hp++; $tries2++ }
            $cert = UI-GetLanCert
            UI-SslBind -Port $hp -Thumb $cert.Thumbprint
            $sync.HttpsPort = $hp; $script:UI_HttpsPort = $hp; $script:UI_CertFp = UI-CertSha256 $cert
        } catch {
            $sync.HttpsPort = 0
            Write-Host " [!] HTTPS for the LAN could not be set up ($($_.Exception.Message)); falling back to plain HTTP on the LAN." -ForegroundColor Yellow
        }
    }
    $script:UI_Started = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $script:UI_Url = "http://127.0.0.1:$Port/?t=$($sync.Token)"
    $rs = $null; $ps = $null; $h = $null; $fw = $false
    try {
        Show-Progress -Activity 'Starting the web interface' -Status 'Building the page state' -Percent 40 -Id 1
        UI-BuildOps
        UI-PublishState
        Show-Progress -Activity 'Starting the web interface' -Status 'Starting the local server' -Percent 70 -Id 1
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $rs.SessionStateProxy.SetVariable('sync', $sync)
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($script:UI_ListenerCode)
        $h = $ps.BeginInvoke()
        $t0 = [datetime]::UtcNow
        while (-not $sync.Ready -and -not $sync.Error -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 8 -and -not $h.IsCompleted) { Start-Sleep -Milliseconds 60 }
        Complete-Progress -Id 1
        if (-not $sync.Ready) {
            $why = $(if ($sync.Error) { $sync.Error } else { 'the listener did not start' })
            Show-Message "The web interface could not start on port ${Port}: $why" 'Error'
            Wait-KeyPress
            return $false
        }
        $fwPort = $(if ($script:UI_HttpsPort -gt 0) { $script:UI_HttpsPort } else { $Port })
        if ($useLan) { $fw = UI-FirewallOpen -Port $fwPort -Name 'ITToolBox Web UI' }
        UI-SetHooks $true
        UI-Banner -Url $script:UI_Url -Lan $useLan
        if ($useLan -and -not $fw) { Write-Host " [!] Could not add the firewall rule: other PCs may not reach it." -ForegroundColor DarkYellow }
        if (-not $NoBrowser -and $cfg.OpenBrowser) {
            if (-not (UI-OpenBrowser $script:UI_Url)) { Write-Host " (No browser could be opened here: open the link above on any device.)" -ForegroundColor DarkGray }
        }
        UI-MainLoop
        return $true
    } finally {
        $sync.Stopping = $true
        $t1 = [datetime]::UtcNow
        while (([datetime]::UtcNow - $t1).TotalMilliseconds -lt 900) {
            $it = $null
            if ($sync.Queue.TryDequeue([ref]$it)) { UI-Reply $it.Ctx 503 @{ ok = $false; error = 'stopped' } } else { Start-Sleep -Milliseconds 60 }
        }
        UI-KillWorkers
        $sync.Stop = $true
        UI-SetHooks $false
        $script:UI_JobActive = $false; $script:UI_QuickOp = $false; $script:UI_Job = $null
        if ($h) { $t2 = [datetime]::UtcNow; while (-not $h.IsCompleted -and ([datetime]::UtcNow - $t2).TotalSeconds -lt 3) { Start-Sleep -Milliseconds 60 } }
        try { if ($ps) { if ($h -and -not $h.IsCompleted) { $ps.Stop() }; $ps.Dispose() } } catch { }
        try { if ($rs) { $rs.Close(); $rs.Dispose() } } catch { }
        if ($fw) { UI-FirewallClose -Port $fwPort -Name 'ITToolBox Web UI' }
        if ($script:UI_HttpsPort -gt 0) { UI-SslUnbind -Port $script:UI_HttpsPort; $script:UI_HttpsPort = 0 }
        $script:UI_Sync = $null
        Write-Host ""
        Write-Host " Web interface stopped." -ForegroundColor Cyan
        Start-Sleep -Milliseconds 600
    }
}

# Used by the startup code when the script was launched with -UI / -Port / -Lan / -NoBrowser.
function Invoke-WebUIFromCli {
    $c = $script:UI_Cli
    [void](Start-WebUI -Port ([int]$c.Port) -Lan $c.Lan -NoBrowser:([bool]$c.NoBrowser))
}

# ---- self-test (offline, no browser): .\ITToolBox.ps1 -UISelfTest -------------------------------
function UI-SelfTest {
    $script:UI_TestFail = 0
    UI-FixJsonArrays
    function T([string]$n, [bool]$ok) { if ($ok) { Write-Host "   [OK]   $n" -ForegroundColor Green } else { Write-Host "   [FAIL] $n" -ForegroundColor Red; $script:UI_TestFail++ } }
    Show-Header
    Show-PageTitle 'WEB UI SELF-TEST'
    T 'page embedded (ASCII, script tag, API)' (($script:UI_Html.Length -gt 50000) -and ($script:UI_Html -notmatch '[^\x09\x0A\x0D\x20-\x7E]') -and $script:UI_Html.Contains('/api/state') -and $script:UI_Html.Contains('</script>'))
    $tk = $null; $er = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($script:UI_ListenerCode, [ref]$tk, [ref]$er)
    T 'listener code parses' ($er.Count -eq 0)
    [void][System.Management.Automation.Language.Parser]::ParseInput($script:HTTPD_Code, [ref]$tk, [ref]$er)
    T 'native HTTP file server code parses' ($er.Count -eq 0)
    $c1 = UI-ParseCli @('-UI', '-Port', '9001', '-Lan'); $c2 = UI-ParseCli @('--port=9002'); $c3 = UI-ParseCli @('x')
    T 'command line (-UI -Port -Lan, --port=)' ($c1.UI -and $c1.Port -eq 9001 -and $c1.Lan -and $c2.UI -and $c2.Port -eq 9002 -and -not $c3.UI)
    $h = UI-ToHash ('{"a":[1],"b":{"c":"x"},"d":[]}' | ConvertFrom-Json)
    T 'JSON -> hashtable (arrays kept)' (($h.a -is [array]) -and @($h.a).Count -eq 1 -and $h.b.c -eq 'x' -and ($h.d -is [array]) -and @($h.d).Count -eq 0)
    $sync = [hashtable]::Synchronized(@{ Queue = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'); Html = $script:UI_Html; Token = (UI-NewToken); Port = 0; Lan = $false
        Stop = $false; Stopping = $false; Ready = $false; Error = ''; Busy = $false; JobId = ''; State = '{}'; Seq = 0; Jobs = [hashtable]::Synchronized(@{}); Running = [hashtable]::Synchronized(@{}); WorkerToken = (UI-NewToken) })
    $script:UI_Sync = $sync
    UI-BuildOps
    $bad = @($script:UI_Ops.Values | Where-Object { -not $_.Do -or -not $_.Name })
    T "operation table ($($script:UI_Ops.Count) operations)" ($script:UI_Ops.Count -ge 50 -and $bad.Count -eq 0)
    $okState = $false
    try { UI-PublishState; $st = $sync.State | ConvertFrom-Json; $okState = ($st.meta.version -eq $SCRIPT_VERSION) -and ($null -ne $st.apps) -and (@($st.menus).Count -gt 5) } catch { }
    T 'state snapshot builds and serializes' $okState
    $q = UI-RunQuick $script:UI_Ops['state'] @{}
    T 'quick operation' ($q.ok -eq $true)
    UI-SetHooks $true
    $q2 = UI-RunQuick @{ Do = { param($a) [void](Read-Host 'x') } } @{}
    T 'prompts refused in quick operations' ((-not $q2.ok) -and ([string]$q2.error -match 'task'))
    # task with a bridged prompt answered from another thread
    $job = UI-NewJob 'selftest' 'self-test'
    $bg = [powershell]::Create()
    [void]$bg.AddScript({ param($j) for ($i = 0; $i -lt 60 -and -not $j.Prompt; $i++) { Start-Sleep -Milliseconds 50 }; $j.Answer = 'YES' }).AddArgument($job)
    $bgh = $bg.BeginInvoke()
    UI-RunJob $job @{ Do = { param($a) Write-Host 'hello' -ForegroundColor Green; Clear-Host; $v = Read-Host ' Type YES'; UI-Result $v } } @{}
    try { [void]$bg.EndInvoke($bgh); $bg.Dispose() } catch { }
    UI-SetHooks $false
    $hasHello = @($job.Log | Where-Object { $_.t -eq 'hello' -and $_.c -eq 'Green' }).Count -eq 1
    $hasClear = @($job.Log | Where-Object { $_.k -eq 'clear' }).Count -eq 1
    T 'task: colours captured, screen clear bridged' ($hasHello -and $hasClear)
    T 'task: Read-Host answered from the browser side' ($job.State -eq 'done' -and $job.Result -eq 'YES')
    # cancel: a retry loop that catches errors and asks again (NetAgent style) must end quickly
    UI-SetHooks $true
    $job2 = UI-NewJob 'selftest' 'cancel'
    $job2.Cancel = $true
    $t0 = [datetime]::UtcNow
    UI-RunJob $job2 @{ Do = { param($a) for ($i = 0; $i -lt 500; $i++) { try { throw 'no connection' } catch { if ($_.Exception.Message -like 'Cancelado*') { throw }; Write-Host 'URL or x to quit: ' -NoNewline; $u = Read-Host } } } } @{}
    T 'cancel: unknown question aborts the task at once' ($job2.State -eq 'cancelled' -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 3)
    $job3 = UI-NewJob 'selftest' 'cancel q'
    $job3.Cancel = $true
    UI-RunJob $job3 @{ Do = { param($a) Write-Host "Ollama URL or 'q' to quit: " -NoNewline; $u = Read-Host; UI-Result $u } } @{}
    T "cancel: answers 'q' when the screen offers it" ($job3.Result -eq 'q')
    $job4 = UI-NewJob 'selftest' 'cancel menu'
    $job4.Cancel = $true
    UI-RunJob $job4 @{ Do = { param($a) Write-Host ' [1] One'; Write-Host ' [V] Back'; $k = Read-Host; UI-Result $k } } @{}
    UI-SetHooks $false
    T "cancel: answers 'V' in a classic menu" ($job4.Result -eq 'V')
    # real HTTP round trip through the listener runspace
    $port = 0; for ($p = 18765; $p -lt 18865; $p++) { if (-not (UI-PortInUse -Port $p)) { $port = $p; break } }
    $sync.Port = $port; $sync.Stop = $false; $sync.Ready = $false
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open(); $rs.SessionStateProxy.SetVariable('sync', $sync)
    $ps = [powershell]::Create(); $ps.Runspace = $rs; [void]$ps.AddScript($script:UI_ListenerCode); $lh = $ps.BeginInvoke()
    $t0 = [datetime]::UtcNow; while (-not $sync.Ready -and -not $sync.Error -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 6) { Start-Sleep -Milliseconds 50 }
    T "listener started (port $port)" ([bool]$sync.Ready)
    if ($sync.Ready) {
        $base = "http://127.0.0.1:$port"
        $get = {
            param([string]$u, [string]$cookie)
            try {
                $r = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($u); $r.AllowAutoRedirect = $false; $r.Timeout = 5000
                if ($cookie) { $r.Headers.Add('Cookie', $cookie) }
                $resp = $null
                try { $resp = $r.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response }
                if (-not $resp) { return @{ Code = 0; Body = ''; SetCookie = '' } }
                $code = [int]$resp.StatusCode; $sc = [string]$resp.Headers['Set-Cookie']
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream()); $body = $sr.ReadToEnd(); $sr.Dispose(); $resp.Close()
                return @{ Code = $code; Body = $body; SetCookie = $sc }
            } catch { return @{ Code = 0; Body = [string]$_.Exception.Message; SetCookie = '' } }
        }
        $r1 = & $get "$base/" ''
        T 'no key -> 401' ($r1.Code -eq 401)
        $r2 = & $get "$base/?t=$($sync.Token)" ''
        T 'key -> 302 + HttpOnly cookie' ($r2.Code -eq 302 -and $r2.SetCookie -match 'HttpOnly')
        $ck = "itb$port=$($sync.Token)"
        $r3 = & $get "$base/" $ck
        T 'page served with the cookie' ($r3.Code -eq 200 -and $r3.Body.Contains('ITToolBox'))
        $r4 = & $get "$base/api/state" $ck
        T 'state endpoint' ($r4.Code -eq 200 -and $r4.Body.Contains('"meta"'))
        $r5 = & $get "$base/api/job?id=$($job.Id)&from=0" $ck
        T 'task endpoint' ($r5.Code -eq 200 -and $r5.Body.Contains('hello'))
        # POST /api/run answered by this thread (queue pump). The request is sent from a helper
        # runspace with a plain synchronous call: the APM pattern (BeginGetResponse) of .NET Framework
        # (PS 5.1) does not report completion reliably while this thread is pumping the queue.
        $cps = [powershell]::Create()
        [void]$cps.AddScript({
            param($u, $ck)
            try {
                $wr = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($u); $wr.Method = 'POST'; $wr.ContentType = 'application/json'
                $wr.Timeout = 10000; $wr.KeepAlive = $false; $wr.ServicePoint.Expect100Continue = $false
                $wr.Headers.Add('Cookie', $ck); $wr.Headers.Add('X-ITB', '1')
                $pb = [System.Text.Encoding]::UTF8.GetBytes('{"op":"state","args":{}}'); $wr.ContentLength = $pb.Length
                $rqs = $wr.GetRequestStream(); $rqs.Write($pb, 0, $pb.Length); $rqs.Close()
                $resp = $wr.GetResponse(); $sr = New-Object System.IO.StreamReader($resp.GetResponseStream()); $b = $sr.ReadToEnd(); $sr.Dispose(); $resp.Close()
                return $b
            } catch { return "ERROR: $($_.Exception.Message)" }
        }).AddArgument("$base/api/run").AddArgument($ck)
        $ch = $cps.BeginInvoke()
        $t0 = [datetime]::UtcNow
        while (-not $ch.IsCompleted -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 12) { $it = $null; if ($sync.Queue.TryDequeue([ref]$it)) { UI-HandleItem $it } else { Start-Sleep -Milliseconds 30 } }
        $okRun = $false; $runBody = ''
        try { $runBody = [string](@($cps.EndInvoke($ch)) -join ''); $okRun = ($runBody -match '"ok"\s*:\s*true') } catch { $runBody = "ERROR: $($_.Exception.Message)" } finally { $cps.Dispose() }
        T 'operation round trip (POST /api/run)' $okRun
        if (-not $okRun) { Write-Host ("          " + $(if ($runBody.Length -gt 300) { $runBody.Substring(0, 300) } else { $runBody })) -ForegroundColor DarkGray }
    }
    $sync.Stop = $true
    $t0 = [datetime]::UtcNow; while (-not $lh.IsCompleted -and ([datetime]::UtcNow - $t0).TotalSeconds -lt 3) { Start-Sleep -Milliseconds 50 }
    try { if (-not $lh.IsCompleted) { $ps.Stop() }; $ps.Dispose(); $rs.Close(); $rs.Dispose() } catch { }
    $script:UI_Sync = $null
    # native file server
    $dir = Join-Path (UI-TempDir) ('ittoolbox_selftest_' + [System.IO.Path]::GetRandomFileName().Replace('.', ''))
    [void](New-Item -ItemType Directory -Path $dir -Force)
    [System.IO.File]::WriteAllText((Join-Path $dir 'test.json'), '{"ok":1}', (New-Object System.Text.UTF8Encoding($false)))
    $hp = 0; for ($p = 18900; $p -lt 19000; $p++) { if (-not (UI-PortInUse -Port $p)) { $hp = $p; break } }
    $saved = $script:HttpSrv; $script:HttpSrv = $null
    $okSrv = $false; $okFile = $false; $okTrav = $false
    try {
        $okSrv = [bool](Start-HttpSrvCore -Dir $dir -Port $hp -Lan $false -NoSave)
        if ($okSrv) {
            try { $okFile = ((Invoke-WebRequest -Uri "http://127.0.0.1:$hp/test.json" -UseBasicParsing -TimeoutSec 5).Content -match '"ok"') } catch { }
            try { $null = Invoke-WebRequest -Uri "http://127.0.0.1:$hp/..%2F..%2Fwin.ini" -UseBasicParsing -TimeoutSec 5; $okTrav = $false } catch { $okTrav = $true }
        }
    } finally {
        if ($script:HttpSrv -and $script:HttpSrv.Proc -and -not $script:HttpSrv.Proc.HasExited) { UI-StopTree -ProcId $script:HttpSrv.Proc.Id }
        $script:HttpSrv = $saved
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    T "native HTTP file server starts (port $hp, no Python)" $okSrv
    T 'serves a file' $okFile
    T 'blocks path traversal' $okTrav
    Write-Host ""
    if ($script:UI_TestFail -eq 0) { Show-Message 'Web UI self-test: ALL OK' 'Success' } else { Show-Message "Web UI self-test: $($script:UI_TestFail) failure(s)" 'Error' }
    return ($script:UI_TestFail -eq 0)
}

# ---- the page (generated client; do not edit by hand) -------------------------------------------
$script:UI_Html = @'
<!doctype html>
<html lang="en" data-theme="dark" data-density="comfortable">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark light">
<title>ITToolBox</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%2314b8a6'/%3E%3Cpath d='M9 11h14M9 16h9M9 21h12' stroke='%23fff' stroke-width='2.6' stroke-linecap='round'/%3E%3C/svg%3E">
<style>
:root{
  --acc:#14b8a6; --acc2:#0d9488; --accfg:#041311; --accsoft:rgba(20,184,166,.14);
  --bg:#0b0f14; --bg2:#0f141b; --panel:#131a22; --panel2:#18212b; --line:#223040; --line2:#2b3b4d;
  --fg:#e6edf3; --fg2:#a7b4c2; --fg3:#7a8899; --ok:#22c55e; --warn:#f59e0b; --err:#ef4444; --info:#38bdf8;
  --shadow:0 10px 30px rgba(0,0,0,.35); --r:12px; --r2:8px; --pad:18px; --gap:14px; --row:40px;
  --font:"Segoe UI Variable Text","Segoe UI",system-ui,-apple-system,"Ubuntu","Cantarell","Noto Sans",Roboto,Arial,sans-serif;
  --mono:"Cascadia Mono","Cascadia Code",Consolas,"JetBrains Mono","DejaVu Sans Mono","Liberation Mono",ui-monospace,monospace;
  --side:244px;
}
html[data-theme=light]{
  --bg:#f4f6f9; --bg2:#eef1f5; --panel:#ffffff; --panel2:#f7f9fb; --line:#dde3ea; --line2:#cfd7e1;
  --fg:#0f1720; --fg2:#435263; --fg3:#6b7a8c; --shadow:0 10px 30px rgba(15,23,32,.10); --accfg:#ffffff;
}
html[data-density=compact]{ --pad:12px; --gap:10px; --row:32px; }
*{box-sizing:border-box}
html,body{height:100%}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.45 var(--font);-webkit-font-smoothing:antialiased}
a{color:var(--acc)}
button,input,select,textarea{font:inherit;color:inherit}
::selection{background:var(--accsoft)}
.app{display:grid;grid-template-columns:var(--side) 1fr;min-height:100vh}
.app.collapsed{--side:68px}
/* ---- sidebar ---- */
.side{position:sticky;top:0;height:100vh;background:var(--bg2);border-right:1px solid var(--line);display:flex;flex-direction:column;overflow:hidden;z-index:30}
.brand{display:flex;align-items:center;gap:10px;padding:16px 16px 12px;min-height:62px}
.logo{width:34px;height:34px;border-radius:10px;background:linear-gradient(135deg,var(--acc),var(--acc2));display:grid;place-items:center;flex:none;box-shadow:0 6px 18px var(--accsoft)}
.logo svg{width:20px;height:20px;stroke:#fff}
.brand b{font-size:15px;letter-spacing:.2px;white-space:nowrap}
.brand small{display:block;color:var(--fg3);font-size:11px;white-space:nowrap}
.brand small span{display:block;overflow:hidden;text-overflow:ellipsis;max-width:170px}
.nav{flex:1;overflow:auto;padding:6px 10px 10px}
.nav .sec{font-size:10.5px;text-transform:uppercase;letter-spacing:.9px;color:var(--fg3);padding:12px 10px 6px;white-space:nowrap}
.nav a{display:flex;align-items:center;gap:12px;padding:9px 10px;border-radius:9px;color:var(--fg2);text-decoration:none;white-space:nowrap;position:relative;margin:1px 0}
.nav a:hover{background:var(--panel);color:var(--fg)}
.nav a.on{background:var(--accsoft);color:var(--fg)}
.nav a.on::before{content:"";position:absolute;left:-10px;top:8px;bottom:8px;width:3px;border-radius:3px;background:var(--acc)}
.nav a svg{width:18px;height:18px;flex:none}
.nav a .cnt{margin-left:auto;font-size:11px;color:var(--fg3);background:var(--panel2);border:1px solid var(--line);padding:0 7px;border-radius:20px}
.app.collapsed .brand b,.app.collapsed .brand small,.app.collapsed .nav .sec,.app.collapsed .nav a span,.app.collapsed .nav a .cnt,.app.collapsed .sidefoot span{display:none}
.app.collapsed .nav a{justify-content:center}
.sidefoot{border-top:1px solid var(--line);padding:10px;display:flex;gap:6px;align-items:center}
.sidefoot .dot{width:8px;height:8px;border-radius:50%;background:var(--ok);flex:none;box-shadow:0 0 0 3px rgba(34,197,94,.15)}
.sidefoot .dot.busy{background:var(--warn);box-shadow:0 0 0 3px rgba(245,158,11,.18);animation:pulse 1.2s infinite}
.sidefoot .dot.off{background:var(--err)}
.sidefoot span{font-size:12px;color:var(--fg3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
@keyframes pulse{50%{opacity:.35}}
/* ---- main ---- */
.main{min-width:0;display:flex;flex-direction:column}
.top{position:sticky;top:0;z-index:20;background:var(--bg);background:color-mix(in srgb,var(--bg) 86%,transparent);backdrop-filter:blur(10px);border-bottom:1px solid var(--line);display:flex;align-items:center;gap:10px;padding:10px 22px;min-height:58px}
.top h1{font-size:17px;margin:0;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.top .crumb{color:var(--fg3);font-size:12px}
.top .sp{flex:1}
.content{padding:22px;max-width:1500px;width:100%}
.iconbtn{width:36px;height:36px;border-radius:9px;border:1px solid var(--line);background:var(--panel);display:grid;place-items:center;cursor:pointer;color:var(--fg2);flex:none}
.iconbtn:hover{color:var(--fg);border-color:var(--line2)}
.iconbtn svg{width:18px;height:18px}
.kbd{font:11px var(--mono);border:1px solid var(--line2);border-bottom-width:2px;border-radius:5px;padding:0 5px;color:var(--fg3)}
.search{display:flex;align-items:center;gap:8px;background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:0 10px;height:36px;min-width:220px;cursor:pointer;color:var(--fg3)}
.search svg{width:16px;height:16px}
/* ---- generic ---- */
.grid{display:grid;gap:var(--gap)}
.g2{grid-template-columns:repeat(2,minmax(0,1fr))}.g3{grid-template-columns:repeat(3,minmax(0,1fr))}.g4{grid-template-columns:repeat(4,minmax(0,1fr))}
.g5{grid-template-columns:repeat(5,minmax(0,1fr))}
.card{background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:var(--pad);min-width:0}
.card h3{margin:0 0 4px;font-size:14px;font-weight:600;display:flex;align-items:center;gap:8px}
.card h3 svg{width:17px;height:17px;color:var(--acc)}
.card .sub{color:var(--fg3);font-size:12.5px;margin-bottom:12px}
.card.flat{background:var(--panel2)}
.hdr{display:flex;align-items:flex-end;gap:12px;margin-bottom:16px;flex-wrap:wrap}
.hdr .t{flex:1;min-width:220px}
.hdr h2{margin:0;font-size:22px;font-weight:650;letter-spacing:-.2px}
.hdr p{margin:0;color:var(--fg3)}
.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
.row.nw{flex-wrap:nowrap}
.sp{flex:1}
.mt{margin-top:var(--gap)}.mb{margin-bottom:var(--gap)}
.muted{color:var(--fg3)}.small{font-size:12px}.mono{font-family:var(--mono)}
.trunc{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.kpi{display:flex;flex-direction:column;gap:6px;position:relative;overflow:hidden;cursor:pointer;transition:border-color .15s,transform .15s}
.kpi:hover{border-color:var(--line2);transform:translateY(-1px)}
.kpi .v{font-size:28px;font-weight:700;letter-spacing:-.5px}
.kpi .l{color:var(--fg3);font-size:12.5px}
.kpi svg.bgi{position:absolute;right:-8px;bottom:-10px;width:78px;height:78px;color:var(--acc);opacity:.10}
/* buttons */
.btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;height:36px;padding:0 14px;border-radius:9px;border:1px solid var(--line2);background:var(--panel2);cursor:pointer;white-space:nowrap;font-weight:550;color:var(--fg)}
.btn:hover{border-color:var(--fg3)}
.btn svg{width:16px;height:16px}
.btn.pri{background:var(--acc);border-color:var(--acc);color:var(--accfg)}
.btn.pri:hover{filter:brightness(1.08)}
.btn.danger{background:rgba(239,68,68,.12);border-color:rgba(239,68,68,.45);color:#fca5a5}
html[data-theme=light] .btn.danger{color:#b91c1c}
.btn.ghost{background:transparent;border-color:transparent;color:var(--fg2)}
.btn.ghost:hover{background:var(--panel2);color:var(--fg)}
.btn.sm{height:30px;padding:0 10px;font-size:12.5px;border-radius:8px}
.btn[disabled]{opacity:.45;cursor:not-allowed;filter:none}
.btns{display:flex;gap:8px;flex-wrap:wrap}
/* inputs */
.in,select.in,textarea.in{width:100%;height:36px;border-radius:9px;border:1px solid var(--line2);background:var(--bg2);padding:0 11px;outline:none}
textarea.in{height:auto;min-height:90px;padding:9px 11px;resize:vertical;line-height:1.45}
textarea.code{font:12.5px/1.5 var(--mono);min-height:260px;white-space:pre;tab-size:4}
.in:focus{border-color:var(--acc);box-shadow:0 0 0 3px var(--accsoft)}
.f{display:flex;flex-direction:column;gap:6px;font-size:12.5px;color:var(--fg2);min-width:0}
.f .h{color:var(--fg3);font-size:11.5px}
.form{display:grid;gap:12px}
.form.c2{grid-template-columns:1fr 1fr}
.full{grid-column:1/-1}
.sw{position:relative;display:inline-flex;align-items:center;gap:10px;cursor:pointer;user-select:none}
.sw input{position:absolute;opacity:0;width:0;height:0}
.sw i{width:38px;height:22px;border-radius:20px;background:var(--line2);position:relative;transition:.2s;flex:none}
.sw i::after{content:"";position:absolute;left:3px;top:3px;width:16px;height:16px;border-radius:50%;background:#fff;transition:.2s;box-shadow:0 1px 3px rgba(0,0,0,.3)}
.sw input:checked+i{background:var(--acc)}
.sw input:checked+i::after{left:19px}
.sw input:focus-visible+i{box-shadow:0 0 0 3px var(--accsoft)}
.chk{width:18px;height:18px;accent-color:var(--acc);cursor:pointer;flex:none}
.seg{display:inline-flex;background:var(--bg2);border:1px solid var(--line2);border-radius:9px;padding:3px;gap:2px}
.seg button{border:0;background:transparent;padding:5px 11px;border-radius:7px;cursor:pointer;color:var(--fg2);font-size:12.5px;white-space:nowrap}
.seg button.on{background:var(--panel);color:var(--fg);box-shadow:0 1px 3px rgba(0,0,0,.2)}
.chips{display:flex;gap:6px;flex-wrap:wrap}
.chip{border:1px solid var(--line2);background:var(--panel2);border-radius:20px;padding:4px 11px;font-size:12.5px;cursor:pointer;color:var(--fg2);white-space:nowrap}
.chip.on{background:var(--accsoft);border-color:var(--acc);color:var(--fg)}
.chip b{font-weight:600;color:var(--fg3);margin-left:4px}
.badge{display:inline-flex;align-items:center;gap:4px;border-radius:20px;padding:1px 8px;font-size:11px;font-weight:600;border:1px solid var(--line2);color:var(--fg2);background:var(--panel2);white-space:nowrap}
.badge.ok{color:var(--ok);border-color:rgba(34,197,94,.4);background:rgba(34,197,94,.10)}
.badge.warn{color:var(--warn);border-color:rgba(245,158,11,.4);background:rgba(245,158,11,.10)}
.badge.err{color:var(--err);border-color:rgba(239,68,68,.4);background:rgba(239,68,68,.10)}
.badge.info{color:var(--info);border-color:rgba(56,189,248,.4);background:rgba(56,189,248,.10)}
.badge.acc{color:var(--acc);border-color:var(--acc);background:var(--accsoft)}
.tabs{display:flex;gap:4px;border-bottom:1px solid var(--line);margin-bottom:16px;overflow:auto}
.tabs button{border:0;background:transparent;padding:10px 14px;cursor:pointer;color:var(--fg3);border-bottom:2px solid transparent;margin-bottom:-1px;white-space:nowrap;font-weight:550}
.tabs button.on{color:var(--fg);border-bottom-color:var(--acc)}
.tabs button b{font-weight:600;margin-left:6px;color:var(--fg3);font-size:11.5px}
/* tables / lists */
.tbl{width:100%;border-collapse:separate;border-spacing:0}
.tbl th{position:sticky;top:58px;background:var(--panel);text-align:left;font-size:11.5px;text-transform:uppercase;letter-spacing:.6px;color:var(--fg3);font-weight:600;padding:9px 10px;border-bottom:1px solid var(--line);z-index:1}
.tbl td{padding:0 10px;height:var(--row);border-bottom:1px solid var(--line);vertical-align:middle}
.tbl tr:hover td{background:var(--panel2)}
.tbl tr.sel td{background:var(--accsoft)}
.tbl .act{white-space:nowrap;text-align:right}
.wrap{overflow:auto;border:1px solid var(--line);border-radius:var(--r);background:var(--panel)}
.wrap .tbl th{top:0}
.group{margin-bottom:16px}
.group h4{margin:0 0 8px;font-size:12px;text-transform:uppercase;letter-spacing:.8px;color:var(--fg3);display:flex;align-items:center;gap:8px}
.group h4 .ln{flex:1;height:1px;background:var(--line)}
.tiles{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:10px}
.tile{display:flex;gap:11px;align-items:center;background:var(--panel);border:1px solid var(--line);border-radius:11px;padding:10px 12px;cursor:pointer;min-width:0;transition:border-color .12s}
.tile:hover{border-color:var(--line2)}
.tile.sel{border-color:var(--acc);background:var(--accsoft)}
.tile.dis{opacity:.45;cursor:default}
.tile .av{width:34px;height:34px;border-radius:9px;display:grid;place-items:center;font-weight:700;font-size:13px;flex:none;color:#fff}
.tile .tx{min-width:0;flex:1}
.tile .nm{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.tile .ds{font-size:11.5px;color:var(--fg3);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.tile .ds.dd{color:var(--fg2);white-space:normal;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;line-height:1.35}
.list .tile{border-radius:9px}
.tiles.list{grid-template-columns:1fr}
.empty{text-align:center;padding:46px 20px;color:var(--fg3);border:1px dashed var(--line2);border-radius:var(--r)}
.empty svg{width:42px;height:42px;opacity:.5;margin-bottom:8px}
.empty b{display:block;color:var(--fg2);font-size:15px;margin-bottom:4px}
.kv{display:grid;grid-template-columns:max-content 1fr;gap:6px 14px;font-size:13px}
.kv dt{color:var(--fg3)}.kv dd{margin:0;min-width:0;overflow-wrap:anywhere}
.stat{display:flex;align-items:center;gap:8px}
.led{width:9px;height:9px;border-radius:50%;background:var(--fg3);flex:none}
.led.ok{background:var(--ok);box-shadow:0 0 0 3px rgba(34,197,94,.15)}
.led.err{background:var(--err)}.led.warn{background:var(--warn)}
.bulk{display:none}
#bulkTop .bulk{position:sticky;top:8px;z-index:15;margin:0 0 14px;display:flex;align-items:center;gap:10px;background:var(--panel);border:1px solid var(--acc);border-radius:12px;padding:10px 12px;box-shadow:var(--shadow);flex-wrap:wrap}
.bulk b{font-size:13px}
.rb-roles{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:var(--gap)}
.rb-role{display:flex;gap:14px;align-items:flex-start;flex-wrap:wrap;background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:var(--pad);transition:border-color .15s,box-shadow .15s}
.rb-role.on{border-color:var(--acc);box-shadow:0 0 0 3px var(--accsoft)}
.rb-role.lock{opacity:.62}
.rb-role .ic{width:42px;height:42px;border-radius:11px;background:var(--accsoft);color:var(--acc);display:grid;place-items:center;flex:none}
.rb-role .ic svg{width:22px;height:22px}
.rb-role .tx{flex:1;min-width:200px}
.rb-role h3{margin:0 0 4px;font-size:15px;display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.rb-role p{margin:0;color:var(--fg3);font-size:12.5px}
.rb-role .btns{width:100%}
.rb-role .badge svg{width:11px;height:11px;vertical-align:-1px}
.rb-stats{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:var(--gap);margin-top:var(--gap)}
.rb-st{display:flex;gap:11px;align-items:center;background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:12px 14px}
.rb-st svg{width:22px;height:22px;color:var(--acc);flex:none}
.rb-st b{display:block;font-size:22px;line-height:1.1}.rb-st span{color:var(--fg3);font-size:12px}
.rb-pcs{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:12px;margin-top:10px}
.rb-pc{background:var(--panel);border:1px solid var(--line);border-radius:var(--r);padding:12px;display:flex;flex-direction:column;gap:8px;min-width:0;transition:border-color .12s,transform .12s}
.rb-pc:hover{border-color:var(--line2);transform:translateY(-1px)}
.rb-pc.sel{border-color:var(--acc);background:var(--accsoft)}
.rb-pc.noag{border-color:rgba(239,68,68,.55);background:rgba(239,68,68,.05)}
.rb-pc .hd{display:flex;gap:10px;align-items:center;min-width:0}
.rb-pc .av{width:36px;height:36px;border-radius:10px;display:grid;place-items:center;font-weight:700;font-size:13px;flex:none;color:#fff}
.rb-pc .tx{min-width:0;flex:1}
.rb-pc .nm{font-weight:600;display:flex;gap:7px;align-items:center;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.rb-pc .ds{font-size:11.5px;color:var(--fg3)}
.rb-pc .meta{font-size:11.5px;color:var(--fg2)}
.rb-pc .tags{display:flex;gap:5px;flex-wrap:wrap}
.rb-pc .qa{display:flex;gap:6px;border-top:1px solid var(--line);padding-top:8px;margin-top:2px}
.rb-pc .qa .btn{flex:1;justify-content:center}
.rb-crumbs{font-size:13px;display:flex;gap:6px;flex-wrap:wrap;align-items:center}
.rb-ent svg{width:15px;height:15px;vertical-align:-2px;margin-right:4px}
.rb-crumbs a{color:var(--acc);text-decoration:none;font-weight:600}
.rb-guide summary{cursor:pointer;display:flex;gap:8px;align-items:center;font-weight:600;font-size:14px}
.rb-guide summary svg{width:17px;height:17px;color:var(--acc)}
.rb-guide[open] summary{margin-bottom:10px}
.rb-sec{border:1px solid var(--line);border-radius:9px;margin-top:8px;background:var(--panel2)}
.rb-sec summary{cursor:pointer;padding:8px 12px;font-weight:600;font-size:13px}
.rb-pick{max-height:200px;overflow:auto;padding:4px 8px 8px;display:grid;gap:2px}
.rb-opt{display:flex;gap:8px;align-items:center;padding:4px 6px;border-radius:7px;cursor:pointer;font-size:13px}
.rb-opt:hover{background:var(--accsoft)}
.rb-opt em{color:var(--fg3);font-style:normal;font-size:11.5px;margin-left:auto;white-space:nowrap}
@media(max-width:760px){.rb-roles{grid-template-columns:1fr}.rb-stats{grid-template-columns:repeat(2,minmax(0,1fr))}}
.note{border:1px solid var(--line2);border-left:3px solid var(--info);background:var(--panel2);border-radius:9px;padding:10px 12px;color:var(--fg2);font-size:12.5px}
.note.warn{border-left-color:var(--warn)}.note.err{border-left-color:var(--err)}.note.ok{border-left-color:var(--ok)}
pre.code{margin:0;font:12.5px/1.55 var(--mono);background:var(--bg2);border:1px solid var(--line);border-radius:9px;padding:12px;overflow:auto;max-height:60vh;white-space:pre}
.qa{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:10px}
.qa button{display:flex;flex-direction:column;align-items:flex-start;gap:8px;border:1px solid var(--line);background:var(--panel2);border-radius:11px;padding:12px;cursor:pointer;text-align:left}
.qa button:hover{border-color:var(--acc)}
.qa svg{width:20px;height:20px;color:var(--acc)}
.qa b{font-size:13px}.qa small{color:var(--fg3);font-size:11.5px}
/* modal */
.ov{position:fixed;inset:0;background:rgba(3,6,10,.55);backdrop-filter:blur(3px);display:flex;align-items:center;justify-content:center;z-index:80;padding:16px;animation:fade .15s}
.modal{background:var(--panel);border:1px solid var(--line2);border-radius:14px;box-shadow:var(--shadow);width:min(560px,100%);max-height:calc(100vh - 32px);display:flex;flex-direction:column;animation:pop .16s}
.modal.wide{width:min(900px,100%)}
.modal .mh{display:flex;align-items:center;gap:10px;padding:16px 18px;border-bottom:1px solid var(--line)}
.modal .mh h3{margin:0;font-size:15.5px;flex:1}
.modal .mb{padding:18px;overflow:auto}
.modal .mf{display:flex;gap:8px;justify-content:flex-end;padding:12px 18px;border-top:1px solid var(--line);flex-wrap:wrap}
@keyframes fade{from{opacity:0}}
@keyframes pop{from{transform:translateY(8px) scale(.98);opacity:0}}
/* toasts */
.toasts{position:fixed;right:18px;top:70px;display:flex;flex-direction:column;gap:8px;z-index:95;max-width:min(420px,calc(100vw - 36px))}
.toast{background:var(--panel);border:1px solid var(--line2);border-left:3px solid var(--info);border-radius:10px;padding:10px 12px;box-shadow:var(--shadow);font-size:13px;animation:pop .18s;display:flex;gap:10px;align-items:flex-start}
.toast.ok{border-left-color:var(--ok)}.toast.err{border-left-color:var(--err)}.toast.warn{border-left-color:var(--warn)}
.toast .x{margin-left:auto;cursor:pointer;color:var(--fg3);border:0;background:none;padding:0 2px}
.toast.busy{align-items:center;border-left-color:var(--acc)}
/* job drawer */
.job{position:fixed;right:18px;bottom:18px;width:min(760px,calc(100vw - 36px));height:min(560px,calc(100vh - 100px));background:var(--panel);border:1px solid var(--line2);border-radius:14px;box-shadow:0 20px 60px rgba(0,0,0,.5);display:flex;flex-direction:column;z-index:70;animation:pop .18s}
.job.min{height:auto}
#jobBtn{position:relative}
#jobBtn .jcount{position:absolute;top:-4px;right:-4px;background:var(--acc);color:var(--accfg);border-radius:9px;font-size:10px;min-width:16px;height:16px;line-height:16px;text-align:center;padding:0 3px}
.alist .aopt{display:flex;align-items:center;gap:12px;text-align:left;padding:10px 12px;border:1px solid var(--line2);border-radius:10px;background:var(--panel2);color:var(--fg);cursor:pointer;font:inherit;width:100%}
.job.min .term,.job.min .prompt,.job.min .jf{display:none}
.job.max{right:12px;left:12px;bottom:12px;top:12px;width:auto;height:auto}
.job .jh{display:flex;align-items:center;gap:10px;padding:10px 12px 10px 16px;border-bottom:1px solid var(--line)}
.job .jh b{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.job .el{font:12px var(--mono);color:var(--fg3)}
.term{flex:1;overflow:auto;background:#06090d;color:#d6dde6;font:var(--tfs,12.5px)/1.5 var(--mono);padding:12px 14px;white-space:pre-wrap;overflow-wrap:anywhere}
html[data-theme=light] .term{background:#0b1016}
.term .ts{color:#4b5a6b;user-select:none}
.term .hr{display:block;border-top:1px dashed #263241;margin:8px 0;height:0}
.term .echo{color:#5eead4;font-weight:600}
.c-Black{color:#6b7280}.c-DarkBlue{color:#3b82f6}.c-DarkGreen{color:#16a34a}.c-DarkCyan{color:#0891b2}.c-DarkRed{color:#dc2626}.c-DarkMagenta{color:#a855f7}.c-DarkYellow{color:#ca8a04}.c-Gray{color:#c3cbd5}.c-DarkGray{color:#7b8794}.c-Blue{color:#60a5fa}.c-Green{color:#4ade80}.c-Cyan{color:#22d3ee}.c-Red{color:#f87171}.c-Magenta{color:#e879f9}.c-Yellow{color:#facc15}.c-White{color:#f8fafc}.c-err{color:#f87171}.c-warn{color:#fbbf24}
.job.ui{height:auto;max-height:min(420px,calc(100vh - 100px))}
.job.ui .term,.job.ui .prompt{display:none}
.job .jstat{display:none;padding:12px 16px;overflow:auto;max-height:300px;font-size:13px;line-height:1.55}
.job.ui .jstat{display:block}
.jprog{padding:8px 14px 9px;border-bottom:1px solid var(--line);background:var(--panel)}
.jprog .pg+.pg{margin-top:7px}
.jprog .pt{display:flex;gap:8px;align-items:baseline;font-size:12.5px;min-width:0}
.jprog .pt .trunc{flex:1;min-width:0}
.jprog .pc{font-variant-numeric:tabular-nums;color:var(--fg2)}
.jprog .pb{height:6px;border-radius:4px;background:var(--line2);overflow:hidden;margin-top:5px}
.jprog .pb i{display:block;height:100%;background:var(--acc);border-radius:4px;transition:width .3s}
.jprog .pb.ind i{width:32%;animation:jpind 1.25s ease-in-out infinite}
@keyframes jpind{0%{margin-left:-32%}100%{margin-left:100%}}
.job.min .jprog{display:none!important}
.job.min .jstat{display:none}
.ai{white-space:pre-wrap;overflow-wrap:anywhere}
.ai svg,#pfStat svg{width:14px;height:14px;vertical-align:-2px}
.ai.ok{color:var(--ok)}.ai.err{color:var(--err)}.ai.warn{color:var(--warn)}.ai.acc{color:var(--acc)}.ai.muted{color:var(--fg3)}
.ov.ask{z-index:120}
.ask .modal{width:min(620px,100%)}
.ask.again,.ask.again .modal{animation:none}
.ask .mh svg{width:18px;height:18px;color:var(--acc);flex:none}
.ask .ainfo{display:flex;flex-direction:column;gap:3px;font-size:13.5px;margin-bottom:12px;max-height:38vh;overflow:auto}
.ask .aq{font-weight:600;margin:4px 0 10px}
.ask .achk{display:flex;flex-direction:column;gap:10px;margin:6px 0 4px}
.ask .alist{display:flex;flex-direction:column;gap:6px;margin:6px 0;max-height:46vh;overflow:auto}
.ask .aopt{display:flex;align-items:center;gap:12px;text-align:left;padding:10px 12px;border:1px solid var(--line2);border-radius:10px;background:var(--panel2);color:var(--fg);cursor:pointer;font:inherit}
.ask .aopt:hover,.ask .aopt:focus{border-color:var(--acc);background:var(--accsoft);outline:none}
.ask .aopt b{min-width:26px;height:26px;border-radius:7px;display:inline-flex;align-items:center;justify-content:center;background:var(--line);color:var(--fg2);font-size:12px;flex:none}
.ask .aopt.danger span{color:var(--err)}
.ask #akIn{width:100%;margin-top:6px}
.ask .mf{justify-content:flex-start;align-items:center}
.ask.busy .modal{opacity:.7;pointer-events:none}
.prompt{display:flex;flex-direction:column;gap:8px;padding:10px 12px;border-top:1px solid var(--line);background:var(--panel2)}
.prompt .pq{font:12.5px var(--mono);color:var(--acc)}
.prompt .row input{flex:1;min-width:140px}
.jf{display:flex;align-items:center;gap:8px;padding:10px 12px;border-top:1px solid var(--line)}
#busy{position:fixed;top:0;left:0;right:0;height:3px;z-index:120;overflow:hidden;display:none;background:var(--line2)}
#busy i{position:absolute;top:0;bottom:0;width:35%;background:var(--acc);animation:bz 1.1s ease-in-out infinite}
#busyTx{position:fixed;top:10px;left:50%;transform:translateX(-50%);z-index:120;display:none;align-items:center;gap:8px;padding:6px 14px;border-radius:999px;background:var(--card);border:1px solid var(--line2);box-shadow:0 6px 20px rgba(0,0,0,.35);font-size:12.5px;color:var(--fg)}
@keyframes bz{0%{left:-35%}100%{left:100%}}
.spin{width:16px;height:16px;border-radius:50%;border:2px solid var(--line2);border-top-color:var(--acc);animation:sp .8s linear infinite;flex:none}
@keyframes sp{to{transform:rotate(360deg)}}
/* chat */
.chat{display:flex;flex-direction:column;height:calc(100vh - 200px);min-height:420px}
.msgs{flex:1;overflow:auto;padding:6px 2px 14px;display:flex;flex-direction:column;gap:12px}
.msg{max-width:min(760px,90%);border-radius:14px;padding:10px 14px;border:1px solid var(--line);background:var(--panel);white-space:pre-wrap;overflow-wrap:anywhere}
.msg.me{align-self:flex-end;background:var(--accsoft);border-color:var(--acc)}
.msg.sys{align-self:center;background:transparent;border-style:dashed;color:var(--fg3);font-size:12.5px}
.msg pre{margin:6px 0 0;font:12px/1.5 var(--mono);white-space:pre-wrap;color:var(--fg2)}
.composer{display:flex;gap:8px;border:1px solid var(--line2);background:var(--panel);border-radius:14px;padding:8px}
.composer textarea{flex:1;border:0;background:transparent;resize:none;outline:none;min-height:40px;max-height:160px;padding:8px}
/* palette */
.pal{width:min(620px,100%);align-self:flex-start;margin-top:10vh}
.pal input{border:0;border-bottom:1px solid var(--line);border-radius:14px 14px 0 0;height:52px;font-size:16px;background:transparent;padding:0 18px;width:100%;outline:none}
.pal .items{max-height:52vh;overflow:auto;padding:6px}
.pal .it{display:flex;gap:10px;align-items:center;padding:9px 12px;border-radius:9px;cursor:pointer}
.pal .it.on,.pal .it:hover{background:var(--accsoft)}
.pal .it svg{width:16px;height:16px;color:var(--fg3)}
.pal .it small{margin-left:auto;color:var(--fg3)}
/* misc */
.dual{display:grid;grid-template-columns:1fr 1fr;gap:12px}
.dual .box{border:1px solid var(--line);border-radius:10px;max-height:320px;overflow:auto;background:var(--bg2)}
.dual .box label{display:flex;gap:10px;align-items:center;padding:7px 10px;border-bottom:1px solid var(--line);cursor:pointer;font-size:13px}
.swatch{width:26px;height:26px;border-radius:50%;border:2px solid transparent;cursor:pointer;flex:none}
.swatch.on{border-color:var(--fg);box-shadow:0 0 0 2px var(--panel) inset}
.risk-safe{color:var(--ok)}.risk-confirm{color:var(--warn)}.risk-danger{color:var(--err)}
.act-list{display:flex;flex-direction:column;gap:4px;max-height:calc(100vh - 260px);overflow:auto}
.act-list button{display:flex;gap:10px;align-items:center;text-align:left;border:1px solid transparent;background:transparent;padding:8px 10px;border-radius:9px;cursor:pointer;color:var(--fg2)}
.act-list button:hover{background:var(--panel2)}
.act-list button.on{border-color:var(--acc);background:var(--accsoft);color:var(--fg)}
.act-list .nm{font:12.5px var(--mono);flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis}
.hamb{display:none}
.scrim{display:none}
@media (max-width:1180px){.g4,.g5{grid-template-columns:repeat(2,minmax(0,1fr))}.g3{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media (max-width:860px){
  .app,.app.collapsed{grid-template-columns:1fr;--side:270px}
  .side{position:fixed;left:0;top:0;bottom:0;width:270px;transform:translateX(-100%);transition:transform .2s;box-shadow:var(--shadow)}
  .app.open .side{transform:none}
  .app.open .scrim{display:block;position:fixed;inset:0;background:rgba(0,0,0,.4);z-index:25}
  .app.collapsed .brand b,.app.collapsed .brand small,.app.collapsed .nav .sec,.app.collapsed .nav a span,.app.collapsed .nav a .cnt,.app.collapsed .sidefoot span{display:revert}
  .app.collapsed .nav a{justify-content:flex-start}
  .hamb{display:grid}.colbtn{display:none}
  .content{padding:14px}
  .top{padding:10px 14px}
  .search{min-width:0;width:36px;padding:0;justify-content:center}.search span,.search .kbd{display:none}
  .g2,.g3,.g4,.g5,.form.c2,.dual{grid-template-columns:1fr}
  .job{right:8px;left:8px;bottom:8px;width:auto;height:min(70vh,560px)}
  .hide-m{display:none}
  .tbl th{top:0}
}
</style>
</head>
<body>
<div class="app" id="app">
  <aside class="side" id="side">
    <div class="brand">
      <div class="logo"><svg viewBox="0 0 24 24" fill="none" stroke-width="2.4" stroke-linecap="round"><path d="M5 7h14M5 12h9M5 17h12"/></svg></div>
      <div><b>ITToolBox</b><small id="brandSub">Web UI</small></div>
    </div>
    <nav class="nav" id="nav"></nav>
    <div class="sidefoot"><div class="dot" id="srvDot"></div><span id="srvTxt">...</span></div>
  </aside>
  <div class="scrim" data-a="closeSide"></div>
  <div class="main">
    <header class="top">
      <button class="iconbtn hamb" data-a="openSide" title="Menu" aria-label="Menu"></button>
      <button class="iconbtn colbtn" data-a="toggleSide" title="Collapse" aria-label="Collapse sidebar"></button>
      <div style="min-width:0"><h1 id="title">ITToolBox</h1></div>
      <div class="sp"></div>
      <div class="search" data-a="palette" role="button" tabindex="0"><i id="icoSearch"></i><span id="searchTxt">Search</span><span class="kbd">Ctrl K</span></div>
      <button class="iconbtn" data-a="menuRun" id="cmBtn" title="Classic menu" style="display:none"></button>
      <button class="iconbtn" data-a="jobReopen" id="jobBtn" title="Task" style="display:none"></button>
      <button class="iconbtn" data-a="cycleTheme" id="themeBtn" title="Theme" aria-label="Theme"></button>
      <button class="iconbtn" data-a="refresh" id="refBtn" title="Refresh" aria-label="Refresh"></button>
    </header>
    <main class="content" id="content"><div class="empty"><div class="spin" style="margin:0 auto 10px"></div>Loading...</div></main>
  </div>
</div>
<div class="toasts" id="toasts"></div>
<div id="busy"><i></i></div><div id="busyTx"><div class="spin"></div><span id="busyMsg"></span></div>
<div id="layer"></div>
<div id="jobLayer"></div>
<script>
'use strict';
/* ============================================================================
   ITToolBox Web UI - client. Single file, no external resources (works offline).
   Everything on screen is generated from /api/state: apps, packs, scripts, WoL,
   settings, the AI action registry (auto-generated forms) and the classic menus.
   ============================================================================ */
var UIV = '1.7.0';
var $ = function (s, r) { return (r || document).querySelector(s); };
var $$ = function (s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); };
function arr(x) { return Array.isArray(x) ? x : (x === null || x === undefined ? [] : [x]); }
function esc(s) { return String(s === null || s === undefined ? '' : s).replace(/[&<>"']/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]; }); }
function low(s) { return String(s || '').toLowerCase(); }
function norm(s) { return low(s).normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/[^a-z0-9]+/g, ' ').trim(); }
function uniq(a) { var o = [], seen = {}; a.forEach(function (x) { if (!seen[x]) { seen[x] = 1; o.push(x); } }); return o; }
function byName(a, b) { return String(a.Name || '').localeCompare(String(b.Name || ''), undefined, { sensitivity: 'base' }); }
function hashCol(s) { var h = 0; s = String(s || ''); for (var i = 0; i < s.length; i++) { h = (h * 31 + s.charCodeAt(i)) | 0; } var hues = [172, 199, 221, 262, 291, 330, 14, 38, 88, 142]; return 'hsl(' + hues[Math.abs(h) % hues.length] + ' 55% 42%)'; }
function initials(s) { var w = String(s || '?').replace(/[^A-Za-z0-9 ]/g, ' ').trim().split(/\s+/); return ((w[0] || '?').charAt(0) + (w[1] ? w[1].charAt(0) : (w[0] || '').charAt(1) || '')).toUpperCase(); }
function fmtTime(ms) { var s = Math.floor(ms / 1000); return (s >= 60 ? Math.floor(s / 60) + 'm ' : '') + (s % 60) + 's'; }
function debounce(fn, ms) { var t; return function () { var a = arguments, th = this; clearTimeout(t); t = setTimeout(function () { fn.apply(th, a); }, ms); }; }

/* ---------------------------------------------------------------- i18n --- */
var ES = {
  'Local network': 'Red local', 'Discovery': 'Descubrimiento', 'Diagnostics': 'Diagn\u00f3stico', 'Connections and security': 'Conexiones y seguridad', 'Other': 'Otras',
  'Local networks (IP and mask)': 'Redes locales (IP y m\u00e1scara)',
  'Public IP': 'IP p\u00fablica',
  'Ping sweep of a network': 'Barrido ping de una red',
  'Discover devices on the network': 'Descubrir equipos de la red',
  'Detailed network scan (nmap)': 'Escaneo detallado de la red (nmap)',
  'Scan the ports of a host': 'Escanear los puertos de un equipo',
  'ARP table': 'Tabla ARP',
  'Wi-Fi: connected AP, BSSID and signal': 'Wi-Fi: AP conectado, BSSID y se\u00f1al',
  'Network interfaces': 'Interfaces de red',
  'Check network tools (nmap, tshark...)': 'Comprobar herramientas de red (nmap, tshark...)',
  'Trace the route to a host': 'Trazar la ruta hasta un equipo',
  'Resolve a name (DNS)': 'Resolver un nombre (DNS)',
  'Full IP configuration': 'Configuraci\u00f3n IP completa',
  'Ports listening on this PC': 'Puertos en escucha de este PC',
  'Test a TCP port': 'Probar un puerto TCP',
  'Ping a host': 'Hacer ping a un equipo',
  'Path MTU to a host': 'MTU de la ruta hasta un equipo',
  'Active connections': 'Conexiones activas',
  'Routing table': 'Tabla de rutas',
  'Check the default gateway': 'Comprobar la puerta de enlace',
  'DNS servers in use': 'Servidores DNS en uso',
  'Resolve a name using a given DNS server': 'Resolver un nombre con un servidor DNS concreto',
  'Reverse DNS (IP to name)': 'DNS inverso (IP a nombre)',
  'Check a web address (HTTP)': 'Comprobar una direcci\u00f3n web (HTTP)',
  'Is there Internet?': '\u00bfHay Internet?',
  'Network adapters status': 'Estado de los adaptadores de red',
  'Adapter traffic': 'Tr\u00e1fico de los adaptadores',
  'Windows Firewall status': 'Estado del Firewall de Windows',
  'Saved Wi-Fi profiles': 'Perfiles Wi-Fi guardados',
  'Shared folders (SMB)': 'Carpetas compartidas (SMB)',
  'Wake a PC (Wake on LAN)': 'Encender un PC (Wake on LAN)',
  'Flush the DNS cache': 'Vaciar la cach\u00e9 DNS',
  'List the files of a folder': 'Listar los archivos de una carpeta',
  'Read a text file': 'Leer un archivo de texto',
  'Search text in files': 'Buscar texto en archivos',
  'Find the connected AP in my list': 'Buscar el AP conectado en mi lista',
  'Find an AP in Meraki': 'Buscar un AP en Meraki',
  'Start NetAgent': 'Iniciar NetAgent', 'Advanced options': 'Opciones avanzadas', 'Actions': 'Acciones', 'New action': 'Nueva acci\u00f3n', 'Title': 'T\u00edtulo', 'Internal name': 'Nombre interno', 'Description': 'Descripci\u00f3n', 'Command': 'Comando', 'Shell': 'Int\u00e9rprete', 'Risk': 'Riesgo', 'Timeout (s)': 'Tiempo m\u00e1ximo (s)', 'Parameters': 'Par\u00e1metros', 'Duplicate': 'Duplicar', 'Restore original': 'Restaurar original', 'Bring back deleted built-ins': 'Recuperar las integradas borradas', 'Back to actions': 'Volver a las acciones', 'Edit': 'Editar', 'Delete action': 'Borrar acci\u00f3n', 'Name of the copy': 'Nombre de la copia', 'Built-in code: duplicate it to change title, description, risk or parameters.': 'C\u00f3digo integrado: dupl\u00edcalo para cambiar t\u00edtulo, descripci\u00f3n, riesgo o par\u00e1metros.', 'Use {name} placeholders in the command: each one becomes a parameter.': 'Usa marcadores {nombre} en el comando: cada uno pasa a ser un par\u00e1metro.', 'One per line: name | type | required or optional | description': 'Una por l\u00ednea: nombre | tipo | required u optional | descripci\u00f3n', 'Create, edit, duplicate or delete actions. They are saved in the app, exported with the NetAgent settings and the AI can use them.': 'Crea, edita, duplica o borra acciones. Se guardan en la app, se exportan con los ajustes de NetAgent y la IA puede usarlas.', 'custom': 'propia', 'modified': 'modificada',
  'Presets': 'Presets', 'Save as preset': 'Guardar como preset', 'Preset name': 'Nombre del preset', 'Delete preset': 'Borrar preset', 'Pick an action or a preset on the left.': 'Elige una acci\u00f3n o un preset a la izquierda.',
  'Network tools without AI: pick an action or a preset, fill the form and run it. The AI chat is optional.': 'Herramientas de red sin IA: elige una acci\u00f3n o un preset, rellena el formulario y ejec\u00fatalo. El chat con IA es opcional.',
  'Use this folder': 'Usar esta carpeta',
  'Add selected': 'A\u00f1adir seleccionados',
  'Type a path and press Enter': 'Escribe una ruta y pulsa Enter',
  '(drives)': '(unidades)',
  'Choose a local folder': 'Elige una carpeta local',
  'Choose local files / folders': 'Elige archivos / carpetas locales',
  'Open a folder first.': 'Abre primero una carpeta.',
  'Tick at least one file or folder.': 'Marca al menos un archivo o carpeta.',
  'Run with': 'Ejecutar con',
  'Current account (this script\'s permissions)': 'Cuenta actual (permisos de este script)',
  'Saved: automatic per PC': 'Guardada: autom\u00e1tica por PC',
  'Saved': 'Guardada',
  'Another user (asked in the console)': 'Otro usuario (se pide en la consola)',
  'Credentials': 'Credenciales',
  'Add credential': 'A\u00f1adir credencial',
  'Edit credential': 'Editar credencial',
  'Saved logins to use on one or several PCs (also this one). Passwords are protected with Windows DPAPI: only you, on this PC, can use them.': 'Accesos guardados para usar en uno o varios PCs (tambi\u00e9n este). Las contrase\u00f1as se protegen con DPAPI de Windows: solo t\u00fa, en este PC, puedes usarlas.',
  'No saved credentials. Without one the script uses its own (current) permissions.': 'No hay credenciales guardadas. Sin ellas el script usa sus propios permisos (actuales).',
  'User': 'Usuario',
  'Password': 'Contrase\u00f1a',
  'empty = keep': 'vac\u00edo = mantener',
  'PCs that use it (names separated by space, * = all)': 'PCs que la usan (nombres separados por espacio, * = todos)',
  'Note': 'Nota',
  'Remote files': 'Archivos remotos',
  'Back to Remote Box': 'Volver a Remote Box',
  'Up': 'Subir',
  'New folder': 'Nueva carpeta',
  'New file': 'Nuevo archivo',
  'Downloaded.': 'Descargado.',
  'View / edit text': 'Ver / editar texto',
  'Files': 'Archivos',
  'Modified': 'Modificado',
  'Empty folder.': 'Carpeta vac\u00eda.',
  'Browse and change files on the remote PC with the permissions of the account you choose.': 'Explora y cambia archivos del PC remoto con los permisos de la cuenta que elijas.',
  'The folder and everything inside it will be deleted.': 'Se borrar\u00e1 la carpeta y todo su contenido.',
  'Local folder to save into (on this PC)': 'Carpeta local donde guardar (en este PC)',
  'this PC name': 'nombre de este PC',
  'Done.': 'Hecho.',
  'Send files': 'Enviar archivos',
  'Files / folders on this PC (one path per line)': 'Archivos / carpetas de este PC (una ruta por l\u00ednea)',
  'Destination folder on the remote PCs': 'Carpeta de destino en los PCs remotos',
  'Copies over WinRM in 1 MB chunks, with overall and per-file progress. Existing files with the same name are overwritten.': 'Copia por WinRM (m\u00e1x. 2 GB). Los archivos con el mismo nombre se sobrescriben.',
  'Remote Box': 'Remote Box',
  'Control other PCs from here (Orchestrator) or let this PC be controlled (Agent).': 'Controla otros PCs desde aqu\u00ed (Orquestador) o deja que este PC sea controlado (Agente).',
  'Orchestrator': 'Orquestador',
  'Agent': 'Agente',
  'Active': 'Activo',
  'Off': 'Apagado',
  'Locked': 'Bloqueado',
  'Controls other PCs: discover them, install apps / packs / scripts, wake, shut down and restart.': 'Controla otros PCs: descubrirlos, instalar apps / packs / scripts, encender, apagar y reiniciar.',
  'This PC can be found and controlled by an orchestrator (WinRM + hidden startup task).': 'Este PC puede ser encontrado y controlado por un orquestador (WinRM + tarea de inicio oculta).',
  'Enable Orchestrator': 'Activar Orquestador',
  'A PC is either Orchestrator or Agent: turn the other one off first.': 'Un PC es Orquestador o Agente: apaga primero el otro.',
  'Choose a role for this PC. A PC is either Orchestrator or Agent, never both.': 'Elige un rol para este PC. Un PC es Orquestador o Agente, nunca ambos.',
  'Orchestrator enabled.': 'Orquestador activado.',
  'Orchestrator off.': 'Orquestador apagado.',
  'Answering now': 'Responden ahora',
  'Wake on LAN ready': 'Listos para Wake on LAN',
  'MAC unknown': 'MAC desconocida',
  'Restart': 'Reiniciar',
  'Shut down': 'Apagar',
  'Scheduled': 'Programado',
  'Cancel scheduled': 'Cancelar programado',
  'Add to Wake on LAN': 'A\u00f1adir a Wake on LAN',
  'Add the PCs found to Wake on LAN (MAC detected automatically)?': '\u00bfA\u00f1adir los PCs encontrados a Wake on LAN (MAC detectada autom\u00e1ticamente)?',
  'magic packets sent': 'paquetes m\u00e1gicos enviados',
  'Install on PCs': 'Instalar en PCs',
  'Uninstall on PCs': 'Desinstalar en PCs',
  'Applications': 'Aplicaciones',
  'Filter...': 'Filtrar...',
  'Select at least one application, pack or script.': 'Selecciona al menos una aplicaci\u00f3n, pack o script.',
  'Needs PowerShell remoting on the targets and an admin account there. Scripts run on each PC with its own PowerShell.': 'Requiere PowerShell remoting en los destinos y una cuenta admin all\u00ed. Los scripts se ejecutan en cada PC con su propio PowerShell.',
  'Scheduled restart / shutdown': 'Reinicio / apagado programado',
  'When': 'Cu\u00e1ndo',
  'Message for the user (optional)': 'Mensaje para el usuario (opcional)',
  'Delay (optional)': 'Retraso (opcional)',
  'Force: close apps without asking': 'Forzar: cerrar apps sin preguntar',
  'PC': 'PC',
  'Search': 'Buscar', 'Loading...': 'Cargando...', 'Refresh': 'Actualizar', 'Theme': 'Tema', 'Task': 'Tarea',
  'General': 'General', 'Software': 'Software', 'Tools': 'Herramientas', 'System': 'Sistema',
  'Dashboard': 'Inicio', 'Install': 'Instalar', 'Uninstall': 'Desinstalar', 'Updates': 'Actualizaciones', 'Catalog': 'Cat\u00e1logo',
  'Scripts': 'Scripts', 'Wake on LAN': 'Wake on LAN', 'AI assistant': 'Asistente IA', 'AI Mode': 'Modo IA', 'Actions': 'Acciones',
  'Install from a script': 'Instalar desde un script', 'Uninstall with a script': 'Desinstalar con un script', 'Classic menu of this page': 'Men\u00fa cl\u00e1sico de esta p\u00e1gina',
  'Press "Check installed" to list only the apps installed on this PC.': 'Pulsa "Comprobar instaladas" para ver solo las apps instaladas en este equipo.',
  'Show the Actions page (advanced)': 'Mostrar la p\u00e1gina Acciones (avanzado)', 'Advanced': 'Avanzado', 'Language and translation (classic menu)': 'Idioma y traducci\u00f3n (men\u00fa cl\u00e1sico)',
  'Natural-language network agent on a local or LAN Ollama: ping sweep, discovery, nmap, public IPs, Wi-Fi access points, DNS, traceroute...': 'Agente de red en lenguaje natural con Ollama local o en la LAN: barrido ping, descubrimiento, nmap, IPs p\u00fablicas, puntos de acceso Wi-Fi, DNS, traceroute...',
  'Loading the module': 'Cargando el modulo',
  'Module': 'Modulo', 'Module version': 'Version del modulo', 'NetAgent module version': 'Version del modulo NetAgent', 'fixed version': 'version fija', 'latest published': 'ultima publicada', 'this ITToolBox': 'este ITToolBox', 'loaded': 'cargada', 'built-in checksum': 'checksum incorporado', 'checksum from the tag': 'checksum de la etiqueta', 'checksum published with the tag': 'checksum publicado en la etiqueta',
  'Always the latest published (default)': 'Siempre la ultima publicada (por defecto)', 'Use this version': 'Usar esta version', 'Choose version': 'Elegir version', 'No versions found on GitHub.': 'No se encontraron versiones en GitHub.', 'Reading the versions from GitHub...': 'Leyendo las versiones de GitHub...',
  'NetAgent module downloaded from the GitHub version tags. By default the latest published one is used.': 'Modulo NetAgent descargado de las etiquetas de version de GitHub. Por defecto se usa la ultima publicada.', 'The NetAgent module could not be loaded.': 'No se pudo cargar el modulo NetAgent.', 'Retry': 'Reintentar',
  'Loading the NetAgent module (downloaded from GitHub the first time, SHA-256 checked)...': 'Cargando el modulo NetAgent (se descarga de GitHub la primera vez y se comprueba su SHA-256)...',
  'Open NetAgent': 'Abrir NetAgent', 'Self-test': 'Autotest', 'Offline checks, no Ollama needed.': 'Comprobaciones sin conexi\u00f3n; no necesita Ollama.',
  'NetAgent runs in the task panel: type your requests there; /salir closes it.': 'NetAgent se ejecuta en el panel de tareas: escribe all\u00ed tus peticiones; /salir lo cierra.', 'Classic console': 'Consola cl\u00e1sica',
  'Data and sync': 'Datos y sync', 'Services': 'Servicios', 'Settings': 'Ajustes',
  'PCs, default logins and login definitions (no passwords)': 'PCs, logins por defecto y definiciones de login (sin contrase\u00f1as)', 'Remote Box': 'Remote Box',
  'Runs': 'Se ejecuta', 'Runs as': 'Cuenta', 'While I am logged on (as me)': 'Mientras tenga la sesi\u00f3n iniciada (como yo)', 'Even with nobody logged on (SYSTEM account)': 'Incluso sin nadie con sesi\u00f3n (cuenta SYSTEM)', 'SYSTEM (no session needed)': 'SYSTEM (sin sesi\u00f3n)',
  'Offline': 'Sin conexi\u00f3n', 'No answer to ping or to the WinRM / file sharing ports. It is checked again in the background.': 'No responde a ping ni a los puertos WinRM / archivos. Se vuelve a comprobar en segundo plano.', 'Default credential for this PC': 'Credencial predeterminada de este PC', '(none: current account or the credential assigned in the list)': '(ninguna: cuenta actual o la credencial asignada en la lista)', 'Credential': 'Credencial', 'It is used when you leave "Run with" on its default. You can still choose another one each time.': 'Se usa cuando dejas "Ejecutar con" por defecto. Siempre puedes elegir otra.', "Each PC's default (else saved for it, else current account)": 'La predeterminada de cada PC (si no, la guardada para \u00e9l, si no, la cuenta actual)',
 
  'Connected': 'Conectado', 'Working...': 'Trabajando...', 'Disconnected': 'Desconectado',
  'Apps': 'Apps', 'Categories': 'Categor\u00edas', 'Packs': 'Packs', 'Devices': 'Dispositivos', 'apps': 'apps',
  'System information': 'Informaci\u00f3n del sistema', 'Platform': 'Plataforma', 'PowerShell': 'PowerShell', 'Administrator': 'Administrador',
  'Package manager': 'Gestor de paquetes', 'Persistence': 'Persistencia', 'Script file': 'Archivo del script', 'yes': 's\u00ed', 'no': 'no',
  'available': 'disponible', 'not available': 'no disponible', 'in the script file': 'en el propio script', 'memory only (console mode)': 'solo en memoria (modo consola)',
  'Quick actions': 'Acciones r\u00e1pidas', 'Install apps': 'Instalar apps', 'Update all': 'Actualizar todo', 'Sync now': 'Sincronizar ahora', 'Wake devices': 'Encender equipos',
  'Open console': 'Abrir consola', 'quit': 'salir', 'Cancelling...': 'Cancelando...', 'natural language': 'lenguaje natural', 'Run a script': 'Ejecutar un script', 'from the catalog': 'del cat\u00e1logo', 'pending upgrades': 'actualizaciones pendientes',
  'default source': 'origen por defecto', 'Wake on LAN': 'Wake on LAN', 'classic menus': 'men\u00fas cl\u00e1sicos', 'library': 'biblioteca',
  'HTTP server': 'Servidor HTTP', 'Running': 'En marcha', 'Stopped': 'Parado', 'AI': 'IA', 'Provider': 'Proveedor', 'Model': 'Modelo', 'not configured': 'sin configurar',
  'Catalog sync': 'Sincronizaci\u00f3n del cat\u00e1logo', 'Default source': 'Origen por defecto', 'Last sync': '\u00daltima sincronizaci\u00f3n', 'never': 'nunca',
  'Recent tasks': 'Tareas recientes', 'No tasks yet in this session.': 'A\u00fan no hay tareas en esta sesi\u00f3n.',
  'Search apps...': 'Buscar apps...', 'All': 'Todas', 'All types': 'Todos los tipos', 'Check installed': 'Comprobar instaladas',
  'Select visible': 'Seleccionar visibles', 'Clear': 'Limpiar', 'selected': 'seleccionadas', 'Add to pack': 'A\u00f1adir a pack', 'Installed': 'Instalada', 'Not installed': 'No instalada',
  'Status': 'Estado', 'any': 'cualquiera', 'installed': 'instaladas', 'not installed': 'no instaladas',
  'The catalog is empty': 'El cat\u00e1logo est\u00e1 vac\u00edo', 'Add apps in Catalog or sync a catalog from Data and sync.': 'A\u00f1ade apps en Cat\u00e1logo o sincroniza un cat\u00e1logo desde Datos y sync.',
  'No apps match the filters.': 'Ninguna app coincide con los filtros.', 'Install selected': 'Instalar seleccionadas', 'Uninstall selected': 'Desinstalar seleccionadas',
  'Install the whole category': 'Instalar la categor\u00eda entera', 'Install pack': 'Instalar pack', 'Uninstall pack': 'Desinstalar pack', 'View': 'Ver', 'No packs yet.': 'Todav\u00eda no hay packs.',
  'Confirm install': 'Confirmar instalaci\u00f3n', 'Confirm uninstall': 'Confirmar desinstalaci\u00f3n', 'These apps will be installed:': 'Se instalar\u00e1n estas apps:',
  'These apps will be uninstalled:': 'Se desinstalar\u00e1n estas apps:', 'Cancel': 'Cancelar', 'Continue': 'Continuar', 'OK': 'Aceptar', 'Close': 'Cerrar', 'Save': 'Guardar', 'Delete': 'Eliminar',
  'Edit': 'Editar', 'Add': 'A\u00f1adir', 'Create': 'Crear', 'Rename': 'Renombrar', 'Move': 'Mover', 'Run': 'Ejecutar', 'Start': 'Iniciar', 'Stop': 'Detener', 'Kill': 'Matar', 'Back': 'Volver',
  'Find pending updates': 'Buscar actualizaciones pendientes', 'Force-install selected': 'Forzar las seleccionadas', 'Second pass without admin': 'Segunda pasada sin admin',
  'Pending updates': 'Actualizaciones pendientes', 'Press "Find pending updates" to read the list from the package manager.': 'Pulsa "Buscar actualizaciones pendientes" para leer la lista del gestor de paquetes.',
  'Nothing pending.': 'Nada pendiente.', 'Name': 'Nombre', 'A task is already running': 'Ya hay una tarea en marcha', 'This action uses the same thing as that task (e.g. two installs or updates), so it cannot run at the same time. It was not started and nothing was sent to the running task.': 'Esta acci\u00f3n usa lo mismo que esa tarea (p. ej. dos instalaciones o actualizaciones), as\u00ed que no pueden ir a la vez. No se ha iniciado y no se ha enviado nada a la tarea en marcha.', 'Tasks': 'Tareas', 'Only one task can run at a time. The action you chose was not started and nothing was sent to the running task.': 'Solo puede ejecutarse una tarea a la vez. La acci\u00f3n elegida no se ha iniciado y no se ha enviado nada a la tarea en marcha.', 'Show the task': 'Ver la tarea', 'Stop it and continue': 'Detenerla y continuar', 'Stopping': 'Deteniendo', 'The task did not stop. Try again or use Cancel task.': 'La tarea no se detuvo. Int\u00e9ntalo de nuevo o usa Cancelar tarea.', 'App settings': 'Ajustes de la app', 'Web UI look, AI providers, NetAgent, sync, HTTP server, categories': 'Aspecto de la interfaz, proveedores IA, NetAgent, sync, servidor HTTP, categor\u00edas', 'Include the AI API keys in clear text (keep the file private)': 'Incluir las claves API de IA en texto claro (guarda el archivo en privado)', 'AI providers and models': 'Proveedores y modelos de IA', 'Active provider': 'Proveedor activo', 'Model': 'Modelo', 'not selected': 'sin elegir', 'No provider configured.': 'No hay ning\u00fan proveedor configurado.', 'Ollama, LM Studio or any OpenAI-compatible server, local or on the LAN.': 'Ollama, LM Studio o cualquier servidor compatible con OpenAI, local o en la LAN.', 'Manage providers': 'Gestionar proveedores', 'Type': 'Tipo', 'active': 'activo', 'Activate': 'Activar', 'Edit': 'Editar', 'Add provider': 'A\u00f1adir proveedor', 'Remove provider': 'Quitar proveedor', 'Edit provider': 'Editar proveedor', 'Ollama on the LAN': 'Ollama en la LAN', 'automatic': 'autom\u00e1tico', 'API key (optional)': 'Clave API (opcional)', 'saved - leave empty to keep it': 'guardada - d\u00e9jalo vac\u00edo para conservarla', '(load the list)': '(carga la lista)', 'Load models': 'Cargar modelos', 'Use as the active provider': 'Usar como proveedor activo', 'Connecting...': 'Conectando...', 'No connection': 'Sin conexi\u00f3n', 'Connected, but the server has no models (e.g. ollama pull gemma3).': 'Conectado, pero el servidor no tiene modelos (p. ej. ollama pull gemma3).', 'Connected': 'Conectado', 'models': 'modelos', 'Invalid URL: it must start with http:// or https://': 'URL no v\u00e1lida: debe empezar por http:// o https://', 'NetAgent model': 'Modelo de NetAgent', 'NetAgent needs an Ollama server (Ollama API). If its URL does not answer it uses the active AI provider.': 'NetAgent necesita un servidor Ollama (API de Ollama). Si su URL no responde usa el proveedor de IA activo.', 'Use the server of': 'Usar el servidor de', 'This server does not answer the Ollama API': 'Este servidor no responde a la API de Ollama', 'Choose a provider and a model first.': 'Elige primero un proveedor y un modelo.', 'Number or option': 'N\u00famero u opci\u00f3n', 'Type your answer': 'Escribe tu respuesta', 'Confirm': 'Confirmar', 'Yes': 'S\u00ed', 'No': 'No', 'Skip / back': 'Omitir / volver', 'Show the console output of tasks (classic view)': 'Mostrar la salida de consola de las tareas (vista cl\u00e1sica)', 'New category': 'Nueva categor\u00eda', 'The category is empty.': 'La categor\u00eda est\u00e1 vac\u00eda.', 'Always ask (UI / Verbose / AI)': 'Preguntar siempre (UI / Verbose / IA)', 'UI Mode (web interface)': 'Modo UI (interfaz web)', 'Verbose Mode (console menus)': 'Modo Verbose (men\u00fas de consola)', 'ID': 'ID', 'Category': 'Categor\u00eda', 'Type': 'Tipo', 'Parameters': 'Par\u00e1metros', 'Prerequisite': 'Prerrequisito', 'none': 'ninguno',
  'Add app': 'A\u00f1adir app', 'Search winget': 'Buscar en winget', 'Manual (URL / script)': 'Manual (URL / script)', 'Edit app': 'Editar app', 'New app': 'Nueva app',
  'Move to category': 'Mover a categor\u00eda', 'Delete selected': 'Eliminar seleccionadas', 'ID / URL': 'ID / URL', 'Installer template': 'Plantilla del instalador', 'Verify ID': 'Verificar ID',
  'Prerequisite type': 'Tipo de prerrequisito', 'Prerequisite ID / URL': 'ID / URL del prerrequisito', 'Prerequisite parameters': 'Par\u00e1metros del prerrequisito', 'What the app does or what it is for': 'Qu\u00e9 hace la app o para qu\u00e9 sirve', 'Prerequisite SHA-256': 'SHA-256 del prerrequisito', 'optional - Download prerequisite only': 'opcional - solo prerrequisito Download', 'Installer SHA-256': 'SHA-256 del instalador', 'optional - the installer only runs if it matches': 'opcional - el instalador solo se ejecuta si coincide', 'Compute': 'Calcular', 'Uninstall match': 'Coincidencia para desinstalar', 'exact name in Apps and Features (* ? allowed) or MSI {ProductCode}': 'nombre exacto en Aplicaciones (* ? permitidos) o {ProductCode} MSI', 'On other PCs': 'En otros PCs', 'Inventory report': 'Informe de inventario', 'History': 'Historial', 'Inventory': 'Inventario', 'Filter (app, action, result, PC, date)': 'Filtrar (app, accion, resultado, PC, fecha)', 'Export CSV': 'Exportar CSV', 'Date': 'Fecha', 'Action': 'Acci\u00f3n', 'Result': 'Resultado', 'Source': 'Origen', 'Detail': 'Detalle', 'No entries yet.': 'A\u00fan no hay entradas.', 'Installs, uninstalls and updates are recorded here.': 'Aqu\u00ed se registran instalaciones, desinstalaciones y actualizaciones.', 'Exported': 'Exportado', 'Delete the whole history?': '\u00bfBorrar todo el historial?', 'Run inventory': 'Hacer inventario', 'Open HTML': 'Abrir HTML', 'Open CSV': 'Abrir CSV', 'Installed and available version of every catalog app.': 'Versi\u00f3n instalada y disponible de cada app del cat\u00e1logo.', 'The report is saved as CSV and HTML in the reports folder.': 'El informe se guarda en CSV y HTML en la carpeta reports.', 'with updates': 'con actualizaciones', 'Installed': 'Instalada', 'Version': 'Versi\u00f3n', 'update available': 'actualizaci\u00f3n disponible', 'Scheduled tasks': 'Tareas programadas', 'Windows Task Scheduler: runs ITToolBox hidden with -RunTask, elevated: as you (while logged on) or as SYSTEM (even with nobody logged on).': 'Programador de tareas de Windows: ejecuta ITToolBox oculto con -RunTask, elevado, como t\u00fa (con sesi\u00f3n) o como SYSTEM (incluso sin sesi\u00f3n).', 'Next run': 'Pr\u00f3xima', 'Last run': '\u00daltima', 'Run now': 'Ejecutar ahora', 'No ITToolBox tasks yet.': 'A\u00fan no hay tareas de ITToolBox.', 'New task': 'Nueva tarea', 'Task': 'Tarea', 'Frequency': 'Frecuencia', 'Daily': 'Diaria', 'Weekly': 'Semanal', 'Day (weekly)': 'D\u00eda (semanal)', 'Time': 'Hora', 'Monday': 'Lunes', 'Tuesday': 'Martes', 'Wednesday': 'Mi\u00e9rcoles', 'Thursday': 'Jueves', 'Friday': 'Viernes', 'Saturday': 'S\u00e1bado', 'Sunday': 'Domingo', 'Started in the background.': 'Iniciada en segundo plano.', 'Install on other PCs (WinRM):': 'Instalar en otros PCs (WinRM):', 'Uninstall on other PCs (WinRM):': 'Desinstalar en otros PCs (WinRM):', 'Computers': 'Equipos', 'Use other credentials (asked in the next step)': 'Usar otras credenciales (se piden en el siguiente paso)', 'Needs PowerShell remoting on the targets, an admin account there and winget for Winget / Store apps. Downloads run on each PC with the SHA-256 check.': 'Requiere PowerShell remoting en los destinos, una cuenta de administrador all\u00ed y winget para apps Winget / Store. Las descargas se ejecutan en cada PC con la comprobaci\u00f3n SHA-256.', 'Install on other PCs': 'Instalar en otros PCs', 'Uninstall on other PCs': 'Desinstalar en otros PCs', 'Update all apps (winget upgrade --all)': 'Actualizar todas las apps (winget upgrade --all)', 'Catalog sync from the default source (safe changes only, https)': 'Sincronizar el cat\u00e1logo desde el origen por defecto (solo cambios seguros, https)', 'Inventory report (CSV + HTML)': 'Informe de inventario (CSV + HTML)', 'latest release': '\u00faltima versi\u00f3n publicada', 'Check it against the vendor published hash if there is one.': 'Comprueba que coincide con el hash publicado por el fabricante, si lo hay.',
  'Always ask (UI / Verbose / AI / Agent)': 'Preguntar siempre (UI / Verbose / IA / Agente)', 'Agent Mode (receive orders)': 'Modo Agente (recibir \u00f3rdenes)',
   'Find the PCs that run ITToolBox and send them orders (WinRM).': 'Encuentra los PCs que ejecutan ITToolBox y env\u00eda-les \u00f3rdenes (WinRM).', 'Add PC': 'A\u00f1adir PC', 'Discover': 'Descubrir', 'answers': 'responde', 'manual': 'manual', 'not seen': 'no visto',
  'WinRM off': 'WinRM apagado', 'Check every': 'Comprobar cada', 'Browse remote...': 'Examinar remoto...', 'Browse PC': 'Examinar PC', 'Choose a remote folder': 'Elegir una carpeta remota', 'Choose remote files / folders': 'Elegir archivos / carpetas remotos', 'New folder name': 'Nombre de la carpeta nueva', 'Create folder': 'Crear carpeta', 'Refreshes every': 'Se actualiza cada', 'Get files': 'Obtener archivos', 'Get': 'Obtener', 'Files / folders on the remote PCs (one path per line)': 'Archivos / carpetas en los PCs remotos (una ruta por l\u00ednea)', 'Copies over WinRM in 1 MB chunks, with overall and per-file progress. With several PCs, each one goes into its own sub folder. Existing files with the same name are overwritten.': 'Copia por WinRM en bloques de 1 MB, con progreso general y por archivo. Con varios PCs, cada uno va a su propia subcarpeta. Los archivos con el mismo nombre se sobrescriben.', 'How often the PCs are checked for the agent': 'Cada cu\u00e1nto se comprueba si los PCs tienen el agente', 'WoL only - no agent': 'Solo WoL - sin agente', 'No agent answered: only usable for Wake on LAN. It is checked again in the background.': 'Ning\u00fan agente respondi\u00f3: solo sirve para Wake on LAN. Se vuelve a comprobar en segundo plano.', 'Check apps': 'Comprobar apps', 'Check installed apps': 'Comprobar apps instaladas', 'Check': 'Comprobar', 'Apps to check (optional: IDs separated by spaces; empty = the whole catalog)': 'Apps a comprobar (opcional: IDs separados por espacios; vac\u00edo = todo el cat\u00e1logo)', 'Last seen': '\u00daltima vez', 'Install apps': 'Instalar apps', 'Uninstall apps': 'Desinstalar apps', 'Update all apps': 'Actualizar todas las apps', 'Wake on LAN: turn on the chosen PCs (needs Orchestrator)': 'Wake on LAN: encender los PCs elegidos (requiere Orquestador)', 'PCs to wake (empty = all known PCs)': 'PCs a encender (vac\u00edo = todos los conocidos)', 'Manual: type user and password now': 'Manual: escribir usuario y contrase\u00f1a ahora', 'Use': 'Usar', 'Used only for this action; it is not saved.': 'Solo se usa en esta acci\u00f3n; no se guarda.', 'Update ITToolBox': 'Actualizar ITToolBox', 'Older than this orchestrator. Select it and use Update ITToolBox.': 'M\u00e1s antigua que este orquestador. Selecci\u00f3nala y usa Actualizar ITToolBox.', 'Sends a clean copy of this version (no catalog, keys or settings) to the agent PCs. Each agent checks it, keeps a backup and goes back by itself if it does not start.': 'Env\u00eda una copia limpia de esta versi\u00f3n (sin cat\u00e1logo, claves ni ajustes) a los PCs agente. Cada agente la verifica, guarda copia de seguridad y vuelve atr\u00e1s solo si no arranca.', 'Reinstall even if the version is the same or newer': 'Reinstalar aunque la versi\u00f3n sea la misma o m\u00e1s nueva', 'Test connection': 'Probar conexi\u00f3n', 'Remove from list': 'Quitar de la lista',
  'No PCs yet': 'A\u00fan no hay PCs', 'Run Discover (the PCs need agent mode ON) or add PCs by name / IP.': 'Pulsa Descubrir (los PCs necesitan el modo agente activado) o a\u00f1ade PCs por nombre / IP.', 'This PC: agent mode': 'Este PC: modo agente',
  'Prepare this PC so another ITToolBox can find it and send it orders. Needs Administrator.': 'Prepara este PC para que otro ITToolBox lo encuentre y le env\u00ede \u00f3rdenes. Requiere Administrador.', 'Startup task': 'Tarea de inicio', 'Firewall (discovery)': 'Firewall (descubrimiento)',
  'Answers discovery': 'Responde al descubrimiento', 'Allowed from': 'Permitido desde', 'Group': 'Grupo', 'Script copy': 'Copia del script', 'Prepare this PC': 'Preparar este PC', 'Turn off': 'Apagar', 'How it works': 'C\u00f3mo funciona',
  'Other subnets / IPs (optional)': 'Otras subredes / IPs (opcional)', 'Group (optional)': 'Grupo (opcional)', 'Broadcasts do not cross routers: type the other subnets. The PCs must have agent mode ON.': 'Los broadcast no cruzan routers: escribe las otras subredes. Los PCs deben tener el modo agente activado.',
  'Searching...': 'Buscando...', 'Loading Remote Box...': 'Cargando Remote Box...', 'Searching for PCs on the network...': 'Buscando PCs en la red...', 'Reading': 'Leyendo', 'Changing role...': 'Cambiando rol...', 'PC(s) found': 'PC(s) encontrados', 'Known PCs': 'PCs conocidos', 'Tip: the Remote PCs page finds the PCs that run ITToolBox and fills this list.': 'Consejo: la p\u00e1gina PCs remotos encuentra los PCs con ITToolBox y rellena esta lista.',
  'Select the apps, then use "On other PCs"': 'Elige las apps y usa "En otros PCs"', 'Update': 'Actualizar', 'Prepare': 'Preparar', 'Who may connect': 'Qui\u00e9n puede conectar', 'This PC is NOT in a domain and is managed with a local administrator account': 'Este PC NO est\u00e1 en un dominio y se gestiona con una cuenta de administrador local',
  'Enables WinRM, limits the firewall to the scope above, keeps a copy of the script and registers a hidden startup task (SYSTEM).': 'Activa WinRM, limita el firewall al \u00e1mbito indicado, guarda una copia del script y registra una tarea de inicio oculta (SYSTEM).',
  'Removes the startup task, the discovery firewall rule and the agent folder.': 'Elimina la tarea de inicio, la regla de firewall de descubrimiento y la carpeta del agente.', 'Also turn WinRM off': 'Apagar tambi\u00e9n WinRM',
  'Results': 'Resultados', 'Type a search term': 'Escribe un t\u00e9rmino de b\u00fasqueda', 'Pick': 'Elegir', 'Source': 'Origen',
  'New name': 'Nuevo nombre', 'Delete category': 'Eliminar categor\u00eda', 'Move its apps to': 'Mover sus apps a', 'Delete its apps too': 'Eliminar tambi\u00e9n sus apps',
  'New pack': 'Nuevo pack', 'Pack name': 'Nombre del pack', 'Edit apps': 'Editar apps', 'Export': 'Exportar', 'Import': 'Importar', 'In the pack': 'En el pack', 'Catalog apps': 'Apps del cat\u00e1logo',
  'Add script': 'A\u00f1adir script', 'Run code once': 'Ejecutar c\u00f3digo una vez', 'Engine': 'Motor', 'Embedded': 'Embebido', 'Link (https)': 'Enlace (https)', 'Description': 'Descripci\u00f3n',
  'Code': 'C\u00f3digo', 'Load .ps1 file': 'Cargar archivo .ps1', 'lines': 'l\u00edneas', 'Run selected': 'Ejecutar seleccionados', 'Engine for this run': 'Motor para esta ejecuci\u00f3n',
  "Each script's own engine": 'El motor de cada script', 'The library is empty': 'La biblioteca est\u00e1 vac\u00eda', 'Add your PowerShell scripts to run them from here.': 'A\u00f1ade tus scripts PowerShell para ejecutarlos desde aqu\u00ed.',
  'Arguments': 'Argumentos', 'Edit script': 'Editar script', 'New script': 'Nuevo script', 'Any (current host)': 'Cualquiera (host actual)',
  'Refresh status': 'Actualizar estado', 'Auto refresh': 'Auto refresco', 'Add device': 'A\u00f1adir dispositivo', 'Scan network': 'Escanear red', 'Wake by MAC': 'Encender por MAC',
  'Wake': 'Encender', 'Wake selected': 'Encender seleccionados', 'online': 'en l\u00ednea', 'offline': 'apagado', 'unknown': 'desconocido', 'Broadcast': 'Broadcast', 'Port': 'Puerto', 'IP': 'IP',
  'No devices yet': 'A\u00fan no hay dispositivos', 'Add devices by MAC or scan the network.': 'A\u00f1ade dispositivos por MAC o escanea la red.', 'Device packs': 'Packs de dispositivos',
  'Edit device': 'Editar dispositivo', 'New device': 'Nuevo dispositivo', 'automatic': 'autom\u00e1tico', 'Wake pack': 'Encender pack', 'Save selected': 'Guardar seleccionados', 'Found': 'Encontrados',
  'Sync': 'Sincronizar', 'Export / Import': 'Exportar / Importar', 'Startup sync': 'Sync al inicio', 'Certificates': 'Certificados',
  'Sync from the default source': 'Sincronizar desde el origen por defecto', 'Sync from another source': 'Sincronizar desde otro origen', 'URL or file path': 'URL o ruta de archivo',
  'Change default': 'Cambiar por defecto', 'Reset default': 'Restablecer por defecto', 'Recent sources': 'Or\u00edgenes recientes', 'Export data': 'Exportar datos', 'Import data': 'Importar datos',
  'Sections': 'Secciones', 'Download JSON': 'Descargar JSON', 'Choose a JSON file': 'Elige un archivo JSON', 'Enabled': 'Activado', 'Mode': 'Modo', 'Ask': 'Preguntar', 'Auto': 'Autom\u00e1tico',
  'Source mode': 'Modo de origen', 'One shared file': 'Un archivo com\u00fan', 'One file per section': 'Un archivo por secci\u00f3n', 'Shared source': 'Origen com\u00fan',
  'Apps source': 'Origen de apps', 'Scripts source': 'Origen de scripts', 'WoL source': 'Origen de WoL', 'Auto-start local server when a source is this PC': 'Arrancar el servidor local si un origen es este PC',
  'Folder to share': 'Carpeta a compartir', 'Extra names treated as this PC': 'Nombres extra tratados como este PC', 'Run now': 'Ejecutar ahora', 'No pinned certificates.': 'No hay certificados fijados.',
  'Remove': 'Quitar', 'Folder': 'Carpeta', 'Allow other PCs (LAN)': 'Permitir otros PCs (LAN)', 'Browse...': 'Examinar...', 'Auto-start with ITToolBox': 'Arrancar con ITToolBox',
  'Keep running on exit': 'Seguir activo al salir', 'Served files': 'Archivos servidos', 'Set as default': 'Poner por defecto', 'Open folder': 'Abrir carpeta', 'Native server (no Python needed)': 'Servidor nativo (sin Python)',
  'Web UI': 'Interfaz web', 'Address': 'Direcci\u00f3n', 'Network addresses': 'Direcciones de red', 'Open the browser automatically': 'Abrir el navegador autom\u00e1ticamente',
  'Write a message...': 'Escribe un mensaje...', 'Send': 'Enviar', 'New conversation': 'Nueva conversaci\u00f3n', 'Configure providers': 'Configurar proveedores', 'AI console': 'Consola IA',
  'Ask in natural language: install, packs, sync, Wake on LAN, scripts...': 'Pide en lenguaje natural: instalar, packs, sync, Wake on LAN, scripts...',
  'Generated automatically from the action registry': 'Generado autom\u00e1ticamente desde el registro de acciones', 'Preview plan': 'Ver plan', 'Risk': 'Riesgo',
  'safe': 'seguro', 'confirm': 'confirmar', 'danger': 'peligro', 'Required': 'Obligatorio', 'Pick an action on the left.': 'Elige una acci\u00f3n a la izquierda.', 'Filter actions...': 'Filtrar acciones...',
  'One value per line': 'Un valor por l\u00ednea', 'Plan': 'Plan', 'Missing information': 'Falta informaci\u00f3n', 'This action needs your confirmation.': 'Esta acci\u00f3n necesita tu confirmaci\u00f3n.',
  'Type YES to confirm': 'Escribe YES para confirmar', 'The classic menus run here exactly as in the console: every question appears in the task panel.': 'Los men\u00fas cl\u00e1sicos se ejecutan aqu\u00ed igual que en la consola: cada pregunta aparece en el panel de tareas.',
  'Appearance': 'Apariencia', 'System': 'Sistema', 'Light': 'Claro', 'Dark': 'Oscuro', 'Accent color': 'Color de acento', 'Density': 'Densidad', 'Comfortable': 'C\u00f3moda', 'Compact': 'Compacta',
  'Text size': 'Tama\u00f1o del texto', 'Collapsed sidebar': 'Barra lateral contra\u00edda', 'Behavior': 'Comportamiento', 'Start page': 'P\u00e1gina de inicio', 'Ask before installing': 'Preguntar antes de instalar',
  'Close finished tasks automatically': 'Cerrar las tareas terminadas autom\u00e1ticamente', 'Wake on LAN refresh': 'Refresco de Wake on LAN', 'off': 'desactivado', 'Terminal': 'Terminal',
  'Keep history when the screen is cleared': 'Conservar el historial al limpiar la pantalla', 'Show timestamps': 'Mostrar hora', 'Language': 'Idioma', 'Interface language': 'Idioma de la interfaz',
  'Program language': 'Idioma del programa', 'Program start': 'Inicio del programa', 'Always ask': 'Preguntar siempre', 'Open the AI directly': 'Abrir la IA directamente', 'Classic menu': 'Men\u00fa cl\u00e1sico',
  'Open the Web UI': 'Abrir la interfaz web', 'Web UI server': 'Servidor de la interfaz web', 'Default port': 'Puerto por defecto', 'Applies the next time the Web UI starts.': 'Se aplica la pr\u00f3xima vez que arranque la interfaz web.',
  'About': 'Acerca de', 'Stop the Web UI': 'Detener la interfaz web', 'Reset interface settings': 'Restablecer ajustes de la interfaz', 'Automatic': 'Autom\u00e1tico',
  'A task is already running.': 'Ya hay una tarea en marcha.', 'Running': 'En marcha', 'Done': 'Terminado', 'Failed': 'Fallido', 'Cancelled': 'Cancelado', 'Cancel task': 'Cancelar tarea',
  'Answer': 'Responder', 'Type your answer and press Enter': 'Escribe tu respuesta y pulsa Intro', 'Minimize': 'Minimizar', 'Maximize': 'Maximizar', 'Waiting for your answer': 'Esperando tu respuesta',
  'Saved.': 'Guardado.', 'Error': 'Error', 'Session expired': 'Sesi\u00f3n caducada', 'Open the link shown in the ITToolBox console again.': 'Abre de nuevo el enlace que muestra la consola de ITToolBox.',
  'The Web UI was stopped. You can close this tab.': 'La interfaz web se ha detenido. Puedes cerrar esta pesta\u00f1a.', 'Connection lost. Retrying...': 'Conexi\u00f3n perdida. Reintentando...',
  'Go to': 'Ir a', 'Command': 'Comando', 'Action': 'Acci\u00f3n', 'App': 'App', 'Nothing found.': 'Nada encontrado.', 'Type to search pages, commands, apps and actions': 'Escribe para buscar p\u00e1ginas, comandos, apps y acciones',
  'Copied.': 'Copiado.', 'Copy': 'Copiar', 'Open': 'Abrir', 'Details': 'Detalles', 'Result': 'Resultado', 'Value': 'Valor', 'Network': 'Red', 'Users': 'Usuarios',
  'Install applications': 'Instalar aplicaciones', 'Uninstall applications': 'Desinstalar aplicaciones', 'Update apps': 'Actualizar apps', 
  'PowerShell scripts': 'Scripts PowerShell', 'Remote catalog sync': 'Sincronizaci\u00f3n de cat\u00e1logo remoto',
  'Export / import data': 'Exportar / importar datos', 'Background services': 'Servicios en segundo plano', 'HTTP file server': 'Servidor de archivos HTTP', 'ITToolBox settings': 'Ajustes de ITToolBox',
  'Language and translation': 'Idioma y traducci\u00f3n', 'AI assistant menu': 'Men\u00fa del asistente IA', 'Startup sync settings': 'Ajustes del sync al inicio', 'Trusted certificates': 'Certificados de confianza',
  'AI providers and models': 'Proveedores y modelos de IA', 'Update everything (classic)': 'Actualizar todo (cl\u00e1sico)', 'AI chat (console)': 'Chat IA (consola)', 'Wake on LAN (classic)': 'Wake on LAN (cl\u00e1sico)',
  'Category management': 'Gesti\u00f3n de categor\u00edas', 'Pack management': 'Gesti\u00f3n de packs', 'Edit apps (classic)': 'Editar apps (cl\u00e1sico)', 
  'Cancel requested.': 'Cancelaci\u00f3n solicitada.', 'Checking...': 'Comprobando...', 'Task finished.': 'Tarea terminada.', 'Task failed.': 'La tarea ha fallado.',
  'Added to the pack.': 'A\u00f1adidas al pack.', 'Choose a pack': 'Elige un pack', 'Choose a category': 'Elige una categor\u00eda', 'or type a new one': 'o escribe una nueva', 'Deleted.': 'Eliminado.',
  'Delete these items?': '\u00bfEliminar estos elementos?', 'This cannot be undone.': 'No se puede deshacer.', 'Copy link': 'Copiar enlace', 'Select a folder first.': 'Elige primero una carpeta.',
  'Start the server first.': 'Arranca primero el servidor.', 'Upload': 'Subir', 'Download': 'Descargar', 'Size': 'Tama\u00f1o', 'Kinds': 'Tipos', 'not an ITToolBox file': 'no es un archivo de ITToolBox',
  'Import from this file': 'Importar desde este archivo', 'Hidden background process, keeps running while ITToolBox works.': 'Proceso oculto en segundo plano; sigue activo mientras usas ITToolBox.',
  'Anyone on the network can read this folder while it runs.': 'Cualquiera en la red puede leer esta carpeta mientras est\u00e9 en marcha.', 'Pending answer in the task panel.': 'Respuesta pendiente en el panel de tareas.',
  'Scan results': 'Resultados del escaneo', 'No devices found (they must be on).': 'No se encontraron dispositivos (deben estar encendidos).', 'already saved': 'ya guardado',
  'Members': 'Miembros', 'New device pack': 'Nuevo pack de dispositivos', 'Edit device pack': 'Editar pack de dispositivos', 'Exported': 'Exportado', 'Imported file': 'Archivo importado',
  'groups': 'grupos', 'actions': 'acciones', 'Plan preview': 'Vista previa del plan', 'No plan needed: safe action.': 'Sin plan: acci\u00f3n segura.', 'Restart the Web UI to apply.': 'Reinicia la interfaz web para aplicarlo.',
  'Changes are saved in the script itself.': 'Los cambios se guardan en el propio script.', 'Code changes are reviewed in the task panel before they are kept (YES).': 'Los cambios de c\u00f3digo se revisan en el panel de tareas antes de guardarlos (YES).',
  'Remote scripts are previewed in the task panel and need YES before they are saved.': 'Los scripts remotos se previsualizan en el panel de tareas y necesitan YES antes de guardarse.',
  'Only https links.': 'Solo enlaces https.', 'per section': 'por secci\u00f3n', 'shared': 'com\u00fan', 'Shortcuts': 'Atajos', 'Program': 'Programa', 'Interface': 'Interfaz', 'Server': 'Servidor',
  'Select all': 'Seleccionar todo', 'Select none': 'No seleccionar nada', 'Everything': 'Todo', 'Changed': 'Cambiado', 'Applied.': 'Aplicado.', 'items': 'elementos', 'Send a test': 'Probar'
};
var LANG = 'en';
function t(s) { if (LANG === 'es' && Object.prototype.hasOwnProperty.call(ES, s)) { return ES[s]; } return s; }

/* --------------------------------------------------------------- icons --- */
var IC = {
  home: '<path d="M3 11l9-7 9 7"/><path d="M5 10v10h14V10"/><path d="M10 20v-6h4v6"/>',
  download: '<path d="M12 3v12"/><path d="M7 10l5 5 5-5"/><path d="M4 21h16"/>',
  upload: '<path d="M12 21V9"/><path d="M7 14l5-5 5 5"/><path d="M4 3h16"/>',
  refresh: '<path d="M21 12a9 9 0 1 1-3-6.7"/><path d="M21 4v5h-5"/>',
  layers: '<path d="M12 3l9 5-9 5-9-5 9-5z"/><path d="M3 13l9 5 9-5"/>',
  box: '<path d="M21 8l-9-5-9 5v8l9 5 9-5V8z"/><path d="M3 8l9 5 9-5"/><path d="M12 13v8"/>',
  code: '<path d="M8 6l-6 6 6 6"/><path d="M16 6l6 6-6 6"/>',
  power: '<path d="M12 2v10"/><path d="M18.4 6.6a9 9 0 1 1-12.8 0"/>',
  db: '<ellipse cx="12" cy="5" rx="8" ry="3"/><path d="M4 5v14c0 1.7 3.6 3 8 3s8-1.3 8-3V5"/><path d="M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3"/>',
  server: '<rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/>',
  spark: '<path d="M12 3l1.8 5.2L19 10l-5.2 1.8L12 17l-1.8-5.2L5 10l5.2-1.8z"/><path d="M19 15l.8 2.2L22 18l-2.2.8L19 21l-.8-2.2L16 18l2.2-.8z"/>',
  zap: '<path d="M13 2L4 14h7l-1 8 9-12h-7z"/>',
  term: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9l3 3-3 3"/><path d="M13 15h4"/>',
  gear: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>',
  search: '<circle cx="11" cy="11" r="7"/><path d="M21 21l-4.3-4.3"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  edit: '<path d="M12 20h9"/><path d="M16.5 3.5a2.1 2.1 0 1 1 3 3L7 19l-4 1 1-4z"/>',
  trash: '<path d="M3 6h18"/><path d="M8 6V4h8v2"/><path d="M19 6l-1 14H6L5 6"/>',
  x: '<path d="M18 6L6 18M6 6l12 12"/>',
  check: '<path d="M20 6L9 17l-5-5"/>',
  play: '<path d="M6 4l14 8-14 8z"/>',
  stop: '<rect x="6" y="6" width="12" height="12" rx="2"/>',
  menu: '<path d="M3 6h18M3 12h18M3 18h18"/>',
  sidebar: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M9 4v16"/>',
  sun: '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>',
  moon: '<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>',
  auto: '<circle cx="12" cy="12" r="9"/><path d="M12 3v18" /><path d="M12 3a9 9 0 0 1 0 18z" fill="currentColor"/>',
  link: '<path d="M10 13a5 5 0 0 0 7 0l3-3a5 5 0 0 0-7-7l-1 1"/><path d="M14 11a5 5 0 0 0-7 0l-3 3a5 5 0 0 0 7 7l1-1"/>',
  folder: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>',
  shield: '<path d="M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z"/>',
  cpu: '<rect x="5" y="5" width="14" height="14" rx="2"/><rect x="9" y="9" width="6" height="6"/><path d="M9 2v3M15 2v3M9 19v3M15 19v3M2 9h3M2 15h3M19 9h3M19 15h3"/>',
  info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5h.01"/>',
  alert: '<path d="M12 3l10 18H2z"/><path d="M12 10v5M12 18h.01"/>',
  copy: '<rect x="9" y="9" width="12" height="12" rx="2"/><path d="M5 15V5a2 2 0 0 1 2-2h8"/>',
  grid: '<rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/>',
  list: '<path d="M8 6h13M8 12h13M8 18h13M3 6h.01M3 12h.01M3 18h.01"/>',
  move: '<path d="M5 9l-3 3 3 3M9 5l3-3 3 3M15 19l-3 3-3-3M19 9l3 3-3 3M2 12h20M12 2v20"/>',
  tag: '<path d="M20 12l-8 8-9-9V3h8z"/><circle cx="7.5" cy="7.5" r="1.5"/>',
  clock: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
  globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/>',
  wifi: '<path d="M5 12.5a10 10 0 0 1 14 0M8.5 16a5 5 0 0 1 7 0M2 9a15 15 0 0 1 20 0M12 20h.01"/>',
  eye: '<path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/>',
  min: '<path d="M5 12h14"/>',
  max: '<path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/>',
  send: '<path d="M22 2L11 13"/><path d="M22 2l-7 20-4-9-9-4z"/>',
  filter: '<path d="M3 5h18l-7 8v6l-4 2v-8z"/>',
  file: '<path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z"/><path d="M14 3v6h6"/>',
  lock: '<rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>',
  chev: '<path d="M9 6l6 6-6 6"/>'
};
function ico(n, cls) { return '<svg class="' + (cls || '') + '" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">' + (IC[n] || IC.info) + '</svg>'; }

/* ------------------------------------------------------------- settings --- */
var DEF_CFG = { theme: 'system', accent: 'teal', density: 'comfortable', font: 100, collapsed: false, startPage: 'dashboard', confirmInstall: true, autoClose: false,
  wolRefresh: 10, termKeep: false, termTs: false, termView: false, termFont: 12.5, lang: 'auto', view: 'grid', showActions: false };
var ACCENTS = { teal: ['#14b8a6', '#0d9488'], blue: ['#3b82f6', '#2563eb'], violet: ['#8b5cf6', '#7c3aed'], amber: ['#f59e0b', '#d97706'], rose: ['#f43f5e', '#e11d48'], green: ['#22c55e', '#16a34a'], slate: ['#64748b', '#475569'] };
var S = { state: null, seq: -1, page: '', cfg: Object.assign({}, DEF_CFG), installed: null, upgrades: null, wolLive: {}, chat: [], hist: [], busy: false, stopped: false,
  sel: { install: {}, uninst: {}, catalog: {}, upg: {}, wol: {}, scripts: {}, fleet: {} }, f: { q: '', cat: '', type: '', inst: '', uq: '', ucat: '', utype: '', uinst: 'yes', utab: 'apps', tab: 'apps', ctab: 'apps', dtab: 'sync', cq: '', ccat: '', sq: '', aq: '', act: '', naq: '', naAct: '', naVals: {}, naPname: '' },
  online: true };
function loadCfg() { try { var j = JSON.parse(localStorage.getItem('itb.ui') || 'null'); if (j && typeof j === 'object') { S.cfg = Object.assign({}, DEF_CFG, j); } } catch (e) { } }
var pushCfg = debounce(function () { quiet('ui.saveConfig', { cfg: S.cfg }); }, 800);
function saveCfg(remote) { try { localStorage.setItem('itb.ui', JSON.stringify(S.cfg)); } catch (e) { } applyCfg(); if (remote !== false) { pushCfg(); } }
function sysDark() { try { return window.matchMedia('(prefers-color-scheme: dark)').matches; } catch (e) { return true; } }
function applyCfg() {
  var c = S.cfg, h = document.documentElement;
  h.setAttribute('data-theme', c.theme === 'system' ? (sysDark() ? 'dark' : 'light') : c.theme);
  h.setAttribute('data-density', c.density === 'compact' ? 'compact' : 'comfortable');
  h.style.fontSize = ''; document.body.style.fontSize = (14 * (Number(c.font) || 100) / 100).toFixed(1) + 'px';
  var a = ACCENTS[c.accent] || ACCENTS.teal;
  h.style.setProperty('--acc', a[0]); h.style.setProperty('--acc2', a[1]); h.style.setProperty('--accsoft', hexA(a[0], 0.15));
  h.style.setProperty('--tfs', (Number(c.termFont) || 12.5) + 'px');
  $('#app').classList.toggle('collapsed', !!c.collapsed);
  var st = S.state, pl = st && st.ai ? low(st.ai.lang) : '';
  LANG = c.lang === 'es' ? 'es' : (c.lang === 'en' ? 'en' : (pl.indexOf('es') === 0 ? 'es' : 'en'));
  h.setAttribute('lang', LANG);
  $('#themeBtn').innerHTML = ico(c.theme === 'light' ? 'sun' : (c.theme === 'dark' ? 'moon' : 'auto'));
}
function hexA(hex, a) { var n = parseInt(hex.slice(1), 16); return 'rgba(' + ((n >> 16) & 255) + ',' + ((n >> 8) & 255) + ',' + (n & 255) + ',' + a + ')'; }

/* ------------------------------------------------------------------ api --- */
function authFail() {
  if (S.stopped) { return; }
  S.stopped = true;
  $('#content').innerHTML = '<div class="empty mt">' + ico('lock') + '<b>' + esc(t('Session expired')) + '</b>' + esc(t('Open the link shown in the ITToolBox console again.')) + '</div>';
}
function api(op, args) {
  return fetch('/api/run', { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-ITB': '1' }, body: JSON.stringify({ op: op, args: args || {} }), cache: 'no-store', credentials: 'same-origin' })
    .then(function (r) {
      if (r.status === 401) { authFail(); throw new Error('unauthorized'); }
      return r.json().then(function (j) { j._status = r.status; return j; }, function () { return { ok: false, error: 'HTTP ' + r.status, _status: r.status }; });
    });
}
function logText(log) { return arr(log).map(function (l) { return l.t; }).join('').trim(); }
/* Only ONE task runs at a time (it owns the console of the script). Another action while a task runs
   (e.g. NetAgent minimized) never touches that task: this dialog offers to show it, or to stop it and
   then run the new action, or to leave it. */
function busyBox(jobId, retry) {
  var cur = Job.all[jobId] || null, name = cur ? cur.title : t('Task');
  return modal({ title: t('A task is already running'), body: '<p><b>' + esc(name) + '</b></p><p class="muted">' + esc(t('This action uses the same thing as that task (e.g. two installs or updates), so it cannot run at the same time. It was not started and nothing was sent to the running task.')) + '</p>',
    buttons: [{ label: t('Close'), value: null }, { label: t('Show the task'), value: 'show' }, { label: t('Stop it and continue'), kind: 'danger', value: 'stop' }] }).then(function (v) {
    if (v === 'show') { Job.attach(jobId); throw new Error('busy'); }
    if (v !== 'stop') { throw new Error('busy'); }
    toast(t('Stopping') + ': ' + name, 'warn');
    if (cur) { var cb = cur.el && cur.el.querySelector('[data-j=cancel]'); if (cb) { cb.click(); } } else { post('/api/job/cancel', { id: jobId }); }
    var t0 = Date.now();
    var wait = function () {
      return fetch('/api/ping', { cache: 'no-store', credentials: 'same-origin' }).then(function (r) { return r.json(); }).then(function (p) {
        if (arr(p.jobs).indexOf(jobId) < 0) { return retry(); }
        if (Date.now() - t0 > 30000) { toast(t('The task did not stop. Try again or use Cancel task.'), 'err', 8000); throw new Error('busy'); }
        return new Promise(function (res) { setTimeout(res, 500); }).then(wait);
      });
    };
    return wait();
  });
}
/* quick op: returns result or throws; shows a toast on error */
var BUSY = { n: 0, tm: 0, msg: '' };
function busy(d, msg) {
  BUSY.n = Math.max(0, BUSY.n + d); if (msg) { BUSY.msg = msg; }
  if (BUSY.n > 0) {
    if (!BUSY.tm) { BUSY.tm = setTimeout(function () { BUSY.tm = 0; if (BUSY.n > 0) { $('#busy').style.display = 'block'; $('#busyMsg').textContent = BUSY.msg || t('Working...'); $('#busyTx').style.display = 'flex'; } }, 350); }
  } else { clearTimeout(BUSY.tm); BUSY.tm = 0; BUSY.msg = ''; $('#busy').style.display = 'none'; $('#busyTx').style.display = 'none'; }
}
function quick(op, args, okMsg, busyMsg) {
  busy(1, busyMsg);
  return api(op, args).then(function (j) { busy(-1);
    if (j._status === 409) { return busyBox(j.job, function () { return quick(op, args, okMsg); }); }
    if (!j.ok) { var m = j.error || logText(j.log) || t('Error'); toast(m, 'err', 9000); throw new Error(m); }
    if (okMsg) { toast(okMsg, 'ok'); }
    var lt = logText(j.log); if (lt && /\[X\]|\[!\]/.test(lt)) { toast(lt.slice(0, 400), /\[X\]/.test(lt) ? 'err' : 'warn', 8000); }
    if (j.seq !== undefined && j.seq !== S.seq) { loadState(); }
    return j.result;
  }, function (e) { busy(-1); throw e; });
}
function quiet(op, args) { return api(op, args).catch(function () { }); }
/* job op: opens the task panel, resolves with the final job object */
function job(op, args, title, opts) {
  opts = opts || {};
  return api(op, args).then(function (j) {
    if (j._status === 409) { return busyBox(j.job, function () { return job(op, args, title, opts); }); }
    if (!j.ok) { toast(j.error || t('Error'), 'err', 9000); throw new Error(j.error || 'error'); }
    return Job.run(j.job, title || op, opts);
  });
}
function loadState() {
  return fetch('/api/state', { cache: 'no-store', credentials: 'same-origin' }).then(function (r) {
    if (r.status === 401) { authFail(); throw new Error('unauthorized'); }
    return r.json();
  }).then(function (st) {
    var first = !S.state;
    S.state = st; S.seq = st.seq;
    if (first && st.ui && typeof st.ui === 'object' && !localStorage.getItem('itb.ui')) { S.cfg = Object.assign({}, DEF_CFG, st.ui); }
    if (st.wol && st.wol.live) { Object.keys(st.wol.live).forEach(function (k) { S.wolLive[k] = st.wol.live[k]; }); }
    applyCfg(); buildNav();
    if (first) { var p = (location.hash || '').replace(/^#\/?/, ''); go(PAGES[p] ? p : (PAGES[S.cfg.startPage] ? S.cfg.startPage : 'dashboard'), true); }
    else { render(true); }
    return st;
  });
}

/* --------------------------------------------------------------- toasts --- */
function toast(msg, kind, ms) {
  var el = document.createElement('div');
  el.className = 'toast ' + (kind || '');
  el.innerHTML = '<div style="white-space:pre-wrap;overflow-wrap:anywhere">' + esc(msg) + '</div><button class="x" aria-label="close">&#x2715;</button>';
  $('#toasts').appendChild(el);
  var kill = function () { if (el.parentNode) { el.parentNode.removeChild(el); } };
  el.querySelector('.x').onclick = kill;
  setTimeout(kill, ms || (kind === 'err' ? 8000 : 3800));
}

/* --------------------------------------------------------------- modals --- */
/* modal({title, body, wide, buttons:[{label, kind, value}], onOpen(el), validate(el, value)}) -> Promise(value|null) */
function modal(o) {
  return new Promise(function (resolve) {
    var ov = document.createElement('div');
    ov.className = 'ov';
    var bt = arr(o.buttons || [{ label: t('Close'), value: null }]);
    ov.innerHTML = '<div class="modal ' + (o.wide ? 'wide' : '') + '" role="dialog" aria-modal="true"><div class="mh"><h3>' + esc(o.title || '') + '</h3><button class="iconbtn" data-v="__x" aria-label="close">' + ico('x') + '</button></div>' +
      '<div class="mb">' + (o.body || '') + '</div><div class="mf">' + bt.map(function (b, i) { return '<button class="btn ' + (b.kind || '') + '" data-i="' + i + '">' + esc(b.label) + '</button>'; }).join('') + '</div></div>';
    $('#layer').appendChild(ov);
    var done = function (v) { document.removeEventListener('keydown', key, true); if (ov.parentNode) { ov.parentNode.removeChild(ov); } resolve(v); };
    var key = function (e) {
      if (e.key === 'Escape') { e.stopPropagation(); done(null); }
      if (e.key === 'Enter' && !e.shiftKey && e.target && e.target.tagName !== 'TEXTAREA' && e.target.tagName !== 'BUTTON' && ov.contains(e.target)) {
        var p = bt.findIndex(function (b) { return b.kind && b.kind.indexOf('pri') >= 0 || (b.kind && b.kind.indexOf('danger') >= 0); });
        if (p >= 0) { e.preventDefault(); click(p); }
      }
    };
    var click = function (i) {
      var b = bt[i];
      if (b.value !== null && b.value !== undefined && o.validate) { var ok = o.validate(ov, b.value); if (ok === false) { return; } }
      done(b.value === undefined ? null : b.value);
    };
    ov.addEventListener('mousedown', function (e) { if (e.target === ov && !o.sticky) { done(null); } });
    ov.addEventListener('click', function (e) {
      var x = e.target.closest('[data-v="__x"]'); if (x) { done(null); return; }
      var b = e.target.closest('.mf [data-i]'); if (b) { click(Number(b.getAttribute('data-i'))); }
    });
    document.addEventListener('keydown', key, true);
    if (o.onOpen) { o.onOpen(ov); }
    var f = ov.querySelector('[autofocus]') || ov.querySelector('.mb input:not([type=checkbox]),.mb select,.mb textarea');
    if (f) { setTimeout(function () { f.focus(); }, 30); }
  });
}
function confirmBox(title, html, opts) {
  opts = opts || {};
  var body = html + (opts.typeYes ? '<label class="f mt">' + esc(t('Type YES to confirm')) + '<input class="in" id="cfYes" autocomplete="off" autofocus></label>' : '');
  return modal({ title: title, body: body, buttons: [{ label: t('Cancel'), value: null }, { label: opts.ok || t('Continue'), kind: opts.danger ? 'danger' : 'pri', value: 'ok' }],
    validate: function (el) { if (!opts.typeYes) { return true; } var v = (el.querySelector('#cfYes').value || '').trim().toUpperCase(); if (v !== 'YES' && v !== 'SI' && v !== 'S\u00cd') { el.querySelector('#cfYes').focus(); return false; } return true; } })
    .then(function (v) { return v === 'ok'; });
}
function promptBox(title, label, value, opts) {
  opts = opts || {};
  var got = null;
  return modal({ title: title, body: '<label class="f">' + esc(label) + '<input class="in" id="pbv" value="' + esc(value || '') + '" ' + (opts.list ? 'list="pbl"' : '') + ' autocomplete="off" autofocus></label>' +
    (opts.list ? '<datalist id="pbl">' + arr(opts.list).map(function (x) { return '<option value="' + esc(x) + '">'; }).join('') + '</datalist>' : '') + (opts.hint ? '<div class="muted small mt">' + esc(opts.hint) + '</div>' : ''),
    buttons: [{ label: t('Cancel'), value: null }, { label: opts.ok || t('OK'), kind: 'pri', value: 'ok' }],
    validate: function (el) { var v = el.querySelector('#pbv').value.trim(); if (!v && !opts.allowEmpty) { el.querySelector('#pbv').focus(); return false; } got = v; return true; }
  }).then(function (v) { return v === 'ok' ? got : null; });
}
/* form modal: returns an object with every [name] field of the body, or null */
function formBox(o) {
  var got = null;
  return modal({ title: o.title, wide: o.wide, body: o.body, onOpen: o.onOpen, buttons: [{ label: t('Cancel'), value: null }, { label: o.ok || t('Save'), kind: o.danger ? 'danger' : 'pri', value: 'ok' }],
    validate: function (el) {
      var v = {};
      $$('[name]', el).forEach(function (i) { v[i.name] = i.type === 'checkbox' ? i.checked : i.value; });
      if (o.check) { var m = o.check(v, el); if (m) { toast(m, 'warn'); return false; } }
      got = v; return true;
    } }).then(function (r) { return r === 'ok' ? got : null; });
}

/* ------------------------------------------------------------ task panel --- */
function post(path, body) {
  return fetch(path, { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-ITB': '1' }, body: JSON.stringify(body || {}), cache: 'no-store', credentials: 'same-origin' })
    .then(function (r) { if (r.status === 401) { authFail(); } return r.json().catch(function () { return {}; }); });
}
function promptChoices(ptext, tail) {
  var out = [], seen = {};
  var add = function (v, l) { if (!seen[v]) { seen[v] = 1; out.push([v, l]); } };
  var lines = tail.split('\n'), last = lines.slice(-40).join('\n'), end = (ptext || '') + ' ' + lines.slice(-3).join(' ');
  if (/\((y|s)\/n\)|\[(y|s)\/n\]/i.test(end)) { add('Y', t('yes').toUpperCase() + ' (Y)'); add('N', 'NO (N)'); }
  if (/\bYES\b/.test(end) || /\bSI\b/.test(ptext || '')) { add('YES', 'YES'); }
  if (/\bMIRROR\b/.test(end)) { add('MIRROR', 'MIRROR'); }
  if (/\bDELETE\b/.test(ptext || '')) { add('DELETE', 'DELETE'); }
  if (/'q'/i.test(end)) { add('q', 'q  (' + t('quit') + ')'); }
  if (/(^|\s)\/(salir|exit|quit)\b/i.test(end)) { add('/salir', '/salir'); }
  var re = /\[([0-9]{1,2}|[A-Z])\]\s+([^\[\n]{1,60})/g, m;
  while ((m = re.exec(last)) !== null && out.length < 22) {
    var lab = m[2].replace(/\s{2,}.*$/, '').trim(); if (lab.length > 30) { lab = lab.slice(0, 29) + '\u2026'; }
    add(m[1], m[1] + '  ' + lab);
  }
  return out;
}
var Job = {
  cur: null, all: {},
  list: function () { return Object.keys(Job.all).map(function (k) { return Job.all[k]; }); },
  attach: function (id) { if (Job.all[id]) { Job.show(Job.all[id]); return Promise.resolve(null); } return Job.run(id, t('Task'), {}); },
  run: function (id, title, opts) {
    if (Job.all[id]) { Job.show(Job.all[id]); return Promise.resolve(null); }
    Job.list().forEach(function (x) { if (x.state !== 'running' && x !== Job.cur) { Job.close(x, true); } });   // tidy finished hidden panels
    return new Promise(function (resolve) {
      var c = { id: id, title: title, opts: opts || {}, from: 0, state: 'running', start: Date.now(), pid: null, tail: '', atStart: true, resolve: resolve, prompted: false, fails: 0, scr: [], allMsgs: [] };
      Job.all[id] = c;
      Job.build(c);
      if (!c.opts.silent) { Job.show(c); }
      else { c.busyT = setTimeout(function () { Job.busyOn(c); }, 1200); }   /* silent task still running: small busy toast */
      Job.poll(c);
    });
  },
  build: function (c) {
    var el = document.createElement('div');
    el.className = 'job' + (c.opts.max ? ' max' : '') + (c.opts.term || S.cfg.termView ? '' : ' ui');
    el.style.display = 'none';
    el.innerHTML = '<div class="jh"><div class="spin" id="jSpin"></div><b id="jTitle"></b><span class="el" id="jEl">0s</span><span id="jBadge" class="badge info">' + esc(t('Running')) + '</span>' +
      '<button class="iconbtn" data-j="min" title="' + esc(t('Minimize')) + '">' + ico('min') + '</button><button class="iconbtn" data-j="max" title="' + esc(t('Maximize')) + '">' + ico('max') + '</button>' +
      '<button class="iconbtn" data-j="x" title="' + esc(t('Close')) + '">' + ico('x') + '</button></div>' +
      '<div class="jprog" id="jProg" style="display:none"></div><div class="jstat" id="jStat"><div class="ai muted">' + esc(t('Working...')) + '</div></div><div class="term" id="jTerm" tabindex="0"></div><div class="prompt" id="jPrompt" style="display:none"></div>' +
      '<div class="jf"><span class="muted small" id="jInfo"></span><div class="sp"></div><button class="btn sm ghost" data-j="det">' + ico('term') + esc(t('Details')) + '</button><button class="btn sm danger" data-j="cancel">' + ico('stop') + esc(t('Cancel task')) + '</button><button class="btn sm" data-j="close" style="display:none">' + esc(t('Close')) + '</button></div>';
    el.querySelector('#jTitle').textContent = c.title;
    el.addEventListener('click', function (e) {
      var b = e.target.closest('[data-j]'); if (!b) { return; }
      var a = b.getAttribute('data-j');
      if (a === 'min') { el.classList.toggle('min'); el.classList.remove('max'); }
      if (a === 'max') { el.classList.toggle('max'); el.classList.remove('min'); }
      if (a === 'x') { if (c.state === 'running') { Job.hide(c); } else { Job.close(c); } }
      if (a === 'close') { Job.close(c); }
      if (a === 'det') { el.classList.toggle('ui'); if (Ask.c === c) { Ask.close(); c.pid = null; } if (!el.classList.contains('ui')) { c.term.scrollTop = c.term.scrollHeight; } }
      if (a === 'cancel') {
        b.disabled = true; b.innerHTML = '<div class="spin"></div>' + esc(t('Cancelling...'));
        post('/api/job/cancel', { id: c.id }).then(function () { toast(t('Cancel requested.'), 'warn'); });
        if (c.pid) { Job.answer(c, '__cancel'); }
        if (Ask.c === c) { Ask.close(); }
      }
      if (a === 'ans') { Job.answer(c, b.getAttribute('data-v')); }
    });
    $('#jobLayer').appendChild(el);
    c.el = el; c.term = el.querySelector('#jTerm');
    c.tick = setInterval(function () { if (c.state === 'running') { el.querySelector('#jEl').textContent = fmtTime(Date.now() - c.start); } }, 1000);
    Job.topBtn();
  },
  /* one panel visible at a time; the others keep running (and polling) in the background */
  show: function (c) {
    c = c || Job.cur; if (!c) { return; }
    Job.list().forEach(function (x) { if (x !== c && x.el) { x.el.style.display = 'none'; } });
    Job.cur = c; c.el.style.display = ''; c.el.classList.remove('min'); Job.topBtn();
  },
  hide: function (c) { c = c || Job.cur; if (!c) { return; } c.el.style.display = 'none'; Job.topBtn(); },
  close: function (c, silent) {
    Job.busyOff(c);
    if (c === true || c === false) { silent = c; c = null; }
    c = c || Job.cur; if (!c) { return; }
    clearInterval(c.tick); clearTimeout(c.timer); c.closed = true; if (Ask.c === c) { Ask.close(); }
    if (c.el && c.el.parentNode) { c.el.parentNode.removeChild(c.el); }
    delete Job.all[c.id];
    if (Job.cur === c) { Job.cur = null; }
    Job.topBtn();
    if (c.state === 'running' && !silent) { toast(t('Running') + ': ' + c.title, 'info'); }
  },
  visible: function (x) { return x.el && x.el.style.display !== 'none' && !x.el.classList.contains('min'); },
  topBtn: function () {
    var b = $('#jobBtn'), l = Job.list(), hid = l.filter(function (x) { return !Job.visible(x); });
    if (!hid.length) { b.style.display = 'none'; return; }
    var run = l.filter(function (x) { return x.state === 'running'; }).length;
    b.style.display = ''; b.innerHTML = (run ? '<div class="spin"></div>' : ico('term')) + (l.length > 1 ? '<b class="jcount">' + l.length + '</b>' : '');
    b.title = l.map(function (x) { return x.title; }).join(' | ');
  },
  poll: function (c) {
    if (c.closed && c.state !== 'running') { return; }
    fetch('/api/job?id=' + encodeURIComponent(c.id) + '&from=' + c.from, { cache: 'no-store', credentials: 'same-origin' }).then(function (r) {
      if (r.status === 401) { authFail(); throw new Error('unauthorized'); }
      return r.json();
    }).then(function (j) {
      c.fails = 0;
      if (!j.ok) { Job.finish(c, { state: 'error', error: j.error || 'job not found' }); return; }
      Job.lines(c, arr(j.lines)); c.from = j.next;
      if (j.state === 'running') {
        Job.prompt(c, j.prompt);
        c.timer = setTimeout(function () { Job.poll(c); }, j.prompt ? 500 : 300);
      } else { Job.prompt(c, null); Job.finish(c, j); }
    }).catch(function (e) {
      if (String(e && e.message) === 'unauthorized') { return; }
      c.fails++; c.timer = setTimeout(function () { Job.poll(c); }, Math.min(4000, 400 * c.fails));
    });
  },
  lines: function (c, ls) {
    if (!ls.length) { return; }
    var term = c.term, nearBottom = term.scrollHeight - term.scrollTop - term.clientHeight < 60, frag = document.createDocumentFragment();
    ls.forEach(function (l) {
      if (l.k === 'prog') { Job.prog(c, l.t); return; }
      if (l.k === 'clear') { c.scr = []; c.scrOpen = false; }
      if (l.k === 'clear') {
        if (S.cfg.termKeep || c.opts.keep) { var hr = document.createElement('span'); hr.className = 'hr'; frag.appendChild(hr); c.atStart = true; }
        else { term.innerHTML = ''; frag = document.createDocumentFragment(); c.atStart = true; }
        if (c.opts.onLine) { c.opts.onLine({ k: 'clear' }); }
        return;
      }
      var txt = String(l.t === null || l.t === undefined ? '' : l.t);
      if (S.cfg.termTs && c.atStart) { var ts = document.createElement('span'); ts.className = 'ts'; ts.textContent = new Date().toTimeString().slice(0, 8) + '  '; frag.appendChild(ts); }
      var sp = document.createElement('span');
      sp.className = l.k === 'echo' ? 'echo' : (l.k === 'err' ? 'c-err' : (l.k === 'warn' ? 'c-warn' : (l.c ? 'c-' + l.c : '')));
      sp.textContent = txt + (l.n ? '' : '\n');
      frag.appendChild(sp);
      if (c.scrOpen && c.scr.length) { c.scr[c.scr.length - 1].t += txt; } else { c.scr.push({ t: txt, c: l.c || (l.k === 'err' ? 'Red' : (l.k === 'warn' ? 'Yellow' : '')), k: l.k }); }
      if (c.scr.length > 400) { c.scr = c.scr.slice(-300); }
      c.scrOpen = !!l.n;
      if (/^\s*(\[OK\]|\[X\]|\[!\]|>>)\s/.test(txt)) { c.allMsgs.push({ t: txt.trim(), c: l.c || '' }); if (c.allMsgs.length > 30) { c.allMsgs.shift(); } }
      c.atStart = !l.n;
      c.tail = (c.tail + txt + (l.n ? '' : '\n')).slice(-4000);
      if (c.opts.onLine) { c.opts.onLine(l); }
    });
    term.appendChild(frag);
    var stEl = c.el.querySelector('#jStat'); if (stEl) { stEl.innerHTML = jobStatusHtml(c, false); }
    if (nearBottom || ls.length > 40) { term.scrollTop = term.scrollHeight; }
  },
  prog: function (c, raw) {
    var p = null; try { p = JSON.parse(raw); } catch (e) { return; }
    c.bars = c.bars || {};
    var k = String(p.id || 0);
    if (p.e) { delete c.bars[k]; } else { c.bars[k] = { a: p.a || '', s: p.s || '', p: (typeof p.p === 'number' ? p.p : -1) }; }
    Job.drawProg(c);
  },
  busyOn: function (c) {
    if (c.state !== 'running' || c.busyEl || !$('#toasts')) { return; }
    var el = document.createElement('div'); el.className = 'toast busy';
    el.innerHTML = '<div class="spin"></div><div style="min-width:0;flex:1"><b>' + esc(c.title) + '</b><div class="muted small trunc" id="bSt">' + esc(t('Working...')) + '</div></div><span class="muted small mono" id="bEl"></span>';
    $('#toasts').appendChild(el); c.busyEl = el;
    c.busyTick = setInterval(function () { var e = el.querySelector('#bEl'); if (e) { e.textContent = Math.round((Date.now() - c.start) / 1000) + 's'; } }, 1000);
    Job.drawProg(c);
  },
  busyOff: function (c) {
    clearTimeout(c.busyT); clearInterval(c.busyTick);
    if (c.busyEl && c.busyEl.parentNode) { c.busyEl.parentNode.removeChild(c.busyEl); }
    c.busyEl = null;
  },
  drawProg: function (c) {
    if (c.busyEl) { var ks0 = Object.keys(c.bars || {}).sort(), b0 = ks0.length ? c.bars[ks0[ks0.length - 1]] : null, st = c.busyEl.querySelector('#bSt'); if (st && b0) { st.textContent = b0.a + (b0.s ? ' - ' + b0.s : '') + (b0.p >= 0 ? ' (' + b0.p + '%)' : ''); } }
    var box = c.el.querySelector('#jProg'); if (!box) { return; }
    var ks = Object.keys(c.bars || {}).sort();
    if (!ks.length || c.state && c.state !== 'running') { box.style.display = 'none'; box.innerHTML = ''; return; }
    box.style.display = '';
    box.innerHTML = ks.map(function (k) {
      var b = c.bars[k], det = b.p >= 0;
      return '<div class="pg"><div class="pt"><b>' + esc(b.a) + '</b><span class="muted trunc">' + esc(b.s) + '</span>' + (det ? '<span class="pc">' + b.p + '%</span>' : '') + '</div>' +
        '<div class="pb' + (det ? '' : ' ind') + '"><i style="' + (det ? 'width:' + b.p + '%' : '') + '"></i></div></div>';
    }).join('');
  },
  prompt: function (c, p) {
    var box = c.el.querySelector('#jPrompt');
    if (!p) { if (c.pid) { c.pid = null; box.style.display = 'none'; box.innerHTML = ''; } if (Ask.c === c) { Ask.close(); } return; }
    if (c.pid === p.id) { return; }
    c.pid = p.id; c.prompted = true;
    if (c.el.classList.contains('ui')) { Ask.open(c, p); return; }
    if (!Job.visible(c) && (!c.opts.term || Job.cur === c)) { Job.show(c); }
    var ch = promptChoices(p.text, c.tail);
    box.innerHTML = '<div class="pq">' + esc(p.text ? p.text : t('Waiting for your answer')) + '</div>' +
      '<div class="row"><input class="in mono" id="jIn" type="' + (p.secret ? 'password' : 'text') + '" placeholder="' + esc(t('Type your answer and press Enter')) + '" autocomplete="off">' +
      '<button class="btn pri sm" data-j="ans" data-v="__in">' + esc(t('Answer')) + '</button><button class="btn sm" data-j="ans" data-v="">Enter</button></div>' +
      (ch.length ? '<div class="chips">' + ch.map(function (x) { return '<button class="chip" data-j="ans" data-v="' + esc(x[0]) + '">' + esc(x[1]) + '</button>'; }).join('') + '</div>' : '');
    box.style.display = '';
    var inp = box.querySelector('#jIn');
    inp.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); Job.answer(c, '__in'); } });
    setTimeout(function () { inp.focus(); }, 20);
    c.term.scrollTop = c.term.scrollHeight;
  },
  send: function (c, v) {
    if (!c.pid) { return; }
    var pid = c.pid;
    post('/api/job/answer', { id: c.id, pid: pid, value: v }).then(function (r) { if (!r.ok) { c.pid = null; } });
  },
  answer: function (c, v) {
    if (!c.pid) { return; }
    if (v === '__cancel') { c.pid = null; var bx = c.el.querySelector('#jPrompt'); bx.style.display = 'none'; bx.innerHTML = ''; return; }
    var val = v === '__in' ? (c.el.querySelector('#jIn') || { value: '' }).value : v;
    var pid = c.pid;
    var box = c.el.querySelector('#jPrompt'); box.style.display = 'none'; box.innerHTML = '';
    post('/api/job/answer', { id: c.id, pid: pid, value: val }).then(function (r) { if (!r.ok) { c.pid = null; } });
  },
  finish: function (c, j) {
    if (c.state !== 'running') { return; }
    c.state = j.state || 'done';
    clearInterval(c.tick);
    var el = c.el;
    Job.busyOff(c); c.bars = {}; Job.drawProg(c);
    el.querySelector('#jSpin').style.display = 'none';
    if (Ask.c === c) { Ask.close(); }
    var stEl = el.querySelector('#jStat'); if (stEl) { stEl.innerHTML = jobStatusHtml(c, true); }
    var map = { done: ['ok', t('Done')], error: ['err', t('Failed')], cancelled: ['warn', t('Cancelled')] }, m = map[c.state] || map.done;
    var bd = el.querySelector('#jBadge'); bd.className = 'badge ' + m[0]; bd.textContent = m[1];
    el.querySelector('#jEl').textContent = fmtTime(Date.now() - c.start);
    el.querySelector('[data-j=cancel]').style.display = 'none';
    el.querySelector('[data-j=close]').style.display = '';
    if (j.error) { el.querySelector('#jInfo').textContent = j.error; var e2 = document.createElement('span'); e2.className = 'c-err'; e2.textContent = '\n' + j.error + '\n'; c.term.appendChild(e2); c.term.scrollTop = c.term.scrollHeight; }
    S.hist.unshift({ title: c.title, state: c.state, at: new Date(), ms: Date.now() - c.start });
    S.hist = S.hist.slice(0, 12);
    Job.topBtn();
    if (c.state === 'error' && el.style.display === 'none' && !c.opts.silent) { toast(t('Task failed.') + ' ' + c.title, 'err', 8000); }
    if (c.state === 'done' && (c.opts.silent || (S.cfg.autoClose && !c.prompted && !c.opts.keepOpen))) {
      if (el.style.display === 'none') { Job.close(c); } else { setTimeout(function () { if (Job.all[c.id] === c) { Job.close(c); } }, c.opts.silent ? 1200 : 1600); }
    }
    if (c.state === 'done' && el.style.display === 'none' && !c.opts.silent) { toast(t('Task finished.') + ' ' + c.title, 'ok', 5000); }
    loadState().catch(function () { });
    c.resolve({ state: c.state, result: j.result, error: j.error || '' });
  }
};

/* ------------------------------------------------------------- navigation --- */
/* Sidebar. Every classic menu is covered by exactly one page; "cm" = classic menu of that page (top bar
   button), so nothing is listed twice. hidden() = not in the sidebar (still reachable with Ctrl+K). */
var NAV = [
  { sec: 'General' }, { id: 'dashboard', ic: 'home', l: 'Dashboard' }, { id: 'ai', ic: 'spark', l: 'AI Mode', cm: 'Show-AIMenu' },
  { sec: 'Software' }, { id: 'install', ic: 'download', l: 'Install', cm: 'Show-InstallAppsMenu', cnt: function (s) { return arr(s.apps).length; } },
  { id: 'uninstall', ic: 'trash', l: 'Uninstall', cm: 'Show-UninstallAppsMenu' }, { id: 'updates', ic: 'refresh', l: 'Updates', cm: 'Invoke-WingetUpgradeAll' },
  { id: 'catalog', ic: 'layers', l: 'Catalog', cm: function () { return { apps: 'Show-CatalogDataMenu', cats: 'Show-CategoryMenu', packs: 'Show-PackManagementMenu' }[S.f.ctab]; } },
  { sec: 'Tools' }, { id: 'scripts', ic: 'code', l: 'Scripts', cm: 'Show-ScriptsMenu', cnt: function (s) { return arr(s.scripts).length; } },
  { id: 'wol', ic: 'power', l: 'Wake on LAN', cm: 'Show-WolMenu', cnt: function (s) { return arr(s.wol && s.wol.devices).length; } },
  { id: 'netagent', ic: 'wifi', l: 'NetAgent', cm: 'Show-NetAgentMenu' },
  { id: 'remote', ic: 'server', l: 'Remote Box', cm: 'Show-FleetMenu', cnt: function (s) { return fleetPcs().length; } },
  { id: 'actions', ic: 'zap', l: 'Actions', hidden: function () { return !S.cfg.showActions; }, cnt: function (s) { return arr(s.actions).length; } },
  { sec: 'System' }, { id: 'data', ic: 'db', l: 'Data and sync', cm: function () { return { sync: 'Show-SyncMenu', xfer: 'Show-DataTransferMenu', startup: 'Show-StartupSyncSettings', certs: 'Show-PinnedCertsMenu' }[S.f.dtab]; } },
  { id: 'services', ic: 'server', l: 'Services', cm: 'Show-ServicesMenu' }, { id: 'settings', ic: 'gear', l: 'Settings', cm: 'Show-SettingsMenu' },
  { id: 'console', ic: 'term', l: 'Classic console', hidden: function () { return true; } }
];
function navEntry(id) { return NAV.filter(function (x) { return x.id === id; })[0]; }
function pageMenu(id) {
  var n = navEntry(id); if (!n || !n.cm) { return ''; }
  var m = typeof n.cm === 'function' ? n.cm() : n.cm;
  return arr(st().menus).some(function (x) { return x.id === m; }) ? m : '';
}
function buildNav() {
  var s = S.state || {};
  $('#nav').innerHTML = NAV.map(function (n) {
    if (n.sec) { return '<div class="sec">' + esc(t(n.sec)) + '</div>'; }
    if (n.hidden && n.hidden()) { return ''; }
    var c = n.cnt ? n.cnt(s) : null;
    return '<a href="#/' + n.id + '" data-nav="' + n.id + '" class="' + (S.page === n.id ? 'on' : '') + '" title="' + esc(t(n.l)) + '">' + ico(n.ic) + '<span>' + esc(t(n.l)) + '</span>' + (c ? '<span class="cnt">' + c + '</span>' : '') + '</a>';
  }).join('');
  var m = s.meta || {};
  $('#brandSub').innerHTML = [('v' + (m.version || '?') + ' \u00b7 ' + (m.platform || '')), (m.machine || ''), (m.ps ? 'PowerShell ' + m.ps : '')].filter(Boolean).map(function (x) { return '<span title="' + esc(x) + '">' + esc(x) + '</span>'; }).join('');
  $('#searchTxt').textContent = t('Search');
}
function navLabel(id) { if (id === 'rfiles') { return t('Remote files'); } var n = NAV.filter(function (x) { return x.id === id; })[0]; return n ? t(n.l) : id; }
function go(p, force) {
  if (!PAGES[p]) { p = 'dashboard'; }
  if (S.page === p && !force) { return; }
  S.page = p;
  if (location.hash !== '#/' + p) { history.replaceState(null, '', '#/' + p); }
  $('#app').classList.remove('open');
  render();
  window.scrollTo(0, 0);
}
function render(keepScroll) {
  if (!S.state || S.stopped) { return; }
  var y = window.scrollY, fa = document.activeElement, fid = fa && fa.id, sel = fid && fa.selectionStart;
  $$('#nav a').forEach(function (a) { a.classList.toggle('on', a.getAttribute('data-nav') === S.page); });
  var P = PAGES[S.page];
  $('#title').textContent = navLabel(S.page);
  var cm = pageMenu(S.page), cb = $('#cmBtn'); cb.style.display = cm ? '' : 'none'; cb.title = t('Classic menu of this page'); cb.setAttribute('data-id', cm);
  document.title = navLabel(S.page) + ' - ITToolBox';
  $('#content').innerHTML = P.render();
  if (P.mount) { P.mount(); }
  syncBulk();
  if (keepScroll) { window.scrollTo(0, y); }
  if (fid) { var ne = document.getElementById(fid); if (ne && ne !== document.activeElement && (ne.tagName === 'INPUT' || ne.tagName === 'TEXTAREA')) { ne.focus(); try { if (sel !== null && sel !== undefined) { ne.setSelectionRange(sel, sel); } } catch (e) { } } }
}
function rerenderPart(id, html) { var el = document.getElementById(id); if (el) { el.innerHTML = html; syncBulk(); } }
/* selection action bars: one standard place for every page, at the top right under the page header (the page code still emits them in place; they are mirrored here) */
function syncBulk() {
  var c = document.getElementById('content'); if (!c) { return; }
  var top = document.getElementById('bulkTop');
  var b = $$('.bulk', c).filter(function (x) { return !x.closest('#bulkTop'); })[0];
  if (!b) { if (top) { top.remove(); } return; }
  if (!top) { top = document.createElement('div'); top.id = 'bulkTop'; var h = c.querySelector('.hdr'); if (h) { h.insertAdjacentElement('afterend', top); } else { c.insertBefore(top, c.firstChild); } }
  top.innerHTML = b.outerHTML;
}

/* ------------------------------------------------------------- helpers --- */
function st() { return S.state || {}; }
function apps() { return arr(st().apps); }
function packs() { return arr(st().packs); }
function cats() { return arr(st().categories); }
function findApp(id) { var l = low(id); return apps().filter(function (a) { return low(a.ID) === l; })[0]; }
function selKeys(k) { return Object.keys(S.sel[k]).filter(function (x) { return S.sel[k][x]; }); }
function hdr(title, sub, right) { if (!sub && !right) { return ''; } return '<div class="hdr"><div class="t">' + (sub ? '<p>' + sub + '</p>' : '') + '</div>' + (right ? '<div class="btns">' + right + '</div>' : '') + '</div>'; }
function btn(label, act, o) { o = o || {}; return '<button class="btn ' + (o.kind || '') + (o.sm ? ' sm' : '') + '" data-a="' + act + '"' + (o.data ? ' ' + o.data : '') + (o.dis ? ' disabled' : '') + (o.title ? ' title="' + esc(o.title) + '"' : '') + '>' + (o.ic ? ico(o.ic) : '') + esc(label) + '</button>'; }
function sw(id, on, label, data) { return '<label class="sw"><input type="checkbox" id="' + id + '" ' + (on ? 'checked' : '') + ' ' + (data || '') + '><i></i><span>' + esc(label) + '</span></label>'; }
function seg(name, opts, cur) { return '<div class="seg" data-seg="' + name + '">' + opts.map(function (o) { return '<button data-v="' + esc(o[0]) + '" class="' + (String(cur) === String(o[0]) ? 'on' : '') + '">' + esc(o[1]) + '</button>'; }).join('') + '</div>'; }
function emptyBox(icn, title, text, extra) { return '<div class="empty">' + ico(icn) + '<b>' + esc(title) + '</b>' + esc(text || '') + (extra ? '<div class="btns mt" style="justify-content:center">' + extra + '</div>' : '') + '</div>'; }
function typeBadge(tp) { var c = { Winget: 'info', MSStore: 'info', Download: 'warn', Script: 'err', GitHub: 'warn' }[tp] || ''; return '<span class="badge ' + c + '">' + esc(tp) + '</span>'; }
function riskBadge(r) { var c = { safe: 'ok', confirm: 'warn', danger: 'err' }[r] || ''; return '<span class="badge ' + c + '">' + esc(t(r || 'safe')) + '</span>'; }
function copyText(s) { try { navigator.clipboard.writeText(s).then(function () { toast(t('Copied.'), 'ok'); }); } catch (e) { toast(s, 'info', 12000); } }
function download(name, text) {
  var b = new Blob([text], { type: 'application/json;charset=utf-8' }), u = URL.createObjectURL(b), a = document.createElement('a');
  a.href = u; a.download = name; document.body.appendChild(a); a.click(); setTimeout(function () { URL.revokeObjectURL(u); a.parentNode.removeChild(a); }, 500);
}
function readFile(accept) {
  return new Promise(function (resolve) {
    var i = document.createElement('input'); i.type = 'file'; i.accept = accept || '';
    i.onchange = function () { var f = i.files && i.files[0]; if (!f) { resolve(null); return; } if (f.size > 8 * 1024 * 1024) { toast('> 8 MB', 'err'); resolve(null); return; } var r = new FileReader(); r.onload = function () { resolve({ name: f.name, text: String(r.result || '') }); }; r.onerror = function () { resolve(null); }; r.readAsText(f); };
    i.click();
  });
}
function appTile(a, sel, extra) {
  var inst = S.installed ? S.installed[low(a.ID)] : undefined;
  return '<div class="tile ' + (sel ? 'sel' : '') + '" data-a="selApp" data-id="' + esc(a.ID) + '" title="' + esc(a.Name + (a.Description ? '\n' + a.Description : '') + '\n' + a.ID) + '">' +
    '<div class="av" style="background:' + hashCol(a.Name) + '">' + esc(initials(a.Name)) + '</div><div class="tx"><div class="nm">' + esc(a.Name) + '</div>' + (a.Description ? '<div class="ds dd">' + esc(a.Description) + '</div>' : '') + '<div class="ds mono">' + esc(a.ID) + '</div></div>' +
    '<div class="row nw" style="gap:5px">' + (inst === true ? '<span class="badge ok">' + ico('check') + '</span>' : (inst === false ? '<span class="badge">&#x2014;</span>' : '')) + typeBadge(a.Type) +
    (extra || '') + '</div></div>';
}
/* ------------------------------------------------------ question dialogs --- */
/* Web UI = everything UI: a classic question (Read-Host) is shown as a dialog built from the screen
   the classic code just drew (title, text, [x] check boxes, [K] options, numbered lists, YES / Y-N
   confirmations, text input). The console output stays available under "Details". */
var ASK_WORDS = ['YES', 'DELETE', 'MIRROR', 'RESET'];
function askColor(c) { return { Green: 'ok', Red: 'err', Yellow: 'warn', DarkYellow: 'warn', Magenta: 'acc', Cyan: 'acc', DarkGray: 'muted', Gray: 'muted' }[c] || ''; }
function parseScreen(scr, ptext) {
  var r = { title: '', info: [], checks: [], opts: [], list: [], word: '', yn: false, input: false, enter: '', label: '', noKey: false };
  var ls = scr.map(function (l) { return { t: String(l.t || '').replace(/\s+$/, ''), c: l.c || '', k: l.k || '' }; });
  ls = ls.filter(function (l) { return !/^=+$/.test(l.t.trim()) && !/ITToolBox v\d[\d.]* \| /.test(l.t) && l.k !== 'echo'; });
  while (ls.length && !ls[ls.length - 1].t.trim()) { ls.pop(); }
  if (ls.length) {
    var last = ls[ls.length - 1].t.trim();
    if (/:$/.test(last) && last.length < 140 && !/^\[/.test(last)) { ls.pop(); if (!/^(Option|Opci[o\u00f3]n|Opcion):?$/i.test(last)) { r.label = last.replace(/:$/, ''); } }
  }
  var sep = function (s) { return /^-{6,}$/.test(s.trim()); }, seen = {};
  for (var i = 0; i < ls.length; i++) {
    var s = ls[i].t, tr = s.trim();
    if (!tr || sep(tr)) { continue; }
    if (!r.title && i + 1 < ls.length && sep(ls[i + 1].t) && !/^\[/.test(tr)) { r.title = tr; continue; }
    var m = /^\[(\d{1,3})\]\s*\[(x|X|\*| )\]\s*(.+)$/.exec(tr);
    if (m) { r.checks.push({ k: m[1], on: m[2] !== ' ', label: m[3].replace(/\s{2,}/g, '  ') }); seen[m[1]] = 1; continue; }
    if (/^\[[^\]]{1,24}\]/.test(tr)) {
      var re = /\[([^\]]{1,24})\]\s*([^\[]*)/g, x;
      while ((x = re.exec(tr)) !== null) {
        var k = x[1].trim(), lab = x[2].trim().replace(/\s{3,}.*$/, '');
        if (/^No\.?$/i.test(k)) { r.noKey = true; continue; }
        if (/[-\/]/.test(k) || / /.test(k) || /^[xX* ]$/.test(k)) { continue; }
        if (seen[k.toUpperCase()]) { continue; }
        seen[k.toUpperCase()] = 1;
        var o = { k: k, label: lab || k };
        if (/\(ENTER\)|ENTER\)/i.test(lab)) { r.enter = k; o.label = lab.replace(/\s*\(ENTER\)/i, ''); }
        r.opts.push(o);
      }
      continue;
    }
    m = /^(\d{1,3})\.\s+(.+)$/.exec(tr);
    if (m) { r.list.push({ k: m[1], label: m[2] }); continue; }
    r.info.push({ t: tr, c: ls[i].c, k: ls[i].k });
  }
  var q = (ptext || '') + ' ' + r.label;
  for (var w = 0; w < ASK_WORDS.length; w++) { if (new RegExp('\\b' + ASK_WORDS[w] + '\\b').test(q)) { r.word = ASK_WORDS[w]; break; } }
  if (/\((y|s)\/n\)|\[(y|s)\/n\]|\b(y|s)\/N\b/i.test(q)) { r.yn = true; r.word = ''; }
  var asksValue = /\b(name|url|path|id|value|text|port|folder|file|key|model|mac|ip|nombre|ruta|valor|puerto|carpeta|archivo|clave|modelo)\b/i.test(q) || /'q'/.test(q);
  if (!r.word && !r.yn && (asksValue || r.noKey || (!r.opts.length && !r.list.length && !r.checks.length))) { r.input = true; }
  return r;
}
var Ask = {
  el: null, c: null,
  kind: function (o) {
    var l = (o.label + ' ' + o.k).toLowerCase();
    if (/^(v|q)$/i.test(o.k) || /\b(back|cancel|volver|cancelar|quit|salir)\b/.test(l)) { return 'ghost'; }
    if (/\b(delete|remove|kill|reset|uninstall|mirror|espejo|borrar|eliminar|desinstalar|factory)\b/.test(l)) { return 'danger'; }
    return '';
  },
  pending: [],
  open: function (c, p) {
    if (Ask.el && Ask.c && Ask.c !== c) { Ask.pending = Ask.pending.filter(function (x) { return x.c !== c; }); Ask.pending.push({ c: c, p: p }); return; }   // one dialog at a time
    var d = parseScreen(c.scr || [], p.text);
    Ask.c = c;
    if (!Ask.el) {
      Ask.el = document.createElement('div'); Ask.el.className = 'ov ask';
      Ask.el.addEventListener('click', Ask.click);
      Ask.el.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' && e.target.id !== 'akIn') { return; }
        if (e.key === 'Enter') { e.preventDefault(); var b = Ask.el.querySelector('.mf .pri, .mf .danger'); if (b) { b.click(); } }
        if (e.key === 'Escape') { var g = Ask.el.querySelector('.mf [data-back]'); if (g) { g.click(); } }
      });
      $('#layer').appendChild(Ask.el);
    }
    if (Ask.el.innerHTML) { Ask.el.classList.add('again'); }
    Ask.el.classList.remove('busy');
    var title = d.title || c.title, body = '', foot = [], left = [];
    var infoHtml = d.info.slice(-14).map(function (l) { var cl = askColor(l.c); return '<div class="ai ' + cl + '">' + esc(l.t) + '</div>'; }).join('');
    if (infoHtml) { body += '<div class="ainfo">' + infoHtml + '</div>'; }
    var qtext = p.text || d.label;
    if (qtext && (d.word || d.yn || d.input)) { body += '<p class="aq">' + esc(qtext.replace(/\s*\((y|s)\/n\)\s*$/i, '').replace(/\s*\((YES|DELETE|MIRROR|RESET)\)\s*$/, '').replace(/\s*(Type|Escribe)\s+(YES|DELETE|MIRROR|RESET)\s*$/i, '').replace(/^\s*(Type|Escribe)\s+(YES|DELETE|MIRROR|RESET)\s+(to|para)\s+(.)(.*)$/i, function (m0, a1, a2, a3, c1, rest) { return c1.toUpperCase() + rest + '?'; })) + '</p>'; }
    if (d.checks.length) {
      body += '<div class="achk">' + d.checks.map(function (x) { return '<label class="sw" data-ak="' + esc(x.k) + '"><input type="checkbox" ' + (x.on ? 'checked' : '') + '><i></i><span>' + esc(x.label) + '</span></label>'; }).join('') + '</div>';
    }
    if (d.list.length) {
      body += '<div class="alist">' + d.list.map(function (x) { return '<button class="aopt" data-ak="' + esc(x.k) + '"><b>' + esc(x.k) + '</b><span>' + esc(x.label) + '</span></button>'; }).join('') + '</div>';
    }
    var numOpts = d.opts.filter(function (o) { return /^\d+$/.test(o.k); }), keyOpts = d.opts.filter(function (o) { return !/^\d+$/.test(o.k); });
    if (numOpts.length && !d.checks.length) {
      body += '<div class="alist">' + numOpts.map(function (o) { return '<button class="aopt ' + Ask.kind(o) + '" data-ak="' + esc(o.k) + '"><b>' + esc(o.k) + '</b><span>' + esc(o.label) + '</span></button>'; }).join('') + '</div>';
    } else { keyOpts = numOpts.concat(keyOpts); }
    var longOpts = keyOpts.filter(function (o) { return Ask.kind(o) !== 'ghost' && o.label.length > 24 && !(d.enter && o.k === d.enter); });
    if (longOpts.length) { longOpts = keyOpts.filter(function (o) { return Ask.kind(o) !== 'ghost' && !(d.enter && o.k === d.enter); }); }
    if (longOpts.length) {
      body += '<div class="alist">' + longOpts.map(function (o) { return '<button class="aopt ' + Ask.kind(o) + '" data-ak="' + esc(o.k) + '"><b>' + esc(o.k) + '</b><span>' + esc(o.label) + '</span></button>'; }).join('') + '</div>';
      keyOpts = keyOpts.filter(function (o) { return longOpts.indexOf(o) < 0; });
    }
    if (d.input) { body += '<input class="in" id="akIn" type="' + (p.secret ? 'password' : 'text') + '" autocomplete="off" placeholder="' + esc(d.noKey ? t('Number or option') : t('Type your answer')) + '">'; }
    if (d.word) {
      left.push('<button class="btn ghost" data-ak="" data-back="1">' + esc(t('Cancel')) + '</button>');
      foot.push('<button class="btn danger" data-ak="' + d.word + '">' + ico('check') + esc(d.word === 'YES' ? t('Confirm') : t('Confirm') + ' (' + d.word + ')') + '</button>');
    } else if (d.yn) {
      left.push('<button class="btn ghost" data-ak="N" data-back="1">' + esc(t('No')) + '</button>');
      foot.push('<button class="btn pri" data-ak="Y">' + ico('check') + esc(t('Yes')) + '</button>');
    }
    keyOpts.forEach(function (o) {
      var k = Ask.kind(o), isEnter = d.enter && o.k === d.enter;
      var h = '<button class="btn ' + (isEnter ? 'pri' : k) + '" data-ak="' + esc(isEnter ? '' : o.k) + '"' + (k === 'ghost' ? ' data-back="1"' : '') + '>' + esc(o.label) + '</button>';
      if (k === 'ghost') { left.push(h); } else { foot.push(h); }
    });
    if (d.input) { foot.push('<button class="btn pri" data-ak="__in">' + esc(t('OK')) + '</button>'); if (!left.length && !d.word && !d.yn) { left.push('<button class="btn ghost" data-ak="" data-back="1">' + esc(t('Skip / back')) + '</button>'); } }
    if (!foot.length && !left.length && !d.checks.length && !d.list.length && !numOpts.length) { foot.push('<button class="btn pri" data-ak="">' + esc(t('Continue')) + '</button>'); }
    var tools = (Job.list().filter(function (x) { return x.state === 'running'; }).length > 1 ? '<span class="badge info">' + esc(c.title) + '</span>' : '') + '<button class="btn sm ghost" data-ax="det">' + ico('term') + esc(t('Details')) + '</button><button class="btn sm ghost" data-ax="stop">' + ico('stop') + esc(t('Cancel task')) + '</button>';
    Ask.el.innerHTML = '<div class="modal" role="dialog" aria-modal="true"><div class="mh">' + ico('info') + '<h3>' + esc(title) + '</h3><span class="muted small">' + esc(c.title !== title ? c.title : '') + '</span></div>' +
      '<div class="mb">' + body + '</div><div class="mf"><div class="row nw" style="gap:6px">' + tools + left.join('') + '</div><div class="sp"></div>' + foot.join('') + '</div></div>';
    var inp = Ask.el.querySelector('#akIn');
    setTimeout(function () { if (inp) { inp.focus(); } else { var b = Ask.el.querySelector('.mf .pri, .mf .danger, .aopt'); if (b) { b.focus(); } } }, 30);
  },
  click: function (e) {
    var x = e.target.closest('[data-ax]');
    if (x) {
      var a = x.getAttribute('data-ax'), c = Ask.c;
      if (a === 'det' && c) { Ask.close(); c.el.classList.remove('ui'); c.pid = null; Job.show(c); c.term.scrollTop = c.term.scrollHeight; }
      if (a === 'stop' && c) { var cb = c.el.querySelector('[data-j=cancel]'); if (cb) { cb.click(); } Ask.close(); }
      return;
    }
    var b = e.target.closest('[data-ak]'); if (!b || !Ask.c) { return; }
    if (b.tagName === 'LABEL') { e.preventDefault(); }
    var v = b.getAttribute('data-ak');
    if (v === '__in') { v = (Ask.el.querySelector('#akIn') || { value: '' }).value; }
    Ask.busy();
    Job.send(Ask.c, v);
  },
  busy: function () { if (!Ask.el) { return; } Ask.el.classList.add('busy'); Ask.el.querySelectorAll('button,input').forEach(function (b) { b.disabled = true; }); },
  close: function () {
    if (Ask.el && Ask.el.parentNode) { Ask.el.parentNode.removeChild(Ask.el); } Ask.el = null; Ask.c = null;
    while (Ask.pending.length) { var n = Ask.pending.shift(); if (n.c.pid === n.p.id && !n.c.closed && n.c.state === 'running') { Ask.open(n.c, n.p); break; } }
  }
};
function jobStatusHtml(c, done) {
  var ls = (c.scr || []).concat([]).map(function (l) { return { t: String(l.t || '').trim(), c: l.c }; })
    .filter(function (l) { return l.t && !/^[=\-]{6,}$/.test(l.t) && !/ITToolBox v\d/.test(l.t) && !/^(Option|Opci[o\u00f3]n):?$/i.test(l.t); });
  if (done && c.allMsgs && c.allMsgs.length) { ls = c.allMsgs; }
  ls = ls.slice(done ? -8 : -5);
  return ls.map(function (l) { return '<div class="ai ' + askColor(l.c) + '">' + esc(l.t) + '</div>'; }).join('') || '<div class="ai muted">' + esc(t('Working...')) + '</div>';
}

/* ================================================================ PAGES === */
var PAGES = {};
var A = {}; /* click actions: data-a="name" */

/* ----------------------------------------------------------- dashboard --- */
PAGES.dashboard = {
  render: function () {
    var s = st(), m = s.meta || {}, h = (s.svc || {}).http || {}, ai = s.ai || {}, sy = s.sync || {};
    var prov = arr(ai.providers).filter(function (p) { return p.Active; })[0];
    var kpi = function (v, l, ic, pg) { return '<div class="card kpi" data-a="go" data-p="' + pg + '"><div class="v">' + v + '</div><div class="l">' + esc(l) + '</div>' + ico(ic, 'bgi') + '</div>'; };
    var hist = S.hist.length ? S.hist.map(function (x) {
      var c = { done: 'ok', error: 'err', cancelled: 'warn' }[x.state] || '';
      return '<div class="row" style="padding:7px 0;border-bottom:1px solid var(--line)"><span class="led ' + c + '"></span><span class="trunc" style="flex:1">' + esc(x.title) + '</span><span class="muted small mono">' + fmtTime(x.ms) + '</span><span class="muted small">' + x.at.toTimeString().slice(0, 5) + '</span></div>';
    }).join('') : '<div class="muted">' + esc(t('No tasks yet in this session.')) + '</div>';
    return '<div class="grid g5">' + kpi(apps().length, t('Apps'), 'box', 'install') + kpi(cats().length, t('Categories'), 'tag', 'catalog') + kpi(packs().length, t('Packs'), 'layers', 'catalog') +
      kpi(arr(s.scripts).length, t('Scripts'), 'code', 'scripts') + kpi(arr(s.wol && s.wol.devices).length, t('Devices'), 'power', 'wol') + '</div>' +
      '<div class="grid g3 mt">' +
      '<div class="card"><h3>' + ico('zap') + esc(t('Quick actions')) + '</h3><div class="sub">&nbsp;</div><div class="qa">' +
      '<button data-a="go" data-p="install">' + ico('download') + '<b>' + esc(t('Install apps')) + '</b><small>' + esc(t('from the catalog')) + '</small></button>' +
      '<button data-a="upgAll">' + ico('refresh') + '<b>' + esc(t('Update all')) + '</b><small>' + 'winget' + '</small></button>' +
      '<button data-a="syncDefault">' + ico('globe') + '<b>' + esc(t('Sync now')) + '</b><small>' + esc(t('default source')) + '</small></button>' +
      '<button data-a="go" data-p="wol">' + ico('power') + '<b>' + esc(t('Wake devices')) + '</b><small>' + esc(t('Wake on LAN')) + '</small></button>' +
      '<button data-a="go" data-p="scripts">' + ico('code') + '<b>' + esc(t('Run a script')) + '</b><small>' + esc(t('library')) + '</small></button>' +
      '<button data-a="go" data-p="ai">' + ico('spark') + '<b>' + esc(t('AI Mode')) + '</b><small>' + esc(t('natural language')) + '</small></button></div></div>' +
      '<div class="card"><h3>' + ico('cpu') + esc(t('System information')) + '</h3><div class="sub">&nbsp;</div><dl class="kv">' +
      '<dt>PowerShell</dt><dd>' + esc(m.edition || '') + '</dd>' +
      '<dt>' + esc(t('Administrator')) + '</dt><dd>' + (m.admin ? '<span class="badge ok">' + esc(t('yes')) + '</span>' : '<span class="badge err">' + esc(t('no')) + '</span>') + '</dd>' +
      '<dt>' + esc(t('Package manager')) + '</dt><dd>' + esc(m.pkgMgr || '') + ' ' + (m.pkgOk ? '<span class="badge ok">' + esc(t('available')) + '</span>' : '<span class="badge err">' + esc(t('not available')) + '</span>') + '</dd>' +
      '<dt>' + esc(t('Persistence')) + '</dt><dd>' + esc(m.persist ? t('in the script file') : t('memory only (console mode)')) + '</dd>' +
      '<dt>' + esc(t('Script file')) + '</dt><dd class="mono small">' + esc(m.scriptPath || '-') + '</dd></dl></div>' +
      '<div class="card"><h3>' + ico('server') + esc(t('Services')) + '</h3><div class="sub">&nbsp;</div><dl class="kv">' +
      '<dt>' + esc(t('HTTP server')) + '</dt><dd>' + (h.Running ? '<span class="badge ok">' + esc(t('Running')) + '</span> <span class="mono small">:' + esc(h.Port) + '</span>' : '<span class="badge">' + esc(t('Stopped')) + '</span>') + '</dd>' +
      '<dt>' + esc(t('AI')) + '</dt><dd>' + (prov ? esc(prov.Name) + ' \u00b7 <span class="mono small">' + esc(prov.Model || '-') + '</span>' : '<span class="muted">' + esc(t('not configured')) + '</span>') + '</dd>' +
      '<dt>' + esc(t('Default source')) + '</dt><dd class="small trunc" title="' + esc(sy.DefaultUrl) + '">' + esc(sy.DefaultUrl || '-') + '</dd>' +
      '<dt>' + esc(t('Last sync')) + '</dt><dd>' + esc(sy.LastSync || t('never')) + '</dd>' +
      '<dt>' + esc(t('Startup sync')) + '</dt><dd>' + (sy.StartupEnabled ? '<span class="badge ok">' + esc(sy.StartupMode) + '</span>' : '<span class="badge">' + esc(t('off')) + '</span>') + '</dd></dl></div>' +
      '</div><div class="card mt"><h3>' + ico('clock') + esc(t('Recent tasks')) + '</h3><div class="sub">&nbsp;</div>' + hist + '</div>';
  }
};
A.go = function (el) { go(el.getAttribute('data-p')); };
A.upgAll = function () { job('upgrades.all', {}, t('Update all')); };
A.syncDefault = function () { job('sync.run', { source: '' }, t('Sync from the default source'), { keepOpen: true }); };

/* ------------------------------------------------------------- install --- */
/* Install and Uninstall share the list engine; each has its own filters and selection. */
function MK() { return S.page === 'uninstall' ? 'uninst' : 'install'; }
function FK(k) { return S.page === 'uninstall' ? 'u' + k : k; }
function F(k) { return S.f[FK(k)]; }
function filteredApps() {
  var q = norm(F('q')), c = F('cat'), tp = F('type'), inst = F('inst');
  return apps().filter(function (a) {
    if (c && a.Category !== c) { return false; }
    if (tp && a.Type !== tp) { return false; }
    if (inst && S.installed) { var v = S.installed[low(a.ID)]; if (inst === 'yes' && v !== true) { return false; } if (inst === 'no' && v === true) { return false; } }
    if (q && norm(a.Name + ' ' + a.ID + ' ' + a.Category + ' ' + (a.Description || '')).indexOf(q) < 0) { return false; }
    return true;
  }).sort(byName);
}
function installList() {
  var list = filteredApps(), sel = S.sel[MK()];
  if (!apps().length) { return emptyBox('box', t('The catalog is empty'), t('Add apps in Catalog or sync a catalog from Data and sync.'), btn(t('Add app'), 'go', { kind: 'pri', data: 'data-p="catalog"', ic: 'plus' }) + btn(t('Sync now'), 'syncDefault', { ic: 'globe' })); }
  if (!list.length) { return emptyBox('filter', t('No apps match the filters.'), ''); }
  var groups = {};
  list.forEach(function (a) { (groups[a.Category] = groups[a.Category] || []).push(a); });
  return Object.keys(groups).sort().map(function (g) {
    return '<div class="group"><h4>' + esc(g) + ' <span class="badge">' + groups[g].length + '</span><span class="ln"></span><button class="btn ghost sm" data-a="selGroup" data-c="' + esc(g) + '">' + esc(t('Select all')) + '</button></h4><div class="tiles ' + (S.cfg.view === 'list' ? 'list' : '') + '">' +
      groups[g].map(function (a) { return appTile(a, !!sel[low(a.ID)]); }).join('') + '</div></div>';
  }).join('');
}
function installBulk() {
  var k = MK(), n = selKeys(k).length;
  if (!n) { return ''; }
  var acts = k === 'uninst' ? btn(t('Uninstall selected'), 'uninstSel', { kind: 'danger', ic: 'trash' }) + btn(t('On other PCs'), 'remoteSel', { ic: 'globe', data: 'data-v="Uninstall"' })
    : btn(t('Install selected'), 'instSel', { kind: 'pri', ic: 'download' }) + btn(t('On other PCs'), 'remoteSel', { ic: 'globe', data: 'data-v="Install"' }) + btn(t('Add to pack'), 'addToPack', { ic: 'layers' });
  return '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + acts + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="' + k + '"' }) + '</div>';
}
function filtersBar() {
  var types = uniq(apps().map(function (a) { return a.Type; })).sort();
  return '<div class="row mb"><input class="in" id="fq" placeholder="' + esc(t('Search apps...')) + '" value="' + esc(F('q')) + '" style="max-width:320px">' +
    '<select class="in" id="fcat" style="max-width:220px"><option value="">' + esc(t('All')) + ' (' + esc(t('Categories')) + ')</option>' + cats().map(function (c) { return '<option ' + (F('cat') === c.Name ? 'selected' : '') + '>' + esc(c.Name) + '</option>'; }).join('') + '</select>' +
    '<select class="in" id="ftype" style="max-width:160px"><option value="">' + esc(t('All types')) + '</option>' + types.map(function (x) { return '<option ' + (F('type') === x ? 'selected' : '') + '>' + esc(x) + '</option>'; }).join('') + '</select>' +
    (S.installed ? '<select class="in" id="finst" style="max-width:170px"><option value="">' + esc(t('Status')) + ': ' + esc(t('any')) + '</option><option value="yes" ' + (F('inst') === 'yes' ? 'selected' : '') + '>' + esc(t('installed')) + '</option><option value="no" ' + (F('inst') === 'no' ? 'selected' : '') + '>' + esc(t('not installed')) + '</option></select>' : '') +
    '<div class="sp"></div>' +
    seg('view', [['grid', '\u25a6'], ['list', '\u2630']], S.cfg.view) + btn(t('Select visible'), 'selVisible', { kind: 'ghost', sm: 1 }) + '</div>';
}
function mountFilters() {
  var q = $('#fq'); if (q) { q.addEventListener('input', debounce(function () { S.f[FK('q')] = q.value; rerenderPart('ilist', installList()); }, 120)); }
  var bind = function (id, k) { var e = $('#' + id); if (e) { e.addEventListener('change', function () { S.f[FK(k)] = e.type === 'checkbox' ? e.checked : e.value; rerenderPart('ilist', installList()); }); } };
  bind('fcat', 'cat'); bind('ftype', 'type'); bind('finst', 'inst');
}
function packCards(uninstall) {
  if (!packs().length) { return emptyBox('layers', t('No packs yet.'), '', btn(t('New pack'), 'packNew', { kind: 'pri', ic: 'plus' })); }
  return '<div class="grid g3">' + packs().map(function (p) {
    var names = arr(p.Apps).map(function (a) { return a.Name; });
    return '<div class="card"><h3>' + ico('layers') + esc(p.Name) + '</h3><div class="sub">' + names.length + ' ' + esc(t('apps')) + '</div><div class="muted small" style="min-height:38px">' + esc(names.slice(0, 8).join(', ')) + (names.length > 8 ? ' \u2026' : '') + '</div>' +
      '<div class="btns mt">' + (uninstall ? btn(t('Uninstall pack'), 'packUninst', { sm: 1, kind: 'danger', ic: 'trash', data: 'data-n="' + esc(p.Name) + '"' }) : btn(t('Install pack'), 'packInst', { kind: 'pri', sm: 1, ic: 'download', data: 'data-n="' + esc(p.Name) + '"' })) +
      btn(t('View'), 'packView', { sm: 1, kind: 'ghost', data: 'data-n="' + esc(p.Name) + '"' }) + '</div></div>';
  }).join('') + '</div>';
}
function tabBar(key, list) { return '<div class="tabs">' + list.map(function (x) { return '<button data-a="tab" data-k="' + key + '" data-v="' + x[0] + '" class="' + (S.f[key] === x[0] ? 'on' : '') + '">' + esc(t(x[1])) + '<b>' + x[2] + '</b></button>'; }).join('') + '</div>'; }
PAGES.install = {
  render: function () {
    var tab = S.f.tab;
    var tabs = tabBar('tab', [['apps', 'Apps', apps().length], ['packs', 'Packs', packs().length], ['cats', 'Categories', cats().length]]);
    var head = hdr(t('Install applications'), 'winget' + ' \u00b7 ' + apps().length + ' ' + esc(t('apps')), btn(t('Check installed'), 'checkInst', { ic: 'check' }) + btn(t('Inventory report'), 'invGo', { ic: 'layers' }) + btn(t('Install from a script'), 'srcRun', { ic: 'code', data: 'data-m="Install"' }));
    if (tab === 'packs') { return head + tabs + packCards(false); }
    if (tab === 'cats') {
      return head + tabs + (cats().length ? '<div class="grid g3">' + cats().map(function (c) {
        return '<div class="card"><h3>' + ico('tag') + esc(c.Name) + '</h3><div class="sub">' + c.Count + ' ' + esc(t('apps')) + '</div>' + btn(t('Install the whole category'), 'catInst', { kind: 'pri', sm: 1, ic: 'download', data: 'data-n="' + esc(c.Name) + '"' }) + '</div>';
      }).join('') + '</div>' : emptyBox('tag', t('The catalog is empty'), ''));
    }
    return head + tabs + filtersBar() + '<div id="ilist">' + installList() + '</div><div id="ibulk">' + installBulk() + '</div>';
  },
  mount: mountFilters
};
PAGES.uninstall = {
  render: function () {
    var tab = S.f.utab;
    var tabs = tabBar('utab', [['apps', 'Apps', apps().length], ['packs', 'Packs', packs().length]]);
    var head = hdr(t('Uninstall applications'), 'winget', btn(t('Check installed'), 'checkInst', { ic: 'check', kind: S.installed ? '' : 'pri' }) + btn(t('Uninstall with a script'), 'srcRun', { ic: 'code', data: 'data-m="Uninstall"' }));
    if (tab === 'packs') { return head + tabs + packCards(true); }
    var note = S.installed ? '' : '<div class="note mb">' + esc(t('Press "Check installed" to list only the apps installed on this PC.')) + '</div>';
    return head + tabs + note + filtersBar() + '<div id="ilist">' + installList() + '</div><div id="ibulk">' + installBulk() + '</div>';
  },
  mount: mountFilters
};
function refreshInstallBits() { rerenderPart('ilist', installList()); rerenderPart('ibulk', installBulk()); }
A.tab = function (el) { S.f[el.getAttribute('data-k')] = el.getAttribute('data-v'); render(); };
A.selApp = function (el) { var s = S.sel[MK()], id = low(el.getAttribute('data-id')); s[id] = !s[id]; el.classList.toggle('sel', !!s[id]); rerenderPart('ibulk', installBulk()); };
A.selGroup = function (el) { var s = S.sel[MK()], g = el.getAttribute('data-c'); var l = filteredApps().filter(function (a) { return a.Category === g; }); var all = l.every(function (a) { return s[low(a.ID)]; }); l.forEach(function (a) { s[low(a.ID)] = !all; }); refreshInstallBits(); };
A.selVisible = function () { var s = S.sel[MK()], l = filteredApps(); var all = l.length && l.every(function (a) { return s[low(a.ID)]; }); l.forEach(function (a) { s[low(a.ID)] = !all; }); refreshInstallBits(); };
A.clearSel = function (el) { S.sel[el.getAttribute('data-k')] = {}; render(true); };
A.srcRun = function (el) { var m = el.getAttribute('data-m'); job('scriptsource.run', { mode: m }, m === 'Uninstall' ? t('Uninstall with a script') : t('Install from a script'), { max: true, keepOpen: true }); };
function selectedApps() { return selKeys(MK()).map(findApp).filter(Boolean); }
function appListHtml(list) { return '<div class="tiles list" style="max-height:46vh;overflow:auto">' + list.map(function (a) { return '<div class="tile" style="cursor:default"><div class="av" style="background:' + hashCol(a.Name) + '">' + esc(initials(a.Name)) + '</div><div class="tx"><div class="nm">' + esc(a.Name) + '</div><div class="ds">' + esc(a.Description || a.ID) + '</div></div>' + typeBadge(a.Type) + '</div>'; }).join('') + '</div>'; }
function doInstall(list, uninstall) {
  if (!list.length) { return; }
  var ask = uninstall || S.cfg.confirmInstall;
  var p = ask ? confirmBox(uninstall ? t('Confirm uninstall') : t('Confirm install'), '<p>' + esc(uninstall ? t('These apps will be uninstalled:') : t('These apps will be installed:')) + '</p>' + appListHtml(list), { danger: uninstall, ok: uninstall ? t('Uninstall') : t('Install') }) : Promise.resolve(true);
  p.then(function (ok) {
    if (!ok) { return; }
    var k = uninstall ? 'uninst' : 'install';
    job(uninstall ? 'app.uninstall' : 'app.install', { ids: list.map(function (a) { return a.ID; }) }, (uninstall ? t('Uninstall') : t('Install')) + ': ' + list.map(function (a) { return a.Name; }).join(', ')).then(function () { S.sel[k] = {}; if (S.page === 'install' || S.page === 'uninstall') { refreshInstallBits(); } });
  });
}
A.instSel = function () { doInstall(selectedApps(), false); };
A.uninstSel = function () { doInstall(selectedApps(), true); };
A.checkInst = function () {
  job('app.status', {}, t('Check installed'), { silent: true }).then(function (r) {
    if (r.state === 'done' && r.result) { S.installed = {}; Object.keys(r.result).forEach(function (k) { S.installed[low(k)] = !!r.result[k]; }); render(true); toast(t('Task finished.'), 'ok'); }
    else if (r.state === 'error') { toast(r.error || t('Task failed.'), 'err'); }
  });
};
A.catInst = function (el) { var n = el.getAttribute('data-n'); var l = apps().filter(function (a) { return a.Category === n; }); confirmBox(t('Install the whole category'), '<p><b>' + esc(n) + '</b></p>' + appListHtml(l)).then(function (ok) { if (ok) { job('category.install', { name: n }, t('Install') + ': ' + n); } }); };
function packByName(n) { return packs().filter(function (p) { return p.Name === n; })[0]; }
A.packInst = function (el) { var p = packByName(el.getAttribute('data-n')); if (!p) { return; } confirmBox(t('Install pack') + ': ' + p.Name, appListHtml(arr(p.Apps))).then(function (ok) { if (ok) { job('pack.install', { name: p.Name }, t('Install pack') + ': ' + p.Name); } }); };
A.packUninst = function (el) { var p = packByName(el.getAttribute('data-n')); if (!p) { return; } confirmBox(t('Uninstall pack') + ': ' + p.Name, appListHtml(arr(p.Apps)), { danger: true, typeYes: true, ok: t('Uninstall') }).then(function (ok) { if (ok) { job('pack.uninstall', { name: p.Name }, t('Uninstall pack') + ': ' + p.Name); } }); };
A.packView = function (el) { var p = packByName(el.getAttribute('data-n')); if (p) { modal({ title: p.Name, body: appListHtml(arr(p.Apps)) }); } };
A.addToPack = function () {
  var list = selectedApps(); if (!list.length) { return; }
  promptBox(t('Add to pack'), t('Choose a pack') + ' (' + t('or type a new one') + ')', '', { list: packs().map(function (p) { return p.Name; }) }).then(function (n) {
    if (!n) { return; }
    var p = packByName(n), ids = list.map(function (a) { return a.ID; });
    var chain = p ? Promise.resolve() : quick('pack.create', { name: n });
    chain.then(function () {
      var cur = p ? arr(p.Apps).map(function (a) { return a.ID; }) : [];
      return quick('pack.setApps', { name: n, ids: uniq(cur.concat(ids)) }, t('Added to the pack.'));
    }).then(function () { S.sel.install = {}; loadState(); });
  });
};

/* ------------------------------------------------------------- updates --- */
PAGES.updates = {
  render: function () {
    var u = S.upgrades, n = selKeys('upg').length;
    var right = btn(t('Find pending updates'), 'upgList', { ic: 'search' }) + btn(t('Update all'), 'upgAll', { kind: 'pri', ic: 'refresh' }) + btn(t('Second pass without admin'), 'upgUser', { ic: 'shield' });
    var body;
    if (!u) { body = emptyBox('refresh', t('Pending updates'), t('Press "Find pending updates" to read the list from the package manager.'), btn(t('Find pending updates'), 'upgList', { kind: 'pri', ic: 'search' })); }
    else if (!u.length) { body = emptyBox('check', t('Nothing pending.'), ''); }
    else {
      body = '<div class="wrap"><table class="tbl"><thead><tr><th style="width:36px"><input type="checkbox" class="chk" id="upgAllChk" ' + (n === u.length ? 'checked' : '') + '></th><th>' + esc(t('Name')) + '</th><th>' + esc(t('ID')) + '</th></tr></thead><tbody>' +
        u.map(function (x) { var on = !!S.sel.upg[x.Id]; return '<tr class="' + (on ? 'sel' : '') + '"><td><input type="checkbox" class="chk" data-upg="' + esc(x.Id) + '" ' + (on ? 'checked' : '') + '></td><td>' + esc(x.Name) + '</td><td class="mono small">' + esc(x.Id) + '</td></tr>'; }).join('') +
        '</tbody></table></div>' + (n ? '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + btn(t('Force-install selected'), 'upgForce', { kind: 'pri', ic: 'download' }) + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="upg"' }) + '</div>' : '');
    }
    return hdr(t('Updates'), 'winget' + (u ? ' \u00b7 ' + u.length + ' ' + esc(t('pending upgrades')) : ''), right) + body;
  },
  mount: function () {
    $$('[data-upg]').forEach(function (c) { c.addEventListener('change', function () { S.sel.upg[c.getAttribute('data-upg')] = c.checked; render(true); }); });
    var all = $('#upgAllChk'); if (all) { all.addEventListener('change', function () { S.sel.upg = {}; if (all.checked) { arr(S.upgrades).forEach(function (x) { S.sel.upg[x.Id] = true; }); } render(true); }); }
  }
};
A.upgList = function () { job('upgrades.list', {}, t('Find pending updates'), { silent: true }).then(function (r) { if (r.state === 'done') { S.upgrades = arr(r.result); S.sel.upg = {}; if (S.page === 'updates') { render(true); } else { go('updates'); } } }); };
A.upgForce = function () { var ids = selKeys('upg'); if (ids.length) { job('upgrades.force', { ids: ids }, t('Force-install selected')).then(function () { S.upgrades = null; S.sel.upg = {}; render(true); }); } };
A.upgUser = function () { job('upgrades.user', {}, t('Second pass without admin')); };

/* ------------------------------------------------------------- catalog --- */
var APP_TYPES = ['Winget', 'MSStore', 'Download', 'Script', 'GitHub'];
var TEMPLATES = [['', '-'], ['/S', 'NSIS  /S'], ['/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-', 'Inno Setup'], ['/quiet /norestart', 'MSI / Generic'], ['/s /v"/qn"', 'InstallShield']];
function catalogApps() {
  var q = norm(S.f.cq), c = S.f.ccat;
  return apps().filter(function (a) { return (!c || a.Category === c) && (!q || norm(a.Name + ' ' + a.ID + ' ' + a.Category + ' ' + a.Type + ' ' + (a.Description || '')).indexOf(q) >= 0); })
    .sort(function (a, b) { return String(a.Category).localeCompare(String(b.Category)) || byName(a, b); });
}
function catalogTable() {
  var l = catalogApps();
  if (!apps().length) { return emptyBox('box', t('The catalog is empty'), t('Add apps in Catalog or sync a catalog from Data and sync.'), btn(t('Add app'), 'appAdd', { kind: 'pri', ic: 'plus' }) + btn(t('Search winget'), 'appSearch', { ic: 'search' })); }
  if (!l.length) { return emptyBox('filter', t('No apps match the filters.'), ''); }
  var allOn = l.every(function (a) { return S.sel.catalog[low(a.ID)]; });
  return '<div class="wrap"><table class="tbl"><thead><tr><th style="width:36px"><input type="checkbox" class="chk" id="catAll" ' + (allOn ? 'checked' : '') + '></th><th>' + esc(t('Name')) + '</th><th>' + esc(t('Category')) + '</th><th>' + esc(t('Type')) + '</th><th class="hide-m">' + esc(t('ID / URL')) + '</th><th class="hide-m">' + esc(t('Prerequisite')) + '</th><th></th></tr></thead><tbody>' +
    l.map(function (a) {
      var on = !!S.sel.catalog[low(a.ID)], pr = a.Prereq || {};
      return '<tr class="' + (on ? 'sel' : '') + '"><td><input type="checkbox" class="chk" data-cs="' + esc(a.ID) + '" ' + (on ? 'checked' : '') + '></td><td><b>' + esc(a.Name) + '</b>' + (a.Risk ? ' <span class="badge warn">' + esc(a.Risk) + '</span>' : '') + (a.Description ? '<div class="muted small trunc" style="max-width:420px" title="' + esc(a.Description) + '">' + esc(a.Description) + '</div>' : '') + '</td><td>' + esc(a.Category) + '</td><td>' + typeBadge(a.Type) +
        '</td><td class="mono small trunc hide-m" style="max-width:320px" title="' + esc(a.ID) + '">' + esc(a.ID) + '</td><td class="small hide-m">' + (pr.Type && pr.Type !== 'None' ? esc(pr.Type) + ': <span class="mono">' + esc(pr.ID) + '</span>' : '<span class="muted">-</span>') +
        '</td><td class="act">' + btn('', 'appEdit', { kind: 'ghost', sm: 1, ic: 'edit', data: 'data-id="' + esc(a.ID) + '"', title: t('Edit') }) + btn('', 'appDel', { kind: 'ghost', sm: 1, ic: 'trash', data: 'data-id="' + esc(a.ID) + '"', title: t('Delete') }) + '</td></tr>';
    }).join('') + '</tbody></table></div>';
}
function catalogBulk() {
  var n = selKeys('catalog').length; if (!n) { return ''; }
  return '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + btn(t('Move to category'), 'appMove', { ic: 'move' }) + btn(t('Add to pack'), 'catToPack', { ic: 'layers' }) + btn(t('Delete selected'), 'appDelSel', { kind: 'danger', ic: 'trash' }) + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="catalog"' }) + '</div>';
}
PAGES.catalog = {
  render: function () {
    var tab = S.f.ctab;
    var tabs = '<div class="tabs"><button data-a="tab" data-k="ctab" data-v="apps" class="' + (tab === 'apps' ? 'on' : '') + '">' + esc(t('Apps')) + '<b>' + apps().length + '</b></button>' +
      '<button data-a="tab" data-k="ctab" data-v="cats" class="' + (tab === 'cats' ? 'on' : '') + '">' + esc(t('Categories')) + '<b>' + cats().length + '</b></button>' +
      '<button data-a="tab" data-k="ctab" data-v="packs" class="' + (tab === 'packs' ? 'on' : '') + '">' + esc(t('Packs')) + '<b>' + packs().length + '</b></button></div>';
    var head = hdr(t('Catalog'), esc(t('Changes are saved in the script itself.')), btn(t('Search winget'), 'appSearch', { ic: 'search' }) + btn(t('Manual (URL / script)'), 'appAdd', { kind: 'pri', ic: 'plus' }));
    if (tab === 'cats') {
      return head + tabs + '<div class="row mb">' + btn(t('New category'), 'catNew', { kind: 'pri', ic: 'plus' }) + '</div>' + (cats().length ? '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Category')) + '</th><th>' + esc(t('Apps')) + '</th><th></th></tr></thead><tbody>' +
        cats().map(function (c) { return '<tr><td><b>' + esc(c.Name) + '</b></td><td>' + c.Count + '</td><td class="act">' + btn(t('Rename'), 'catRename', { sm: 1, kind: 'ghost', ic: 'edit', data: 'data-n="' + esc(c.Name) + '"' }) + btn(t('Delete'), 'catDelete', { sm: 1, kind: 'ghost', ic: 'trash', data: 'data-n="' + esc(c.Name) + '"' }) + '</td></tr>'; }).join('') +
        '</tbody></table></div>' : emptyBox('tag', t('The catalog is empty'), ''));
    }
    if (tab === 'packs') {
      return head + tabs + '<div class="row mb">' + btn(t('New pack'), 'packNew', { kind: 'pri', ic: 'plus' }) + '</div>' + (packs().length ? '<div class="grid g3">' + packs().map(function (p) {
        var names = arr(p.Apps).map(function (a) { return a.Name; });
        return '<div class="card"><h3>' + ico('layers') + esc(p.Name) + '</h3><div class="sub">' + names.length + ' ' + esc(t('apps')) + '</div><div class="muted small" style="min-height:38px">' + esc(names.slice(0, 10).join(', ')) + (names.length > 10 ? ' \u2026' : '') + '</div><div class="btns mt">' +
          btn(t('Edit apps'), 'packEdit', { sm: 1, kind: 'pri', ic: 'edit', data: 'data-n="' + esc(p.Name) + '"' }) + btn(t('Rename'), 'packRename', { sm: 1, data: 'data-n="' + esc(p.Name) + '"' }) + btn(t('Export'), 'packExport', { sm: 1, ic: 'download', data: 'data-n="' + esc(p.Name) + '"' }) + btn(t('Delete'), 'packDelete', { sm: 1, kind: 'danger', data: 'data-n="' + esc(p.Name) + '"' }) + '</div></div>';
      }).join('') + '</div>' : emptyBox('layers', t('No packs yet.'), ''));
    }
    return head + tabs + '<div class="row mb"><input class="in" id="cq" placeholder="' + esc(t('Search apps...')) + '" value="' + esc(S.f.cq) + '" style="max-width:320px"><select class="in" id="ccat" style="max-width:220px"><option value="">' + esc(t('All')) + '</option>' +
      cats().map(function (c) { return '<option ' + (S.f.ccat === c.Name ? 'selected' : '') + '>' + esc(c.Name) + '</option>'; }).join('') + '</select></div><div id="ctbl">' + catalogTable() + '</div><div id="cbulk">' + catalogBulk() + '</div>';
  },
  mount: function () {
    var q = $('#cq'); if (q) { q.addEventListener('input', debounce(function () { S.f.cq = q.value; rerenderPart('ctbl', catalogTable()); PAGES.catalog.bindTable(); }, 120)); }
    var c = $('#ccat'); if (c) { c.addEventListener('change', function () { S.f.ccat = c.value; rerenderPart('ctbl', catalogTable()); PAGES.catalog.bindTable(); }); }
    PAGES.catalog.bindTable();
  },
  bindTable: function () {
    $$('[data-cs]').forEach(function (c) { c.addEventListener('change', function () { S.sel.catalog[low(c.getAttribute('data-cs'))] = c.checked; c.closest('tr').classList.toggle('sel', c.checked); rerenderPart('cbulk', catalogBulk()); }); });
    var all = $('#catAll'); if (all) { all.addEventListener('change', function () { catalogApps().forEach(function (a) { S.sel.catalog[low(a.ID)] = all.checked; }); rerenderPart('ctbl', catalogTable()); rerenderPart('cbulk', catalogBulk()); PAGES.catalog.bindTable(); }); }
  }
};
function appForm(a, title) {
  a = a || { Name: '', ID: '', Type: 'Winget', Category: '', Params: '', Prereq: { Type: 'None', ID: '', Params: '' }, Description: '' };
  var pr = a.Prereq || { Type: 'None', ID: '', Params: '' };
  var opt = function (list, cur) { return list.map(function (x) { var v = Array.isArray(x) ? x[0] : x, l = Array.isArray(x) ? x[1] : x; return '<option value="' + esc(v) + '" ' + (String(cur) === String(v) ? 'selected' : '') + '>' + esc(l) + '</option>'; }).join(''); };
  var body = '<div class="form c2">' +
    '<label class="f">' + esc(t('Name')) + '<input class="in" name="Name" value="' + esc(a.Name) + '" autofocus></label>' +
    '<label class="f">' + esc(t('Category')) + '<input class="in" name="Category" list="catList" value="' + esc(a.Category) + '"><datalist id="catList">' + cats().map(function (c) { return '<option value="' + esc(c.Name) + '">'; }).join('') + '</datalist></label>' +
    '<label class="f">' + esc(t('Type')) + '<select class="in" name="Type" id="afType">' + opt(APP_TYPES, a.Type) + '</select></label>' +
    '<label class="f">' + esc(t('ID / URL')) + '<div class="row nw"><input class="in mono" name="ID" id="afId" value="' + esc(a.ID) + '"><button type="button" class="btn sm" id="afVerify">' + esc(t('Verify ID')) + '</button></div><span class="h" id="afHint"></span></label>' +
    '<label class="f full">' + esc(t('Parameters')) + '<div class="row nw"><input class="in mono" name="Params" id="afParams" value="' + esc(a.Params) + '"><select class="in" id="afTpl" style="max-width:190px" title="' + esc(t('Installer template')) + '">' + opt(TEMPLATES, '') + '</select></div></label>' +
    '<label class="f">' + esc(t('Prerequisite type')) + '<select class="in" name="PType">' + opt([['None', t('none')], 'Winget', 'Download', 'Script'], pr.Type || 'None') + '</select></label>' +
    '<label class="f">' + esc(t('Prerequisite ID / URL')) + '<input class="in mono" name="PID" value="' + esc(pr.ID) + '"></label>' +
    '<label class="f full">' + esc(t('Prerequisite parameters')) + '<input class="in mono" name="PParams" value="' + esc(pr.Params) + '"></label>' +
    '<label class="f full" id="afPShaRow">' + esc(t('Prerequisite SHA-256')) + '<input class="in mono" name="PSha" maxlength="80" value="' + esc(pr.Sha256 || '') + '" placeholder="' + esc(t('optional - Download prerequisite only')) + '"></label>' +
    '<label class="f full dlonly">' + esc(t('Installer SHA-256')) + '<div class="row nw"><input class="in mono" name="Sha256" id="afSha" maxlength="80" value="' + esc(a.Sha256 || '') + '" placeholder="' + esc(t('optional - the installer only runs if it matches')) + '"><button type="button" class="btn sm" id="afShaGo">' + esc(t('Compute')) + '</button></div></label>' +
    '<label class="f full umonly">' + esc(t('Uninstall match')) + '<input class="in mono" name="UninstallMatch" maxlength="200" value="' + esc(a.UninstallMatch || '') + '" placeholder="' + esc(t('exact name in Apps and Features (* ? allowed) or MSI {ProductCode}')) + '"></label>' +
    '<label class="f full">' + esc(t('Description')) + '<textarea class="in" name="Description" maxlength="300" rows="2" style="min-height:58px" placeholder="' + esc(t('What the app does or what it is for')) + '">' + esc(a.Description || '') + '</textarea></label>' +
    '<div class="note full">' + esc(t('Remote scripts are previewed in the task panel and need YES before they are saved.')) + '</div></div>';
  return formBox({ title: title, wide: true, body: body,
    onOpen: function (el) {
      var tp = el.querySelector('#afType'), id = el.querySelector('#afId'), hint = el.querySelector('#afHint');
      var upd = function () {
        var v = tp.value, hints = { Winget: 'Publisher.App', MSStore: '9NBLGGH4NNS1', Download: 'https://.../setup.exe | .msi', Script: 'https://.../install.ps1', GitHub: 'owner/repo | owner/repo|*x64.msi  (' + t('latest release') + ')' };
        hint.textContent = hints[v] || ''; el.querySelector('#afVerify').style.display = (v === 'Winget' || v === 'MSStore') ? '' : 'none';
        el.querySelector('#afTpl').style.display = (v === 'Download' || v === 'GitHub') ? '' : 'none';
        $$('.dlonly', el).forEach(function (x) { x.style.display = v === 'Download' ? '' : 'none'; });
        $$('.umonly', el).forEach(function (x) { x.style.display = (v === 'Download' || v === 'GitHub') ? '' : 'none'; });
      };
      var pt = el.querySelector('[name=PType]'), pupd = function () { el.querySelector('#afPShaRow').style.display = pt.value === 'Download' ? '' : 'none'; };
      pt.addEventListener('change', pupd); pupd();
      el.querySelector('#afShaGo').addEventListener('click', function () {
        var u = id.value.trim(); if (!/^https?:\/\/\S+$/i.test(u)) { toast('http(s)://', 'warn'); return; }
        var b = el.querySelector('#afShaGo'); b.disabled = true; b.textContent = t('Checking...');
        job('download.sha256', { url: u }, t('Compute') + ': SHA-256', { silent: true }).then(function (r) {
          b.disabled = false; b.textContent = t('Compute');
          if (r.state === 'done' && r.result) { el.querySelector('#afSha').value = r.result; toast(t('Check it against the vendor published hash if there is one.'), 'ok'); }
          else { toast(r.error || t('Task failed.'), 'err'); }
        });
      });
      tp.addEventListener('change', upd); upd();
      el.querySelector('#afTpl').addEventListener('change', function (e) { if (e.target.value) { el.querySelector('#afParams').value = e.target.value; } });
      el.querySelector('#afVerify').addEventListener('click', function () {
        var v = id.value.trim(); if (!v) { return; }
        hint.textContent = t('Checking...');
        job('winget.verify', { id: v }, t('Verify ID') + ': ' + v, { silent: true }).then(function (r) {
          if (r.state === 'done' && r.result) {
            var rn = typeof r.result === 'string' ? r.result : (r.result.name || ''), rd = typeof r.result === 'string' ? '' : (r.result.description || '');
            hint.innerHTML = '<span class="badge ok">' + ico('check') + esc(rn) + '</span>'; var nm = el.querySelector('[name=Name]'); if (!nm.value) { nm.value = rn; }
            var de = el.querySelector('[name=Description]'); if (de && !de.value.trim() && rd) { de.value = rd; }
          }
          else { hint.innerHTML = '<span class="badge err">' + esc(t('Nothing found.')) + '</span>'; }
        });
      });
      if (title === t('New app') && a.ID && a.Type === 'Winget' && !a.Description) { el.querySelector('#afVerify').click(); }   /* fills name + description from winget */
    },
    check: function (v) {
      if (!v.Name.trim()) { return t('Name') + ': ' + t('Required'); }
      if (!v.ID.trim()) { return t('ID / URL') + ': ' + t('Required'); }
      if ((v.Type === 'Download') && !/^https?:\/\/\S+$/i.test(v.ID.trim())) { return 'http(s)://'; }
      if ((v.Type === 'Script') && !/^https:\/\/\S+$/i.test(v.ID.trim())) { return t('Only https links.'); }
      if ((v.Type === 'GitHub') && !/^[A-Za-z0-9][\w.\-]*\/[\w.\-]+(\|[^\s|]+)?$/.test(v.ID.trim())) { return 'GitHub: owner/repo[|*pattern]'; }
      var sh = function (x) { return String(x || '').replace(/^\s*sha-?256\s*[:=]?\s*/i, '').replace(/[\s:]/g, '').toLowerCase(); };
      if (v.Type === 'Download' && v.Sha256.trim() && !/^[0-9a-f]{64}$/.test(sh(v.Sha256))) { return 'SHA-256: 64 hex'; }
      if (v.PType === 'Download' && v.PSha.trim() && !/^[0-9a-f]{64}$/.test(sh(v.PSha))) { return t('Prerequisite SHA-256') + ': 64 hex'; }
      return '';
    } }).then(function (v) {
    if (!v) { return null; }
    return { Name: v.Name.trim(), ID: v.ID.trim(), Type: v.Type, Category: v.Category.trim() || 'General', Params: v.Params.trim(), Prereq: { Type: v.PType, ID: v.PType === 'None' ? '' : v.PID.trim(), Params: v.PType === 'None' ? '' : v.PParams.trim(), Sha256: v.PType === 'Download' ? v.PSha.trim() : '' }, Description: String(v.Description || '').replace(/\s+/g, ' ').trim(),
      Sha256: v.Type === 'Download' ? v.Sha256.trim() : '', UninstallMatch: (v.Type === 'Download' || v.Type === 'GitHub') ? v.UninstallMatch.trim() : '' };
  });
}
function saveApp(orig, a) { return job('app.save', { orig: orig || '', app: a }, t('Save') + ': ' + a.Name, { silent: true }).then(function (r) { if (r.state === 'done') { toast(t('Saved.'), 'ok'); } return r; }); }
A.appAdd = function (el, ev, pre) { appForm(pre || null, t('New app')).then(function (a) { if (a) { saveApp('', a); } }); };
A.appEdit = function (el) { var a = findApp(el.getAttribute('data-id')); if (a) { appForm(JSON.parse(JSON.stringify(a)), t('Edit app')).then(function (n) { if (n) { saveApp(a.ID, n); } }); } };
A.appDel = function (el) { var a = findApp(el.getAttribute('data-id')); if (!a) { return; } confirmBox(t('Delete'), '<p>' + esc(t('Delete these items?')) + '</p><b>' + esc(a.Name) + '</b><p class="muted small">' + esc(t('This cannot be undone.')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('app.delete', { ids: [a.ID] }, t('Deleted.')); } }); };
A.appDelSel = function () { var ids = selKeys('catalog'), l = ids.map(findApp).filter(Boolean); if (!l.length) { return; } confirmBox(t('Delete selected'), '<p>' + esc(t('Delete these items?')) + '</p>' + appListHtml(l), { danger: true, typeYes: l.length > 3, ok: t('Delete') }).then(function (ok) { if (ok) { quick('app.delete', { ids: l.map(function (a) { return a.ID; }) }, t('Deleted.')).then(function () { S.sel.catalog = {}; }); } }); };
A.appMove = function () { var ids = selKeys('catalog').map(findApp).filter(Boolean).map(function (a) { return a.ID; }); if (!ids.length) { return; } promptBox(t('Move to category'), t('Choose a category') + ' (' + t('or type a new one') + ')', '', { list: cats().map(function (c) { return c.Name; }) }).then(function (c) { if (c) { quick('app.move', { ids: ids, category: c }, t('Saved.')).then(function () { S.sel.catalog = {}; }); } }); };
A.catToPack = function () { S.sel.install = Object.assign({}, S.sel.catalog); A.addToPack(); };
A.appSearch = function () {
  var body = '<div class="row nw"><input class="in" id="wsq" placeholder="' + esc(t('Type a search term')) + '" autofocus><button class="btn pri" id="wsGo">' + ico('search') + esc(t('Search')) + '</button></div><div id="wsRes" class="mt"></div>';
  var picked = null;
  modal({ title: t('Search winget'), wide: true, body: body, buttons: [{ label: t('Close'), value: null }],
    onOpen: function (el) {
      var run = function () {
        var q = el.querySelector('#wsq').value.trim(); if (!q) { return; }
        el.querySelector('#wsRes').innerHTML = '<div class="row"><div class="spin"></div>' + esc(t('Checking...')) + '</div>';
        job('winget.search', { q: q }, t('Search') + ': ' + q, { silent: true }).then(function (r) {
          var l = arr(r.result);
          if (!l.length) { el.querySelector('#wsRes').innerHTML = emptyBox('search', t('Nothing found.'), ''); return; }
          el.querySelector('#wsRes').innerHTML = '<div class="wrap" style="max-height:52vh"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('ID')) + '</th><th>' + esc(t('Source')) + '</th><th></th></tr></thead><tbody>' +
            l.map(function (x, i) { var have = findApp(x.ID); return '<tr><td>' + esc(x.Name) + (x.Desc ? '<div class="muted small trunc" style="max-width:360px">' + esc(x.Desc) + '</div>' : '') + '</td><td class="mono small">' + esc(x.ID) + '</td><td><span class="badge">' + esc(x.Source) + '</span></td><td class="act">' + (have ? '<span class="badge ok">' + esc(t('Catalog')) + '</span>' : '<button class="btn sm pri" data-pick="' + i + '">' + esc(t('Pick')) + '</button>') + '</td></tr>'; }).join('') + '</tbody></table></div>';
          $$('[data-pick]', el).forEach(function (b) { b.addEventListener('click', function () { picked = l[Number(b.getAttribute('data-pick'))]; el.querySelector('[data-v="__x"]').click(); }); });
        });
      };
      el.querySelector('#wsGo').addEventListener('click', run);
      el.querySelector('#wsq').addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); run(); } });
    } }).then(function () {
    if (!picked) { return; }
    var tp = /store/i.test(picked.Source) ? 'MSStore' : 'Winget';
    A.appAdd(null, null, { Name: picked.Name, ID: picked.ID, Type: tp, Category: S.f.ccat || '', Params: '', Prereq: { Type: 'None', ID: '', Params: '' } });
  });
};
A.catNew = function () { promptBox(t('New category'), t('Name'), '').then(function (v) { if (v && v.trim()) { quick('category.add', { name: v.trim() }, t('Saved.')); } }); };
A.catRename = function (el) { var n = el.getAttribute('data-n'); promptBox(t('Rename') + ': ' + n, t('New name'), n).then(function (v) { if (v && v !== n) { quick('category.rename', { name: n, newName: v }, t('Saved.')); } }); };
A.catDelete = function (el) {
  var n = el.getAttribute('data-n'), others = cats().filter(function (c) { return c.Name !== n; });
  var me = cats().filter(function (c) { return c.Name === n; })[0];
  if (me && !me.Count) { confirmBox(t('Delete category') + ': ' + n, '<p>' + esc(t('The category is empty.')) + '</p>', { ok: t('Delete'), danger: true }).then(function (ok) { if (ok) { quick('category.delete', { name: n }, t('Deleted.')); } }); return; }
  formBox({ title: t('Delete category') + ': ' + n, danger: true, ok: t('Delete'), body: '<div class="form"><label class="f"><span><input type="radio" name="mode" value="move" checked> ' + esc(t('Move its apps to')) + '</span><input class="in" name="target" list="dcl" placeholder="' + esc(t('Choose a category')) + '"><datalist id="dcl">' + others.map(function (c) { return '<option value="' + esc(c.Name) + '">'; }).join('') + '</datalist></label>' +
    '<label class="f"><span><input type="radio" name="mode" value="delete"> ' + esc(t('Delete its apps too')) + '</span></label><div class="note warn">' + esc(t('This cannot be undone.')) + '</div></div>',
    check: function (v, el) { var m = el.querySelector('input[name=mode]:checked').value; v.mode = m; if (m === 'move' && !v.target.trim()) { return t('Choose a category'); } return ''; } })
    .then(function (v) { if (v) { quick('category.delete', { name: n, mode: v.mode, target: v.target.trim() }, t('Deleted.')); } });
};
A.packNew = function () { promptBox(t('New pack'), t('Pack name'), '').then(function (n) { if (n) { quick('pack.create', { name: n }, t('Saved.')).then(function () { setTimeout(function () { A.packEdit({ getAttribute: function () { return n; } }); }, 400); }); } }); };
A.packRename = function (el) { var n = el.getAttribute('data-n'); promptBox(t('Rename') + ': ' + n, t('New name'), n).then(function (v) { if (v && v !== n) { quick('pack.rename', { name: n, newName: v }, t('Saved.')); } }); };
A.packDelete = function (el) { var n = el.getAttribute('data-n'); confirmBox(t('Delete') + ': ' + n, '<p>' + esc(t('Delete these items?')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('pack.delete', { name: n }, t('Deleted.')); } }); };
A.packExport = function (el) {
  var p = packByName(el.getAttribute('data-n')); if (!p) { return; }
  var o = { Format: 'ITToolBoxDB', SchemaVersion: 1, ExportVersion: (st().meta || {}).version, List: { Name: p.Name, Apps: arr(p.Apps) } };
  download(p.Name.replace(/[^\w.\- ]+/g, '_') + '.json', JSON.stringify(o, null, 2)); toast(t('Exported') + ': ' + p.Name, 'ok');
};
/* dual list picker: items [{id,label,sub}], chosen ids -> Promise(ids|null) */
function dualPick(title, items, chosen) {
  var set = {}; arr(chosen).forEach(function (x) { set[low(x)] = 1; });
  var draw = function (el) {
    var q = norm(el.querySelector('#dpq').value);
    var row = function (x) { return '<label><input type="checkbox" class="chk" data-dp="' + esc(x.id) + '" ' + (set[low(x.id)] ? 'checked' : '') + '><span class="trunc" style="flex:1">' + esc(x.label) + '</span><span class="muted small trunc" style="max-width:40%">' + esc(x.sub || '') + '</span></label>'; };
    el.querySelector('#dpIn').innerHTML = items.filter(function (x) { return set[low(x.id)]; }).map(row).join('') || '<div class="muted small" style="padding:10px">-</div>';
    el.querySelector('#dpAll').innerHTML = items.filter(function (x) { return !set[low(x.id)] && (!q || norm(x.label + ' ' + x.sub + ' ' + x.id).indexOf(q) >= 0); }).map(row).join('') || '<div class="muted small" style="padding:10px">-</div>';
    el.querySelector('#dpCnt').textContent = Object.keys(set).filter(function (k) { return set[k]; }).length;
  };
  var res = null;
  return modal({ title: title, wide: true, body: '<input class="in mb" id="dpq" placeholder="' + esc(t('Search')) + '" autofocus><div class="dual"><div><div class="muted small mb">' + esc(t('Catalog apps')) + '</div><div class="box" id="dpAll"></div></div><div><div class="muted small mb">' + esc(t('In the pack')) + ' (<span id="dpCnt">0</span>)</div><div class="box" id="dpIn"></div></div></div>',
    buttons: [{ label: t('Cancel'), value: null }, { label: t('Save'), kind: 'pri', value: 'ok' }],
    onOpen: function (el) {
      el.querySelector('#dpq').addEventListener('input', function () { draw(el); });
      el.addEventListener('change', function (e) { var c = e.target.closest('[data-dp]'); if (c) { set[low(c.getAttribute('data-dp'))] = c.checked ? 1 : 0; draw(el); } });
      draw(el);
    },
    validate: function () { res = items.filter(function (x) { return set[low(x.id)]; }).map(function (x) { return x.id; }); return true; }
  }).then(function (v) { return v === 'ok' ? res : null; });
}
A.packEdit = function (el) {
  var n = el.getAttribute('data-n'), p = packByName(n); if (!p) { return; }
  var items = apps().slice().sort(byName).map(function (a) { return { id: a.ID, label: a.Name, sub: a.Category }; });
  arr(p.Apps).forEach(function (a) { if (!findApp(a.ID)) { items.push({ id: a.ID, label: a.Name, sub: '(pack)' }); } });
  dualPick(t('Edit apps') + ': ' + n, items, arr(p.Apps).map(function (a) { return a.ID; })).then(function (ids) { if (ids) { quick('pack.setApps', { name: n, ids: ids }, t('Saved.')); } });
};

/* ------------------------------------------------------------- scripts --- */
function scriptByName(n) { return arr(st().scripts).filter(function (s) { return s.Name === n; })[0]; }
PAGES.scripts = {
  render: function () {
    var sc = arr(st().scripts), q = norm(S.f.sq), n = selKeys('scripts').length;
    var head = hdr(t('Scripts'), esc(t('Code changes are reviewed in the task panel before they are kept (YES).')), btn(t('Run code once'), 'scAdhoc', { ic: 'play' }) + btn(t('Add script'), 'scAdd', { kind: 'pri', ic: 'plus' }));
    if (!sc.length) { return head + emptyBox('code', t('The library is empty'), t('Add your PowerShell scripts to run them from here.'), btn(t('Add script'), 'scAdd', { kind: 'pri', ic: 'plus' })); }
    var l = sc.filter(function (s) { return !q || norm(s.Name + ' ' + s.Category + ' ' + s.Description).indexOf(q) >= 0; }), groups = {};
    l.forEach(function (s) { (groups[s.Category] = groups[s.Category] || []).push(s); });
    return head + '<div class="row mb"><input class="in" id="sq" placeholder="' + esc(t('Search')) + '" value="' + esc(S.f.sq) + '" style="max-width:320px"></div>' +
      Object.keys(groups).sort().map(function (g) {
        return '<div class="group"><h4>' + esc(g) + '<span class="ln"></span></h4><div class="grid g3">' + groups[g].sort(byName).map(function (s) {
          var on = !!S.sel.scripts[s.Name];
          return '<div class="card ' + (on ? 'flat' : '') + '" style="' + (on ? 'border-color:var(--acc)' : '') + '"><div class="row nw"><input type="checkbox" class="chk" data-ss="' + esc(s.Name) + '" ' + (on ? 'checked' : '') + '><h3 class="trunc" style="margin:0;flex:1">' + esc(s.Name) + '</h3></div>' +
            '<div class="row mt" style="gap:6px"><span class="badge acc">' + esc(s.Engine === 'Any' ? 'PS any' : 'PS ' + s.Engine) + '</span><span class="badge">' + esc(s.Source === 'Url' ? 'link' : (s.Lines + ' ' + t('lines'))) + '</span>' + (s.Params ? '<span class="badge mono">' + esc(s.Params) + '</span>' : '') + '</div>' +
            '<div class="muted small mt" style="min-height:36px">' + esc(s.Description || (s.Url || '')) + '</div><div class="btns mt">' +
            btn(t('Run'), 'scRun', { sm: 1, kind: 'pri', ic: 'play', data: 'data-n="' + esc(s.Name) + '"' }) + btn(t('View'), 'scView', { sm: 1, ic: 'eye', data: 'data-n="' + esc(s.Name) + '"' }) + btn(t('Edit'), 'scEdit', { sm: 1, ic: 'edit', data: 'data-n="' + esc(s.Name) + '"' }) + btn('', 'scDel', { sm: 1, kind: 'ghost', ic: 'trash', data: 'data-n="' + esc(s.Name) + '"', title: t('Delete') }) + '</div></div>';
        }).join('') + '</div></div>';
      }).join('') + (n ? '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + btn(t('Run selected'), 'scRunSel', { kind: 'pri', ic: 'play' }) + btn(t('Delete selected'), 'scDelSel', { kind: 'danger', ic: 'trash' }) + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="scripts"' }) + '</div>' : '');
  },
  mount: function () {
    var q = $('#sq'); if (q) { q.addEventListener('input', debounce(function () { S.f.sq = q.value; render(true); }, 200)); }
    $$('[data-ss]').forEach(function (c) { c.addEventListener('change', function () { S.sel.scripts[c.getAttribute('data-ss')] = c.checked; render(true); }); });
  }
};
var ENGINES = [['Any', 'Any (current host)'], ['5.1', 'Windows PowerShell 5.1'], ['7', 'PowerShell 7+']];
function scriptForm(s, title) {
  s = s || { Name: '', Category: '', Engine: 'Any', Source: 'Embedded', Url: '', Params: '', Description: '', Code: '' };
  var body = '<div class="form c2"><label class="f">' + esc(t('Name')) + '<input class="in" name="Name" value="' + esc(s.Name) + '" autofocus></label>' +
    '<label class="f">' + esc(t('Category')) + '<input class="in" name="Category" list="scl" value="' + esc(s.Category) + '"><datalist id="scl">' + uniq(arr(st().scripts).map(function (x) { return x.Category; })).map(function (c) { return '<option value="' + esc(c) + '">'; }).join('') + '</datalist></label>' +
    '<label class="f">' + esc(t('Engine')) + '<select class="in" name="Engine">' + ENGINES.map(function (e) { return '<option value="' + e[0] + '" ' + (s.Engine === e[0] ? 'selected' : '') + '>' + esc(t(e[1])) + '</option>'; }).join('') + '</select></label>' +
    '<label class="f">' + esc(t('Source')) + '<select class="in" name="Source" id="sfSrc"><option value="Embedded" ' + (s.Source !== 'Url' ? 'selected' : '') + '>' + esc(t('Embedded')) + '</option><option value="Url" ' + (s.Source === 'Url' ? 'selected' : '') + '>' + esc(t('Link (https)')) + '</option></select></label>' +
    '<label class="f full" id="sfUrlBox">URL<input class="in mono" name="Url" value="' + esc(s.Url) + '" placeholder="https://"></label>' +
    '<label class="f">' + esc(t('Arguments')) + '<input class="in mono" name="Params" value="' + esc(s.Params) + '"></label>' +
    '<label class="f">' + esc(t('Description')) + '<input class="in" name="Description" value="' + esc(s.Description) + '"></label>' +
    '<label class="f full" id="sfCodeBox"><span class="row">' + esc(t('Code')) + '<span class="sp"></span><button type="button" class="btn sm" id="sfLoad">' + ico('upload') + esc(t('Load .ps1 file')) + '</button></span><textarea class="in code" name="Code" id="sfCode" spellcheck="false">' + esc(s.Code) + '</textarea></label></div>';
  return formBox({ title: title, wide: true, body: body,
    onOpen: function (el) {
      var src = el.querySelector('#sfSrc'), upd = function () { var u = src.value === 'Url'; el.querySelector('#sfUrlBox').style.display = u ? '' : 'none'; el.querySelector('#sfCodeBox').style.display = u ? 'none' : ''; };
      src.addEventListener('change', upd); upd();
      el.querySelector('#sfLoad').addEventListener('click', function () { readFile('.ps1,.psm1,.txt').then(function (f) { if (f) { el.querySelector('#sfCode').value = f.text; var n = el.querySelector('[name=Name]'); if (!n.value) { n.value = f.name.replace(/\.[^.]+$/, ''); } } }); });
      el.querySelector('#sfCode').addEventListener('keydown', function (e) { if (e.key === 'Tab') { e.preventDefault(); var ta = e.target, a = ta.selectionStart; ta.setRangeText('    ', a, ta.selectionEnd, 'end'); } });
    },
    check: function (v) { if (!v.Name.trim()) { return t('Name') + ': ' + t('Required'); } if (v.Source === 'Url' && !/^https:\/\/\S+$/i.test(v.Url.trim())) { return t('Only https links.'); } if (v.Source !== 'Url' && !v.Code.trim()) { return t('Code') + ': ' + t('Required'); } return ''; } })
    .then(function (v) { if (!v) { return null; } return { Name: v.Name.trim(), Category: v.Category.trim() || 'General', Engine: v.Engine, Source: v.Source, Url: v.Source === 'Url' ? v.Url.trim() : '', Params: v.Params.trim(), Description: v.Description.trim(), Code: v.Source === 'Url' ? '' : v.Code }; });
}
A.scAdd = function () { scriptForm(null, t('New script')).then(function (s) { if (s) { job('script.save', { orig: '', script: s }, t('Save') + ': ' + s.Name, { silent: true }).then(function (r) { if (r.state === 'done') { toast(t('Saved.'), 'ok'); } }); } }); };
A.scEdit = function (el) {
  var n = el.getAttribute('data-n'), s = scriptByName(n); if (!s) { return; }
  quick('script.get', { name: n }).then(function (code) {
    var c = JSON.parse(JSON.stringify(s)); c.Code = code || '';
    scriptForm(c, t('Edit script')).then(function (ns) { if (ns) { job('script.save', { orig: n, script: ns }, t('Save') + ': ' + ns.Name, { silent: true }).then(function (r) { if (r.state === 'done') { toast(t('Saved.'), 'ok'); } }); } });
  });
};
A.scView = function (el) {
  var n = el.getAttribute('data-n'), s = scriptByName(n); if (!s) { return; }
  if (s.Source === 'Url') { modal({ title: s.Name, body: '<dl class="kv"><dt>URL</dt><dd class="mono">' + esc(s.Url) + '</dd></dl>' }); return; }
  quick('script.get', { name: n }).then(function (code) { modal({ title: s.Name, wide: true, body: '<pre class="code">' + esc(code) + '</pre>', buttons: [{ label: t('Copy'), value: 'c' }, { label: t('Close'), value: null }] }).then(function (v) { if (v === 'c') { copyText(code); } }); });
};
function runScripts(names) {
  formBox({ title: t('Run') + ': ' + names.join(', '), ok: t('Run'), body: '<label class="f">' + esc(t('Engine for this run')) + '<select class="in" name="eng"><option value="">' + esc(t("Each script's own engine")) + '</option><option value="5.1">Windows PowerShell 5.1</option><option value="7">PowerShell 7+</option></select></label>' })
    .then(function (v) { if (v) { job('script.run', { names: names, engine: v.eng }, t('Run') + ': ' + names.join(', ')); } });
}
A.scRun = function (el) { runScripts([el.getAttribute('data-n')]); };
A.scRunSel = function () { var l = selKeys('scripts'); if (l.length) { runScripts(l); } };
A.scDel = function (el) { var n = el.getAttribute('data-n'); confirmBox(t('Delete') + ': ' + n, '<p>' + esc(t('This cannot be undone.')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('script.delete', { names: [n] }, t('Deleted.')); } }); };
A.scDelSel = function () { var l = selKeys('scripts'); if (!l.length) { return; } confirmBox(t('Delete selected'), '<p>' + esc(l.join(', ')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('script.delete', { names: l }, t('Deleted.')).then(function () { S.sel.scripts = {}; }); } }); };
A.scAdhoc = function () {
  formBox({ title: t('Run code once'), wide: true, ok: t('Run'), body: '<div class="form c2"><label class="f">' + esc(t('Engine')) + '<select class="in" name="eng">' + ENGINES.map(function (e) { return '<option value="' + e[0] + '">' + esc(t(e[1])) + '</option>'; }).join('') + '</select></label><label class="f">' + esc(t('Arguments')) + '<input class="in mono" name="args"></label>' +
    '<label class="f full"><span class="row">' + esc(t('Code')) + '<span class="sp"></span><button type="button" class="btn sm" id="ahLoad">' + ico('upload') + esc(t('Load .ps1 file')) + '</button></span><textarea class="in code" name="code" id="ahCode" spellcheck="false" autofocus></textarea></label></div>',
    onOpen: function (el) { el.querySelector('#ahLoad').addEventListener('click', function () { readFile('.ps1,.txt').then(function (f) { if (f) { el.querySelector('#ahCode').value = f.text; } }); }); },
    check: function (v) { return v.code.trim() ? '' : t('Code') + ': ' + t('Required'); } })
    .then(function (v) { if (v) { job('script.adhoc', { code: v.code, engine: v.eng, params: v.args }, t('Run code once')); } });
};

/* ---------------------------------------------------------------- WoL --- */
function wol() { return st().wol || {}; }
function wolDevs() { return arr(wol().devices); }
function wolPacks() { return arr(wol().packs); }
function wolDev(n) { return wolDevs().filter(function (d) { return d.Name === n; })[0]; }
function wolLed(d) {
  var l = S.wolLive[d.MAC] || S.wolLive[low(d.MAC)] || S.wolLive[String(d.MAC).toUpperCase()];
  if (!l || l.Online === null || l.Online === undefined) { return '<span class="stat"><span class="led"></span><span class="muted small">' + esc(t('unknown')) + '</span></span>'; }
  return l.Online ? '<span class="stat"><span class="led ok"></span><span class="small">' + esc(t('online')) + (l.Via ? ' (' + esc(l.Via) + ')' : '') + '</span></span>' : '<span class="stat"><span class="led err"></span><span class="small muted">' + esc(t('offline')) + '</span></span>';
}
var wolTimer = null;
function wolAuto() {
  clearTimeout(wolTimer);
  var sec = Number(S.cfg.wolRefresh) || 0;
  if (!sec || S.page !== 'wol' || !wolDevs().length) { return; }
  wolTimer = setTimeout(function () { if (S.page === 'wol' && !S.busy && !document.hidden && !$('#layer').children.length) { A.wolStatus(null, null, true); } else { wolAuto(); } }, sec * 1000);
}
PAGES.wol = {
  render: function () {
    var d = wolDevs(), n = selKeys('wol').length;
    var head = hdr(t('Wake on LAN'), wolDevs().length + ' ' + esc(t('Devices')) + ' \u00b7 ' + wolPacks().length + ' ' + esc(t('Packs')),
      btn(t('Refresh status'), 'wolStatus', { ic: 'refresh' }) + btn(t('Scan network'), 'wolScan', { ic: 'wifi' }) + btn(t('Wake by MAC'), 'wolMac', { ic: 'power' }) + btn(t('Add device'), 'wolAdd', { kind: 'pri', ic: 'plus' }));
    if (!d.length) { return head + emptyBox('power', t('No devices yet'), t('Add devices by MAC or scan the network.'), btn(t('Add device'), 'wolAdd', { kind: 'pri', ic: 'plus' }) + btn(t('Scan network'), 'wolScan', { ic: 'wifi' })); }
    var rows = d.slice().sort(byName).map(function (x) {
      var on = !!S.sel.wol[x.Name], l = S.wolLive[x.MAC] || {};
      return '<tr class="' + (on ? 'sel' : '') + '"><td><input type="checkbox" class="chk" data-ws="' + esc(x.Name) + '" ' + (on ? 'checked' : '') + '></td><td>' + wolLed(x) + '</td><td><b>' + esc(x.Name) + '</b></td><td class="mono small">' + esc(x.MAC) + '</td><td class="mono small">' + esc(l.IP || x.IP || '-') + '</td><td class="small hide-m">' + esc(x.Broadcast || t('automatic')) + '</td><td class="small hide-m">' + esc(x.Port) + '</td>' +
        '<td class="act">' + btn(t('Wake'), 'wolWake', { sm: 1, kind: 'pri', ic: 'power', data: 'data-n="' + esc(x.Name) + '"' }) + btn('', 'wolEdit', { sm: 1, kind: 'ghost', ic: 'edit', data: 'data-n="' + esc(x.Name) + '"', title: t('Edit') }) + btn('', 'wolDel', { sm: 1, kind: 'ghost', ic: 'trash', data: 'data-n="' + esc(x.Name) + '"', title: t('Delete') }) + '</td></tr>';
    }).join('');
    var allOn = d.every(function (x) { return S.sel.wol[x.Name]; });
    return head + '<div class="row mb"><span class="muted small">' + esc(t('Auto refresh')) + ':</span>' + seg('wolRefresh', [[0, t('off')], [5, '5 s'], [10, '10 s'], [30, '30 s']], S.cfg.wolRefresh) + '</div>' +
      '<div class="wrap"><table class="tbl"><thead><tr><th style="width:36px"><input type="checkbox" class="chk" id="wolAll" ' + (allOn ? 'checked' : '') + '></th><th>' + esc(t('Status')) + '</th><th>' + esc(t('Name')) + '</th><th>MAC</th><th>IP</th><th class="hide-m">' + esc(t('Broadcast')) + '</th><th class="hide-m">' + esc(t('Port')) + '</th><th></th></tr></thead><tbody>' + rows + '</tbody></table></div>' +
      (n ? '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + btn(t('Wake selected'), 'wolWakeSel', { kind: 'pri', ic: 'power' }) + btn(t('New device pack'), 'wolPackNew', { ic: 'layers' }) + btn(t('Delete selected'), 'wolDelSel', { kind: 'danger', ic: 'trash' }) + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="wol"' }) + '</div>' : '') +
      '<div class="hdr mt" style="margin-top:26px"><div class="t"><h2 style="font-size:17px">' + esc(t('Device packs')) + '</h2></div><div class="btns">' + btn(t('New device pack'), 'wolPackNew', { ic: 'plus', sm: 1 }) + '</div></div>' +
      (wolPacks().length ? '<div class="grid g3">' + wolPacks().map(function (p) {
        return '<div class="card"><h3>' + ico('layers') + esc(p.Name) + '</h3><div class="sub">' + arr(p.Devices).length + ' ' + esc(t('Devices')) + '</div><div class="muted small" style="min-height:34px">' + esc(arr(p.Devices).join(', ')) + '</div><div class="btns mt">' +
          btn(t('Wake pack'), 'wolPackWake', { sm: 1, kind: 'pri', ic: 'power', data: 'data-n="' + esc(p.Name) + '"' }) + btn(t('Edit'), 'wolPackEdit', { sm: 1, ic: 'edit', data: 'data-n="' + esc(p.Name) + '"' }) + btn('', 'wolPackDel', { sm: 1, kind: 'ghost', ic: 'trash', data: 'data-n="' + esc(p.Name) + '"', title: t('Delete') }) + '</div></div>';
      }).join('') + '</div>' : '<div class="muted small">-</div>');
  },
  mount: function () {
    $$('[data-ws]').forEach(function (c) { c.addEventListener('change', function () { S.sel.wol[c.getAttribute('data-ws')] = c.checked; render(true); }); });
    var all = $('#wolAll'); if (all) { all.addEventListener('change', function () { S.sel.wol = {}; if (all.checked) { wolDevs().forEach(function (d) { S.sel.wol[d.Name] = true; }); } render(true); }); }
    wolAuto();
  }
};
A.wolStatus = function (el, ev, silentRun) {
  quick('wol.status', {}).then(function (r) { if (r && typeof r === 'object') { Object.keys(r).forEach(function (k) { S.wolLive[k] = r[k]; }); } if (S.page === 'wol') { render(true); } }).catch(function () { }).then(function () { wolAuto(); });
};
function wolWake(names) { if (names.length) { job('wol.wake', { names: names }, t('Wake') + ': ' + names.join(', ')); } }
A.wolWake = function (el) { wolWake([el.getAttribute('data-n')]); };
A.wolWakeSel = function () { wolWake(selKeys('wol')); };
A.wolPackWake = function (el) { var p = wolPacks().filter(function (x) { return x.Name === el.getAttribute('data-n'); })[0]; if (p) { wolWake(arr(p.Devices)); } };
function wolForm(d, title) {
  d = d || { Name: '', MAC: '', IP: '', Broadcast: '', Port: 9 };
  return formBox({ title: title, body: '<div class="form c2"><label class="f">' + esc(t('Name')) + '<input class="in" name="Name" value="' + esc(d.Name) + '" autofocus></label><label class="f">MAC<input class="in mono" name="MAC" value="' + esc(d.MAC) + '" placeholder="AA:BB:CC:DD:EE:FF"></label>' +
    '<label class="f">IP<span class="h">(' + esc(t('automatic')) + ')</span><input class="in mono" name="IP" value="' + esc(d.IP) + '"></label><label class="f">' + esc(t('Broadcast')) + '<span class="h">(' + esc(t('automatic')) + ')</span><input class="in mono" name="Broadcast" value="' + esc(d.Broadcast) + '"></label>' +
    '<label class="f">' + esc(t('Port')) + '<input class="in mono" name="Port" type="number" min="1" max="65535" value="' + esc(d.Port || 9) + '"></label></div>',
    check: function (v) { if (!v.Name.trim()) { return t('Name') + ': ' + t('Required'); } if (!/^([0-9a-f]{2}[:\-.]?){5}[0-9a-f]{2}$/i.test(v.MAC.trim().replace(/\s/g, ''))) { return 'MAC: AA:BB:CC:DD:EE:FF'; } return ''; } })
    .then(function (v) { return v ? { Name: v.Name.trim(), MAC: v.MAC.trim(), IP: v.IP.trim(), Broadcast: v.Broadcast.trim(), Port: Number(v.Port) || 9 } : null; });
}
A.wolAdd = function () { wolForm(null, t('New device')).then(function (d) { if (d) { quick('wol.saveDevice', { orig: '', device: d }, t('Saved.')); } }); };
A.wolEdit = function (el) { var d = wolDev(el.getAttribute('data-n')); if (d) { wolForm(JSON.parse(JSON.stringify(d)), t('Edit device')).then(function (nd) { if (nd) { quick('wol.saveDevice', { orig: d.Name, device: nd }, t('Saved.')); } }); } };
A.wolDel = function (el) { var n = el.getAttribute('data-n'); confirmBox(t('Delete') + ': ' + n, '<p>' + esc(t('This cannot be undone.')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('wol.deleteDevices', { names: [n] }, t('Deleted.')); } }); };
A.wolDelSel = function () { var l = selKeys('wol'); if (!l.length) { return; } confirmBox(t('Delete selected'), '<p>' + esc(l.join(', ')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('wol.deleteDevices', { names: l }, t('Deleted.')).then(function () { S.sel.wol = {}; }); } }); };
A.wolMac = function () {
  formBox({ title: t('Wake by MAC'), ok: t('Wake'), body: '<div class="form"><label class="f">MAC<input class="in mono" name="MAC" placeholder="AA:BB:CC:DD:EE:FF" autofocus></label><label class="f">' + esc(t('Broadcast')) + '<span class="h">(' + esc(t('automatic')) + ')</span><input class="in mono" name="Broadcast"></label><label class="f">' + esc(t('Port')) + '<input class="in mono" name="Port" type="number" value="9"></label><label class="f">' + esc(t('Name')) + ' <span class="h">(' + esc(t('Save')) + ')</span><input class="in" name="Name"></label></div>',
    check: function (v) { return /^([0-9a-f]{2}[:\-.]?){5}[0-9a-f]{2}$/i.test(v.MAC.trim()) ? '' : 'MAC: AA:BB:CC:DD:EE:FF'; } })
    .then(function (v) { if (v) { job('wol.wakeMac', { mac: v.MAC.trim(), broadcast: v.Broadcast.trim(), port: Number(v.Port) || 9, name: v.Name.trim() }, t('Wake by MAC') + ': ' + v.MAC); } });
};
A.wolScan = function () {
  job('wol.scan', {}, t('Scan network'), { silent: false }).then(function (r) {
    var l = arr(r.result); if (r.state !== 'done') { return; }
    if (!l.length) { toast(t('No devices found (they must be on).'), 'warn'); return; }
    var known = {}; wolDevs().forEach(function (d) { known[String(d.MAC).toUpperCase()] = d.Name; });
    var body = '<div class="wrap" style="max-height:56vh"><table class="tbl"><thead><tr><th></th><th>IP</th><th>MAC</th><th>' + esc(t('Name')) + '</th></tr></thead><tbody>' + l.map(function (x, i) {
      var k = known[String(x.MAC).toUpperCase()];
      return '<tr><td><input type="checkbox" class="chk" data-sc="' + i + '" ' + (k ? 'disabled' : '') + '></td><td class="mono small">' + esc(x.IP) + '</td><td class="mono small">' + esc(x.MAC) + '</td><td>' + (k ? '<span class="badge ok">' + esc(k) + ' \u00b7 ' + esc(t('already saved')) + '</span>' : '<input class="in" data-scn="' + i + '" value="' + esc(x.Host || ('PC-' + String(x.IP).split('.').pop())) + '">') + '</td></tr>';
    }).join('') + '</tbody></table></div>';
    var pick = [];
    modal({ title: t('Scan results') + ' (' + l.length + ')', wide: true, body: body, buttons: [{ label: t('Cancel'), value: null }, { label: t('Save selected'), kind: 'pri', value: 'ok' }],
      validate: function (el) { pick = $$('[data-sc]:checked', el).map(function (c) { var i = Number(c.getAttribute('data-sc')); return { Name: (el.querySelector('[data-scn="' + i + '"]') || { value: '' }).value.trim() || l[i].IP, MAC: l[i].MAC, IP: l[i].IP, Broadcast: '', Port: 9 }; }); return true; } })
      .then(function (v) { if (v === 'ok' && pick.length) { quick('wol.addMany', { devices: pick }, t('Saved.')); } });
  });
};
function wolPackForm(name, members, title) {
  var items = wolDevs().slice().sort(byName).map(function (d) { return { id: d.Name, label: d.Name, sub: d.MAC }; });
  var got = null;
  return modal({ title: title, wide: true, body: '<label class="f mb">' + esc(t('Name')) + '<input class="in" id="wpn" value="' + esc(name || '') + '" autofocus></label><div class="box" style="border:1px solid var(--line);border-radius:10px;max-height:46vh;overflow:auto">' +
    items.map(function (x) { return '<label style="display:flex;gap:10px;align-items:center;padding:8px 10px;border-bottom:1px solid var(--line);cursor:pointer"><input type="checkbox" class="chk" data-wp="' + esc(x.id) + '" ' + (arr(members).indexOf(x.id) >= 0 ? 'checked' : '') + '><span style="flex:1">' + esc(x.label) + '</span><span class="mono small muted">' + esc(x.sub) + '</span></label>'; }).join('') + '</div>',
    buttons: [{ label: t('Cancel'), value: null }, { label: t('Save'), kind: 'pri', value: 'ok' }],
    validate: function (el) { var n = el.querySelector('#wpn').value.trim(); if (!n) { el.querySelector('#wpn').focus(); return false; } got = { name: n, devices: $$('[data-wp]:checked', el).map(function (c) { return c.getAttribute('data-wp'); }) }; return true; } })
    .then(function (v) { return v === 'ok' ? got : null; });
}
A.wolPackNew = function () { wolPackForm('', selKeys('wol'), t('New device pack')).then(function (p) { if (p) { quick('wol.savePack', { orig: '', name: p.name, devices: p.devices }, t('Saved.')); } }); };
A.wolPackEdit = function (el) { var n = el.getAttribute('data-n'), p = wolPacks().filter(function (x) { return x.Name === n; })[0]; if (p) { wolPackForm(p.Name, arr(p.Devices), t('Edit device pack')).then(function (r) { if (r) { quick('wol.savePack', { orig: n, name: r.name, devices: r.devices }, t('Saved.')); } }); } };
A.wolPackDel = function (el) { var n = el.getAttribute('data-n'); confirmBox(t('Delete') + ': ' + n, '<p>' + esc(t('This cannot be undone.')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('wol.deletePack', { name: n }, t('Deleted.')); } }); };

/* ------------------------------------------------------- data and sync --- */
PAGES.data = {
  render: function () {
    var tab = S.f.dtab, s = st().sync || {};
    var tabs = '<div class="tabs">' + [['sync', 'Sync'], ['xfer', 'Export / Import'], ['startup', 'Startup sync'], ['certs', 'Certificates'], ['history', 'History'], ['inventory', 'Inventory']].map(function (x) { return '<button data-a="tab" data-k="dtab" data-v="' + x[0] + '" class="' + (tab === x[0] ? 'on' : '') + '">' + esc(t(x[1])) + '</button>'; }).join('') + '</div>';
    var head = hdr(t('Data and sync'), '', '');
    if (tab === 'history') { return head + tabs + historyView(); }
    if (tab === 'inventory') { return head + tabs + inventoryView(); }
    if (tab === 'xfer') {
      var m = st().counts || {};
      var secs = [['Apps', t('Apps'), apps().length], ['Packs', t('Packs'), packs().length], ['Scripts', t('Scripts'), arr(st().scripts).length], ['WoL', t('Wake on LAN'), wolDevs().length + wolPacks().length]];
      var remSec = '<label class="row" style="cursor:pointer"><input type="checkbox" class="chk" data-ex="Remote" id="exRem"><span style="flex:1">' + esc(t('Remote Box')) + '<br><small class="muted">' + esc(t('PCs, default logins and login definitions (no passwords)')) + '</small></span><span class="badge">' + (st().remoteCount || 0) + '</span></label>';
      return head + tabs + '<div class="grid g2"><div class="card"><h3>' + ico('download') + esc(t('Export data')) + '</h3><div class="sub">JSON (ITToolBoxDB)</div><div class="form">' +
        secs.map(function (x) { return '<label class="row" style="cursor:pointer"><input type="checkbox" class="chk" data-ex="' + x[0] + '" checked><span style="flex:1">' + esc(x[1]) + '</span><span class="badge">' + x[2] + '</span></label>'; }).join('') +
        remSec +
        '<label class="row" style="cursor:pointer"><input type="checkbox" class="chk" data-ex="Config" id="exCfg"><span style="flex:1">' + esc(t('App settings')) + '<br><small class="muted">' + esc(t('Web UI look, AI providers, NetAgent, sync, HTTP server, categories')) + '</small></span><span class="badge">' + esc(t('all')) + '</span></label>' +
        (aiProvs().some(function (p) { return p.HasKey; }) ? '' : '<!--') + '<label class="row" id="exKeyRow" style="cursor:pointer;margin-left:28px"><input type="checkbox" class="chk" id="exKeys"><span style="flex:1" class="small">' + esc(t('Include the AI API keys in clear text (keep the file private)')) + '</span></label>' + (aiProvs().some(function (p) { return p.HasKey; }) ? '' : '-->') +
        '</div><div class="btns mt">' + btn(t('Download JSON'), 'dataExport', { kind: 'pri', ic: 'download' }) + '</div></div>' +
        '<div class="card"><h3>' + ico('upload') + esc(t('Import data')) + '</h3><div class="sub">' + esc(t('Choose a JSON file')) + '</div><div class="note">' + esc(t('Pending answer in the task panel.')) + '</div><div class="btns mt">' + btn(t('Choose a JSON file'), 'dataImport', { kind: 'pri', ic: 'file' }) + '</div></div></div>';
    }
    if (tab === 'startup') {
      var sec = s.StartupSourceMode === 'Section';
      return head + tabs + '<div class="card"><div class="form c2">' +
        '<div class="full row">' + sw('suEn', s.StartupEnabled, t('Enabled')) + '<div class="sp"></div><span class="muted small">' + esc(t('Mode')) + '</span>' + seg('suMode', [['Ask', t('Ask')], ['Auto', t('Auto')]], s.StartupMode) + '</div>' +
        '<div class="full row">' + sw('suApps', s.StartupApps, t('Apps') + ' + ' + t('Packs')) + sw('suScripts', s.StartupScripts, t('Scripts')) + sw('suWol', s.StartupWol, t('Wake on LAN')) + '</div>' +
        '<div class="full row"><span class="muted small">' + esc(t('Source mode')) + '</span>' + seg('suSrcMode', [['Shared', t('One shared file')], ['Section', t('One file per section')]], s.StartupSourceMode || 'Shared') + '</div>' +
        (sec ? '<label class="f">' + esc(t('Apps source')) + '<input class="in mono" id="suAppsUrl" value="' + esc(s.StartupAppsUrl) + '"></label><label class="f">' + esc(t('Scripts source')) + '<input class="in mono" id="suScriptsUrl" value="' + esc(s.StartupScriptsUrl) + '"></label><label class="f">' + esc(t('WoL source')) + '<input class="in mono" id="suWolUrl" value="' + esc(s.StartupWolUrl) + '"></label><div></div>'
          : '<label class="f full">' + esc(t('Shared source')) + '<span class="h">' + esc(t('Default source')) + ': ' + esc(s.DefaultUrl) + '</span><input class="in mono" id="suSource" value="' + esc(s.StartupSource) + '"></label>') +
        '<div class="full">' + sw('suServe', s.StartupServeEnabled, t('Auto-start local server when a source is this PC')) + '</div>' +
        '<label class="f">' + esc(t('Folder to share')) + '<div class="row nw"><input class="in mono" id="suDir" value="' + esc(s.StartupServeDir) + '">' + ('<button class="btn sm" data-a="pickFolder" data-t="suDir">' + esc(t('Browse...')) + '</button>') + '</div></label>' +
        '<label class="f">' + esc(t('Extra names treated as this PC')) + '<input class="in mono" id="suHosts" value="' + esc(s.StartupLocalHosts) + '"></label>' +
        '</div><div class="btns mt">' + btn(t('Save'), 'suSave', { kind: 'pri', ic: 'check' }) + btn(t('Run now'), 'suRun', { ic: 'play' }) + '</div></div>';
    }
    if (tab === 'certs') {
      var pins = arr(s.PinnedCerts);
      return head + tabs + (pins.length ? '<div class="wrap"><table class="tbl"><thead><tr><th>Host</th><th>SHA-256</th><th></th></tr></thead><tbody>' + pins.map(function (p) { var x = String(p).split('|'); return '<tr><td class="mono">' + esc(x[0]) + '</td><td class="mono small trunc" style="max-width:520px">' + esc(x[1] || '') + '</td><td class="act">' + btn(t('Remove'), 'unpin', { sm: 1, kind: 'ghost', ic: 'trash', data: 'data-v="' + esc(p) + '"' }) + '</td></tr>'; }).join('') + '</tbody></table></div>' : emptyBox('shield', t('No pinned certificates.'), ''));
    }
    var rec = arr(s.RecentUrls);
    return head + tabs + '<div class="grid g2"><div class="card"><h3>' + ico('globe') + esc(t('Default source')) + '</h3><div class="sub mono" style="overflow-wrap:anywhere">' + esc(s.DefaultUrl || '-') + '</div><dl class="kv mb"><dt>' + esc(t('Last sync')) + '</dt><dd>' + esc(s.LastSync || t('never')) + '</dd>' + (s.LastUrl ? '<dt>' + esc(t('Source')) + '</dt><dd class="mono small">' + esc(s.LastUrl) + '</dd>' : '') + '</dl><div class="btns">' +
      btn(t('Sync now'), 'syncDefault', { kind: 'pri', ic: 'refresh' }) + btn(t('Change default'), 'syncSetDef', { ic: 'edit' }) + btn(t('Reset default'), 'syncResetDef', { kind: 'ghost' }) + '</div></div>' +
      '<div class="card"><h3>' + ico('link') + esc(t('Sync from another source')) + '</h3><div class="sub">Nextcloud / ownCloud / Google Drive / OneDrive / Dropbox / GitHub</div><div class="row nw"><input class="in mono" id="syncUrl" placeholder="' + esc(t('URL or file path')) + '"><button class="btn pri" data-a="syncOther">' + ico('refresh') + esc(t('Sync')) + '</button></div>' +
      (rec.length ? '<div class="muted small mt mb">' + esc(t('Recent sources')) + '</div><div class="chips">' + rec.map(function (u) { return '<button class="chip mono" data-a="syncRecent" data-v="' + esc(u) + '" title="' + esc(u) + '">' + esc(u.length > 48 ? u.slice(0, 46) + '\u2026' : u) + '</button>'; }).join('') + '</div>' : '') + '</div></div>';
  }
};
A.dataExport = function () {
  var secs = $$('[data-ex]:checked').map(function (c) { return c.getAttribute('data-ex'); }); if (!secs.length) { return; }
  quick('data.export', { sections: secs, includeKeys: !!($('#exKeys') && $('#exKeys').checked && $('#exCfg').checked) }).then(function (r) { if (r && r.text) { download(r.name || 'ITToolBox.json', r.text); toast(t('Exported') + ': ' + r.name + '  (' + r.info + ')', 'ok'); } });
};
A.dataImport = function () { readFile('.json,application/json').then(function (f) { if (f) { job('data.import', { name: f.name, text: f.text }, t('Import') + ': ' + f.name, { keepOpen: true }); } }); };
A.syncOther = function () { var u = ($('#syncUrl') || {}).value; if (u && u.trim()) { job('sync.run', { source: u.trim() }, t('Sync') + ': ' + u.trim(), { keepOpen: true }); } };
A.syncRecent = function (el) { job('sync.run', { source: el.getAttribute('data-v') }, t('Sync') + ': ' + el.getAttribute('data-v'), { keepOpen: true }); };
A.syncSetDef = function () { promptBox(t('Change default'), t('URL or file path'), (st().sync || {}).DefaultUrl).then(function (v) { if (v) { quick('sync.setDefault', { url: v }, t('Saved.')); } }); };
A.syncResetDef = function () { quick('sync.resetDefault', {}, t('Saved.')); };
A.unpin = function (el) { quick('sync.unpin', { entry: el.getAttribute('data-v') }, t('Deleted.')); };
function segVal(n) { var b = $('[data-seg="' + n + '"] button.on'); return b ? b.getAttribute('data-v') : ''; }
function chkVal(id) { var e = $('#' + id); return e ? !!e.checked : false; }
function inVal(id, def) { var e = $('#' + id); return e ? e.value.trim() : (def || ''); }
A.suSave = function () {
  var s = st().sync || {};
  var o = { StartupEnabled: chkVal('suEn'), StartupMode: segVal('suMode') || 'Ask', StartupApps: chkVal('suApps'), StartupScripts: chkVal('suScripts'), StartupWol: chkVal('suWol'), StartupSourceMode: segVal('suSrcMode') || 'Shared',
    StartupSource: inVal('suSource', s.StartupSource), StartupAppsUrl: inVal('suAppsUrl', s.StartupAppsUrl), StartupScriptsUrl: inVal('suScriptsUrl', s.StartupScriptsUrl), StartupWolUrl: inVal('suWolUrl', s.StartupWolUrl),
    StartupServeEnabled: chkVal('suServe'), StartupServeDir: inVal('suDir'), StartupLocalHosts: inVal('suHosts') };
  return quick('sync.startupSave', o, t('Saved.'));
};
A.suRun = function () { A.suSave().then(function () { job('sync.startupRun', {}, t('Startup sync'), { keepOpen: true }); }); };
A.pickFolder = function (el) { var tid = el.getAttribute('data-t'); quick('ui.pickFolder', { start: inVal(tid) }).then(function (d) { if (d) { var e = $('#' + tid); if (e) { e.value = d; e.dispatchEvent(new Event('change')); } } }); };


/* ------------------------------------------- history / inventory / tasks / remote (4.15.0) --- */
function resBadge(r) { var c = { 'OK': 'ok', 'NO CHANGE': '', 'FAILED': 'err' }[r]; return '<span class="badge ' + (c === undefined ? 'warn' : c) + '">' + esc(r || '-') + '</span>'; }
function historyView() {
  if (!S.hist2) { setTimeout(A.histLoad, 0); return '<div class="muted">' + esc(t('Working...')) + '</div>'; }
  var rows = arr(S.hist2.rows);
  return '<div class="row mb"><input class="in" id="hq" placeholder="' + esc(t('Filter (app, action, result, PC, date)')) + '" value="' + esc(S.f.hq || '') + '" style="max-width:340px"><div class="sp"></div>' +
    btn(t('Refresh'), 'histLoad', { ic: 'refresh' }) + btn(t('Export CSV'), 'histExport', { ic: 'download' }) + btn(t('Clear'), 'histClear', { kind: 'danger', ic: 'trash' }) + '</div>' +
    '<div class="muted small mb mono">' + esc(S.hist2.file || '') + '</div>' +
    (rows.length ? '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Date')) + '</th><th>' + esc(t('Action')) + '</th><th>' + esc(t('Name')) + '</th><th>' + esc(t('Result')) + '</th><th class="hide-m">PC</th><th class="hide-m">' + esc(t('Source')) + '</th><th class="hide-m">' + esc(t('Detail')) + '</th></tr></thead><tbody>' +
      rows.map(function (r) { return '<tr><td class="mono small">' + esc(r.Date) + '</td><td>' + esc(r.Action) + '</td><td><b>' + esc(r.Name) + '</b><div class="muted small mono">' + esc(r.ID) + '</div></td><td>' + resBadge(r.Result) + (r.Code ? ' <span class="muted small mono">' + esc(r.Code) + '</span>' : '') + '</td><td class="hide-m">' + esc(r.Computer) + '</td><td class="hide-m small">' + esc(r.Source) + '</td><td class="hide-m small trunc" style="max-width:260px" title="' + esc(r.Detail) + '">' + esc(r.Detail) + '</td></tr>'; }).join('') +
      '</tbody></table></div>' : emptyBox('clock', t('No entries yet.'), t('Installs, uninstalls and updates are recorded here.')));
}
A.histLoad = function () { quick('history.list', { filter: S.f.hq || '' }).then(function (r) { S.hist2 = r || { rows: [] }; if (S.page === 'data') { render(true); } }); };
A.histExport = function () { quick('history.export', {}).then(function (p) { if (p) { toast(t('Exported') + ': ' + p, 'ok', 8000); quick('file.open', { path: p }); } }); };
A.histClear = function () { confirmBox(t('Clear'), '<p>' + esc(t('Delete the whole history?')) + '</p>', { danger: true, typeYes: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('history.clear', {}, t('Deleted.')).then(A.histLoad); } }); };
function inventoryView() {
  var r = S.inv;
  var head = '<div class="row mb">' + btn(t('Run inventory'), 'invRun', { kind: 'pri', ic: 'refresh' }) + (r ? btn(t('Open HTML'), 'invOpen', { ic: 'globe', data: 'data-p="' + esc(r.html) + '"' }) + btn(t('Open CSV'), 'invOpen', { ic: 'download', data: 'data-p="' + esc(r.csv) + '"' }) : '') + '</div>';
  if (!r) { return head + emptyBox('layers', t('Installed and available version of every catalog app.'), t('The report is saved as CSV and HTML in the reports folder.')); }
  var f = S.f.invf || '';
  var rows = arr(r.rows).filter(function (x) { return !f || (f === 'yes' && x.Installed === 'Yes') || (f === 'no' && x.Installed !== 'Yes') || (f === 'upd' && x.Update); });
  return head + '<div class="grid g3 mb"><div class="card kpi"><div class="v">' + r.total + '</div><div class="l">' + esc(t('Apps')) + '</div></div><div class="card kpi"><div class="v">' + r.installed + '</div><div class="l">' + esc(t('installed')) + '</div></div><div class="card kpi"><div class="v">' + r.updates + '</div><div class="l">' + esc(t('with updates')) + '</div></div></div>' +
    '<div class="row mb">' + seg('invf', [['', t('All')], ['yes', t('installed')], ['no', t('not installed')], ['upd', t('with updates')]], f) + '</div>' +
    '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('Category')) + '</th><th>' + esc(t('Installed')) + '</th><th>' + esc(t('Version')) + '</th><th></th></tr></thead><tbody>' +
    rows.map(function (x) { return '<tr><td><b>' + esc(x.Name) + '</b><div class="muted small mono">' + esc(x.ID) + '</div></td><td>' + esc(x.Category) + '</td><td>' + (x.Installed === 'Yes' ? '<span class="badge ok">' + esc(t('yes')) + '</span>' : '<span class="badge">' + esc(t('no')) + '</span>') + '</td><td class="mono small">' + esc(x.Version) + '</td><td>' + (x.Update ? '<span class="badge warn">' + esc(t('update available')) + '</span>' : '') + '</td></tr>'; }).join('') + '</tbody></table></div>';
}
A.invGo = function () { S.f.dtab = 'inventory'; go('data'); if (!S.inv) { A.invRun(); } };
A.invRun = function () { job('inventory.run', {}, t('Inventory report')).then(function (r) { if (r.state === 'done' && r.result) { S.inv = r.result; if (S.page === 'data') { render(true); } } }); };
A.invOpen = function (el) { quick('file.open', { path: el.getAttribute('data-p') }); };
function schedCard() {
  var ts = S.tasks;
  if (!ts) { setTimeout(A.tasksLoad, 0); }
  var list = ts ? arr(ts.tasks) : [];
  return '<div class="card mt"><h3>' + ico('clock') + esc(t('Scheduled tasks')) + '</h3><div class="sub">' + esc(t('Windows Task Scheduler: runs ITToolBox hidden with -RunTask, elevated: as you (while logged on) or as SYSTEM (even with nobody logged on).')) + '</div>' +
    (list.length ? '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('Status')) + '</th><th>' + esc(t('Runs as')) + '</th><th>' + esc(t('Next run')) + '</th><th>' + esc(t('Last run')) + '</th><th></th></tr></thead><tbody>' +
      list.map(function (x) { return '<tr><td><b>' + esc(x.Name) + '</b></td><td>' + esc(x.State) + '</td><td class="small">' + esc(/system/i.test(x.Who || '') ? t('SYSTEM (no session needed)') : (x.Who || '')) + '</td><td class="mono small">' + esc(x.Next) + '</td><td class="mono small">' + esc(x.Last) + (x.Last ? ' <span class="muted">(' + esc(x.Result) + ')</span>' : '') + '</td><td class="act">' + btn('', 'taskRun', { kind: 'ghost', sm: 1, ic: 'play', title: t('Run now'), data: 'data-n="' + esc(x.Name) + '"' }) + btn('', 'taskDel', { kind: 'ghost', sm: 1, ic: 'trash', title: t('Delete'), data: 'data-n="' + esc(x.Name) + '"' }) + '</td></tr>'; }).join('') +
      '</tbody></table></div>' : '<div class="muted mb">' + esc(ts ? t('No ITToolBox tasks yet.') : t('Working...')) + '</div>') +
    '<div class="btns mt">' + btn(t('New task'), 'taskNew', { kind: 'pri', ic: 'plus' }) + btn(t('Refresh'), 'tasksLoad', { ic: 'refresh' }) + '</div></div>';
}
A.tasksLoad = function () { quick('tasks.list', {}).then(function (r) { S.tasks = r || { tasks: [] }; if (S.page === 'services') { render(true); } }); };
A.taskNew = function () {
  var kinds = (S.tasks && S.tasks.kinds) || { UpgradeAll: 'Update all apps', Sync: 'Catalog sync', Inventory: 'Inventory report' };
  var o = function (l, cur) { return l.map(function (x) { return '<option value="' + esc(x[0]) + '"' + (x[0] === cur ? ' selected' : '') + '>' + esc(x[1]) + '</option>'; }).join(''); };
  var body = '<div class="form c2"><label class="f full">' + esc(t('Task')) + '<select class="in" name="kind">' + o(Object.keys(kinds).map(function (k) { return [k, t(kinds[k])]; }), 'UpgradeAll') + '</select></label>' +
    '<label class="f">' + esc(t('Frequency')) + '<select class="in" name="every">' + o([['Daily', t('Daily')], ['Weekly', t('Weekly')]], 'Daily') + '</select></label>' +
    '<label class="f">' + esc(t('Day (weekly)')) + '<select class="in" name="day">' + o(['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'].map(function (d) { return [d, t(d)]; }), 'Sunday') + '</select></label>' +
    '<label class="f">' + esc(t('Time')) + '<input class="in mono" name="at" value="03:00" placeholder="HH:mm"></label>' +
    '<label class="f full" id="wakeBox" hidden>' + esc(t('PCs to wake (empty = all known PCs)')) + '<input class="in mono" name="pcs" placeholder="' + esc(((S.tasks && S.tasks.pcs) || []).join(' ')) + '"></label>' +
    '<label class="f full">' + esc(t('Runs')) + '<select class="in" name="runas">' + o([['User', t('While I am logged on (as me)')], ['System', t('Even with nobody logged on (SYSTEM account)')]], 'User') + '</select></label></div>';
  formBox({ title: t('New task'), body: body, onOpen: function (el) { var k = el.querySelector('[name=kind]'), w = el.querySelector('#wakeBox'); var f = function () { w.hidden = k.value !== 'Wake'; }; k.addEventListener('change', f); f(); }, check: function (v) { return /^([01]?\d|2[0-3]):[0-5]\d$/.test(v.at.trim()) ? '' : t('Time') + ': HH:mm'; } }).then(function (v) {
    if (v) { quick('tasks.save', { kind: v.kind, pcs: (v.pcs || '').trim(), every: v.every, day: v.day, at: v.at.trim(), runas: v.runas }, t('Saved.')).then(A.tasksLoad); }
  });
};
A.taskDel = function (el) { var n = el.getAttribute('data-n'); confirmBox(t('Delete') + ': ' + n, '<p>' + esc(t('This cannot be undone.')) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('tasks.delete', { name: n }, t('Deleted.')).then(A.tasksLoad); } }); };
A.taskRun = function (el) { quick('tasks.run', { name: el.getAttribute('data-n') }, t('Started in the background.')).then(function () { setTimeout(A.tasksLoad, 3000); }); };
A.remoteSel = function (el) {
  var verb = el.getAttribute('data-v') || 'Install', l = selectedApps();
  if (!l.length) { return; }
  var body = '<p>' + esc(verb === 'Install' ? t('Install on other PCs (WinRM):') : t('Uninstall on other PCs (WinRM):')) + '</p>' + appListHtml(l) +
    '<label class="f mt">' + esc(t('Computers')) + '<textarea class="in mono" name="pcs" rows="3" placeholder="PC01, PC02 192.168.1.20 ..." autofocus>' + esc((S.fleetPrefill || []).join(' ')) + '</textarea></label>' +
    (fleetPcs().length ? '<div class="row mt"><span class="muted small">' + esc(t('Known PCs')) + ':</span>' + fleetPcs().map(function (p) { return btn(p.Name, 'pcAdd', { sm: 1, data: 'data-n="' + esc(p.Target || p.Name) + '"' }); }).join('') + '</div>' : '<div class="muted small mt">' + esc(t('Tip: the Remote Box page finds the PCs that run ITToolBox and fills this list.')) + '</div>') +
    '' + authSel() + '' +
    '<div class="note mt">' + esc(t('Needs PowerShell remoting on the targets, an admin account there and winget for Winget / Store apps. Downloads run on each PC with the SHA-256 check.')) + '</div>';
  formBox({ title: verb === 'Install' ? t('Install on other PCs') : t('Uninstall on other PCs'), wide: true, danger: verb !== 'Install', ok: verb === 'Install' ? t('Install') : t('Uninstall'), body: body,
    check: function (v) { return v.pcs.trim() ? '' : t('Computers') + ': ' + t('Required'); } }).then(function (v) {
    if (v) { job('remote.deploy', { ids: l.map(function (a) { return a.ID; }), computers: v.pcs, verb: verb, auth: authOf(v) }, (verb === 'Install' ? t('Install on other PCs') : t('Uninstall on other PCs')), { keepOpen: true }); }
  });
};

/* ------------------------------------------------------------ remote box --- */
function fleetPcs() { return S.fleet ? arr(S.fleet.pcs) : []; }
function fleetRole() { return (S.fleet && S.fleet.role) || 'None'; }
function fleetTargets() { var sel = selKeys('fleet'); return fleetPcs().filter(function (p) { return sel.indexOf(p.Name) >= 0; }).map(function (p) { return p.Target || p.Name; }); }
function fleetYn(b) { return b ? '<span class="badge ok">OK</span>' : '<span class="badge">NO</span>'; }
function rowsBox(title, rows, cols) {
  var h = '<div class="wrap"><table class="tbl"><thead><tr>' + cols.map(function (c) { return '<th>' + esc(t(c[1])) + '</th>'; }).join('') + '</tr></thead><tbody>' +
    arr(rows).map(function (r) { var ok = r.Ok === true || r.Result === 'OK' || r.Result === 'NO CHANGE'; return '<tr>' + cols.map(function (c, i) { var v = r[c[0]]; return '<td class="' + (i > 1 ? 'small' : '') + '">' + (c[0] === 'Result' || c[0] === 'Ok' ? '<span class="badge ' + (ok ? 'ok' : 'err') + '">' + esc(c[0] === 'Ok' ? (ok ? 'OK' : t('Failed')) : String(v)) + '</span>' : esc(v === undefined || v === null ? '' : String(v))) + '</td>'; }).join('') + '</tr>'; }).join('') + '</tbody></table></div>';
  return modal({ title: title, wide: true, body: h, buttons: [{ label: t('Close'), kind: 'pri', value: 'ok' }] });
}
function roleCard(kind, role) {
  var isO = kind === 'O', on = isO ? role === 'Orchestrator' : role === 'Agent', locked = isO ? role === 'Agent' : role === 'Orchestrator';
  var title = isO ? t('Orchestrator') : t('Agent'), icn = isO ? 'layers' : 'power';
  var txt = isO ? t('Controls other PCs: discover them, install apps / packs / scripts, wake, shut down and restart.') : t('This PC can be found and controlled by an orchestrator (WinRM + hidden startup task).');
  var act = on ? btn(isO ? t('Turn off') : t('Turn off'), isO ? 'rbRole' : 'agentOff', { kind: 'danger', ic: 'x', data: 'data-o="0"' })
    : btn(isO ? t('Enable Orchestrator') : t('Prepare this PC'), isO ? 'rbRole' : 'agentOn', { kind: locked ? '' : 'pri', ic: icn, dis: locked, data: 'data-o="1"', title: locked ? t('A PC is either Orchestrator or Agent: turn the other one off first.') : '' });
  return '<div class="rb-role' + (on ? ' on' : '') + (locked ? ' lock' : '') + '"><div class="ic">' + ico(icn) + '</div><div class="tx"><h3>' + esc(title) + ' ' + (on ? '<span class="badge ok">' + esc(t('Active')) + '</span>' : (locked ? '<span class="badge">' + ico('lock') + ' ' + esc(t('Locked')) + '</span>' : '<span class="badge">' + esc(t('Off')) + '</span>')) + '</h3><p>' + esc(txt) + '</p></div><div class="btns">' + act + '</div></div>';
}
function agentCard(ag) {
  return '<div class="card mt"><h3>' + ico('power') + esc(t('This PC: agent mode')) + ' ' + (ag && ag.Running ? '<span class="badge ok">ON</span>' : '<span class="badge">OFF</span>') + '</h3><div class="sub">' + esc(t('Prepare this PC so another ITToolBox can find it and send it orders. Needs Administrator.')) + '</div>' +
    (ag ? '<dl class="kv mb"><dt>' + esc(t('Startup task')) + '</dt><dd>' + esc(ag.Task) + '</dd><dt>WinRM</dt><dd>' + fleetYn(ag.WinRM) + '</dd><dt>' + esc(t('Firewall (discovery)')) + '</dt><dd>' + fleetYn(ag.Firewall) + '</dd><dt>' + esc(t('Answers discovery')) + '</dt><dd>' + fleetYn(ag.Listening) + '</dd><dt>' + esc(t('Allowed from')) + '</dt><dd class="mono small">' + esc(ag.AllowFrom) + '</dd>' +
      (ag.Group ? '<dt>' + esc(t('Group')) + '</dt><dd>' + esc(ag.Group) + '</dd>' : '') + (ag.Version ? '<dt>' + esc(t('Script copy')) + '</dt><dd>v' + esc(ag.Version) + '</dd>' : '') + '</dl>' : '<div class="muted mb">' + esc(t('Working...')) + '</div>') +
    '<div class="btns">' + btn(t('Refresh'), 'fleetLoad', { ic: 'refresh' }) +
      (ag && ag.Task && ag.Task !== 'Not installed' ? (ag.Running ? btn(t('Stop service'), 'agentStop', { ic: 'x' }) : btn(t('Start service'), 'agentStart', { ic: 'power' })) : '') + '</div></div>';
}
PAGES.remote = {
  render: function () {
    var fl = S.fleet; if (!fl) { setTimeout(A.fleetLoad, 0); }
    var role = fleetRole(), pcs = fleetPcs(), ag = (fl && fl.agent) || null, n = selKeys('fleet').length, live = S.fleetLive || {};
    var head = hdr(t('Remote Box'), esc(t('Control other PCs from here (Orchestrator) or let this PC be controlled (Agent).')),
      role === 'Orchestrator' ? '<span class="muted small" title="' + esc(t('How often the PCs are checked for the agent')) + '">' + esc(t('Check every')) + '</span>' + seg('fleetCheck', [[5, '5 s'], [10, '10 s'], [20, '20 s']], (fl && fl.interval) || 10) + btn(t('Add PC'), 'fleetAdd', { ic: 'plus' }) + btn(t('Discover'), 'fleetDiscover', { kind: 'pri', ic: 'wifi' }) : '');
    var out = head + '<div class="rb-roles">' + roleCard('O', role) + roleCard('A', role) + '</div>';
    if (!fl) { out += '<div class="empty mt"><div class="spin" style="margin:0 auto 10px"></div>' + esc(t('Loading Remote Box...')) + '</div>'; }
    if (role === 'Agent') { out += agentCard(ag); }
    if (role === 'Orchestrator') {
      var withMac = pcs.filter(function (p) { return p.Mac; }).length, answering = pcs.filter(function (p) { return live[p.Name]; }).length, winrm = pcs.filter(function (p) { return p.WinRM; }).length;
      var st = function (v, l, i) { return '<div class="rb-st">' + ico(i) + '<div><b>' + v + '</b><span>' + esc(l) + '</span></div></div>'; };
      out += '<div class="rb-stats">' + st(pcs.length, t('Known PCs'), 'server') + st(answering, t('Answering now'), 'wifi') + st(winrm, 'WinRM', 'zap') + st(withMac, t('Wake on LAN ready'), 'power') + '</div>';
      var cards = pcs.map(function (p) {
        var on = !!S.sel.fleet[p.Name], isLive = !!live[p.Name], nm = esc(p.Name);
        var q = function (act, icn, tt) { return '<button class="btn sm ghost" data-a="fleetPower" data-act="' + act + '" data-n="' + esc(p.Target || p.Name) + '" title="' + esc(tt) + '">' + ico(icn) + '</button>'; };
        var isUp = isLive || !!(S.fleetUp || {})[p.Name];
        var offl = !!S.fleetChecked && !isUp;
        var noAg = !!S.fleetChecked && !p.Version && !isLive && !offl;
        return '<div class="rb-pc' + (on ? ' sel' : '') + ((noAg || offl) ? ' noag' : '') + '"><div class="hd"><input type="checkbox" class="chk" data-fs="' + esc(p.Name) + '" ' + (on ? 'checked' : '') + '><div class="av" style="background:' + hashCol(p.Name) + '">' + esc(initials(p.Name)) + '</div><div class="tx"><div class="nm"><span class="led ' + (isLive ? 'ok' : (noAg ? 'err' : (p.WinRM ? 'warn' : ''))) + '"></span>' + nm + '</div><div class="ds mono">' + esc(p.Ip || p.Target || '-') + '</div></div></div>' +
          '<div class="meta"><span class="mono">' + esc(p.Mac || t('MAC unknown')) + '</span></div>' +
          '<div class="tags">' + (offl ? '<span class="badge err" title="' + esc(t('No answer to ping or to the WinRM / file sharing ports. It is checked again in the background.')) + '">' + esc(t('Offline')) + '</span>' : '') + (p.Cred ? '<span class="badge" title="' + esc(t('Default credential for this PC')) + '">' + ico('lock') + ' ' + esc(p.Cred) + '</span>' : '') + (noAg ? '<span class="badge err" title="' + esc(t('No agent answered: only usable for Wake on LAN. It is checked again in the background.')) + '">' + esc(t('WoL only - no agent')) + '</span>' : '') + (p.Version ? '<span class="badge' + (verOld(p.Version) ? ' warn' : '') + '"' + (verOld(p.Version) ? ' title="' + esc(t('Older than this orchestrator. Select it and use Update ITToolBox.')) + '"' : '') + '>v' + esc(p.Version) + (verOld(p.Version) ? ' \u2191' : '') + '</span>' : '') + (p.Manual ? '<span class="badge">' + esc(t('manual')) + '</span>' : (p.WinRM ? '<span class="badge ok">WinRM</span>' : '<span class="badge warn">' + esc(t('WinRM off')) + '</span>')) + (p.InWol ? '<span class="badge info">WoL</span>' : '') + '</div>' +
          '<div class="qa">' + q('Wake', 'play', t('Wake on LAN')) + q('Restart', 'refresh', t('Restart')) + q('Shutdown', 'power', t('Shut down')) + '<button class="btn sm ghost" data-a="pcCred" data-n="' + esc(p.Name) + '" title="' + esc(t('Default credential for this PC')) + '">' + ico('lock') + '</button><button class="btn sm ghost" data-a="rfOpen" data-n="' + esc(p.Target || p.Name) + '" title="' + esc(t('Files')) + '">' + ico('server') + '</button></div></div>';
      }).join('');
      var allOn = pcs.length && pcs.every(function (p) { return S.sel.fleet[p.Name]; });
      var bulk = n ? '<div class="bulk"><b>' + n + ' ' + esc(t('selected')) + '</b><div class="sp"></div>' + btn(t('Install'), 'fleetDeploy', { kind: 'pri', ic: 'download', data: 'data-v="Install"' }) + btn(t('Uninstall'), 'fleetDeploy', { ic: 'trash', data: 'data-v="Uninstall"' }) +
        btn(t('Check apps'), 'fleetInventory', { ic: 'check' }) + btn(t('Update all apps'), 'fleetUpgrade', { ic: 'refresh' }) + btn(t('Update ITToolBox'), 'fleetUpdate', { ic: 'upload' }) + btn(t('Wake'), 'fleetPower', { ic: 'play', data: 'data-act="Wake"' }) + btn(t('Restart'), 'fleetPower', { ic: 'refresh', data: 'data-act="Restart"' }) + btn(t('Shut down'), 'fleetPower', { ic: 'power', data: 'data-act="Shutdown"' }) + btn(t('Scheduled'), 'fleetPower', { ic: 'clock', data: 'data-act="Sched"' }) + btn(t('Cancel scheduled'), 'fleetPower', { ic: 'x', data: 'data-act="Cancel"' }) +
        btn(t('Send files'), 'fleetSend', { ic: 'upload' }) + btn(t('Get files'), 'fleetGet', { ic: 'download' }) + btn(t('Add to Wake on LAN'), 'fleetWol', { ic: 'plus' }) + btn(t('Test connection'), 'fleetTest', { ic: 'zap' }) + btn(t('Remove from list'), 'fleetForget', { kind: 'danger', ic: 'trash' }) + btn(t('Clear'), 'clearSel', { kind: 'ghost', data: 'data-k="fleet"' }) + '</div>' : '';
      out += pcs.length ? '<div class="row mt" style="justify-content:space-between"><label class="row" style="cursor:pointer"><input type="checkbox" class="chk" id="fleetAll" ' + (allOn ? 'checked' : '') + '><span class="muted small">' + esc(t('Select all')) + '</span></label></div><div class="rb-pcs">' + cards + '</div>' + bulk :
        '<div class="mt">' + emptyBox('server', t('No PCs yet'), fl ? t('Run Discover (the PCs need agent mode ON) or add PCs by name / IP.') : t('Working...'), btn(t('Discover'), 'fleetDiscover', { kind: 'pri', ic: 'wifi' }) + btn(t('Add PC'), 'fleetAdd', { ic: 'plus' })) + '</div>';
    }
    if (role === 'None' && fl) { out += '<div class="note mt">' + esc(t('Choose a role for this PC. A PC is either Orchestrator or Agent, never both.')) + '</div>'; }
    if (role === 'Orchestrator') { out += credCard(); }
    out += '<details class="card mt rb-guide"><summary>' + ico('layers') + esc(t('How it works')) + '</summary><div class="mono small" style="white-space:pre-wrap">' + esc(fl ? arr(fl.guide).join('\n') : '') + '</div></details>';
    return out;
  },
  mount: function () {
    $$('[data-fs]').forEach(function (c) { c.addEventListener('change', function () { S.sel.fleet[c.getAttribute('data-fs')] = c.checked; render(true); }); });
    var all = $('#fleetAll'); if (all) { all.addEventListener('change', function () { S.sel.fleet = {}; if (all.checked) { fleetPcs().forEach(function (d) { S.sel.fleet[d.Name] = true; }); } render(true); }); }
  }
};
A.fleetLoad = function () { quick('fleet.list', {}, '', t('Loading Remote Box...')).then(function (r) { S.fleet = r || { pcs: [] }; if (S.page === 'remote') { render(true); } A.fleetAgents(); }); };
/* background check: which PCs answer as agents (red "WoL only" for the ones that do not); repeated every N s (selector, default 10) while this page is open */
A.fleetAgents = function () {
  if (S.agentBusy || S.page !== 'remote' || fleetRole() !== 'Orchestrator' || document.hidden) { return; }
  var names = fleetPcs().map(function (p) { return p.Name; }); if (!names.length) { return; }
  S.agentBusy = true;
  api('fleet.agents', { names: names }).then(function (j) {
    S.agentBusy = false;
    if (j && j.ok && j.result) { var lv = {}, uv = {}; arr(j.result.live).forEach(function (n) { lv[n] = true; }); arr(j.result.up).forEach(function (n) { uv[n] = true; }); S.fleetLive = lv; S.fleetUp = uv; S.fleetChecked = true; if (S.page === 'remote') { A.fleetLoadQuiet(); } }
  }, function () { S.agentBusy = false; });
};
A.fleetLoadQuiet = function () { api('fleet.list', { agent: false }).then(function (j) { if (j && j.ok && j.result) { var ag = S.fleet && S.fleet.agent; S.fleet = j.result; S.fleet.agent = ag; } if (S.page === 'remote') { render(true); } }); };
function fleetTick() { var s = Number(S.fleet && S.fleet.interval) || 10; setTimeout(function () { if (S.page === 'remote') { A.fleetAgents(); } fleetTick(); }, Math.max(3, s) * 1000); }
fleetTick();
A.rbRole = function (el) {
  var on = el.getAttribute('data-o') === '1';
  quick('role.set', { orchestrator: on }, on ? t('Orchestrator enabled.') : t('Orchestrator off.'), t('Changing role...')).then(A.fleetLoad);
};
A.fleetDiscover = function () {
  formBox({ title: t('Discover'), ok: t('Discover'), body: '<div class="form"><label class="f">' + esc(t('Other subnets / IPs (optional)')) + '<input class="in mono" name="extra" placeholder="10.0.5.0/24 192.168.2.0/24" autofocus></label>' +
    '<label class="f">' + esc(t('Group (optional)')) + '<input class="in" name="group"></label></div><div class="note mt">' + esc(t('Broadcasts do not cross routers: type the other subnets. The PCs must have agent mode ON.')) + '</div>', check: function () { return ''; } }).then(function (v) {
    if (!v) { return; }
    toast(t('Searching...'));
    quick('fleet.discover', { extra: v.extra.trim(), group: v.group.trim() }, '', t('Searching for PCs on the network...')).then(function (r) {
      var f = arr(r && r.found); S.fleetLive = {}; f.forEach(function (p) { S.fleetLive[p.Name] = true; });
      toast(f.length + ' ' + t('PC(s) found'), f.length ? '' : 'warn');
      A.fleetLoad();
      if (f.length) { confirmBox(t('Add to Wake on LAN'), '<p>' + esc(t('Add the PCs found to Wake on LAN (MAC detected automatically)?')) + '</p><p class="mono small">' + esc(f.map(function (p) { return p.Name; }).join(', ')) + '</p>', { ok: t('Add') }).then(function (ok) { if (ok) { quick('fleet.wol', { names: f.map(function (p) { return p.Name; }) }).then(function (x) { rowsBox(t('Add to Wake on LAN'), x && x.rows, [['Name', 'PC'], ['Ok', 'Result'], ['Detail', 'Detail']]); A.fleetLoad(); }); } }); }
    });
  });
};
A.fleetAdd = function () {
  formBox({ title: t('Add PC'), body: '<label class="f">' + esc(t('Computers')) + '<textarea class="in mono" name="names" rows="3" placeholder="PC01 192.168.1.20 ..." autofocus></textarea></label>', check: function (v) { return v.names.trim() ? '' : t('Computers') + ': ' + t('Required'); } }).then(function (v) {
    if (v) { quick('fleet.add', { names: v.names }, t('Saved.')).then(A.fleetLoad); }
  });
};
A.pcCred = function (el) {
  var n = el.getAttribute('data-n'), p = fleetPcs().filter(function (x) { return x.Name === n; })[0] || {}, cs = arr(S.fleet && S.fleet.creds);
  var opts = '<option value="">' + esc(t('(none: current account or the credential assigned in the list)')) + '</option>' + cs.map(function (c) { return '<option value="' + esc(c.Name) + '"' + (c.Name === p.Cred ? ' selected' : '') + '>' + esc(c.Name + ' (' + c.User + ')') + '</option>'; }).join('');
  formBox({ title: t('Default credential for this PC') + ': ' + n, ok: t('Save'), body: '<label class="f">' + esc(t('Credential')) + '<select class="in" name="cred">' + opts + '</select></label><div class="note mt">' + esc(t('It is used when you leave "Run with" on its default. You can still choose another one each time.')) + '</div>', check: function () { return ''; } }).then(function (v) {
    if (v) { quick('fleet.pccred', { name: n, cred: v.cred }, t('Saved.')).then(A.fleetLoad); }
  });
};
A.fleetForget = function () {
  var l = selKeys('fleet'); if (!l.length) { return; }
  confirmBox(t('Remove from list'), '<p>' + esc(l.join(', ')) + '</p>', { danger: true, ok: t('Remove from list') }).then(function (ok) { if (ok) { quick('fleet.forget', { names: l }, t('Deleted.')).then(function () { S.sel.fleet = {}; A.fleetLoad(); }); } });
};
A.fleetTest = function () { var l = fleetTargets(); if (l.length) { job('fleet.test', { names: l }, t('Test connection'), { keepOpen: true }); } };
A.fleetSend = function () {
  var l = fleetTargets(); if (!l.length) { return; }
  formBox({ title: t('Send files'), ok: t('Send'), wide: true, body: '<label class="f">' + esc(t('Computers')) + '<textarea class="in mono" name="pcs" rows="2">' + esc(l.join(' ')) + '</textarea></label>' +
    '<label class="f mt">' + esc(t('Files / folders on this PC (one path per line)')) + '<textarea class="in mono" name="paths" rows="4" placeholder="C:\\Installers\\app.msi" autofocus></textarea></label>' + pkBtn('paths', 'files') +
    '<label class="f mt">' + esc(t('Destination folder on the remote PCs')) + '<input class="in mono" name="dest" placeholder="C:\\Temp\\ITB"></label>' + rkBtn('dest', 'folder') +
    '' + authSel() + '' +
    '<div class="note mt">' + esc(t('Copies over WinRM in 1 MB chunks, with overall and per-file progress. Existing files with the same name are overwritten.')) + '</div>',
    check: function (v) { if (!v.pcs.trim()) { return t('Computers') + ': ' + t('Required'); } if (!v.paths.trim()) { return t('Files / folders on this PC (one path per line)'); } return /^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)/.test(v.dest.trim()) ? '' : t('Destination folder on the remote PCs') + ': C:\\Folder'; } }).then(function (v) {
    if (v) { job('fleet.send', { computers: v.pcs, paths: v.paths, dest: v.dest.trim(), auth: authOf(v) }, t('Send files'), { keepOpen: true }); }
  });
};
A.fleetWol = function () {
  var l = selKeys('fleet'); if (!l.length) { return; }
  quick('fleet.wol', { names: l }).then(function (x) { if (x) { rowsBox(t('Add to Wake on LAN'), x.rows, [['Name', 'PC'], ['Ok', 'Result'], ['Detail', 'Detail']]); A.fleetLoad(); } });
};
A.pcAdd = function (el) { var ta = document.querySelector('textarea[name="pcs"]'); if (ta) { ta.value = (ta.value.trim() + ' ' + el.getAttribute('data-n')).trim(); } };
A.fleetInventory = function () {
  var l = fleetTargets(); if (!l.length) { return; }
  formBox({ title: t('Check installed apps'), ok: t('Check'), body: '<p>' + esc(l.join(', ')) + '</p><label class="f">' + esc(t('Apps to check (optional: IDs separated by spaces; empty = the whole catalog)')) + '<input class="in mono" name="ids" placeholder="Git.Git 7zip.7zip"></label>' + authSel() + '', check: function () { return ''; } }).then(function (v) {
    if (v) { job('fleet.inventory', { computers: l.join(' '), ids: (v.ids || '').trim().split(/\s+/).filter(Boolean), auth: authOf(v) }, t('Check installed apps'), { keepOpen: true }); }
  });
};
function verOld(v) {
  var a = String(v || '').split('.').map(Number), b = String((S.fleet && S.fleet.localVersion) || '').split('.').map(Number);
  if (!a[0] || !b[0]) { return false; }
  for (var i = 0; i < 4; i++) { var x = a[i] || 0, y = b[i] || 0; if (x !== y) { return x < y; } }
  return false;
}
A.fleetUpdate = function () {
  var l = fleetTargets(); if (!l.length) { return; }
  var lv = (S.fleet && S.fleet.localVersion) || '';
  formBox({ title: t('Update ITToolBox'), ok: t('Update'), danger: true, body: '<p class="mono small">' + esc(l.join(', ')) + '</p><div class="note">' + esc(t('Sends a clean copy of this version (no catalog, keys or settings) to the agent PCs. Each agent checks it, keeps a backup and goes back by itself if it does not start.')) + ' v' + esc(lv) + '</div>' +
    '<label class="row mt" style="cursor:pointer"><input type="checkbox" class="chk" name="force"><span>' + esc(t('Reinstall even if the version is the same or newer')) + '</span></label>' + authSel(), check: function () { return ''; } }).then(function (v) {
    if (v) { job('fleet.update', { computers: l.join(' '), force: !!v.force, auth: authOf(v) }, t('Update ITToolBox'), { keepOpen: true }); }
  });
};
A.fleetUpgrade = function () {
  var l = fleetTargets(); if (!l.length) { return; }
  formBox({ title: t('Update all apps'), ok: t('Update'), danger: true, body: '<p>' + esc(l.join(', ')) + '</p>' + authSel() + '', check: function () { return ''; } }).then(function (v) {
    if (v) { job('remote.deploy', { ids: [], computers: l.join(' '), verb: 'UpgradeAll', auth: authOf(v) }, t('Update all apps'), { keepOpen: true }); }
  });
};
// Install / uninstall: apps, packs and scripts in one dialog
A.fleetDeploy = function (el) {
  var verb = el.getAttribute('data-v') || 'Install', l = fleetTargets(); if (!l.length) { return; }
  var inst = verb === 'Install', sc = arr(st().scripts);
  var list = function (kind, items, lab) { return '<details class="rb-sec"' + (kind === 'a' ? ' open' : '') + '><summary>' + esc(lab) + ' <span class="badge" data-cnt="' + kind + '">0</span></summary><div class="rb-pick" data-kind="' + kind + '">' +
    items.map(function (x) { return '<label class="rb-opt" data-s="' + esc((x.n + ' ' + (x.d || '')).toLowerCase()) + '"><input type="checkbox" class="chk" data-k="' + kind + '" value="' + esc(x.v) + '"><span>' + esc(x.n) + '</span><em>' + esc(x.d || '') + '</em></label>'; }).join('') + '</div></details>'; };
  var body = '<label class="f">' + esc(t('Computers')) + '<textarea class="in mono" name="pcs" rows="2">' + esc(l.join(' ')) + '</textarea></label>' +
    '<input class="in mt" id="rbFilter" placeholder="' + esc(t('Filter...')) + '">' +
    list('a', apps().map(function (a) { return { v: a.ID, n: a.Name, d: a.Category }; }), t('Applications')) +
    (inst ? list('p', packs().map(function (p) { return { v: p.Name, n: p.Name, d: arr(p.Apps).length + ' ' + t('apps') }; }), t('Packs')) + list('s', sc.map(function (s) { return { v: s.Name, n: s.Name, d: s.Category }; }), t('Scripts')) : '') +
    '' + authSel() + '' +
    '<div class="note mt">' + esc(t('Needs PowerShell remoting on the targets and an admin account there. Scripts run on each PC with its own PowerShell.')) + '</div>';
  var picked = { a: [], p: [], s: [] };
  formBox({ title: inst ? t('Install on PCs') : t('Uninstall on PCs'), wide: true, danger: !inst, ok: inst ? t('Install') : t('Uninstall'), body: body,
    onOpen: function (box) {
      var upd = function () { ['a', 'p', 's'].forEach(function (k) { var c = $$('input[data-k="' + k + '"]:checked', box).length, b = $('[data-cnt="' + k + '"]', box); if (b) { b.textContent = c; } }); };
      box.addEventListener('change', upd);
      var f = $('#rbFilter', box); if (f) { f.addEventListener('input', function () { var q = f.value.trim().toLowerCase(); $$('.rb-opt', box).forEach(function (o) { o.style.display = !q || o.getAttribute('data-s').indexOf(q) >= 0 ? '' : 'none'; }); }); }
    },
    check: function (v, box) {
      ['a', 'p', 's'].forEach(function (k) { picked[k] = $$('input[data-k="' + k + '"]:checked', box).map(function (i) { return i.value; }); });
      if (!v.pcs.trim()) { return t('Computers') + ': ' + t('Required'); }
      return picked.a.length + picked.p.length + picked.s.length ? '' : t('Select at least one application, pack or script.');
    } }).then(function (v) {
    if (v) { job('remote.deploy', { ids: picked.a, packs: picked.p, scripts: picked.s, computers: v.pcs, verb: verb, auth: authOf(v) }, inst ? t('Install on PCs') : t('Uninstall on PCs'), { keepOpen: true }); }
  });
};
// Power: Wake | Restart | Shutdown | Sched (scheduled restart / shutdown) | Cancel
A.fleetPower = function (el) {
  var act = el.getAttribute('data-act'), one = el.getAttribute('data-n'), l = one ? [one] : fleetTargets(); if (!l.length) { return; }
  if (act === 'Wake') {
    var names = one ? fleetPcs().filter(function (p) { return (p.Target || p.Name) === one; }).map(function (p) { return p.Name; }) : selKeys('fleet');
    quick('fleet.wake', { names: names }).then(function (x) { if (x) { toast(arr(x.rows).filter(function (r) { return r.Ok; }).length + '/' + arr(x.rows).length + ' ' + t('magic packets sent'), 'ok'); rowsBox(t('Wake on LAN'), x.rows, [['Name', 'PC'], ['Mac', 'MAC'], ['Ok', 'Result'], ['Detail', 'Detail']]); } });
    return;
  }
  var sched = act === 'Sched', cancel = act === 'Cancel';
  var title = cancel ? t('Cancel scheduled') : sched ? t('Scheduled restart / shutdown') : act === 'Restart' ? t('Restart') : t('Shut down');
  var body = '<p class="mono small">' + esc(l.join(', ')) + '</p>' +
    (sched ? '<div class="form c2"><label class="f">' + esc(t('Action')) + '<select class="in" name="what"><option value="Restart">' + esc(t('Restart')) + '</option><option value="Shutdown">' + esc(t('Shut down')) + '</option></select></label><label class="f">' + esc(t('When')) + '<input class="in mono" name="delay" value="30m" placeholder="30s | 30m | 2h | 22:30"></label></div>' : '') +
    (!cancel ? '<label class="f mt">' + esc(t('Message for the user (optional)')) + '<input class="in" name="msg" maxlength="200"></label>' + (!sched ? '<label class="f mt">' + esc(t('Delay (optional)')) + '<input class="in mono" name="delay" placeholder="0 | 30s | 5m"></label>' : '') + '<label class="row mt" style="cursor:pointer"><input type="checkbox" class="chk" name="force"><span>' + esc(t('Force: close apps without asking')) + '</span></label>' : '') +
    '' + authSel() + '';
  formBox({ title: title, ok: title, danger: act === 'Shutdown' || (sched), body: body, check: function (v) { return sched && !/^(\d{1,7}\s*[smhd]?|([01]?\d|2[0-3]):[0-5]\d)$/i.test((v.delay || '').trim()) ? t('When') + ': 30s | 30m | 2h | 22:30' : ''; } }).then(function (v) {
    if (!v) { return; }
    job('fleet.power', { computers: l.join(' '), action: cancel ? 'Cancel' : (sched ? v.what : act), delay: (v.delay || '').trim(), message: (v.msg || '').trim(), force: !!v.force, auth: authOf(v) }, title, { keepOpen: true });
  });
};
A.agentOn = function () {
  formBox({ title: t('Prepare this PC'), ok: t('Prepare'), wide: true, body: '<div class="form"><label class="f">' + esc(t('Who may connect')) + '<input class="in mono" name="allow" value="LocalSubnet" placeholder="LocalSubnet | Any | 10.0.0.5,10.0.1.0/24"></label>' +
    '<label class="f">' + esc(t('Group (optional)')) + '<input class="in" name="group"></label><label class="row mt" style="cursor:pointer"><input type="checkbox" class="chk" name="wg"><span>' + esc(t('This PC is NOT in a domain and is managed with a local administrator account')) + '</span></label></div>' +
    '<div class="note mt">' + esc(t('Enables WinRM, limits the firewall to the scope above, keeps a copy of the script and registers a hidden startup task (SYSTEM).')) + '</div>', check: function (v) { return /^(LocalSubnet|Any|[0-9.\/,\s]+)$/i.test(v.allow.trim()) ? '' : t('Who may connect') + ': LocalSubnet | Any | IP / CIDR'; } }).then(function (v) {
    if (v) { job('agent.enable', { allow: v.allow.trim(), group: v.group.trim(), workgroup: !!v.wg }, t('Prepare this PC'), { keepOpen: true }).then(A.fleetLoad); }
  });
};
A.agentStop = function () { job('agent.stop', {}, t('Stop service'), { keepOpen: true }).then(A.fleetLoad); };
A.agentStart = function () { job('agent.start', {}, t('Start service'), { keepOpen: true }).then(A.fleetLoad); };
A.agentOff = function () {
  formBox({ title: t('Turn off'), ok: t('Turn off'), danger: true, body: '<p>' + esc(t('Removes the startup task, the discovery firewall rule and the agent folder.')) + '</p><label class="row mt" style="cursor:pointer"><input type="checkbox" class="chk" name="dr"><span>' + esc(t('Also turn WinRM off')) + '</span></label>', check: function () { return ''; } }).then(function (v) {
    if (v) { job('agent.disable', { remoting: !!v.dr }, t('Turn off'), { keepOpen: true }).then(A.fleetLoad); }
  });
};

/* ------------------------------------------------- credentials + remote files --- */
function b64u(x) { try { return btoa(unescape(encodeURIComponent(x))); } catch (e) { return ''; } }
function authOf(v) { return v.auth === 'manual' ? 'manual:' + b64u((v.mu || '').trim()) + ':' + b64u(v.mp || '') : v.auth; }
document.addEventListener('change', function (e) { var el = e.target; if (el && el.name === 'auth' && el.closest) { var rt = el.closest('.modal'), b = rt && rt.querySelector('.manbox'); if (b) { b.hidden = el.value !== 'manual'; } } });
function authSel() {
  var cs = arr(S.fleet && S.fleet.creds);
  return '<label class="f mt">' + esc(t('Run with')) + '<select class="in" name="auth"><option value="auto">' + esc(t("Each PC's default (else saved for it, else current account)")) + '</option><option value="current">' + esc(t("Current account (this script's permissions)")) + '</option>' +
    cs.map(function (c) { return '<option value="' + esc(c.Name) + '">' + esc(t('Saved') + ': ' + c.Name + ' (' + c.User + ')') + '</option>'; }).join('') + '<option value="manual">' + esc(t('Manual: type user and password now')) + '</option><option value="ask">' + esc(t('Another user (asked in the console)')) + '</option></select></label>' +
    '<div class="manbox form c2 mt" hidden><label class="f">' + esc(t('User')) + '<input class="in mono" name="mu" placeholder="DOMAIN\\user | PC\\user" autocomplete="off"></label><label class="f">' + esc(t('Password')) + '<input class="in" type="password" name="mp" autocomplete="new-password"></label><div class="muted small" style="grid-column:1/-1">' + esc(t('Used only for this action; it is not saved.')) + '</div></div>';
}
function credCard() {
  var cs = arr(S.fleet && S.fleet.creds);
  var rows = cs.map(function (c) {
    return '<tr><td><b>' + esc(c.Name) + '</b></td><td class="mono small">' + esc(c.User) + '</td><td class="small">' + (arr(c.Pcs).length ? esc(arr(c.Pcs).join(', ')) : '<span class="muted">' + esc(t('none')) + '</span>') + '</td><td class="small">' + esc(c.Note || '') + '</td><td style="text-align:right;white-space:nowrap">' +
      '<button class="btn sm ghost" data-a="credEdit" data-n="' + esc(c.Name) + '" title="' + esc(t('Edit')) + '">' + ico('edit') + '</button><button class="btn sm ghost" data-a="credDel" data-n="' + esc(c.Name) + '" title="' + esc(t('Delete')) + '">' + ico('trash') + '</button></td></tr>';
  }).join('');
  return '<div class="card mt"><div class="row" style="justify-content:space-between"><h3>' + ico('lock') + esc(t('Credentials')) + '</h3>' + btn(t('Add credential'), 'credEdit', { ic: 'plus', kind: 'pri' }) + '</div>' +
    '<div class="sub">' + esc(t('Saved logins to use on one or several PCs (also this one). Passwords are protected with Windows DPAPI: only you, on this PC, can use them.')) + '</div>' +
    (cs.length ? '<div class="wrap mt"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('User')) + '</th><th>PCs</th><th>' + esc(t('Note')) + '</th><th></th></tr></thead><tbody>' + rows + '</tbody></table></div>' : '<div class="muted mt">' + esc(t('No saved credentials. Without one the script uses its own (current) permissions.')) + '</div>') + '</div>';
}
A.credEdit = function (el) {
  var n = el.getAttribute('data-n') || '', c = arr(S.fleet && S.fleet.creds).filter(function (x) { return x.Name === n; })[0] || {};
  formBox({ title: n ? t('Edit credential') : t('Add credential'), ok: t('Save'), body: '<div class="form c2"><label class="f">' + esc(t('Name')) + '<input class="in" name="name" value="' + esc(c.Name || '') + '" ' + (n ? 'readonly' : 'autofocus') + ' maxlength="40"></label>' +
    '<label class="f">' + esc(t('User')) + '<input class="in mono" name="user" value="' + esc(c.User || '') + '" placeholder="DOMAIN\\user" autocomplete="off"></label></div>' +
    '<label class="f mt">' + esc(t('Password')) + (n ? ' (' + esc(t('empty = keep')) + ')' : '') + '<input class="in" type="password" name="pw" autocomplete="new-password"></label>' +
    '<label class="f mt">' + esc(t('PCs that use it (names separated by space, * = all)')) + '<input class="in mono" name="pcs" value="' + esc(arr(c.Pcs).join(' ')) + '" placeholder="PC01 SRV-FILES ' + esc(t('this PC name')) + '"></label>' +
    '<label class="f mt">' + esc(t('Note')) + '<input class="in" name="note" value="' + esc(c.Note || '') + '" maxlength="80"></label>',
    check: function (v) { if (!v.name.trim() || !v.user.trim()) { return t('Name') + ' / ' + t('User') + ': ' + t('Required'); } if (!n && !v.pw) { return t('Password') + ': ' + t('Required'); } return ''; } }).then(function (v) {
    if (v) { quick('cred.save', { name: v.name.trim(), user: v.user.trim(), password: v.pw, pcs: v.pcs, note: v.note }, t('Saved.')).then(A.fleetLoad); }
  });
};
A.credDel = function (el) {
  var n = el.getAttribute('data-n');
  confirmBox(t('Delete'), '<p>' + esc(n) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('cred.delete', { names: [n] }, t('Deleted.')).then(A.fleetLoad); } });
};
/* ---- local file picker (browse THIS PC) ---- */
function pickLocal(o) {
  var cur = o.start || '', out = null, folder = o.mode === 'folder';
  return formBox({ title: o.title, wide: true, ok: folder ? t('Use this folder') : t('Add selected'),
    body: '<div class="rb-crumbs mono small" id="pkCr"></div><div class="rb-pick" id="pkList" style="max-height:340px;border:1px solid var(--line);border-radius:9px;margin-top:8px"></div><input class="in mono mt" id="pkPath" placeholder="' + esc(t('Type a path and press Enter')) + '">',
    onOpen: function (box) {
      var list = $('#pkList', box), cr = $('#pkCr', box), pi = $('#pkPath', box), parent = '';
      function load(p) {
        api('local.list', { path: p }).then(function (j) {
          if (!j.ok) { toast(j.error || t('Error'), 'err'); return; }
          var r = j.result; cur = r.Path || ''; parent = r.Parent || ''; pi.value = cur; cr.textContent = cur || t('(drives)');
          var h = cur ? '<div class="rb-opt" data-up="1" style="cursor:pointer"><span>..</span></div>' : '';
          h += arr(r.Items).map(function (it) {
            var full = cur ? (cur.replace(/[\\\/]+$/, '') + (cur.indexOf('/') >= 0 && cur.indexOf('\\') < 0 ? '/' : '\\') + it.Name) : it.Name;
            if (it.IsDir) { return '<div class="rb-opt">' + (folder || !cur ? '' : '<input type="checkbox" class="chk" data-p="' + esc(full) + '">') + '<a href="#" data-dir="' + esc(full) + '" class="rb-ent"><b>' + ico('layers') + ' ' + esc(it.Name) + '</b></a></div>'; }
            return folder ? '' : '<label class="rb-opt"><input type="checkbox" class="chk" data-p="' + esc(full) + '"><span>' + esc(it.Name) + '</span><em>' + esc(rfSize(it.Size)) + '</em></label>';
          }).join('');
          list.innerHTML = h || '<div class="muted small" style="padding:10px">' + esc(t('Empty folder.')) + '</div>';
        });
      }
      box.addEventListener('click', function (e) {
        var d = e.target.closest('[data-dir]'); if (d) { e.preventDefault(); load(d.getAttribute('data-dir')); return; }
        if (e.target.closest('[data-up]')) { load(parent); }
      });
      pi.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); e.stopPropagation(); load(pi.value.trim()); } });
      load(cur);
    },
    check: function (v, box) {
      if (folder) { out = cur ? [cur] : []; return cur ? '' : t('Open a folder first.'); }
      out = $$('input[data-p]:checked', box).map(function (i) { return i.getAttribute('data-p'); });
      return out.length ? '' : t('Tick at least one file or folder.');
    } }).then(function (v) { return v ? out : null; });
}
A.pkBrowse = function (el) {
  var f = document.querySelector('[name="' + el.getAttribute('data-t') + '"]'), m = el.getAttribute('data-m');
  if (!f) { return; }
  pickLocal({ mode: m, title: m === 'folder' ? t('Choose a local folder') : t('Choose local files / folders'), start: m === 'folder' ? f.value.trim() : '' }).then(function (r) {
    if (!r || !r.length) { return; }
    if (m === 'folder') { f.value = r[0]; } else { f.value = (f.value.trim() ? f.value.trim() + '\n' : '') + r.join('\n'); }
  });
};
/* ---- remote picker (Browse remote): folders of a remote PC, refreshed every N s (the Remote Box check speed) ---- */
function pickRemote(o) {
  var cur = o.start || '', out = null, folder = o.mode === 'folder', pc = o.pcs[0], timer = 0, ticked = {}, busyL = false;
  return formBox({ title: o.title, wide: true, ok: folder ? t('Use this folder') : t('Add selected'),
    body: (o.pcs.length > 1 ? '<label class="f">' + esc(t('Browse PC')) + '<select class="in" id="rkPc">' + o.pcs.map(function (n) { return '<option>' + esc(n) + '</option>'; }).join('') + '</select></label>' : '<div class="muted small">' + esc(o.pcs[0]) + '</div>') +
      '<div class="rb-crumbs mono small mt" id="rkCr"></div><div class="rb-pick" id="rkList" style="max-height:320px;border:1px solid var(--line);border-radius:9px;margin-top:8px"></div>' +
      '<input class="in mono mt" id="rkPath" placeholder="' + esc(t('Type a path and press Enter')) + '">' +
      (cur !== undefined ? '<div class="row mt" style="gap:8px"><input class="in" id="rkNew" placeholder="' + esc(t('New folder name')) + '" style="flex:1"><button class="btn sm" type="button" id="rkMk">' + esc(t('Create folder')) + '</button></div>' : '') +
      '<div class="muted small mt" id="rkSt"></div>',
    onOpen: function (box) {
      var list = $('#rkList', box), cr = $('#rkCr', box), pi = $('#rkPath', box), st = $('#rkSt', box), sel = $('#rkPc', box), parent = '';
      function keep() { $$('input[data-p]', box).forEach(function (i) { if (i.checked) { ticked[i.getAttribute('data-p')] = 1; } else { delete ticked[i.getAttribute('data-p')]; } }); }
      function load(p, quiet) {
        if (busyL) { return; } busyL = true; if (!quiet) { st.textContent = t('Working...'); }
        api('rfs.list', { pc: pc, path: p, auth: o.auth }).then(function (j) {
          busyL = false;
          if (!j.ok || (j.result && j.result.Ok === false)) { st.textContent = (j.error || (j.result && j.result.Detail) || t('Error')); return; }
          keep(); var r = j.result; cur = r.Path || ''; parent = rfParent(cur); if (!pi.matches(':focus')) { pi.value = cur; } cr.textContent = cur || t('(drives)');
          var h = cur ? '<div class="rb-opt" data-up="1" style="cursor:pointer"><span>..</span></div>' : '';
          h += arr(r.Items).map(function (it) {
            var full = cur ? rfJoin(cur, it.Name) : it.Name;
            var cb = (folder || !cur) ? '' : '<input type="checkbox" class="chk" data-p="' + esc(full) + '"' + (ticked[full] ? ' checked' : '') + '>';
            if (it.IsDir) { return '<div class="rb-opt">' + cb + '<a href="#" data-dir="' + esc(full) + '" class="rb-ent"><b>' + ico('layers') + ' ' + esc(it.Name) + '</b></a></div>'; }
            return folder ? '' : '<label class="rb-opt">' + cb + '<span>' + esc(it.Name) + '</span><em>' + esc(rfSize(it.Size)) + '</em></label>';
          }).join('');
          list.innerHTML = h || '<div class="muted small" style="padding:10px">' + esc(t('Empty folder.')) + '</div>';
          st.textContent = t('Refreshes every') + ' ' + (Number(S.fleet && S.fleet.interval) || 10) + ' s';
        }, function () { busyL = false; });
      }
      box.addEventListener('click', function (e) {
        var d = e.target.closest('[data-dir]'); if (d) { e.preventDefault(); keep(); load(d.getAttribute('data-dir')); return; }
        if (e.target.closest('[data-up]')) { keep(); load(parent); return; }
        if (e.target.closest('#rkMk')) {
          var nm = $('#rkNew', box).value.trim(); if (!cur) { toast(t('Open a folder first.'), 'warn'); return; } if (!nm) { toast(t('New folder name'), 'warn'); return; }
          api('rfs.act', { pc: pc, op: 'Mkdir', path: cur, arg: nm, auth: o.auth }).then(function (j) { if (!j.ok) { toast(j.error || t('Error'), 'err'); return; } $('#rkNew', box).value = ''; toast(t('Saved.'), 'ok'); busyL = false; load(cur); });
        }
      });
      pi.addEventListener('keydown', function (e) { if (e.key === 'Enter') { e.preventDefault(); e.stopPropagation(); keep(); load(pi.value.trim()); } });
      if (sel) { sel.addEventListener('change', function () { pc = sel.value; ticked = {}; cur = ''; load(''); }); }
      timer = setInterval(function () { if (!document.body.contains(box)) { clearInterval(timer); return; } if (!pi.matches(':focus') && !$('#rkNew', box).matches(':focus')) { load(cur, true); } }, Math.max(3, Number(S.fleet && S.fleet.interval) || 10) * 1000);
      load(cur);
    },
    check: function (v, box) {
      if (folder) { out = cur ? [cur] : []; return cur ? '' : t('Open a folder first.'); }
      keep(); out = Object.keys(ticked); return out.length ? '' : t('Tick at least one file or folder.');
    } }).then(function (v) { clearInterval(timer); return v ? out : null; });
}
function rkAuth() { var a = document.querySelector('[name="auth"]'); return a ? a.value : 'auto'; }
function rkPcs(name) { var f = document.querySelector('[name="' + name + '"]'); return f ? f.value.split(/[\s,;]+/).filter(Boolean) : []; }
A.rkBrowse = function (el) {
  var f = document.querySelector('[name="' + el.getAttribute('data-t') + '"]'), m = el.getAttribute('data-m'), pcs = rkPcs('pcs');
  if (!f) { return; }
  if (!pcs.length) { toast(t('Computers') + ': ' + t('Required'), 'warn'); return; }
  var au = rkAuth(); if (au === 'ask') { toast(t("'Another user' is only available in the console explorer."), 'warn'); return; }
  pickRemote({ pcs: pcs, auth: au, mode: m, title: m === 'folder' ? t('Choose a remote folder') : t('Choose remote files / folders'), start: m === 'folder' ? f.value.trim() : '' }).then(function (r) {
    if (!r || !r.length) { return; }
    if (m === 'folder') { f.value = r[0]; } else { f.value = (f.value.trim() ? f.value.trim() + '\n' : '') + r.join('\n'); }
  });
};
function rkBtn(target, mode) { return btn(t('Browse remote...'), 'rkBrowse', { sm: true, ic: 'server', data: 'data-t="' + target + '" data-m="' + mode + '"' }); }
A.fleetGet = function () {
  var l = fleetTargets(); if (!l.length) { return; }
  formBox({ title: t('Get files'), ok: t('Get'), wide: true, body: '<label class="f">' + esc(t('Computers')) + '<textarea class="in mono" name="pcs" rows="2">' + esc(l.join(' ')) + '</textarea></label>' +
    '<label class="f mt">' + esc(t('Files / folders on the remote PCs (one path per line)')) + '<textarea class="in mono" name="paths" rows="4" placeholder="C:\\Logs\\app.log" autofocus></textarea></label>' + rkBtn('paths', 'files') +
    '<label class="f mt">' + esc(t('Local folder to save into (on this PC)')) + '<input class="in mono" name="dir" placeholder="C:\\Downloads\\FromPCs"></label>' + pkBtn('dir', 'folder') +
    '' + authSel() + '' +
    '<div class="note mt">' + esc(t('Copies over WinRM in 1 MB chunks, with overall and per-file progress. With several PCs, each one goes into its own sub folder. Existing files with the same name are overwritten.')) + '</div>',
    check: function (v) { if (!v.pcs.trim()) { return t('Computers') + ': ' + t('Required'); } if (!v.paths.trim()) { return t('Files / folders on the remote PCs (one path per line)'); } return v.dir.trim() ? '' : t('Local folder to save into (on this PC)'); } }).then(function (v) {
    if (v) { job('fleet.get', { computers: v.pcs, paths: v.paths, dir: v.dir.trim(), auth: authOf(v) }, t('Get files'), { keepOpen: true }); }
  });
};
function pkBtn(target, mode) { return btn(t('Browse...'), 'pkBrowse', { sm: true, ic: 'plus', data: 'data-t="' + target + '" data-m="' + mode + '"' }); }
/* ---- remote file explorer (page 'rfiles') ---- */
function rfJoin(d, n) { return d.replace(/\\+$/, '') + '\\' + n; }
function rfParent(p) { p = p.replace(/\\+$/, ''); if (/^[A-Za-z]:$/.test(p)) { return ''; } var i = p.lastIndexOf('\\'); if (i < 0) { return ''; } var r = p.substring(0, i); return /^[A-Za-z]:$/.test(r) ? r + '\\' : r; }
function rfSize(n) { if (n >= 1073741824) { return (n / 1073741824).toFixed(1) + ' GB'; } if (n >= 1048576) { return (n / 1048576).toFixed(1) + ' MB'; } return Math.max(1, Math.ceil(n / 1024)) + ' KB'; }
A.rfOpen = function (el) {
  S.rf = { pc: el.getAttribute('data-n'), path: '', items: [], auth: 'auto', err: '', note: '' };
  go('rfiles', true); A.rfLoad();
};
A.rfLoad = function (path) {
  var r = S.rf; if (!r) { return; }
  if (typeof path === 'string') { r.path = path; }
  r.err = ''; r.busy = true; render(true); busy(1, t('Reading') + ' ' + r.pc + (r.path ? ': ' + r.path : '') + '...');
  api('rfs.list', { pc: r.pc, path: r.path, auth: r.auth }).then(function (j) {
    r.busy = false; busy(-1);
    if (!j.ok) { r.err = j.error || t('Error'); r.items = []; }
    else if (j.result && j.result.Ok === false) { r.err = j.result.Detail; r.items = []; }
    else { r.items = arr(j.result.Items); r.note = j.result.Detail || ''; }
    if (S.page === 'rfiles') { render(true); }
  });
};
function rfCall(op, path, arg, msg) {
  var r = S.rf;
  return quick('rfs.act', { pc: r.pc, op: op, path: path, arg: arg || '', auth: r.auth }).then(function (x) {
    if (x && x.Ok === false) { toast(x.Detail, 'err', 7000); } else { toast(msg || (x && x.Detail) || t('Done.'), 'ok'); }
    A.rfLoad();
  });
}
PAGES.rfiles = {
  render: function () {
    var r = S.rf; if (!r) { setTimeout(function () { go('remote', true); }, 0); return ''; }
    var cs = arr(S.fleet && S.fleet.creds);
    var crumbs = '<a href="#" data-a="rfGo" data-p="">' + esc(r.pc) + '</a>';
    if (r.path) { var acc = ''; r.path.split('\\').filter(Boolean).forEach(function (seg, i) { acc += (i ? '\\' : '') + seg; var full = i === 0 && /:$/.test(seg) ? seg + '\\' : acc; crumbs += ' <span class="muted">/</span> <a href="#" data-a="rfGo" data-p="' + esc(full) + '">' + esc(seg) + '</a>'; }); }
    var tb = '<div class="row" style="gap:8px;flex-wrap:wrap">' + btn(t('Back to Remote Box'), 'rfBack', { ic: 'x' }) + btn(t('Up'), 'rfUp', { ic: 'refresh', dis: !r.path }) + btn(t('Refresh'), 'rfRefresh', { ic: 'refresh' }) +
      btn(t('New folder'), 'rfMkdir', { ic: 'plus', dis: !r.path }) + btn(t('New file'), 'rfNewFile', { ic: 'plus', dis: !r.path }) + btn(t('Upload'), 'rfUpload', { ic: 'upload', kind: 'pri', dis: !r.path }) +
      '<div class="sp"></div><select class="in" id="rfAuth" style="max-width:300px"><option value="current">' + esc(t("Current account (this script's permissions)")) + '</option><option value="auto">' + esc(t('Saved: automatic per PC')) + '</option><option value="manual">' + esc(t('Manual: type user and password now')) + '</option>' +
      cs.map(function (c) { return '<option value="' + esc(c.Name) + '"' + (r.auth === c.Name ? ' selected' : '') + '>' + esc(t('Saved') + ': ' + c.Name) + '</option>'; }).join('') + '</select></div>';
    var rows = r.items.map(function (it, i) {
      var act = it.IsDir ? '' : '<button class="btn sm ghost" data-a="rfEdit" data-i="' + i + '" title="' + esc(t('View / edit text')) + '">' + ico('code') + '</button><button class="btn sm ghost" data-a="rfGet" data-i="' + i + '" title="' + esc(t('Download')) + '">' + ico('download') + '</button>';
      if (r.path) { act += '<button class="btn sm ghost" data-a="rfRen" data-i="' + i + '" title="' + esc(t('Rename')) + '">' + ico('edit') + '</button><button class="btn sm ghost" data-a="rfDel" data-i="' + i + '" title="' + esc(t('Delete')) + '">' + ico('trash') + '</button>'; }
      return '<tr><td>' + (it.IsDir ? '<a href="#" data-a="rfGo" data-p="' + esc(r.path ? rfJoin(r.path, it.Name) : it.Name) + '"><b class="rb-ent">' + ico('layers') + ' ' + esc(it.Name) + '</b></a>' : esc(it.Name)) + '</td><td class="small">' + (it.IsDir ? (r.path ? '' : esc(it.Modified)) : esc(rfSize(it.Size))) + '</td><td class="small">' + (r.path ? esc(it.Modified) : '') + '</td><td style="text-align:right;white-space:nowrap">' + act + '</td></tr>';
    }).join('');
    return hdr('', esc(t('Browse and change files on the remote PC with the permissions of the account you choose.'))) + '<div class="card">' + tb + '<div class="mt rb-crumbs">' + crumbs + '</div>' +
      (r.err ? '<div class="note err mt">' + esc(r.err) + '</div>' : '') + (r.busy ? '<div class="muted mt">' + esc(t('Working...')) + '</div>' : '') +
      (r.items.length ? '<div class="wrap mt"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('Size')) + '</th><th>' + esc(t('Modified')) + '</th><th></th></tr></thead><tbody>' + rows + '</tbody></table></div>' : (!r.busy && !r.err ? '<div class="muted mt">' + esc(t('Empty folder.')) + '</div>' : '')) +
      (r.note ? '<div class="muted small mt">' + esc(r.note) + '</div>' : '') + '</div>';
  },
  mount: function () { var s = $('#rfAuth'); if (s) { s.value = /^manual:/.test(S.rf.auth) ? 'manual' : S.rf.auth; s.addEventListener('change', function () {
    if (s.value !== 'manual') { S.rf.auth = s.value; A.rfLoad(''); return; }
    formBox({ title: t('Manual: type user and password now'), ok: t('Use'), body: '<div class="form c2"><label class="f">' + esc(t('User')) + '<input class="in mono" name="mu" autocomplete="off"></label><label class="f">' + esc(t('Password')) + '<input class="in" type="password" name="mp" autocomplete="new-password"></label></div><div class="note mt">' + esc(t('Used only for this action; it is not saved.')) + '</div>', check: function (v) { return (v.mu || '').trim() ? '' : t('User'); } }).then(function (v) {
      if (!v) { s.value = /^manual:/.test(S.rf.auth) ? 'manual' : S.rf.auth; return; } S.rf.auth = authOf({ auth: 'manual', mu: v.mu, mp: v.mp }); A.rfLoad('');
    });
  }); } }
};
A.rfBack = function () { go('remote', true); };
A.rfGo = function (el) { A.rfLoad(el.getAttribute('data-p') || ''); };
A.rfUp = function () { A.rfLoad(rfParent(S.rf.path)); };
A.rfRefresh = function () { A.rfLoad(); };
A.rfMkdir = function () { formBox({ title: t('New folder'), body: '<label class="f">' + esc(t('Name')) + '<input class="in" name="n" autofocus></label>', check: function (v) { return v.n.trim() ? '' : t('Name') + ': ' + t('Required'); } }).then(function (v) { if (v) { rfCall('Mkdir', S.rf.path, v.n.trim()); } }); };
A.rfNewFile = function () { formBox({ title: t('New file'), body: '<label class="f">' + esc(t('Name')) + '<input class="in" name="n" autofocus></label>', check: function (v) { return v.n.trim() ? '' : t('Name') + ': ' + t('Required'); } }).then(function (v) { if (v) { rfCall('NewFile', S.rf.path, v.n.trim()); } }); };
A.rfRen = function (el) { var it = S.rf.items[+el.getAttribute('data-i')]; formBox({ title: t('Rename'), body: '<label class="f">' + esc(t('New name')) + '<input class="in" name="n" value="' + esc(it.Name) + '" autofocus></label>', check: function (v) { return v.n.trim() ? '' : t('Name') + ': ' + t('Required'); } }).then(function (v) { if (v) { rfCall('Rename', rfJoin(S.rf.path, it.Name), v.n.trim()); } }); };
A.rfDel = function (el) { var it = S.rf.items[+el.getAttribute('data-i')], p = rfJoin(S.rf.path, it.Name); confirmBox(t('Delete'), '<p class="mono small">' + esc(S.rf.pc + ': ' + p) + '</p>' + (it.IsDir ? '<p>' + esc(t('The folder and everything inside it will be deleted.')) + '</p>' : ''), { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { rfCall('Delete', p, '', t('Deleted.')); } }); };
A.rfEdit = function (el) {
  var it = S.rf.items[+el.getAttribute('data-i')], p = rfJoin(S.rf.path, it.Name);
  quick('rfs.read', { pc: S.rf.pc, path: p, auth: S.rf.auth }).then(function (x) {
    if (!x || x.Ok === false) { toast((x && x.Detail) || t('Error'), 'err', 7000); return; }
    formBox({ title: it.Name, ok: t('Save'), wide: true, body: '<textarea class="in mono" name="txt" rows="18" style="width:100%;white-space:pre" spellcheck="false">' + esc(x.Text) + '</textarea>', check: function () { return ''; } }).then(function (v) { if (v) { rfCall('WriteText', p, v.txt, t('Saved.')); } });
  });
};
A.rfGet = function (el) {
  var it = S.rf.items[+el.getAttribute('data-i')], p = rfJoin(S.rf.path, it.Name);
  formBox({ title: t('Download'), ok: t('Download'), body: '<p class="mono small">' + esc(S.rf.pc + ': ' + p) + '</p><label class="f">' + esc(t('Local folder to save into (on this PC)')) + '<input class="in mono" name="d" placeholder="C:\\Downloads" autofocus></label>' + pkBtn('d', 'folder'), check: function (v) { return v.d.trim() ? '' : t('Required'); } }).then(function (v) {
    if (v) { job('rfs.get', { pc: S.rf.pc, path: p, dir: v.d.trim(), auth: S.rf.auth }, t('Download'), { keepOpen: true }); }
  });
};
A.rfUpload = function () {
  formBox({ title: t('Upload'), ok: t('Upload'), wide: true, body: '<p class="mono small">' + esc(S.rf.pc + ': ' + S.rf.path) + '</p><label class="f">' + esc(t('Files / folders on this PC (one path per line)')) + '<textarea class="in mono" name="paths" rows="4" autofocus></textarea></label>' + pkBtn('paths', 'files'), check: function (v) { return v.paths.trim() ? '' : t('Required'); } }).then(function (v) {
    if (v) { job('fleet.send', { computers: S.rf.pc, paths: v.paths, dest: S.rf.path, auth: S.rf.auth }, t('Upload'), { keepOpen: true }).then(function () { A.rfLoad(); }); }
  });
};

/* ------------------------------------------------------------- services --- */
PAGES.services = {
  render: function () {
    var sv = st().svc || {}, c = sv.config || {}, h = sv.http || {}, w = st().webui || {};
    var files = S.served || null;
    return hdr(t('Services'), esc(t('Native server (no Python needed)')), '') +
      '<div class="grid g2"><div class="card"><h3>' + ico('server') + esc(t('HTTP server')) + ' ' + (h.Running ? '<span class="badge ok">' + esc(t('Running')) + '</span>' : '<span class="badge">' + esc(t('Stopped')) + '</span>') + '</h3><div class="sub">' + esc(t('Hidden background process, keeps running while ITToolBox works.')) + '</div>' +
      (h.Running ? '<dl class="kv mb"><dt>PID</dt><dd class="mono">' + esc(h.Pid) + '</dd><dt>URL</dt><dd class="mono"><a href="' + esc(h.Base) + '" target="_blank" rel="noopener">' + esc(h.Base) + '</a></dd>' + (h.Lan ? '<dt>LAN</dt><dd class="mono">' + esc(h.LanBase) + '</dd>' : '') + '<dt>' + esc(t('Folder')) + '</dt><dd class="mono small">' + esc(h.Dir) + '</dd><dt>' + esc(t('Default source')) + '</dt><dd>' + (h.IsDefault ? '<span class="badge ok">' + esc(t('yes')) + '</span>' : esc(t('no'))) + '</dd></dl>' +
        (h.Lan ? '<div class="note warn mb">' + esc(t('Anyone on the network can read this folder while it runs.')) + '</div>' : '') : '') +
      '<div class="form c2"><label class="f full">' + esc(t('Folder')) + '<div class="row nw"><input class="in mono" id="hsDir" value="' + esc(h.Running ? h.Dir : c.Dir) + '" ' + (h.Running ? 'disabled' : '') + '>' + (h.Running ? '' : '<button class="btn sm" data-a="pickFolder" data-t="hsDir">' + esc(t('Browse...')) + '</button>') + '</div></label>' +
      '<label class="f">' + esc(t('Port')) + '<input class="in mono" id="hsPort" type="number" min="1" max="65535" value="' + esc(h.Running ? h.Port : c.Port) + '" ' + (h.Running ? 'disabled' : '') + '></label><div style="align-self:end">' + sw('hsLan', h.Running ? h.Lan : c.Lan, t('Allow other PCs (LAN)'), h.Running ? 'disabled' : '') + '</div>' +
      '<div class="full row">' + sw('hsAuto', c.AutoStart, t('Auto-start with ITToolBox'), 'data-c="httpCfg"') + sw('hsKeep', c.KeepAlive, t('Keep running on exit'), 'data-c="httpCfg"') + '</div></div>' +
      '<div class="btns mt">' + (h.Running ? btn(t('Stop'), 'httpStop', { kind: 'pri', ic: 'stop' }) + btn(t('Open folder'), 'httpOpen', { ic: 'folder' }) : btn(t('Start'), 'httpStart', { kind: 'pri', ic: 'play' })) + btn(t('Kill'), 'httpKill', { kind: 'danger', ic: 'x' }) + btn(t('Served files'), 'httpFiles', { ic: 'file' }) + '</div>' +
      (files ? '<div class="mt">' + (files.length ? '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('Kinds')) + '</th><th></th></tr></thead><tbody>' + files.map(function (f) {
        var k = arr(f.Kinds);
        return '<tr><td class="mono small">' + esc(f.Name) + '</td><td>' + (k.length ? k.map(function (x) { return '<span class="badge acc">' + esc(x) + '</span>'; }).join(' ') + ' <span class="muted small">' + esc(f.Info || '') + '</span>' : '<span class="muted small">' + esc(t('not an ITToolBox file')) + '</span>') + '</td><td class="act">' +
          (h.Running && k.length ? btn(t('Import'), 'httpImport', { sm: 1, data: 'data-n="' + esc(f.Name) + '"' }) : '') + (h.Running && k.indexOf('Apps') >= 0 ? btn(t('Set as default'), 'httpDefault', { sm: 1, kind: 'ghost', data: 'data-n="' + esc(f.Name) + '"' }) : '') + '</td></tr>';
      }).join('') + '</tbody></table></div>' : '<div class="muted small">-</div>') + '</div>' : '') + '</div>' +
      '<div class="card"><h3>' + ico('globe') + esc(t('Web UI')) + '</h3><div class="sub">ITToolBox ' + esc((st().meta || {}).version) + ' \u00b7 UI ' + esc(UIV) + '</div><dl class="kv"><dt>' + esc(t('Address')) + '</dt><dd class="mono"><a href="' + esc(location.origin + '/') + '">' + esc(location.origin + '/') + '</a></dd>' +
      (arr(w.lanUrls).length ? '<dt>' + esc(t('Network addresses')) + '</dt><dd class="mono small">' + arr(w.lanUrls).map(esc).join('<br>') + '</dd>' : '') + '<dt>' + esc(t('Port')) + '</dt><dd class="mono">' + esc(w.Port) + '</dd><dt>LAN</dt><dd>' + esc(w.Lan ? t('yes') : t('no')) + '</dd></dl>' +
      '<div class="btns mt">' + btn(t('Copy link'), 'copyLink', { ic: 'copy' }) + btn(t('Settings'), 'go', { kind: 'ghost', data: 'data-p="settings"', ic: 'gear' }) + btn(t('Stop the Web UI'), 'uiStop', { kind: 'danger', ic: 'stop' }) + '</div></div></div>';
  },
  mount: function () { $$('[data-c="httpCfg"]').forEach(function (e) { e.addEventListener('change', function () { quick('http.config', { autoStart: chkVal('hsAuto'), keepAlive: chkVal('hsKeep') }, t('Saved.')); }); }); }
};
A.httpStart = function () {
  var d = inVal('hsDir'), p = Number(inVal('hsPort')) || 8080, l = chkVal('hsLan');
  if (!d) { toast(t('Select a folder first.'), 'warn'); return; }
  quick('http.start', { dir: d, port: p, lan: l }, t('Running') + ' :' + p).then(function () { S.served = null; A.httpFiles(); });
};
A.httpStop = function () { quick('http.stop', {}, t('Stopped')); };
A.httpKill = function () { confirmBox(t('Kill'), '<p>' + esc(t('HTTP server')) + '</p>', { danger: true, ok: t('Kill') }).then(function (ok) { if (ok) { quick('http.kill', {}, t('Stopped')); } }); };
A.httpOpen = function () { quick('http.openFolder', {}); };
A.httpFiles = function () { quick('http.files', { dir: inVal('hsDir') }).then(function (r) { S.served = arr(r); if (S.page === 'services') { render(true); } }); };
A.httpImport = function (el) { job('data.importServed', { name: el.getAttribute('data-n') }, t('Import') + ': ' + el.getAttribute('data-n'), { keepOpen: true }); };
A.httpDefault = function (el) { quick('http.setDefault', { name: el.getAttribute('data-n') }, t('Saved.')); };
A.copyLink = function () { copyText(location.origin + '/'); };
A.uiStop = function () {
  confirmBox(t('Stop the Web UI'), '<p>' + esc(t('The Web UI was stopped. You can close this tab.')) + '</p>', { danger: true, ok: t('Stop') }).then(function (ok) {
    if (!ok) { return; }
    quick('ui.stop', {}).then(function () { S.stopped = true; $('#content').innerHTML = '<div class="empty mt">' + ico('power') + '<b>' + esc(t('Stopped')) + '</b>' + esc(t('The Web UI was stopped. You can close this tab.')) + '</div>'; $('#srvDot').className = 'dot off'; });
  });
};
/* ------------------------------------------------------ AI providers ------- */
/* One native manager for the AI providers (used by AI Mode, Settings and NetAgent): list, add, edit,
   test, pick the model from the server's list, activate, remove. No classic menu involved. */
function aiProvs() { return arr((st().ai || {}).providers); }
function aiActive() { return aiProvs().filter(function (p) { return p.Active; })[0]; }
function provTypeLabel(tp) { return tp === 'Ollama' ? 'Ollama API' : 'OpenAI v1'; }
function aiProvCard(extra) {
  var p = aiActive();
  var line = p ? '<dl class="kv"><dt>' + esc(t('Active provider')) + '</dt><dd><b>' + esc(p.Name) + '</b> <span class="badge info">' + esc(provTypeLabel(p.Type)) + '</span></dd><dt>URL</dt><dd class="mono">' + esc(p.Url) + '</dd><dt>' + esc(t('Model')) + '</dt><dd class="mono">' + (p.Model ? esc(p.Model) : '<span class="badge warn">' + esc(t('not selected')) + '</span>') + '</dd></dl>'
    : '<div class="note warn">' + esc(t('No provider configured.')) + '</div>';
  return '<div class="card"><h3>' + ico('cpu') + esc(t('AI providers and models')) + '</h3><div class="sub">' + esc(t('Ollama, LM Studio or any OpenAI-compatible server, local or on the LAN.')) + '</div>' + line +
    '<div class="btns mt">' + btn(t('Manage providers'), 'aiProv', { kind: 'pri', ic: 'gear' }) + (extra || '') + '</div></div>';
}
A.aiProv = function () {
  var body = function () {
    var l = aiProvs();
    return '<div class="wrap"><table class="tbl"><thead><tr><th>' + esc(t('Name')) + '</th><th>' + esc(t('Type')) + '</th><th>URL</th><th>' + esc(t('Model')) + '</th><th></th></tr></thead><tbody>' +
      l.map(function (p) {
        return '<tr class="' + (p.Active ? 'sel' : '') + '"><td><b>' + esc(p.Name) + '</b>' + (p.Active ? ' <span class="badge ok">' + esc(t('active')) + '</span>' : '') + '</td><td><span class="badge info">' + esc(provTypeLabel(p.Type)) + '</span></td>' +
          '<td class="mono small">' + esc(p.Url) + '</td><td class="mono small">' + (p.Model ? esc(p.Model) : '<span class="badge warn">' + esc(t('none')) + '</span>') + '</td><td class="act">' +
          (p.Active ? '' : '<button class="btn sm" data-pv="act" data-n="' + esc(p.Name) + '">' + esc(t('Activate')) + '</button>') +
          '<button class="btn sm ghost" data-pv="edit" data-n="' + esc(p.Name) + '">' + ico('edit') + esc(t('Edit')) + '</button>' +
          '<button class="btn sm ghost" data-pv="del" data-n="' + esc(p.Name) + '">' + ico('trash') + '</button></td></tr>';
      }).join('') + '</tbody></table></div>';
  };
  var ov = null;
  var refresh = function () { if (ov) { ov.querySelector('.mb').innerHTML = body(); } };
  modal({ title: t('AI providers and models'), wide: true, body: body(), buttons: [{ label: t('Close'), value: null }, { label: t('Add provider'), kind: 'pri', value: 'add' }],
    validate: function (el, v) { if (v === 'add') { provForm(null).then(function () { refresh(); }); return false; } return true; },
    onOpen: function (o) {
      ov = o;
      o.addEventListener('click', function (e) {
        var b = e.target.closest('[data-pv]'); if (!b) { return; }
        var n = b.getAttribute('data-n'), a = b.getAttribute('data-pv'), p = aiProvs().filter(function (x) { return x.Name === n; })[0];
        if (a === 'act') { quick('ai.prov.activate', { name: n }, t('Saved.')).then(loadState).then(refresh).catch(function () { }); }
        if (a === 'edit') { provForm(p).then(function () { refresh(); }); }
        if (a === 'del') { confirmBox(t('Remove provider') + ': ' + n, '<p>' + esc(t('This cannot be undone.')) + '</p>', { ok: t('Delete'), danger: true }).then(function (ok) { if (ok) { quick('ai.prov.remove', { name: n }, t('Deleted.')).then(loadState).then(refresh).catch(function () { }); } }); }
      });
    } });
};
/* Add / edit form: type, URL presets, key, model picked from the server's list (loaded automatically). */
function provForm(p) {
  var isNew = !p; p = p || { Name: '', Type: 'Ollama', Url: 'http://localhost:11434', Model: '', HasKey: false };
  var presets = [['Ollama', 'http://localhost:11434', 'Ollama (local)'], ['OpenAI', 'http://localhost:1234', 'LM Studio (local)'], ['Ollama', 'http://192.168.1.10:11434', t('Ollama on the LAN')], ['OpenAI', 'https://api.openai.com', 'OpenAI']];
  var bodyHtml = '<div class="form c2">' +
    '<div class="full row" style="gap:6px">' + presets.map(function (x, i) { return '<button type="button" class="chip" data-ps="' + i + '">' + esc(x[2]) + '</button>'; }).join('') + '</div>' +
    '<label class="f">' + esc(t('Name')) + '<input class="in" name="name" id="pfName" value="' + esc(p.Name) + '" placeholder="' + esc(t('automatic')) + '"></label>' +
    '<label class="f">' + esc(t('Type')) + '<select class="in" name="type" id="pfType"><option value="Ollama" ' + (p.Type === 'Ollama' ? 'selected' : '') + '>Ollama API</option><option value="OpenAI" ' + (p.Type !== 'Ollama' ? 'selected' : '') + '>OpenAI v1 (LM Studio, vLLM, llama.cpp, OpenAI...)</option></select></label>' +
    '<label class="f full">URL<input class="in mono" name="url" id="pfUrl" value="' + esc(p.Url) + '" placeholder="http://192.168.1.10:11434"></label>' +
    '<label class="f full" id="pfKeyRow">' + esc(t('API key (optional)')) + '<input class="in mono" type="password" name="key" id="pfKey" autocomplete="new-password" placeholder="' + esc(p.HasKey ? t('saved - leave empty to keep it') : t('none')) + '"></label>' +
    '<div class="f full"><span>' + esc(t('Model')) + '</span><div class="row nw"><select class="in mono" name="model" id="pfModel"><option value="' + esc(p.Model) + '">' + esc(p.Model || t('(load the list)')) + '</option></select>' +
    '<button type="button" class="btn" id="pfLoad">' + ico('refresh') + esc(t('Load models')) + '</button></div><div class="small mt" id="pfStat"></div></div>' +
    '<div class="full">' + sw('pfAct', isNew || p.Active, t('Use as the active provider')) + '</div></div>';
  var got = null;
  return modal({ title: isNew ? t('Add provider') : t('Edit provider') + ': ' + p.Name, wide: true, body: bodyHtml, sticky: true,
    buttons: [{ label: t('Cancel'), value: null }, { label: t('Save'), kind: 'pri', value: 'ok' }],
    onOpen: function (ov) {
      var q = function (s) { return ov.querySelector(s); };
      var keyRow = function () { q('#pfKeyRow').style.display = q('#pfType').value === 'Ollama' ? 'none' : ''; };
      var load = function () {
        var stEl = q('#pfStat'), sel = q('#pfModel'), cur = sel.value || p.Model;
        stEl.innerHTML = '<span class="muted"><span class="spin" style="display:inline-block;vertical-align:middle;width:12px;height:12px"></span> ' + esc(t('Connecting...')) + '</span>';
        api('ai.prov.models', { orig: isNew ? '' : p.Name, type: q('#pfType').value, url: q('#pfUrl').value.trim(), key: q('#pfKey').value }).then(function (j) {
          if (!j.ok) { stEl.innerHTML = '<span class="ai err">' + esc(j._status === 409 ? t('A task is already running') : (j.error || t('Error'))) + '</span>'; return; }
          var r = j.result || {};
          if (!r.ok) { stEl.innerHTML = '<span class="ai err">' + esc(t('No connection') + ': ' + (r.error || '')) + '</span>'; return; }
          var ms = arr(r.models);
          if (!ms.length) { stEl.innerHTML = '<span class="ai warn">' + esc(t('Connected, but the server has no models (e.g. ollama pull gemma3).')) + '</span>'; return; }
          if (cur && ms.indexOf(cur) < 0) { ms.unshift(cur); }
          sel.innerHTML = ms.map(function (m) { return '<option value="' + esc(m) + '" ' + (m === cur ? 'selected' : '') + '>' + esc(m) + '</option>'; }).join('');
          stEl.innerHTML = '<span class="ai ok">' + ico('check') + ' ' + esc(t('Connected')) + ' \u00b7 ' + ms.length + ' ' + esc(t('models')) + '</span>';
        }).catch(function () { stEl.innerHTML = '<span class="ai err">' + esc(t('Error')) + '</span>'; });
      };
      ov.addEventListener('click', function (e) {
        var ps = e.target.closest('[data-ps]');
        if (ps) { var x = presets[Number(ps.getAttribute('data-ps'))]; q('#pfType').value = x[0]; q('#pfUrl').value = x[1]; if (!q('#pfName').value || isNew) { q('#pfName').value = x[2]; } keyRow(); load(); }
        if (e.target.closest('#pfLoad')) { load(); }
      });
      q('#pfType').addEventListener('change', function () { keyRow(); load(); });
      q('#pfUrl').addEventListener('change', load);
      keyRow();
      if (p.Url) { load(); }
    },
    validate: function (ov) {
      var q = function (s) { return ov.querySelector(s); };
      var url = q('#pfUrl').value.trim(), nm = q('#pfName').value.trim();
      if (!/^https?:\/\/\S+$/.test(url)) { toast(t('Invalid URL: it must start with http:// or https://'), 'warn'); return false; }
      if (!nm) { try { var u = new URL(url); nm = u.hostname + ':' + (u.port || (u.protocol === 'https:' ? '443' : '80')); } catch (e) { nm = url; } }
      got = { orig: isNew ? '' : p.Name, name: nm, type: q('#pfType').value, url: url, key: q('#pfKey').value, model: q('#pfModel').value, activate: q('#pfAct').checked };
      return true;
    } }).then(function (v) {
    if (v !== 'ok' || !got) { return null; }
    return quick('ai.prov.save', got, t('Saved.')).then(function () { return loadState(); }).catch(function () { return null; });
  });
}
/* NetAgent: which Ollama server / model it uses (it needs the Ollama API). */
function naLlmCard() {
  var na = st().netagent || {};
  var opts = aiProvs().map(function (p) { return '<option value="' + esc(p.Name) + '">' + esc(p.Name + ' - ' + p.Url) + '</option>'; }).join('');
  return '<div class="card"><h3>' + ico('cpu') + esc(t('NetAgent model')) + '</h3><div class="sub">' + esc(t('NetAgent needs an Ollama server (Ollama API). If its URL does not answer it uses the active AI provider.')) + '</div>' +
    '<dl class="kv"><dt>URL</dt><dd class="mono">' + esc(na.url || '-') + '</dd><dt>' + esc(t('Model')) + '</dt><dd class="mono">' + esc(na.model || '-') + '</dd></dl>' +
    '<div class="form mt"><label class="f">' + esc(t('Use the server of')) + '<select class="in" id="naProv">' + opts + '</select></label>' +
    '<div class="f"><span>' + esc(t('Model')) + '</span><div class="row nw"><select class="in mono" id="naModel"><option value="' + esc(na.model || '') + '">' + esc(na.model || t('(load the list)')) + '</option></select>' +
    '<button class="btn" data-a="naLoad">' + ico('refresh') + esc(t('Load models')) + '</button></div><div class="small mt" id="naStat"></div></div></div>' +
    '<div class="btns mt">' + btn(t('Save'), 'naSave', { kind: 'pri', ic: 'check' }) + btn(t('Manage providers'), 'aiProv', { ic: 'gear' }) + '</div></div>';
}
function naSelProv() { var n = ($('#naProv') || {}).value; return aiProvs().filter(function (p) { return p.Name === n; })[0]; }
function naBase(u) { return String(u || '').replace(/\/+$/, '').replace(/\/(api|v1)$/, ''); }
A.naLoad = function () {
  var p = naSelProv(), stEl = $('#naStat'), sel = $('#naModel'); if (!p || !stEl) { return; }
  stEl.innerHTML = '<span class="muted">' + esc(t('Connecting...')) + '</span>';
  api('ai.prov.models', { type: 'Ollama', url: naBase(p.Url), key: '' }).then(function (j) {
    var r = (j && j.result) || {};
    if (!j.ok || !r.ok) { stEl.innerHTML = '<span class="ai err">' + esc(t('This server does not answer the Ollama API') + (r.error ? ': ' + r.error : '')) + '</span>'; return; }
    var ms = arr(r.models), cur = sel.value || p.Model;
    sel.innerHTML = ms.map(function (m) { return '<option value="' + esc(m) + '" ' + (m === cur ? 'selected' : '') + '>' + esc(m) + '</option>'; }).join('');
    stEl.innerHTML = '<span class="ai ok">' + esc(t('Connected')) + ' \u00b7 ' + ms.length + ' ' + esc(t('models')) + '</span>';
  });
};
A.naSave = function () {
  var p = naSelProv(); if (!p) { return; }
  quick('netagent.llm', { url: naBase(p.Url), model: ($('#naModel') || {}).value || p.Model || '' }, t('Saved.')).then(function () { loadState().then(function () { render(true); }); }).catch(function () { });
};

/* ---------------------------------------------------------- AI assistant --- */
(function () {
  var r0 = PAGES.services.render; PAGES.services.render = function () { return r0.apply(this, arguments) + schedCard(); };
  var m0 = PAGES.data.mount; PAGES.data.mount = function () {
    if (m0) { m0.apply(this, arguments); }
    var q = $('#hq'); if (q) { q.addEventListener('input', debounce(function () { S.f.hq = q.value; A.histLoad(); }, 350)); }
  };
})();
PAGES.ai = {
  render: function () {
    var ai = st().ai || {}, prov = arr(ai.providers).filter(function (p) { return p.Active; })[0];
    var msgs = S.chat.length ? S.chat.map(function (m) {
      return '<div class="msg ' + m.role + '">' + (m.html ? m.html : esc(m.text)) + (m.busy ? '<div class="row mt"><div class="spin"></div></div>' : '') + '</div>';
    }).join('') : '<div class="msg sys">' + esc(t('Ask in natural language: install, packs, sync, Wake on LAN, scripts...')) + '</div>';
    return hdr(t('AI Mode'), prov ? esc(prov.Name) + ' \u00b7 <span class="mono">' + esc(prov.Model || '-') + '</span> \u00b7 ' + esc(prov.Url || '') : esc(t('not configured')),
      btn(t('New conversation'), 'aiReset', { ic: 'refresh' }) + btn(t('AI providers and models'), 'aiProv', { ic: 'gear' }) + btn(t('AI console'), 'menuRun', { ic: 'term', data: 'data-id="AI-Start"' })) +
      '<div class="chat card"><div class="msgs" id="msgs">' + msgs + '</div><div class="composer"><textarea id="aiIn" rows="1" placeholder="' + esc(t('Write a message...')) + '"></textarea><button class="btn pri" data-a="aiSend">' + ico('send') + esc(t('Send')) + '</button></div></div>';
  },
  mount: function () {
    var m = $('#msgs'); if (m) { m.scrollTop = m.scrollHeight; }
    var i = $('#aiIn'); if (!i) { return; }
    i.addEventListener('keydown', function (e) { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); A.aiSend(); } });
    i.addEventListener('input', function () { i.style.height = 'auto'; i.style.height = Math.min(160, i.scrollHeight) + 'px'; });
    if (!S.chat.some(function (x) { return x.busy; })) { setTimeout(function () { i.focus(); }, 30); }
  }
};
A.aiSend = function () {
  var i = $('#aiIn'); var txt = i ? i.value.trim() : ''; if (!txt) { return; }
  if (S.chat.some(function (x) { return x.busy; })) { return; }
  var ap = aiActive();
  if (!ap || !ap.Model) { toast(t('Choose a provider and a model first.'), 'warn'); A.aiProv(); return; }
  S.chat.push({ role: 'me', text: txt });
  var bot = { role: 'ai', text: '', html: '', busy: true }; S.chat.push(bot);
  render();
  var acc = '', cls = function (l) { return l.k === 'echo' ? 'echo' : (l.k === 'err' ? 'c-err' : (l.k === 'warn' ? 'c-warn' : (l.c ? 'c-' + l.c : ''))); };
  job('ai.chat', { text: txt }, t('AI Mode'), { silent: true, keep: true, onLine: function (l) {
    if (l.k === 'clear') { return; }
    acc += '<span class="' + cls(l) + '">' + esc(l.t) + (l.n ? '' : '\n') + '</span>';
    bot.html = '<pre style="margin:0;color:var(--fg)">' + acc + '</pre>';
    var mm = $('#msgs'); if (mm && S.page === 'ai') { var last = mm.lastElementChild; if (last) { last.innerHTML = bot.html + '<div class="row mt"><div class="spin"></div></div>'; mm.scrollTop = mm.scrollHeight; } }
  } }).then(function (r) {
    bot.busy = false; if (!acc) { bot.html = '<span class="muted">' + esc(r.error || '-') + '</span>'; }
    if (r.state !== 'done' && r.error) { bot.html += '<div class="c-err small mt">' + esc(r.error) + '</div>'; }
    if (r.error && /AI providers and models/.test(r.error)) { bot.html += '<div class="mt">' + btn(t('AI providers and models'), 'aiProv', { sm: 1, ic: 'gear' }) + '</div>'; }
    if (S.page === 'ai') { render(); }
  }).catch(function () { bot.busy = false; if (S.page === 'ai') { render(); } });
};
A.aiReset = function () { quick('ai.reset', {}).then(function () { S.chat = []; render(); }); };

/* ------------------------------------------------------------- actions --- */
function actionsList() { return arr(st().actions); }
function actionDef(n) { return actionsList().filter(function (a) { return a.name === n; })[0]; }
function actionForm(a) {
  var props = arr(a.props);
  if (!props.length) { return '<div class="muted small">' + esc(t('No plan needed: safe action.')) + '</div>'; }
  return '<div class="form c2">' + props.map(function (p) {
    var lab = '<span>' + esc(p.name) + (p.required ? ' <b class="risk-danger">*</b>' : '') + '</span>' + (p.description ? '<span class="h">' + esc(p.description) + '</span>' : '');
    if (p.type === 'boolean') { return '<div class="f">' + lab + '<label class="sw"><input type="checkbox" data-ap="' + esc(p.name) + '" data-t="boolean"><i></i></label></div>'; }
    if (arr(p.enum).length) { return '<label class="f">' + lab + '<select class="in" data-ap="' + esc(p.name) + '" data-t="string"><option value="">-</option>' + arr(p.enum).map(function (e) { return '<option>' + esc(e) + '</option>'; }).join('') + '</select></label>'; }
    if (p.type === 'array') { return '<label class="f full">' + lab + '<textarea class="in" data-ap="' + esc(p.name) + '" data-t="array" rows="3" placeholder="' + esc(t('One value per line')) + '"></textarea></label>'; }
    return '<label class="f">' + lab + '<input class="in" data-ap="' + esc(p.name) + '" data-t="string"></label>';
  }).join('') + '</div>';
}
function actionArgs() {
  var o = {};
  $$('[data-ap]').forEach(function (e) {
    var n = e.getAttribute('data-ap'), tp = e.getAttribute('data-t');
    if (tp === 'boolean') { if (e.checked) { o[n] = true; } return; }
    var v = e.value.trim(); if (!v) { return; }
    o[n] = tp === 'array' ? v.split(/\r?\n|,/).map(function (x) { return x.trim(); }).filter(Boolean) : v;
  });
  return o;
}
PAGES.actions = {
  render: function () {
    var l = actionsList(), q = norm(S.f.aq), cur = actionDef(S.f.act), groups = {};
    l.filter(function (a) { return !q || norm(a.name + ' ' + a.group + ' ' + a.description).indexOf(q) >= 0; }).forEach(function (a) { (groups[a.group] = groups[a.group] || []).push(a); });
    var left = '<input class="in mb" id="aq" placeholder="' + esc(t('Filter actions...')) + '" value="' + esc(S.f.aq) + '"><div class="act-list">' + Object.keys(groups).sort().map(function (g) {
      return '<div class="muted small" style="padding:8px 10px 2px;text-transform:uppercase;letter-spacing:.7px">' + esc(g) + '</div>' + groups[g].map(function (a) { return '<button data-a="actPick" data-n="' + esc(a.name) + '" class="' + (cur && cur.name === a.name ? 'on' : '') + '"><span class="nm">' + esc(a.name) + '</span><span class="led ' + ({ safe: 'ok', confirm: 'warn', danger: 'err' }[a.risk] || '') + '"></span></button>'; }).join('');
    }).join('') + '</div>';
    var right = cur ? '<div class="card"><h3 class="mono">' + esc(cur.name) + ' ' + riskBadge(cur.risk) + ' <span class="badge">' + esc(t(cur.group)) + '</span></h3><div class="sub" style="font-size:13.5px;color:var(--fg2)">' + esc(cur.description) + '</div>' + actionForm(cur) +
      '<div id="actPlan" class="mt"></div><div class="btns mt">' + (cur.risk !== 'safe' ? btn(t('Preview plan'), 'actPlan', { ic: 'eye' }) : '') + btn(t('Run'), 'actRun', { kind: cur.risk === 'danger' ? 'danger' : 'pri', ic: 'play' }) + '</div></div>'
      : '<div class="card">' + emptyBox('zap', t('Pick an action on the left.'), '') + '</div>';
    return hdr(t('Actions'), esc(t('Generated automatically from the action registry')) + ' \u00b7 ' + l.length + ' ' + esc(t('actions')) + ' \u00b7 ' + Object.keys(groups).length + ' ' + esc(t('groups')), '') +
      '<div class="grid" style="grid-template-columns:minmax(220px,300px) 1fr;align-items:start">' + '<div class="card" style="padding:10px">' + left + '</div>' + right + '</div>';
  },
  mount: function () { var q = $('#aq'); if (q) { q.addEventListener('input', debounce(function () { S.f.aq = q.value; render(true); }, 150)); } }
};
A.actPick = function (el) { S.f.act = el.getAttribute('data-n'); render(true); };
function planHtml(p) {
  if (!p) { return ''; }
  if (p.error) { return '<div class="note err">' + esc(p.error) + '</div>'; }
  if (arr(p.needs).length) { return '<div class="note warn"><b>' + esc(t('Missing information')) + '</b><br>' + arr(p.needs).map(esc).join('<br>') + '</div>'; }
  var lines = arr(p.lines);
  return '<div class="note ' + (p.risk === 'danger' ? 'err' : (p.risk === 'confirm' ? 'warn' : 'ok')) + '"><b>' + esc(t('Plan preview')) + '</b> ' + riskBadge(p.risk) + (lines.length ? '<pre class="code mt">' + esc(lines.join('\n')) + '</pre>' : '') + '</div>';
}
A.actPlan = function () { var a = actionDef(S.f.act); if (!a) { return; } quick('action.plan', { name: a.name, args: actionArgs() }).then(function (p) { rerenderPart('actPlan', planHtml(p)); }); };
A.actRun = function () {
  var a = actionDef(S.f.act); if (!a) { return; }
  var args = actionArgs();
  var go2 = function () { job('action.run', { name: a.name, args: args }, a.name); };
  if (a.risk === 'safe') { go2(); return; }
  quick('action.plan', { name: a.name, args: args }).then(function (p) {
    rerenderPart('actPlan', planHtml(p));
    if (!p || p.error || arr(p.needs).length) { return; }
    if (p.risk === 'safe') { go2(); return; }
    confirmBox(a.name, '<p>' + esc(t('This action needs your confirmation.')) + '</p>' + planHtml(p), { danger: p.risk === 'danger', typeYes: p.risk === 'danger', ok: t('Run') }).then(function (ok) { if (ok) { go2(); } });
  });
};

/* ------------------------------------------------------------ NetAgent --- */
var NA_GROUPS = ['Local network', 'Wi-Fi', 'Discovery', 'Diagnostics', 'DNS', 'Connections and security', 'Files', 'Other'];
function naActs() { return arr((st().netagent || {}).actions); }
function naPres() { return arr((st().netagent || {}).presets); }
function naDef(n) { return naActs().filter(function (a) { return a.name === n; })[0]; }
function naListHtml(act, cur) {
  var q = norm(S.f.naq), groups = {};
  naActs().filter(function (a) { return !q || norm(a.title + ' ' + t(a.title) + ' ' + a.name + ' ' + a.group + ' ' + a.description).indexOf(q) >= 0; }).forEach(function (a) { (groups[a.group] = groups[a.group] || []).push(a); });
  return NA_GROUPS.filter(function (g) { return groups[g]; }).map(function (g) {
    return '<div class="muted small" style="padding:8px 10px 2px;text-transform:uppercase;letter-spacing:.7px">' + esc(t(g)) + '</div>' + groups[g].map(function (a) {
      var tag = a.kind === 'default' ? '' : ' <span class="badge">' + esc(t(a.kind)) + '</span>';
      return '<button data-a="' + act + '" data-n="' + esc(a.name) + '" class="' + (cur && cur === a.name ? 'on' : '') + '"><span class="nm" style="font-family:inherit">' + esc(t(a.title)) + '</span>' + tag + '</button>';
    }).join('');
  }).join('');
}
function naLoad(manual, version) {
  if (manual) { S.naTries = 0; }
  S.naTries = (S.naTries || 0) + 1;
  S.naLoadFailed = false; S.naLoading = true; render(true);
  job('netagent.load', { version: version || '' }, 'NetAgent - ' + t('Loading the module') + (version ? ' ' + version : ''), { silent: false }).then(function (r) {
    var ok = r && r.state === 'done';
    return loadState().then(function () {
      var na = st().netagent || {};
      S.naLoading = false; S.naLoadFailed = !ok || (na.loaded === false && S.naTries >= 2); render(true);
    });
  }).catch(function () { S.naLoading = false; S.naLoadFailed = true; render(true); });
}
A.naLoad = function () { naLoad(true); };
/* module version: last 3 published tags, or always the latest (default) */
A.naVer = function () {
  quick('netagent.versions', {}, null, t('Reading the versions from GitHub...')).then(function (r) {
    r = r || {}; var cur = r.pref || '';
    var row = function (v, label, sub) {
      return '<label style="display:flex;gap:10px;align-items:flex-start;padding:8px 4px;cursor:pointer"><input type="radio" name="naver" value="' + esc(v) + '"' + (v === cur ? ' checked' : '') + '><span><b>' + esc(label) + '</b>' + (sub ? '<br><span class="muted small">' + esc(sub) + '</span>' : '') + '</span></label>';
    };
    var body = '<div class="sub">' + esc(t('NetAgent module downloaded from the GitHub version tags. By default the latest published one is used.')) + '</div>' +
      row('', t('Always the latest published (default)'), '') +
      arr(r.tags).map(function (x) {
        var m = []; if (x.latest) { m.push(t('latest published')); } if (x.own) { m.push(t('this ITToolBox')); } if (x.tag === r.loaded) { m.push(t('loaded')); }
        m.push(x.known ? t('built-in checksum') : t('checksum from the tag'));
        return row(x.tag, x.tag, m.join(' \u00b7 '));
      }).join('') + (arr(r.tags).length ? '' : '<div class="c-err mt">' + esc(t('No versions found on GitHub.')) + '</div>');
    var pick = null;
    return modal({ title: t('NetAgent module version'), body: body, buttons: [{ label: t('Cancel'), value: null }, { label: t('Use this version'), kind: 'pri', value: 'ok' }],
      validate: function (el) { var c = el.querySelector('input[name=naver]:checked'); if (!c) { return false; } pick = c.value; return true; } })
      .then(function (v) { if (v !== 'ok' || pick === null) { return; } return quick('netagent.setVersion', { version: pick }).then(function () { naLoad(true, pick); }); });
  }).catch(function () { });
};
PAGES.netagent = {
  render: function () {
    var na = st().netagent || {};
    if (na.loaded === false) {
      if (!S.naLoading && !S.naLoadFailed) { S.naLoading = true; setTimeout(naLoad, 0); }
      var msg = S.naLoadFailed ? '<div class="c-err">' + esc(t('The NetAgent module could not be loaded.') + (na.error ? ' ' + na.error : '')) + '</div><div class="btns mt">' + btn(t('Retry'), 'naLoad', { kind: 'pri', ic: 'play' }) + btn(t('Choose version'), 'naVer', { ic: 'gear' }) + '</div>'
        : '<div style="display:flex;gap:10px;align-items:center"><div class="spin"></div><span>' + esc(t('Loading the NetAgent module (downloaded from GitHub the first time, SHA-256 checked)...')) + '</span></div>';
      return '<div class="card"><h3>' + ico('wifi') + 'NetAgent</h3>' + msg + '</div>';
    }
    var cur = naDef(S.f.naAct), pres = naPres();
    var top = '<div class="grid g2" style="align-items:start"><div class="card"><h3>' + ico('wifi') + 'NetAgent</h3><div class="sub">' + esc(t('Network tools without AI: pick an action or a preset, fill the form and run it. The AI chat is optional.')) + '</div>' +
      '<div class="btns">' + btn(t('Start NetAgent'), 'menuRun', { kind: 'pri', ic: 'play', data: 'data-id="Invoke-NetAgent"' }) + btn(t('Advanced options'), 'naAdv', { ic: 'gear' }) + btn(t('Self-test'), 'naTest', { ic: 'check' }) + '</div>' +
      '<div class="muted small mt">' + esc(t('Module')) + ': <b>' + esc((na.module || {}).tag || '-') + '</b> \u00b7 ' + esc((na.module || {}).pref ? t('fixed version') : t('latest published')) + ' \u00b7 ' + esc(t((na.module || {}).trust || '')) + ' <button class="btn sm ghost" data-a="naVer">' + ico('gear') + esc(t('Module version')) + '</button></div></div>' + naLlmCard() + '</div>';
    if (S.f.naAdv) { return hdr('NetAgent', '', '') + top + naAdvHtml(); }
    var presH = pres.length ? '<div class="muted small" style="padding:4px 10px 2px;text-transform:uppercase;letter-spacing:.7px">' + esc(t('Presets')) + '</div>' + pres.map(function (p, i) {
      return '<div style="display:flex;gap:4px;align-items:center"><button data-a="naPreset" data-i="' + i + '" style="flex:1;text-align:left"><span class="nm">' + esc(p.name) + '</span></button>' + (p.builtin ? '' : '<button data-a="naPresetDel" data-i="' + i + '" class="ghost" title="' + esc(t('Delete')) + '">' + ico('trash') + '</button>') + '</div>';
    }).join('') : '';
    var left = '<input class="in mb" id="naq" placeholder="' + esc(t('Filter actions...')) + '" value="' + esc(S.f.naq) + '"><div class="act-list">' + naListHtml('naPick', cur && cur.name) + presH + '</div>';
    var right = cur ? '<div class="card"><h3>' + esc(t(cur.title)) + ' ' + riskBadge(cur.risk) + ' <span class="badge">' + esc(t(cur.group)) + '</span></h3><div class="sub" style="font-size:13.5px;color:var(--fg2)">' + esc(cur.description) + '</div>' + actionForm(cur) +
      '<div id="naPlan" class="mt"></div><div class="btns mt">' + btn(t('Run'), 'naRun', { kind: cur.risk === 'danger' ? 'danger' : 'pri', ic: 'play' }) + btn(t('Save as preset'), 'naPresetSave', { ic: 'save' }) + '</div></div>'
      : '<div class="card">' + emptyBox('zap', t('Pick an action or a preset on the left.'), '') + '</div>';
    return hdr('NetAgent', esc(t('Actions')) + ' \u00b7 ' + naActs().length, '') + top +
      '<div class="grid mt" style="grid-template-columns:minmax(230px,320px) 1fr;align-items:start"><div class="card" style="padding:10px">' + left + '</div>' + right + '</div>';
  },
  mount: function () {
    var qi = $('#naq'); if (qi) { qi.addEventListener('input', debounce(function () { S.f.naq = qi.value; render(true); var e = $('#naq'); if (e) { e.focus(); e.setSelectionRange(e.value.length, e.value.length); } }, 150)); }
    var v = S.f.naVals || {};
    $$('[data-ap]').forEach(function (e) {
      var n = e.getAttribute('data-ap'); if (v[n] == null) { return; }
      if (e.getAttribute('data-t') === 'boolean') { e.checked = !!v[n]; } else { e.value = Array.isArray(v[n]) ? v[n].join('\n') : v[n]; }
    });
    var sel = $('#naProv'); if (!sel) { return; }
    var na = st().netagent || {}, m = aiProvs().filter(function (p) { return naBase(p.Url) === naBase(na.url); })[0] || aiActive();
    if (m) { sel.value = m.Name; }
    sel.addEventListener('change', A.naLoad);
  }
};
function naAdvHtml() {
  var na = st().netagent || {}, ed = S.f.naEdit;
  var left = '<input class="in mb" id="naq" placeholder="' + esc(t('Filter actions...')) + '" value="' + esc(S.f.naq) + '"><div class="btns mb">' + btn(t('New action'), 'naNew', { kind: 'pri', ic: 'plus' }) + (na.deleted ? btn(t('Bring back deleted built-ins') + ' (' + na.deleted + ')', 'naRestore', { ic: 'refresh' }) : '') + '</div><div class="act-list">' + naListHtml('naEditPick', ed && ed.orig) + '</div>';
  var right = ed ? naEditorHtml(ed) : '<div class="card">' + emptyBox('gear', t('Create, edit, duplicate or delete actions. They are saved in the app, exported with the NetAgent settings and the AI can use them.'), '') + '</div>';
  return '<div class="btns mt">' + btn(t('Back to actions'), 'naAdvOff', { ic: 'back' }) + '</div><div class="grid mt" style="grid-template-columns:minmax(230px,320px) 1fr;align-items:start"><div class="card" style="padding:10px">' + left + '</div>' + right + '</div>';
}
function naEditorHtml(ed) {
  var ro = (!ed.isNew && ed.kind !== 'custom') ? ' readonly' : '';
  var cmd = ed.type === 'command' ?
    '<label class="f">' + esc(t('Shell')) + '<select class="in" name="shell"><option' + (ed.shell === 'powershell' ? ' selected' : '') + '>powershell</option><option' + (ed.shell === 'cmd' ? ' selected' : '') + '>cmd</option></select></label>' +
    '<label class="f">' + esc(t('Command')) + '<textarea class="in mono" name="command" rows="5" spellcheck="false">' + esc(ed.command) + '</textarea><span class="small muted">' + esc(t('Use {name} placeholders in the command: each one becomes a parameter.')) + '</span></label>' +
    '<label class="f">' + esc(t('Timeout (s)')) + '<input class="in" name="timeout" type="number" min="5" max="3600" value="' + esc(ed.timeout || 120) + '"></label>'
    : '<div class="small muted mb">' + esc(t('Built-in code: duplicate it to change title, description, risk or parameters.')) + ' <span class="mono">' + esc(ed.fn) + '</span></div>';
  return '<div class="card" id="naEd"><h3>' + esc(ed.isNew ? t('New action') : t(ed.title || ed.orig)) + ' ' + (ed.isNew ? '' : '<span class="badge">' + esc(t(ed.kind)) + '</span>') + '</h3><div class="form">' +
    '<label class="f">' + esc(t('Title')) + '<input class="in" name="title" value="' + esc(ed.isNew ? ed.title : t(ed.title)) + '"></label>' +
    '<label class="f">' + esc(t('Internal name')) + '<input class="in mono" name="name" value="' + esc(ed.orig) + '"' + ro + '></label>' +
    '<label class="f">' + esc(t('Description')) + '<textarea class="in" name="description" rows="3">' + esc(ed.rawDesc) + '</textarea></label>' +
    '<label class="f">' + esc(t('Risk')) + '<select class="in" name="risk"><option value="safe"' + (ed.risk === 'safe' ? ' selected' : '') + '>safe</option><option value="confirm"' + (ed.risk !== 'safe' ? ' selected' : '') + '>confirm</option></select></label>' + cmd +
    '<label class="f">' + esc(t('Parameters')) + '<textarea class="in mono" name="params" rows="4" spellcheck="false">' + esc(ed.paramsText) + '</textarea><span class="small muted">' + esc(t('One per line: name | type | required or optional | description')) + '</span></label></div>' +
    '<div class="btns mt">' + btn(t('Save'), 'naEdSave', { kind: 'pri', ic: 'check' }) + (ed.isNew ? '' : btn(t('Duplicate'), 'naEdDup', { ic: 'copy' }) + (ed.kind === 'modified' ? btn(t('Restore original'), 'naEdReset', { ic: 'refresh' }) : '') + btn(t('Delete action'), 'naEdDel', { kind: 'danger', ic: 'trash' })) + '</div></div>';
}
function naReload(sel) {
  return loadState().then(function () {
    var d = sel && naDef(sel);
    S.f.naEdit = d ? { orig: d.name, isNew: false, kind: d.kind, type: d.type, title: d.title, rawDesc: d.rawDesc, risk: d.risk, shell: d.shell || 'powershell', command: d.command, fn: d.fn, timeout: d.timeout, paramsText: d.paramsText } : null;
    render(true);
  });
}
A.naAdv = function () { S.f.naAdv = true; S.f.naEdit = null; render(true); };
A.naAdvOff = function () { S.f.naAdv = false; render(true); };
A.naNew = function () { S.f.naEdit = { orig: '', isNew: true, kind: 'custom', type: 'command', title: '', rawDesc: '', risk: 'confirm', shell: 'powershell', command: '', fn: '', timeout: 120, paramsText: '' }; render(true); };
A.naEditPick = function (el) { var d = naDef(el.getAttribute('data-n')); if (d) { naReload(d.name); } };
function naEdVals() { var v = {}; $$('#naEd [name]').forEach(function (i) { v[i.name] = i.value; }); return v; }
A.naEdSave = function () {
  var ed = S.f.naEdit; if (!ed) { return; } var v = naEdVals();
  if (ed.isNew && !v.name) { toast(t('Internal name') + '?', 'warn'); return; }
  quick('netagent.action', { mode: 'save', orig: ed.orig, spec: v }, t('Saved.')).then(function (r) { naReload((r && r.name) || ed.orig); }).catch(function () { });
};
A.naEdDup = function () {
  var ed = S.f.naEdit; if (!ed) { return; }
  promptBox(t('Duplicate'), t('Name of the copy'), ed.orig + '_copy', {}).then(function (n) {
    if (!n) { return; }
    quick('netagent.action', { mode: 'duplicate', name: ed.orig, newName: n }, t('Saved.')).then(function (r) { naReload((r && r.name) || n); }).catch(function () { });
  });
};
A.naEdDel = function () {
  var ed = S.f.naEdit; if (!ed) { return; }
  confirmBox(t('Delete action'), '<p>' + esc(t(ed.title || ed.orig)) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('netagent.action', { mode: 'delete', name: ed.orig }, t('Deleted.')).then(function () { naReload(null); }).catch(function () { }); } });
};
A.naEdReset = function () { var ed = S.f.naEdit; if (!ed) { return; } quick('netagent.action', { mode: 'reset', name: ed.orig }, t('Saved.')).then(function () { naReload(ed.orig); }).catch(function () { }); };
A.naRestore = function () { quick('netagent.action', { mode: 'restore' }, t('Saved.')).then(function () { naReload(null); }).catch(function () { }); };
A.naPick = function (el) { S.f.naAct = el.getAttribute('data-n'); S.f.naVals = {}; render(true); };
A.naPreset = function (el) { var p = naPres()[+el.getAttribute('data-i')]; if (!p) { return; } S.f.naAct = p.action; S.f.naVals = p.args || {}; S.f.naPname = p.name; render(true); };
A.naPresetDel = function (el) {
  var p = naPres()[+el.getAttribute('data-i')]; if (!p) { return; }
  confirmBox(t('Delete preset'), '<p>' + esc(p.name) + '</p>', { danger: true, ok: t('Delete') }).then(function (ok) { if (ok) { quick('netagent.preset', { mode: 'delete', name: p.name }, t('Deleted.')).then(function () { loadState().then(function () { render(true); }); }).catch(function () { }); } });
};
A.naPresetSave = function () {
  var a = naDef(S.f.naAct); if (!a) { return; }
  var args = actionArgs(); S.f.naVals = args;
  promptBox(t('Save as preset'), t('Preset name'), S.f.naPname || a.name, {}).then(function (n) {
    if (!n) { return; }
    quick('netagent.preset', { mode: 'save', name: n, action: a.name, args: args }, t('Saved.')).then(function () { S.f.naPname = n; loadState().then(function () { render(true); }); }).catch(function () { });
  });
};
A.naRun = function () {
  var a = naDef(S.f.naAct); if (!a) { return; }
  var args = actionArgs(); S.f.naVals = args;
  var go2 = function () { job('netagent.run', { name: a.name, args: args, confirm: true }, 'NetAgent - ' + a.name); };
  quick('netagent.plan', { name: a.name, args: args }).then(function (p) {
    rerenderPart('naPlan', planHtml(p));
    if (!p || p.error || arr(p.needs).length) { return; }
    if (p.risk === 'safe') { go2(); return; }
    confirmBox(a.name, '<p>' + esc(t('This action needs your confirmation.')) + '</p>' + planHtml(p), { danger: a.risk === 'danger', ok: t('Run') }).then(function (ok) { if (ok) { go2(); } });
  });
};
A.naTest = function () { job('netagent.selftest', {}, 'NetAgent - ' + t('Self-test')); };

/* ------------------------------------------------------------- console --- */
var MENU_INFO = {
  'Show-InstallAppsMenu': ['download', 'Install applications'], 'Show-UninstallAppsMenu': ['trash', 'Uninstall applications'], 'Invoke-WingetUpgradeAll': ['refresh', 'Update everything (classic)'],
  'Show-CatalogDataMenu': ['layers', 'Catalog'], 'Show-DataSyncMenu': ['db', 'Data and sync'], 'Show-EditAppMenu': ['edit', 'Edit apps (classic)'], 'Show-CategoryMenu': ['tag', 'Category management'], 'Show-PackManagementMenu': ['box', 'Pack management'],
  'Show-NetAgentMenu': ['wifi', 'NetAgent'], 'Show-FleetMenu': ['server', 'Remote Box'], 'Show-FleetAgentMenu': ['power', 'Agent mode (this PC)'], 'Show-WolMenu': ['power', 'Wake on LAN (classic)'], 'Show-ScriptsMenu': ['code', 'PowerShell scripts'],
  'Show-SyncMenu': ['globe', 'Remote catalog sync'], 'Show-DataTransferMenu': ['db', 'Export / import data'], 'Show-ServicesMenu': ['server', 'Background services'], 'Show-HttpServerMenu': ['server', 'HTTP file server'],
  'Show-SettingsMenu': ['gear', 'ITToolBox settings'], 'Show-LanguageMenu': ['globe', 'Language and translation'], 'Show-AIMenu': ['spark', 'AI assistant menu'], 'Show-StartupSyncSettings': ['clock', 'Startup sync settings'],
  'Show-PinnedCertsMenu': ['shield', 'Trusted certificates'], 'Invoke-NetAgent': ['wifi', 'NetAgent'], 'AI-ManageProviders': ['cpu', 'AI providers and models'], 'AI-Start': ['spark', 'AI chat (console)']
};
PAGES.console = {
  render: function () {
    var ms = arr(st().menus), groups = {};
    ms.forEach(function (m) { (groups[m.group || 'Other'] = groups[m.group || 'Other'] || []).push(m); });
    return hdr(t('Classic console'), esc(t('The classic menus run here exactly as in the console: every question appears in the task panel.')), '') +
      Object.keys(groups).map(function (g) {
        return '<div class="group"><h4>' + esc(t(g)) + '<span class="ln"></span></h4><div class="qa">' + groups[g].map(function (m) {
          var inf = MENU_INFO[m.id] || ['term', m.id];
          return '<button data-a="menuRun" data-id="' + esc(m.id) + '">' + ico(inf[0]) + '<b>' + esc(t(inf[1])) + '</b><small class="mono">' + esc(m.id) + '</small></button>';
        }).join('') + '</div></div>';
      }).join('');
  }
};
A.menuRun = function (el) { var id = el.getAttribute('data-id'); var inf = MENU_INFO[id] || ['term', id]; job('menu.run', { id: id }, t(inf[1]), { max: id === 'Invoke-NetAgent' || id === 'AI-Start', keepOpen: true, term: id === 'Invoke-NetAgent' || id === 'AI-Start' }); };

/* ------------------------------------------------------------ settings --- */
PAGES.settings = {
  render: function () {
    var c = S.cfg, ai = st().ai || {}, w = st().webui || {}, m = st().meta || {};
    var pages = ['dashboard', 'ai', 'install', 'uninstall', 'updates', 'catalog', 'scripts', 'wol', 'netagent', 'remote', 'data', 'services'];
    return hdr(t('Settings'), '', '') + '<div class="grid g2">' +
      '<div class="card"><h3>' + ico('eye') + esc(t('Appearance')) + '</h3><div class="sub">' + esc(t('Interface')) + '</div><div class="form">' +
      '<div class="row"><span style="width:150px">' + esc(t('Theme')) + '</span>' + seg('theme', [['system', t('System')], ['light', t('Light')], ['dark', t('Dark')]], c.theme) + '</div>' +
      '<div class="row"><span style="width:150px">' + esc(t('Accent color')) + '</span>' + Object.keys(ACCENTS).map(function (k) { return '<span class="swatch ' + (c.accent === k ? 'on' : '') + '" data-a="accent" data-v="' + k + '" title="' + k + '" style="background:' + ACCENTS[k][0] + '"></span>'; }).join('') + '</div>' +
      '<div class="row"><span style="width:150px">' + esc(t('Density')) + '</span>' + seg('density', [['comfortable', t('Comfortable')], ['compact', t('Compact')]], c.density) + '</div>' +
      '<div class="row"><span style="width:150px">' + esc(t('Text size')) + '</span><input type="range" min="85" max="125" step="5" id="cfFont" value="' + esc(c.font) + '" style="flex:1;accent-color:var(--acc)"><span class="mono small" id="cfFontV">' + esc(c.font) + '%</span></div>' +
      '<div>' + sw('cfCollapsed', c.collapsed, t('Collapsed sidebar'), 'data-c="cfg" data-k="collapsed"') + '</div></div></div>' +
      '<div class="card"><h3>' + ico('zap') + esc(t('Behavior')) + '</h3><div class="sub">' + esc(t('Interface')) + '</div><div class="form">' +
      '<label class="f">' + esc(t('Start page')) + '<select class="in" id="cfStart">' + pages.map(function (p) { return '<option value="' + p + '" ' + (c.startPage === p ? 'selected' : '') + '>' + esc(navLabel(p)) + '</option>'; }).join('') + '</select></label>' +
      '<div>' + sw('cfConfirm', c.confirmInstall, t('Ask before installing'), 'data-c="cfg" data-k="confirmInstall"') + '</div>' +
      '<div>' + sw('cfAuto', c.autoClose, t('Close finished tasks automatically'), 'data-c="cfg" data-k="autoClose"') + '</div>' +
      '<div class="row"><span style="width:150px">' + esc(t('Wake on LAN refresh')) + '</span>' + seg('wolRefresh', [[0, t('off')], [5, '5 s'], [10, '10 s'], [30, '30 s']], c.wolRefresh) + '</div>' +
      '<div>' + sw('cfActs', c.showActions, t('Show the Actions page (advanced)'), 'data-c="cfg" data-k="showActions"') + '</div></div></div>' +
      '<div class="card"><h3>' + ico('term') + esc(t('Terminal')) + '</h3><div class="sub">&nbsp;</div><div class="form">' +
      '<div>' + sw('cfTv', c.termView, t('Show the console output of tasks (classic view)'), 'data-c="cfg" data-k="termView"') + '</div>' +
      '<div>' + sw('cfKeep', c.termKeep, t('Keep history when the screen is cleared'), 'data-c="cfg" data-k="termKeep"') + '</div>' +
      '<div>' + sw('cfTs', c.termTs, t('Show timestamps'), 'data-c="cfg" data-k="termTs"') + '</div>' +
      '<div class="row"><span style="width:150px">' + esc(t('Text size')) + '</span>' + seg('termFont', [[11.5, 'S'], [12.5, 'M'], [14, 'L'], [15.5, 'XL']], c.termFont) + '</div></div></div>' +
      '<div class="card"><h3>' + ico('globe') + esc(t('Language')) + '</h3><div class="sub">&nbsp;</div><div class="form">' +
      '<label class="f">' + esc(t('Interface language')) + '<select class="in" id="cfLang"><option value="auto" ' + (c.lang === 'auto' ? 'selected' : '') + '>' + esc(t('Automatic')) + ' (' + esc(ai.lang || 'en-US') + ')</option><option value="en" ' + (c.lang === 'en' ? 'selected' : '') + '>English</option><option value="es" ' + (c.lang === 'es' ? 'selected' : '') + '>Espa\u00f1ol (Espa\u00f1a)</option></select></label>' +
      '<div>' + btn(t('Language and translation (classic menu)'), 'menuRun', { sm: 1, ic: 'term', data: 'data-id="Show-LanguageMenu"' }) + '</div>' +
      '<label class="f">' + esc(t('Program language')) + '<select class="in" id="cfPLang"><option value="en-US" ' + (low(ai.lang).indexOf('en') === 0 ? 'selected' : '') + '>English (en-US)</option><option value="es-ES" ' + (low(ai.lang).indexOf('es') === 0 ? 'selected' : '') + '>Espa\u00f1ol (Espa\u00f1a, es-ES)</option>' +
      (low(ai.lang).indexOf('en') !== 0 && low(ai.lang).indexOf('es') !== 0 && ai.lang ? '<option selected value="' + esc(ai.lang) + '">' + esc(ai.lang) + '</option>' : '') + '</select></label></div></div>' +
      aiProvCard() +
      '<div class="card"><h3>' + ico('play') + esc(t('Program start')) + '</h3><div class="sub">' + esc(t('Program')) + '</div><div class="form"><label class="f">' + esc(t('Program start')) + '<select class="in" id="cfMode">' +
      [['Ask', t('Always ask (UI / Verbose / AI / Agent)')], ['UI', t('UI Mode (web interface)')], ['Classic', t('Verbose Mode (console menus)')], ['AI', t('AI Mode')], ['Agent', t('Agent Mode (receive orders)')]].map(function (x) { return '<option value="' + x[0] + '" ' + (low(ai.startupMode) === low(x[0]) ? 'selected' : '') + '>' + esc(x[1]) + '</option>'; }).join('') + '</select></label></div></div>' +
      '<div class="card"><h3>' + ico('server') + esc(t('Web UI server')) + '</h3><div class="sub">' + esc(t('Applies the next time the Web UI starts.')) + '</div><div class="form c2">' +
      '<label class="f">' + esc(t('Default port')) + '<input class="in mono" id="wuPort" type="number" min="1024" max="65535" value="' + esc(w.Port || 8765) + '"></label><div style="align-self:end">' + sw('wuLan', w.Lan, t('Allow other PCs (LAN)')) + '</div>' +
      '<div class="full">' + sw('wuOpen', w.OpenBrowser !== false, t('Open the browser automatically')) + '</div></div><div class="btns mt">' + btn(t('Save'), 'wuSave', { kind: 'pri', ic: 'check' }) + '</div></div>' +
      '<div class="card"><h3>' + ico('info') + esc(t('About')) + '</h3><div class="sub">&nbsp;</div><dl class="kv"><dt>ITToolBox</dt><dd>' + esc(m.version) + '</dd><dt>Web UI</dt><dd>' + esc(UIV) + ' / ' + esc(m.uiVersion || '') + '</dd><dt>PowerShell</dt><dd>' + esc(m.ps) + '</dd><dt>' + esc(t('Script file')) + '</dt><dd class="mono small">' + esc(m.scriptPath || '-') + '</dd></dl>' +
      '<div class="btns mt">' + btn(t('Reset interface settings'), 'cfReset', { kind: 'ghost' }) + btn(t('Stop the Web UI'), 'uiStop', { kind: 'danger', ic: 'stop' }) + '</div></div></div>';
  },
  mount: function () {
    $$('[data-c="cfg"]').forEach(function (e) { e.addEventListener('change', function () { S.cfg[e.getAttribute('data-k')] = e.checked; saveCfg(); if (e.getAttribute('data-k') === 'showActions') { buildNav(); } }); });
    var f = $('#cfFont'); if (f) { f.addEventListener('input', function () { S.cfg.font = Number(f.value); $('#cfFontV').textContent = f.value + '%'; saveCfg(); }); }
    var s = $('#cfStart'); if (s) { s.addEventListener('change', function () { S.cfg.startPage = s.value; saveCfg(); }); }
    var l = $('#cfLang'); if (l) { l.addEventListener('change', function () { S.cfg.lang = l.value; saveCfg(); buildNav(); render(true); }); }
    var pl = $('#cfPLang'); if (pl) { pl.addEventListener('change', function () { quick('lang.set', { lang: pl.value }, t('Saved.')).then(function () { loadState(); }); }); }
    var md = $('#cfMode'); if (md) { md.addEventListener('change', function () { quick('ai.startupMode', { mode: md.value }, t('Saved.')); }); }
  }
};
A.accent = function (el) { S.cfg.accent = el.getAttribute('data-v'); saveCfg(); render(true); };
A.cfReset = function () { S.cfg = Object.assign({}, DEF_CFG); saveCfg(); buildNav(); render(true); };
A.wuSave = function () { quick('ui.saveServer', { port: Number(inVal('wuPort')) || 8765, lan: chkVal('wuLan'), openBrowser: chkVal('wuOpen') }, t('Saved.') + ' ' + t('Restart the Web UI to apply.')); };
var SEG = {
  invf: function (v) { S.f.invf = v; render(true); },
  view: function (v) { S.cfg.view = v; saveCfg(); render(true); },
  theme: function (v) { S.cfg.theme = v; saveCfg(); render(true); },
  density: function (v) { S.cfg.density = v; saveCfg(); render(true); },
  termFont: function (v) { S.cfg.termFont = Number(v); saveCfg(); render(true); },
  wolRefresh: function (v) { S.cfg.wolRefresh = Number(v); saveCfg(); render(true); },
  fleetCheck: function (v) { quick('fleet.interval', { sec: Number(v) }).then(function (r) { if (S.fleet && r) { S.fleet.interval = r.sec; } render(true); A.fleetAgents(); }); },
  suMode: function () { },
  suSrcMode: function (v) {
    var s = st().sync;
    if (s) {
      s.StartupEnabled = chkVal('suEn'); s.StartupMode = segVal('suMode') || s.StartupMode; s.StartupApps = chkVal('suApps'); s.StartupScripts = chkVal('suScripts'); s.StartupWol = chkVal('suWol');
      s.StartupSource = inVal('suSource', s.StartupSource); s.StartupAppsUrl = inVal('suAppsUrl', s.StartupAppsUrl); s.StartupScriptsUrl = inVal('suScriptsUrl', s.StartupScriptsUrl); s.StartupWolUrl = inVal('suWolUrl', s.StartupWolUrl);
      s.StartupServeEnabled = chkVal('suServe'); s.StartupServeDir = inVal('suDir', s.StartupServeDir); s.StartupLocalHosts = inVal('suHosts', s.StartupLocalHosts); s.StartupSourceMode = v;
    }
    render(true);
  }
};

/* ------------------------------------------------------------- palette --- */
A.palette = function () {
  if ($('.pal')) { return; }
  var items = [];
  NAV.forEach(function (n) { if (n.id && n.id !== 'console') { items.push({ k: t('Go to'), l: t(n.l), ic: n.ic, run: function () { go(n.id); } }); } });
  [['Update all', 'refresh', A.upgAll], ['Sync now', 'globe', A.syncDefault], ['Check installed', 'check', A.checkInst], ['Find pending updates', 'search', A.upgList], ['Add app', 'plus', function () { go('catalog'); A.appAdd(); }],
    ['Add script', 'code', function () { go('scripts'); A.scAdd(); }], ['Add device', 'power', function () { go('wol'); A.wolAdd(); }], ['Scan network', 'wifi', function () { go('wol'); A.wolScan(); }], ['Run code once', 'play', A.scAdhoc]]
    .forEach(function (x) { items.push({ k: t('Command'), l: t(x[0]), ic: x[1], run: x[2] }); });
  actionsList().forEach(function (a) { items.push({ k: t('Action'), l: a.name, sub: a.description, ic: 'zap', run: function () { S.f.act = a.name; go('actions', true); } }); });
  arr(st().menus).forEach(function (m) { var inf = MENU_INFO[m.id] || ['term', m.id]; items.push({ k: t('Classic menu'), l: t(inf[1]), ic: 'term', run: function () { A.menuRun({ getAttribute: function () { return m.id; } }); } }); });
  apps().forEach(function (a) { items.push({ k: t('App'), l: a.Name, sub: a.ID, ic: 'box', run: function () { S.f.tab = 'apps'; S.f.q = a.Name; go('install', true); } }); });
  var ov = document.createElement('div'); ov.className = 'ov';
  ov.innerHTML = '<div class="modal pal"><input placeholder="' + esc(t('Type to search pages, commands, apps and actions')) + '" id="palIn" autocomplete="off"><div class="items" id="palItems"></div></div>';
  $('#layer').appendChild(ov);
  var inp = ov.querySelector('#palIn'), box = ov.querySelector('#palItems'), sel = 0, cur = [];
  var close = function () { if (ov.parentNode) { ov.parentNode.removeChild(ov); } };
  var draw = function () {
    var q = norm(inp.value);
    cur = items.filter(function (x) { return !q || norm(x.l + ' ' + (x.sub || '') + ' ' + x.k).indexOf(q) >= 0; }).slice(0, 60);
    if (sel >= cur.length) { sel = 0; }
    box.innerHTML = cur.length ? cur.map(function (x, i) { return '<div class="it ' + (i === sel ? 'on' : '') + '" data-i="' + i + '">' + ico(x.ic) + '<span class="trunc">' + esc(x.l) + (x.sub ? ' <span class="muted small">' + esc(x.sub) + '</span>' : '') + '</span><small>' + esc(x.k) + '</small></div>'; }).join('') : '<div class="muted" style="padding:14px">' + esc(t('Nothing found.')) + '</div>';
    var on = box.querySelector('.on'); if (on) { on.scrollIntoView({ block: 'nearest' }); }
  };
  inp.addEventListener('input', function () { sel = 0; draw(); });
  inp.addEventListener('keydown', function (e) {
    if (e.key === 'ArrowDown') { e.preventDefault(); sel = Math.min(cur.length - 1, sel + 1); draw(); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); sel = Math.max(0, sel - 1); draw(); }
    else if (e.key === 'Enter') { e.preventDefault(); var x = cur[sel]; close(); if (x) { x.run(); } }
    else if (e.key === 'Escape') { close(); }
  });
  box.addEventListener('click', function (e) { var it = e.target.closest('[data-i]'); if (it) { var x = cur[Number(it.getAttribute('data-i'))]; close(); if (x) { x.run(); } } });
  ov.addEventListener('mousedown', function (e) { if (e.target === ov) { close(); } });
  draw(); setTimeout(function () { inp.focus(); }, 20);
};

/* ---------------------------------------------------------------- shell --- */
A.openSide = function () { $('#app').classList.add('open'); };
A.closeSide = function () { $('#app').classList.remove('open'); };
A.toggleSide = function () { S.cfg.collapsed = !S.cfg.collapsed; saveCfg(); };
A.cycleTheme = function () { var o = ['system', 'light', 'dark']; S.cfg.theme = o[(o.indexOf(S.cfg.theme) + 1) % 3]; saveCfg(); if (S.page === 'settings') { render(true); } };
A.refresh = function () { loadState().then(function () { toast(t('Refresh'), 'ok', 1200); }).catch(function () { }); };
A.jobReopen = function () {
  var l = Job.list(); if (!l.length) { return; }
  if (l.length === 1) { Job.show(l[0]); return; }
  var map = { running: ['info', t('Running')], done: ['ok', t('Done')], error: ['err', t('Failed')], cancelled: ['warn', t('Cancelled')] };
  modal({ title: t('Tasks'), body: '<div class="alist">' + l.map(function (x, i) { var m = map[x.state] || map.running; return '<button class="aopt" data-tj="' + i + '"><span style="flex:1">' + esc(x.title) + '</span><span class="badge ' + m[0] + '">' + esc(m[1]) + '</span></button>'; }).join('') + '</div>',
    buttons: [{ label: t('Close'), value: null }], onOpen: function (ov) { ov.addEventListener('click', function (e) { var b = e.target.closest('[data-tj]'); if (b) { var x = l[Number(b.getAttribute('data-tj'))]; ov.querySelector('[data-v="__x"]').click(); Job.show(x); } }); } });
};

var pingFails = 0;
function ping() {
  if (S.stopped) { return; }
  fetch('/api/ping', { cache: 'no-store', credentials: 'same-origin' }).then(function (r) { if (r.status === 401) { authFail(); throw new Error('unauthorized'); } return r.json(); }).then(function (p) {
    pingFails = 0; S.online = true; S.busy = !!p.busy;
    $('#srvDot').className = 'dot' + (p.busy ? ' busy' : '');
    $('#srvTxt').textContent = p.busy ? t('Working...') : t('Connected');
    if (p.busy && !Job.list().length) { arr(p.jobs).forEach(function (id, i) { Job.run(id, t('Task'), { silent: i > 0 }); }); }
    if (p.seq !== undefined && p.seq !== S.seq) { loadState().catch(function () { }); }
    if (p.stop) { S.stopped = true; $('#content').innerHTML = '<div class="empty mt">' + ico('power') + '<b>' + esc(t('Stopped')) + '</b>' + esc(t('The Web UI was stopped. You can close this tab.')) + '</div>'; $('#srvDot').className = 'dot off'; return; }
    setTimeout(ping, p.busy ? 1500 : 3500);
  }).catch(function (e) {
    if (String(e && e.message) === 'unauthorized') { return; }
    pingFails++; S.online = false;
    $('#srvDot').className = 'dot off'; $('#srvTxt').textContent = t('Disconnected');
    if (pingFails === 2) { toast(t('Connection lost. Retrying...'), 'warn'); }
    setTimeout(ping, Math.min(10000, 1500 * pingFails));
  });
}

function boot() {
  loadCfg(); applyCfg();
  $('.hamb').innerHTML = ico('menu'); $('.colbtn').innerHTML = ico('sidebar'); $('#refBtn').innerHTML = ico('refresh'); $('#cmBtn').innerHTML = ico('term'); $('#icoSearch').outerHTML = ico('search');
  document.addEventListener('click', function (e) {
    var sg = e.target.closest('[data-seg] button');
    if (sg) { var nm = sg.parentNode.getAttribute('data-seg'); $$('button', sg.parentNode).forEach(function (b) { b.classList.toggle('on', b === sg); }); if (SEG[nm]) { SEG[nm](sg.getAttribute('data-v')); } return; }
    var nv = e.target.closest('[data-nav]'); if (nv) { e.preventDefault(); go(nv.getAttribute('data-nav')); return; }
    var el = e.target.closest('[data-a]'); if (!el) { return; }
    var fn = A[el.getAttribute('data-a')]; if (!fn) { return; }
    if (el.tagName === 'A' || el.tagName === 'BUTTON') { e.preventDefault(); }
    try { fn(el, e); } catch (err) { toast(String(err && err.message || err), 'err'); }
  });
  document.addEventListener('keydown', function (e) {
    if ((e.ctrlKey || e.metaKey) && (e.key === 'k' || e.key === 'K')) { e.preventDefault(); A.palette(); }
    if (e.key === 'Enter' && e.target && e.target.classList && e.target.classList.contains('search')) { A.palette(); }
  });
  window.addEventListener('hashchange', function () { var p = (location.hash || '').replace(/^#\/?/, ''); if (PAGES[p] && p !== S.page) { go(p); } });
  try { window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', function () { if (S.cfg.theme === 'system') { applyCfg(); } }); } catch (e) { }
  loadState().then(function () { setTimeout(ping, 1200); }).catch(function (e) { if (String(e && e.message) !== 'unauthorized') { $('#content').innerHTML = '<div class="empty">' + ico('alert') + '<b>' + esc(t('Error')) + '</b>' + esc(String(e && e.message || e)) + '</div>'; setTimeout(boot2, 2500); } });
}
function boot2() { loadState().then(function () { setTimeout(ping, 1200); }).catch(function () { setTimeout(boot2, 3000); }); }
boot();
</script>
</body>
</html>
'@

