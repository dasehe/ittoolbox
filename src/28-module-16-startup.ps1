# ============================================================================
# MODULE 16: STARTUP
# Script entry point. Runs when the .ps1 is launched.
# Order: header -> check Winget -> load DB -> [-UISelfTest] -> startup sync -> Web UI (-UI) or
# start-mode choice -> main menu.
# ============================================================================

if ($env:ITB_WORKER_JOB) {
    Initialize-WolData
    Initialize-Data
    UI-WorkerMain
    exit
}

# -- Headless run from a scheduled task: -RunTask UpgradeAll | Sync | Inventory (Module 9b) --
$rtArgs = @($script:CliArgs | ForEach-Object { "$_" })
$rtIdx = [array]::IndexOf(@($rtArgs | ForEach-Object { $_.ToLowerInvariant() }), '-runtask')
if ($rtIdx -ge 0) {
    Initialize-WolData
    Initialize-Data
    try { AI-LoadState } catch { }
    $rtKind = if ($rtIdx + 1 -lt $rtArgs.Count) { $rtArgs[$rtIdx + 1] } else { '' }
    $wlIdx = [array]::IndexOf(@($rtArgs | ForEach-Object { $_.ToLowerInvariant() }), '-wakelist')
    $rtWake = if ($wlIdx -ge 0 -and $wlIdx + 1 -lt $rtArgs.Count) { $rtArgs[$wlIdx + 1] } else { '' }
    exit (Invoke-ItbRunTask -Kind $rtKind -WakeList $rtWake)
}

# -- Agent mode (Module 9c): -Agent (hidden responder, started by the SYSTEM task) |
#    -EnableAgent [-Group x] [-AllowFrom LocalSubnet|Any|IPs] [-Workgroup] | -DisableAgent [-DisableRemoting]
$agArgs = @($script:CliArgs | ForEach-Object { "$_" })
$agLow = @($agArgs | ForEach-Object { $_.ToLowerInvariant() })
if ($agLow -contains '-agent') { exit (Invoke-ItbAgentMain) }
if ($agLow -contains '-enableagent' -or $agLow -contains '-disableagent') {
    $agOpt = { param($n) $i = [array]::IndexOf($agLow, $n); if ($i -ge 0 -and $i + 1 -lt $agArgs.Count -and -not $agArgs[$i + 1].StartsWith('-')) { $agArgs[$i + 1] } else { '' } }
    try {
        Initialize-WolData; Initialize-Data
        if ($agLow -contains '-enableagent') { $agRes = Enable-ItbAgent -Group (& $agOpt '-group') -AllowFrom (& $agOpt '-allowfrom') -Workgroup:($agLow -contains '-workgroup') }
        else { $agRes = Disable-ItbAgent -DisableRemoting:($agLow -contains '-disableremoting') }
        exit $(if (@($agRes | Where-Object { -not $_.Ok }).Count -eq 0) { 0 } else { 1 })
    } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 2 }
}

Show-Header
Write-Host " Starting ITToolBox v$SCRIPT_VERSION..." -ForegroundColor Cyan
Write-Host " PowerShell $($PSVersionTable.PSVersion)" -ForegroundColor DarkGray
Write-Host ""
$script:StartupT0 = [datetime]::UtcNow
# Startup progress: one bar (Id 1) with the step being done, plus a " [n/6]" line per step.
function Show-StartupStep {
    param([int]$N, [string]$Text)
    if ($script:AI_TrActive) { $Text = AI-Tr $Text }
    Show-Progress -Activity "Starting ITToolBox v$SCRIPT_VERSION" -Status ("Step {0}/6: {1}" -f $N, $Text) -Percent ([int](($N - 1) * 100 / 6)) -Id 1
    Write-Host (" [{0}/6] {1}..." -f $N, $Text) -ForegroundColor DarkGray
}

# -- Settings and language first, so every startup message is translated -------
Show-StartupStep 1 "Loading settings and language"
try { AI-LoadState; AI-ApplyLanguage } catch { }

# -- Check / install Winget ----------------------------------------------------
Show-StartupStep 2 "Checking Winget"
if (Ensure-Winget) {
    Write-Host " Winget OK." -ForegroundColor Green
} else {
    Write-Host " [!] Winget not available - install/uninstall will not work." -ForegroundColor Yellow
}

# -- Load the database from the script's literals -------------------------------
Show-StartupStep 3 "Loading the database"
Initialize-WolData
Initialize-Data

$numApps  = $script:AppsConfig.Count
$numCats  = @(Get-Categories).Count
$numPacks = $script:AppLists.Count
$catWord2 = if ($numCats -eq 1) { "category" } else { "categories" }

Write-Host " $numApps app(s) loaded across $numCats $catWord2." -ForegroundColor Gray
Write-Host " $numPacks pack(s) loaded."                          -ForegroundColor Gray
Write-Host " $($script:Scripts.Count) script(s) loaded."                 -ForegroundColor Gray
Write-Host " Catalog source: $($script:SyncSettings.DefaultUrl)" -ForegroundColor DarkGray

# -- Warn if the script has no path (interactive console execution) -------------
if ([string]::IsNullOrEmpty($ScriptPath)) {
    Write-Host ""
    Write-Host " [!] Console mode: changes will NOT be saved to disk." -ForegroundColor Yellow
    Write-Host "     Run the script from a .ps1 file to enable auto-save." -ForegroundColor DarkGray
}

Write-Host ""

# -- Command line: -UI / -Port / -Lan / -NoBrowser / -UISelfTest (Module 15b) ----
$script:UI_Cli = UI-ParseCli $script:CliArgs
if ($script:UI_Cli.SelfTest) {
    try { AI-LoadState; AI-ApplyLanguage } catch { }
    $okUi = UI-SelfTest
    exit $(if ($okUi) { 0 } else { 1 })
}

# -- Optional sync of Apps / Scripts / Wake on LAN (ITToolBox Settings) ---------
Show-StartupStep 4 "Startup sync"
Invoke-StartupSync
Show-StartupStep 5 "Background services"
Invoke-ServicesStartup
Show-StartupStep 6 "Opening the start mode"
Complete-Progress -Id 1
Write-Host (" Ready in {0}." -f (Format-Elapsed ([datetime]::UtcNow - $script:StartupT0).TotalSeconds)) -ForegroundColor Green

# -- Start mode: web interface (-UI), AI or classic (Modules 14e / 15b) ---------
try {
    if ($script:UI_Cli.UI) {
        try { AI-LoadState; AI-ApplyLanguage } catch { }
        Invoke-WebUIFromCli
    } else {
        Invoke-AIStartupChoice
        if ($script:ItbAgentStart) { if ((Show-ItbAgentMode) -eq 'quit') { exit 0 } }
    }
    Show-MainMenu
} finally { Invoke-ServicesShutdown }
