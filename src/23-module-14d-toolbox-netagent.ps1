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
        Config    = [ordered]@{ Url = 'http://localhost:11434'; Model = ''; MaxSteps = 8; HistoryTurns = 6; Detail = $false; NmapAsked = $false; Iface = ''; ModuleVersion = '' }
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

# ---- On-demand module (v4.34.0; version choice v4.35.0) -------------------------------------
# The NetAgent code (UI, processes, network, Wi-Fi, actions, Ollama agent) lives in
# modules/ITToolBox.NetAgent.ps1, published with every version tag (vX.Y.Z) of the repository.
# By default the LATEST published version is used (if its tag has no module, the previous one);
# NetAgent menu [5] / web "Module version" pick one of the last 3 tags (Config.ModuleVersion).
# Integrity: a version this script knows must match its built-in SHA-256 ($script:NA_ModuleHashes,
# written by tools/build.ps1); a newer one must match the .sha256 file published in the same tag.
# The module must declare the same API ($script:NA_ModuleApi). State and persistence stay above.
$script:NA_ModuleFile   = 'ITToolBox.NetAgent.ps1'
$script:NA_ModuleSha256 = '547805274D27F537161A4E7013A18F5259ED3DCD6E9916DE6F8B134DF71BA1EC'
$script:NA_ModuleHashes = [ordered]@{ 'v4.40.1' = '547805274D27F537161A4E7013A18F5259ED3DCD6E9916DE6F8B134DF71BA1EC'; 'v4.40.0' = '547805274D27F537161A4E7013A18F5259ED3DCD6E9916DE6F8B134DF71BA1EC'; 'v4.39.1' = '547805274D27F537161A4E7013A18F5259ED3DCD6E9916DE6F8B134DF71BA1EC'; 'v4.39.0' = '547805274D27F537161A4E7013A18F5259ED3DCD6E9916DE6F8B134DF71BA1EC'; 'v4.38.1' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.38.0' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.37.3' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.37.2' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.37.1' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.37.0' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.36.0' = '2B0E53DFEAC64D38693F87AF38D98F6C26CD27A0FCAC46162B4587E929B03D17'; 'v4.35.0' = '7DC27737042B885660A40F031F62A3F998A103419FEF5285B119073A61B22952'; 'v4.34.1' = 'B415F525BEE04C55131BF2AAB42737BA22123FD79BB49D9F138D487966F82315'; 'v4.34.0' = 'B415F525BEE04C55131BF2AAB42737BA22123FD79BB49D9F138D487966F82315' }
$script:NA_ApiVersion   = 1
$script:NA_ModuleMinTag = '4.34.0'
$script:NA_ModuleBase   = 'https://raw.githubusercontent.com/dasehe/ittoolbox'
$script:NA_TagsApi      = 'https://api.github.com/repos/dasehe/ittoolbox/tags?per_page=100'
$script:NA_Loaded       = $false
$script:NA_ModulePath   = ''
$script:NA_ModuleTag    = ''
$script:NA_ModuleTrust  = ''
$script:NA_LoadError    = ''
$script:NA_TagList      = $null

function Get-NetAgentModuleSha([string]$Path) {
    $s = [System.Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($s.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '') } finally { $s.Dispose() }
}
function Get-NetAgentModuleDir { return (Join-Path (Get-ItbRoot) 'modules') }
function Get-NetAgentModuleCache([string]$Tag = "v$SCRIPT_VERSION") { return (Join-Path (Get-NetAgentModuleDir) ("ITToolBox.NetAgent-" + $Tag.TrimStart('v') + '.ps1')) }
function Get-NetAgentLastTag {
    $f = Join-Path (Get-NetAgentModuleDir) 'netagent-last.txt'
    try { if (Test-Path -LiteralPath $f) { $t = ([IO.File]::ReadAllText($f)).Trim(); if ($t -match '^v\d+\.\d+\.\d+$') { return $t } } } catch { }
    return ''
}
function Get-NetAgentPref {
    if ($null -eq $script:NA_State) { try { NA-LoadState } catch { } }
    $v = ''; try { $v = [string]$script:NA_State.Config.ModuleVersion } catch { }
    if ($v -match '^v\d+\.\d+\.\d+$') { return $v } else { return '' }
}

