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

# ---- On-demand module (v4.34.0) -----------------------------------------------------------
# The NetAgent code (UI, processes, network, Wi-Fi, actions, Ollama agent) lives in
# modules/ITToolBox.NetAgent.ps1. It is loaded the first time NetAgent is used: from the
# "modules" folder next to this script, from the local cache, or downloaded from the GitHub
# tag of this version. It is loaded ONLY if its SHA-256 matches the value below (written by
# tools/build.ps1). State and persistence (above) stay in this script.
$script:NA_ModuleFile   = 'ITToolBox.NetAgent.ps1'
$script:NA_ModuleSha256 = 'B415F525BEE04C55131BF2AAB42737BA22123FD79BB49D9F138D487966F82315'
$script:NA_ModuleBase   = 'https://raw.githubusercontent.com/dasehe/ittoolbox'
$script:NA_Loaded       = $false
$script:NA_ModulePath   = ''
$script:NA_LoadError    = ''

function Get-NetAgentModuleSha([string]$Path) {
    $s = [System.Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($s.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '') } finally { $s.Dispose() }
}

function Get-NetAgentModuleCache { return (Join-Path (Join-Path (Get-ItbRoot) 'modules') ("ITToolBox.NetAgent-$SCRIPT_VERSION.ps1")) }

# Loads the module into this script's scope. Returns $true when NetAgent is ready; on failure
# the reason is in $script:NA_LoadError (and is shown unless -Quiet). -LocalOnly never downloads
# (used by the web UI server, whose download runs as a task in a separate process).
function Use-NetAgent {
    param([switch]$Quiet, [switch]$LocalOnly)
    if ($script:NA_Loaded) { return $true }
    if (-not $LocalOnly) { $script:NA_LoadError = '' }
    $want = [string]$script:NA_ModuleSha256
    $file = $null
    try {
        if ($want -notmatch '^[0-9A-F]{64}$') { throw 'this build of ITToolBox has no NetAgent module checksum.' }
        $cands = @()
        if (-not [string]::IsNullOrEmpty($ScriptPath)) {
            $dir = Split-Path -Parent $ScriptPath
            $cands += (Join-Path (Join-Path $dir 'modules') $script:NA_ModuleFile)
            $cands += (Join-Path $dir $script:NA_ModuleFile)
        }
        $cache = Get-NetAgentModuleCache
        $cands += $cache
        foreach ($c in $cands) { if ((Test-Path -LiteralPath $c -PathType Leaf) -and ((Get-NetAgentModuleSha $c) -eq $want)) { $file = $c; break } }
        if (-not $file -and $LocalOnly) { return $false }
        if (-not $file) {
            $url = "$($script:NA_ModuleBase)/v$SCRIPT_VERSION/modules/$($script:NA_ModuleFile)"
            Show-Progress -Activity 'NetAgent' -Status "Downloading the NetAgent module (v$SCRIPT_VERSION)..." -Percent 20 -Id 3
            if (-not $Quiet) { Write-Host "  Downloading the NetAgent module: $url" -ForegroundColor Gray }
            $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_netagent_' + [Guid]::NewGuid().ToString('N') + '.ps1')
            try {
                $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
                try { Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop } finally { $ProgressPreference = $pp }
                Show-Progress -Activity 'NetAgent' -Status 'Checking the SHA-256 of the module...' -Percent 70 -Id 3
                $got = Get-NetAgentModuleSha $tmp
                if ($got -ne $want) { throw "integrity check failed (SHA-256 $got, expected $want). The module was NOT loaded." }
                $cd = Split-Path -Parent $cache
                if (-not (Test-Path -LiteralPath $cd)) { New-Item -ItemType Directory -Path $cd -Force | Out-Null }
                Move-Item -LiteralPath $tmp -Destination $cache -Force
                $file = $cache
            } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
        Show-Progress -Activity 'NetAgent' -Status 'Loading the NetAgent module...' -Percent 90 -Id 3
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tk, [ref]$er)
        if ($er -and @($er).Count -gt 0) { throw "the module does not parse: $($er[0].Message)" }
        $names = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
        . $file
        # dot-sourcing inside this function defines the functions here: publish them to the script scope
        foreach ($n in $names) { Set-Item -LiteralPath "function:script:$n" -Value (Get-Item -LiteralPath "function:$n").ScriptBlock }
        $script:NA_ModulePath = $file
        $script:NA_Loaded = $true
    } catch {
        $script:NA_LoadError = "NetAgent module not available: $("$($_.Exception.Message)".Split("`n")[0])"
        if (-not $Quiet) { Show-Message $script:NA_LoadError 'Error' }
    } finally { Complete-Progress -Id 3 }
    return [bool]$script:NA_Loaded
}

# Entry point used by menus, the web UI and the AI: loads the module, then runs the real one
# (which replaces this function in the script scope).
function Invoke-NetAgent {
    if (-not (Use-NetAgent)) { return }
    Invoke-NetAgent @args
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
