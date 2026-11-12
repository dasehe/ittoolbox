# ============================================================================
# MODULE 5: VISUAL ENGINE
# Presentation functions reused by every menu.
# Consistent pattern: Show-Header -> Show-PageTitle -> [content] -> Show-PageFooter -> Read-Host
# ============================================================================

function Show-Header {
    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "              ITToolBox v$SCRIPT_VERSION | WINDOWS" -ForegroundColor Yellow
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Show-Separator {
    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
}

function Show-PageTitle {
    param([string]$Title)
    Write-Host " $Title" -ForegroundColor Yellow
    Show-Separator
}

# Show-PageFooter: prints the available options and leaves the cursor ready for Read-Host.
# $Options: string with lines separated by `n, each describing one key.
function Show-PageFooter {
    param([string]$Options = "")
    Write-Host ""
    Show-Separator
    if ($Options) {
        foreach ($line in ($Options -split "`n")) {
            Write-Host " $($line.Trim())" -ForegroundColor Gray
        }
        Show-Separator
    }
    Write-Host " Option: " -NoNewline -ForegroundColor Yellow
}

# Show-Message: message with an icon and color based on type.
# Valid types: Success | Error | Warning | Info
function Show-Message {
    param([string]$Message, [string]$Type = "Info")
    $colors   = @{ Success="Green"; Error="Red"; Warning="Yellow"; Info="Cyan" }
    $prefixes = @{ Success="[OK] "; Error="[X]  "; Warning="[!]  "; Info=">>   " }
    $c = if ($colors[$Type])   { $colors[$Type]   } else { "White"  }
    $p = if ($prefixes[$Type]) { $prefixes[$Type] } else { ">>   "  }
    Write-Host "$p$Message" -ForegroundColor $c
}

# ---------------------------------------------------------------------------
# PROGRESS AND BUSY INDICATORS (v4.14.13)
# Show-Progress / Complete-Progress -> progress bar (Write-Progress). In the console it is the
#     PowerShell bar; inside a Web UI task the Write-Progress proxy turns it into the bar of
#     the task panel (Module 15b), also from worker processes.
# Show-BusyTick / Clear-BusyLine -> "[|] Waiting for ... 12s" spinner on one console line while
#     something with no percentage runs (AI answer, winget query, nmap...). In a Web UI task it
#     becomes an indeterminate bar. Nothing is drawn when the output is redirected.
# Invoke-Busy      -> runs a script block (native commands only: winget...) in a background
#                     runspace and animates the spinner until it ends.
# Invoke-AppBatch  -> install / uninstall a list of apps with "[i/N]" and an overall bar.
# Format-Elapsed   -> "8s", "2m 05s"
# ---------------------------------------------------------------------------
$script:ITB_SpinI     = 0
$script:ITB_BusyShown = $false
$script:ITB_BusyLen   = 0

function Format-Elapsed {
    param([double]$Seconds)
    $s = [int][Math]::Floor($Seconds)
    if ($s -lt 60) { return "${s}s" }
    return ("{0}m {1:00}s" -f [int][Math]::Floor($s / 60), ($s % 60))
}

function Test-ItbConsole {
    if ($global:ITB_ProgressHook) { return $false }
    try { return (-not [Console]::IsOutputRedirected) } catch { return $false }
}

$script:ITB_ProgT = @{}
function Show-Progress {
    param([string]$Activity, [string]$Status = '', [int]$Percent = -1, [int]$Id = 1)
    # Console: at most ~5 redraws per second per bar (the Web UI proxy throttles on its own)
    if (-not $global:ITB_ProgressHook) {
        $now = [datetime]::UtcNow; $k = [string]$Id
        $lp = $script:ITB_ProgT[$k]
        if ($lp -and ($now - $lp.T).TotalMilliseconds -lt 200 -and [Math]::Abs($Percent - $lp.P) -lt 5) { return }
        $script:ITB_ProgT[$k] = @{ T = $now; P = $Percent }
    }
    if ($script:AI_TrActive) { $Activity = AI-Tr $Activity; if ($Status) { $Status = AI-Tr $Status } }
    $a = @{ Activity = $(if ($Activity) { $Activity } else { ' ' }); Id = $Id }
    if ($Status) { $a.Status = $Status }
    if ($Percent -ge 0) { $a.PercentComplete = [Math]::Max(0, [Math]::Min(100, $Percent)) }
    try { Write-Progress @a } catch { }
}

function Complete-Progress {
    param([int]$Id = 1)
    [void]$script:ITB_ProgT.Remove([string]$Id)
    try { Write-Progress -Activity ' ' -Id $Id -Completed } catch { }
}

function Show-BusyTick {
    param([string]$Label, [datetime]$Since, [int]$Id = 9)
    $sec = ([datetime]::UtcNow - $Since).TotalSeconds
    if ($global:ITB_ProgressHook) { Show-Progress -Activity $Label -Status (Format-Elapsed $sec) -Id $Id; return }
    if (-not (Test-ItbConsole)) { return }
    if ($sec -lt 0.8) { return }    # quick answers: no flicker
    $lbl = if ($script:AI_TrActive) { AI-Tr $Label } else { $Label }
    $fr = '|/-\'[$script:ITB_SpinI % 4]; $script:ITB_SpinI++
    $txt = " [$fr] $lbl  $(Format-Elapsed $sec)"
    $w = 120; try { $w = [Console]::WindowWidth - 1 } catch { }
    if ($w -lt 20) { $w = 79 }
    if ($txt.Length -gt $w) { $txt = $txt.Substring(0, $w) }
    $pad = [Math]::Max(0, $script:ITB_BusyLen - $txt.Length)
    try {
        $fc = [Console]::ForegroundColor; [Console]::ForegroundColor = 'DarkCyan'
        [Console]::Write("`r" + $txt + (' ' * $pad))
        [Console]::ForegroundColor = $fc
    } catch { }
    $script:ITB_BusyLen = $txt.Length; $script:ITB_BusyShown = $true
}

function Clear-BusyLine {
    param([int]$Id = 9)
    if ($global:ITB_ProgressHook) { Complete-Progress -Id $Id; return }
    if (-not $script:ITB_BusyShown) { return }
    try { [Console]::Write("`r" + (' ' * $script:ITB_BusyLen) + "`r") } catch { }
    $script:ITB_BusyShown = $false; $script:ITB_BusyLen = 0
}

function Invoke-Busy {
    param([string]$Label, [scriptblock]$Script, [object[]]$ArgumentList = @())
    if (-not $global:ITB_ProgressHook -and -not (Test-ItbConsole)) { return (& $Script @ArgumentList) }
    $ps = [powershell]::Create()
    [void]$ps.AddScript($Script.ToString())
    foreach ($x in @($ArgumentList)) { [void]$ps.AddArgument($x) }
    $t0 = [datetime]::UtcNow
    $h = $ps.BeginInvoke()
    try {
        while (-not $h.AsyncWaitHandle.WaitOne(150)) {
            Show-BusyTick $Label $t0
            if ($global:ITB_ProgressHook -and (Get-Command UI-CheckCancel -ErrorAction SilentlyContinue)) {
                try { UI-CheckCancel } catch { try { $ps.Stop() } catch { }; throw }
            }
        }
        return @($ps.EndInvoke($h))
    } finally {
        Clear-BusyLine
        try { $ps.Dispose() } catch { }
    }
}

function Invoke-AppBatch {
    param([ValidateSet('Install', 'Uninstall')][string]$Verb, [object[]]$Apps, [scriptblock]$Before = $null)
    $list = @($Apps | Where-Object { $_ }); $n = $list.Count; $i = 0; $t0 = [datetime]::UtcNow
    $act = if ($Verb -eq 'Uninstall') { 'Uninstalling applications' } else { 'Installing applications' }
    try {
        foreach ($app in $list) {
            if ($Before) { & $Before }
            $i++
            Show-Progress -Activity $act -Status ("{0}/{1}: {2}" -f $i, $n, $app.Name) -Percent ([int](($i - 1) * 100 / [Math]::Max(1, $n))) -Id 2
            if ($n -gt 1) { Write-Host ""; Write-Host (" [{0}/{1}] {2}" -f $i, $n, $app.Name) -ForegroundColor DarkCyan -NoNewline; Write-Host "" }
            if ($Verb -eq 'Uninstall') { Uninstall-App -App $app } else { Install-App -App $app }
        }
    } finally { Complete-Progress -Id 2 }
    if ($n -gt 1) {
        Write-Host ""
        Write-Host (" Finished: {0} app(s) in {1}." -f $n, (Format-Elapsed ([datetime]::UtcNow - $t0).TotalSeconds)) -ForegroundColor Cyan
    }
}

# Wait-KeyPress: pauses until the user presses any key.
# Falls back to Read-Host for PS7 environments without RawUI (e.g. VS Code terminal).
function Wait-KeyPress {
    if ($script:UI_JobActive -or $script:UI_QuickOp) { return }   # Web UI: the browser is the console
    Write-Host ""
    Write-Host " Press any key to continue..." -ForegroundColor DarkGray
    try   { $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown") }
    catch { $null = Read-Host }
}

# Read-CategoryChoice: shared helper to let the user pick or create a category.
# Returns the chosen category name, or $null if cancelled.
# Requires Get-Categories (Module 7) to be loaded before calling it.
function Read-CategoryChoice {
    param([string]$ExcludeCategory = "", [string[]]$Pool)
    $src  = if ($PSBoundParameters.ContainsKey('Pool')) { @($Pool) } else { @(Get-Categories) }
    $cats = @($src | Where-Object { $_ -ne $ExcludeCategory })
    Write-Host ""
    if ($cats.Count -gt 0) {
        Write-Host " Available categories:" -ForegroundColor Cyan
        for ($i = 0; $i -lt $cats.Count; $i++) {
            Write-Host "   $($i+1). $($cats[$i])" -ForegroundColor White
        }
    } else {
        Write-Host " (No categories yet - type N to create the first one)" -ForegroundColor DarkGray
    }
    Write-Host "   N. New category" -ForegroundColor Yellow
    $ci = (Read-Host " Category (No. or N)").Trim()

    if ($ci -match '^\d+$' -and [int]$ci -ge 1 -and [int]$ci -le $cats.Count) {
        return $cats[[int]$ci - 1]
    }
    if ($ci.ToUpper() -eq "N") {
        $nc = (Read-Host " Name of the new category").Trim()
        if (-not [string]::IsNullOrWhiteSpace($nc)) { return $nc }
    }
    return $null
}