# Last -Max version tags (newest first) that carry the module. Rows: Tag, Latest, Known, Own.
function Get-NetAgentTags {
    param([int]$Max = 3, [switch]$Refresh)
    if ($Refresh -or $null -eq $script:NA_TagList) {
        $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { $r = Invoke-RestMethod -Uri $script:NA_TagsApi -Headers @{ 'User-Agent' = 'ITToolBox'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 20 -ErrorAction Stop }
        finally { $ProgressPreference = $pp }
        $min = [version]$script:NA_ModuleMinTag
        $script:NA_TagList = @(@($r) | ForEach-Object { [string]$_.name } | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' -and [version]$_.Substring(1) -ge $min } |
            Sort-Object { [version]$_.Substring(1) } -Descending -Unique)
    }
    $i = 0
    return @(foreach ($t in @($script:NA_TagList | Select-Object -First $Max)) {
        [pscustomobject]@{ Tag = $t; Latest = ($i++ -eq 0); Known = $script:NA_ModuleHashes.Contains($t); Own = ($t -eq "v$SCRIPT_VERSION") }
    })
}

# Verified copy of the module of one tag: local "modules" folder (built-in checksum only), cache, or
# download. Returns @{ Path; Trust } or throws with the reason.
function Get-NetAgentModuleFile {
    param([Parameter(Mandatory)][string]$Tag, [switch]$LocalOnly)
    if ($Tag -notmatch '^v\d+\.\d+\.\d+$') { throw "invalid version '$Tag'" }
    $known = [string]$script:NA_ModuleHashes[$Tag]
    if ($known -and -not [string]::IsNullOrEmpty($ScriptPath)) {
        $dir = Split-Path -Parent $ScriptPath
        foreach ($c in @((Join-Path (Join-Path $dir 'modules') $script:NA_ModuleFile), (Join-Path $dir $script:NA_ModuleFile))) {
            if ((Test-Path -LiteralPath $c -PathType Leaf) -and ((Get-NetAgentModuleSha $c) -eq $known)) { return @{ Path = $c; Trust = 'built-in checksum' } }
        }
    }
    $cache = Get-NetAgentModuleCache $Tag
    if (Test-Path -LiteralPath $cache -PathType Leaf) {
        $h = Get-NetAgentModuleSha $cache
        if ($known) { if ($h -eq $known) { return @{ Path = $cache; Trust = 'built-in checksum' } } }
        else {
            $side = ''; try { $side = ([IO.File]::ReadAllText("$cache.sha256")).Trim() } catch { }
            if ($side -and $h -eq $side) { return @{ Path = $cache; Trust = 'checksum published with the tag' } }
        }
    }
    if ($LocalOnly) { throw "no verified local copy of $Tag" }
    $url = "$($script:NA_ModuleBase)/$Tag/modules/$($script:NA_ModuleFile)"
    Show-Progress -Activity 'NetAgent' -Status "Downloading the NetAgent module ($Tag)..." -Percent 20 -Id 3
    Write-Host "  Downloading the NetAgent module ($Tag): $url" -ForegroundColor Gray
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('itb_netagent_' + [Guid]::NewGuid().ToString('N') + '.ps1')
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
    try {
        try { Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop }
        catch { throw "the $Tag tag has no NetAgent module or GitHub could not be reached ($("$($_.Exception.Message)".Split("`n")[0]))" }
        Show-Progress -Activity 'NetAgent' -Status 'Checking the SHA-256 of the module...' -Percent 70 -Id 3
        $got = Get-NetAgentModuleSha $tmp
        if ($known) {
            if ($got -ne $known) { throw "integrity check failed for $Tag (SHA-256 $got, expected $known). The module was NOT loaded." }
            $trust = 'built-in checksum'
        } else {
            $st = Join-Path ([IO.Path]::GetTempPath()) ('itb_netagent_' + [Guid]::NewGuid().ToString('N') + '.sha256')
            try {
                try { Invoke-WebRequest -Uri "$url.sha256" -OutFile $st -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop } catch { throw "$Tag is newer than this ITToolBox and publishes no checksum: the module was NOT loaded." }
                $pub = ([regex]::Match([IO.File]::ReadAllText($st), '\b[0-9A-Fa-f]{64}\b').Value).ToUpperInvariant()
            } finally { Remove-Item -LiteralPath $st -Force -ErrorAction SilentlyContinue }
            if (-not $pub -or $got -ne $pub) { throw "integrity check failed for $Tag (SHA-256 $got, published $pub). The module was NOT loaded." }
            $trust = 'checksum published with the tag'
        }
        $cd = Split-Path -Parent $cache
        if (-not (Test-Path -LiteralPath $cd)) { New-Item -ItemType Directory -Path $cd -Force | Out-Null }
        Move-Item -LiteralPath $tmp -Destination $cache -Force
        [IO.File]::WriteAllText("$cache.sha256", $got)
        return @{ Path = $cache; Trust = $trust }
    } finally { $ProgressPreference = $pp; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Loads the module into this script's scope. Returns $true when NetAgent is ready; on failure the reason
# is in $script:NA_LoadError (shown unless -Quiet). -Version: a tag (default: preference, else the latest
# published). -Refresh: ask GitHub which tag is the latest (opening NetAgent); without it the last tag
# used is reused. -LocalOnly never downloads (web UI server: the download runs as a task in another
# process). -Force reloads even if a module is already loaded (version change).
function Use-NetAgent {
    param([string]$Version = '', [switch]$Quiet, [switch]$LocalOnly, [switch]$Refresh, [switch]$Force)
    if ($script:NA_Loaded -and -not $Force -and (-not $Version -or $Version -eq $script:NA_ModuleTag)) { return $true }
    if (-not $LocalOnly) { $script:NA_LoadError = '' }
    $ok = $false
    try {
        $order = New-Object System.Collections.ArrayList
        $pref = $(if ($Version) { $Version } else { Get-NetAgentPref })
        if ($pref) { [void]$order.Add($pref) }
        else {
            $last = Get-NetAgentLastTag
            if ($Refresh -and -not $LocalOnly) {
                Show-Progress -Activity 'NetAgent' -Status 'Looking for the latest published NetAgent module...' -Percent 5 -Id 3
                try { foreach ($t in @(Get-NetAgentTags -Max 3 -Refresh)) { [void]$order.Add($t.Tag) } }
                catch { if (-not $Quiet) { Write-Host "  GitHub version list not available ($("$($_.Exception.Message)".Split("`n")[0])): using the local / built-in version." -ForegroundColor Yellow } }
            }
            foreach ($t in @($last, "v$SCRIPT_VERSION")) { if ($t -and -not $order.Contains($t)) { [void]$order.Add($t) } }
        }
        $m = $null; $tag = ''; $errs = @()
        foreach ($t in $order) {
            try { $m = Get-NetAgentModuleFile -Tag $t -LocalOnly:$LocalOnly; $tag = $t; break }
            catch { $errs += "$($t): $("$($_.Exception.Message)".Split("`n")[0])" }
        }
        if (-not $m) { throw ($errs -join ' | ') }
        Show-Progress -Activity 'NetAgent' -Status "Loading the NetAgent module ($tag)..." -Percent 90 -Id 3
        $tk = $null; $er = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($m.Path, [ref]$tk, [ref]$er)
        if ($er -and @($er).Count -gt 0) { throw "the $tag module does not parse: $($er[0].Message)" }
        $api = 1
        $as = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:NA_ModuleApi' }, $false)
        if ($as -and $as.Right.Extent.Text -match '^\s*(\d+)\s*$') { $api = [int]$Matches[1] }
        if ($api -ne $script:NA_ApiVersion) { throw "the $tag module needs a different ITToolBox (module API $api, this ITToolBox $($script:NA_ApiVersion)): choose another version or update ITToolBox" }
        $names = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
        . $m.Path
        # dot-sourcing inside this function defines the functions here: publish them to the script scope
        foreach ($n in $names) { Set-Item -LiteralPath "function:script:$n" -Value (Get-Item -LiteralPath "function:$n").ScriptBlock }
        $script:NA_ModulePath = $m.Path; $script:NA_ModuleTag = $tag; $script:NA_ModuleTrust = [string]$m.Trust
        $script:NA_Loaded = $true; $script:NA_LoadError = ''; $ok = $true
        # the Spanish texts of the module are a separate pack, only fetched when the program is not in English
        if ($script:AI_TrActive) { [void](AI-TrLoadModule -Name 'netagent' -LocalOnly:$LocalOnly) }
        if (-not $LocalOnly) {
            try { $d = Get-NetAgentModuleDir; if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }; [IO.File]::WriteAllText((Join-Path $d 'netagent-last.txt'), $tag) } catch { }
        }
        if (-not $Quiet -and $tag -ne $order[0]) { Write-Host "  NetAgent module $tag loaded ($($order[0]) was not available)." -ForegroundColor Yellow }
    } catch {
        if (-not $LocalOnly) { $script:NA_LoadError = "NetAgent module not available: $("$($_.Exception.Message)".Split("`n")[0])" }
        if (-not $Quiet -and -not $LocalOnly) { Show-Message $script:NA_LoadError 'Error' }
    } finally { Complete-Progress -Id 3 }
    return [bool]($ok -or $script:NA_Loaded)
}

