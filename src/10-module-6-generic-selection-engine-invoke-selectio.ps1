# ============================================================================
# MODULE 6: GENERIC SELECTION ENGINE - Invoke-SelectionMenu
#
# CORE OF THE ENTIRE UX. Consistent pattern across every selection screen:
#   - Numbered list with checkboxes [ ] / [X]
#   - Numbers       -> toggle item on/off
#   - [T]           -> toggle all
#   - [Letter]      -> run an action on the selected items
#   - [V]           -> go back (returns $null)
#
# PARAMETERS:
#   Title      : Screen title
#   Items      : Array of PSCustomObject with properties:
#                  .Label    -> text shown in the list
#                  .Value    -> object returned when selected (the app, the pack, etc.)
#                  .Tag      -> visual group (used with -GroupByTag)
#                  .Disabled -> if $true, shown grayed out and not selectable
#                  .Note     -> extra text shown in brackets next to the name
#   Actions    : Array of hashtables @{Key="I"; Text="Install"}
#   GroupByTag : If set, groups items visually by .Tag (sorted A-Z)
#   FooterHint : Optional extra line at the bottom (e.g. a warning)
#   Single     : If set, only allows selecting 1 item at a time
#
# RETURNS:
#   @{ Action = "KEY"; Items = @(selected values) }
#   $null if the user pressed [V]
# ============================================================================

# Ends a selection-list line: prints the item's description (.Desc, optional) in dark grey
# after the label, cut to the console width so every item stays on one line.
function Write-SelectionDesc {
    param([object]$Item, [int]$Used)
    $d = ""
    if ($Item.PSObject.Properties['Desc']) { $d = "$($Item.Desc)".Trim() }
    if (-not $d) { Write-Host ""; return }
    $w = 120
    try { $w = [Console]::WindowWidth } catch { }
    if ($w -lt 40) { $w = 120 }
    $room = $w - $Used - 5
    if ($room -lt 12) { Write-Host ""; return }
    if ($d.Length -gt $room) { $d = $d.Substring(0, $room - 3).TrimEnd() + "..." }
    Write-Host ("  - " + $d) -ForegroundColor DarkGray
}

function Invoke-SelectionMenu {
    param(
        [string]      $Title,
        [object[]]    $Items,
        [hashtable[]] $Actions,
        [switch]      $GroupByTag,
        [string]      $FooterHint = "",
        [switch]      $Single
    )

    # --- Build display order (reorder by Tag if GroupByTag) ---
    [object[]]$disp = if ($GroupByTag) {
        [string[]]$tags = @($Items | ForEach-Object { $_.Tag } | Sort-Object -Unique)
        $ordered = @()
        foreach ($t in $tags) {
            $ordered += @($Items | Where-Object { $_.Tag -eq $t })
        }
        $ordered
    } else {
        @($Items)
    }

    # Selection table: 1-based index -> bool
    [hashtable]$sel = @{}

    do {
        # -- Header --------------------------------------------------------------
        Show-Header
        Show-PageTitle $Title

        # Selected counter (only if any are selected)
        [int]$sc = @($sel.Keys | Where-Object { $sel[$_] -eq $true }).Count
        if ($sc -gt 0) {
            Write-Host " Selected: $sc" -ForegroundColor Green
            Write-Host ""
        }

        # -- Render the list -------------------------------------------------------
        if ($GroupByTag) {
            [string[]]$tags = @($disp | ForEach-Object { $_.Tag } | Sort-Object -Unique)
            [int]$di = 0
            foreach ($tag in $tags) {
                Write-Host " --- $tag ---" -ForegroundColor Cyan
                foreach ($item in @($disp | Where-Object { $_.Tag -eq $tag })) {
                    $di++
                    if ($item.Disabled) {
                        $note = if ($item.Note) { "  [$($item.Note)]" } else { "" }
                        Write-Host "  [---] $($item.Label)$note" -ForegroundColor DarkGray -NoNewline
                        Write-SelectionDesc $item ("  [---] $($item.Label)$note").Length
                    } else {
                        $on   = ($sel[$di] -eq $true)
                        $mark = if ($on) { "[X]" } else { "[ ]" }
                        $col  = if ($on) { "Green" } else { "White" }
                        $note = if ($item.Note) { "  [$($item.Note)]" } else { "" }
                        Write-Host "  $mark $di. $($item.Label)$note" -ForegroundColor $col -NoNewline
                        Write-SelectionDesc $item ("  $mark $di. $($item.Label)$note").Length
                    }
                }
                Write-Host ""
            }
        } else {
            for ($i = 0; $i -lt $disp.Count; $i++) {
                $item = $disp[$i]
                $di   = $i + 1
                if ($item.Disabled) {
                    $note = if ($item.Note) { "  [$($item.Note)]" } else { "" }
                    Write-Host "  [---] $($item.Label)$note" -ForegroundColor DarkGray -NoNewline
                    Write-SelectionDesc $item ("  [---] $($item.Label)$note").Length
                } else {
                    $on   = ($sel[$di] -eq $true)
                    $mark = if ($on) { "[X]" } else { "[ ]" }
                    $col  = if ($on) { "Green" } else { "White" }
                    $note = if ($item.Note) { "  [$($item.Note)]" } else { "" }
                    Write-Host "  $mark $di. $($item.Label)$note" -ForegroundColor $col -NoNewline
                    Write-SelectionDesc $item ("  $mark $di. $($item.Label)$note").Length
                }
            }
        }

        # -- Dynamic footer ----------------------------------------------------------
        $footerLines = @()
        if ($Single) {
            $footerLines += "[No.] Select"
        } else {
            $footerLines += "[No.] Toggle item   [T] Toggle all"
        }
        foreach ($a in $Actions) {
            $footerLines += "[$($a.Key)] $($a.Text)"
        }
        $footerLines += "[V] Back"
        if ($FooterHint) { $footerLines += $FooterHint }
        Show-PageFooter ($footerLines -join "`n")

        # -- Read input --------------------------------------------------------------
        $inp = (Read-Host).Trim().ToUpper()

        # Go back
        if ($inp -eq "V") { return $null }

        # Toggle all (multi-select mode only)
        if ($inp -eq "T" -and -not $Single) {
            $allIdx = @(for ($i = 0; $i -lt $disp.Count; $i++) {
                if (-not $disp[$i].Disabled) { $i + 1 }
            })
            $curSel = @($allIdx | Where-Object { $sel[$_] -eq $true })
            if ($curSel.Count -eq $allIdx.Count) {
                # All selected -> deselect all
                foreach ($i in $allIdx) { $sel[$i] = $false }
            } else {
                # Select all enabled items
                foreach ($i in $allIdx) { $sel[$i] = $true }
            }
            continue
        }

        # Action key -> collect selected items and return the result
        $act = @($Actions | Where-Object { $_.Key -eq $inp }) | Select-Object -First 1
        if ($act) {
            $out = @()
            for ($i = 0; $i -lt $disp.Count; $i++) {
                if ($sel[$i + 1] -eq $true) { $out += $disp[$i].Value }
            }
            return @{ Action = $inp; Items = $out }
        }

        # Number -> toggle / single selection
        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $disp.Count -and -not $disp[$n - 1].Disabled) {
                if ($Single) {
                    # Single mode: clear everything and mark only this one
                    $sel = @{}
                    $sel[$n] = $true
                } else {
                    # Multi mode: toggle
                    $sel[$n] = -not ($sel[$n] -eq $true)
                }
            }
        }

    } while ($true)
}