# NetAgent menu [5]: pick the module version (last 3 tags) or "always the latest published".
function Show-NetAgentModuleMenu {
    Show-Header
    Show-PageTitle "NETAGENT MODULE VERSION"
    $pref = Get-NetAgentPref
    Write-Host ("  Loaded:     " + $(if ($script:NA_Loaded) { "$($script:NA_ModuleTag)  ($($script:NA_ModuleTrust))" } else { '-' })) -ForegroundColor Gray
    Write-Host ("  Preference: " + $(if ($pref) { $pref } else { 'always the latest published (default)' })) -ForegroundColor Gray
    Write-Host ""
    $tags = @()
    try { $tags = @(Get-NetAgentTags -Max 3 -Refresh) } catch { Show-Message "Could not read the versions from GitHub: $("$($_.Exception.Message)".Split("`n")[0])" 'Warning' }
    if ($script:NA_Loaded -and $tags.Count -gt 0 -and @($script:NA_TagList) -notcontains $script:NA_ModuleTag) {
        Write-Host "  Loaded version $($script:NA_ModuleTag) is not published yet (local copy)." -ForegroundColor Yellow
    }
    for ($i = 0; $i -lt $tags.Count; $i++) {
        $t = $tags[$i]; $marks = @()
        if ($t.Latest) { $marks += 'latest published' }
        if ($t.Own) { $marks += 'this ITToolBox' }
        if ($t.Tag -eq $script:NA_ModuleTag) { $marks += 'loaded' }
        $marks += $(if ($t.Known) { 'built-in checksum' } else { 'checksum from the tag' })
        Write-Host ("  [{0}] {1,-10} {2}" -f ($i + 1), $t.Tag, ($marks -join ', ')) -ForegroundColor $(if ($t.Tag -eq $script:NA_ModuleTag) { 'Green' } else { 'White' })
    }
    Write-Host "  [A] Always the latest published (default)" -ForegroundColor Yellow
    Show-PageFooter "[1-$($tags.Count)] Use that version`n[A] Latest published   [V] Back"
    $c = (Read-Host).Trim().ToUpper()
    $new = $null
    if ($c -eq 'A') { $new = '' }
    elseif ($c -match '^\d+$' -and [int]$c -ge 1 -and [int]$c -le $tags.Count) { $new = $tags[[int]$c - 1].Tag }
    if ($null -eq $new) { return }
    if ($null -eq $script:NA_State) { NA-LoadState }
    $script:NA_State.Config.ModuleVersion = $new; NA-SaveState
    if (Use-NetAgent -Version $new -Refresh -Force) { Show-Message "NetAgent module $($script:NA_ModuleTag) loaded ($($script:NA_ModuleTrust))." 'Success' }
    Wait-KeyPress
}

# Entry point used by menus, the web UI and the AI: loads the module, then runs the real one
# (which replaces this function in the script scope).
function Invoke-NetAgent {
    if (-not (Use-NetAgent -Refresh)) { return }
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
