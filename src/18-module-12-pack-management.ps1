# ============================================================================
# MODULE 12: PACK MANAGEMENT
#
# Show-PackManagementMenu -> list packs, create, open, import, export
# Show-PackDetail         -> edit one pack: add/remove apps, rename, delete, export
# Import-PacksFromJson    -> import ONE OR SEVERAL packs from a single JSON file,
#                            with per-pack collision handling (overwrite/rename/skip)
# Export-PacksMenu        -> multi-select packs and export ONE OR SEVERAL at once
#
# JSON FORMAT SUPPORTED (both directions, for backward compatibility):
#   Single pack : @{ List  = <pack> }
#   Multi pack  : @{ Lists = @(<pack>, <pack>, ...) }
# ============================================================================

function Show-PackManagementMenu {
    do {
        Show-Header
        Show-PageTitle "MANAGE PACKS"

        if ($script:AppLists.Count -eq 0) {
            Write-Host " No packs defined yet." -ForegroundColor Yellow
            Write-Host ""
        } else {
            for ($i = 0; $i -lt $script:AppLists.Count; $i++) {
                $cnt = $script:AppLists[$i].Apps.Count
                $appsLabel = if ($cnt -eq 1) { "1 app" } else { "$cnt apps" }
                Write-Host "   $($i+1). $($script:AppLists[$i].Name)  ($appsLabel)" -ForegroundColor White
            }
        }

        Show-PageFooter "[No.] Edit pack`n[C] Create new pack`n[V] Back (import / export: Catalog and data > Export / Import)"
        $inp = (Read-Host).Trim().ToUpper()

        switch ($inp) {
            "V" { return }

            "C" {
                Show-Header
                Show-PageTitle "CREATE NEW PACK"
                $name = (Read-Host " Pack name (ENTER = cancel)").Trim()
                if ([string]::IsNullOrWhiteSpace($name)) { continue }

                # Avoid a duplicate name
                if (@($script:AppLists | Where-Object { $_.Name -eq $name }).Count -gt 0) {
                    Show-Message "A pack named '$name' already exists." "Error"
                    Wait-KeyPress; continue
                }

                $script:AppLists += @{ Name = $name; Apps = @() }
                if (Save-ListsToScript) {
                    Show-Message "Pack '$name' created." "Success"
                }
                # Jump straight into editing the newly created pack
                Show-PackDetail -PackName $name
            }


            default {
                if ($inp -match '^\d+$') {
                    $n = [int]$inp
                    if ($n -ge 1 -and $n -le $script:AppLists.Count) {
                        Show-PackDetail -PackName $script:AppLists[$n - 1].Name
                    }
                }
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
function Show-PackDetail {
    param([string]$PackName)

    do {
        # Locate the pack in memory on every iteration (it may have been renamed)
        $packIdx = -1
        for ($i = 0; $i -lt $script:AppLists.Count; $i++) {
            if ($script:AppLists[$i].Name -eq $PackName) { $packIdx = $i; break }
        }
        if ($packIdx -lt 0) {
            Show-Message "Pack '$PackName' not found." "Error"
            Wait-KeyPress; return
        }
        $pack = $script:AppLists[$packIdx]   # reference to the hashtable

        Show-Header
        Show-PageTitle "PACK: $($pack.Name)  ($($pack.Apps.Count) app$(if($pack.Apps.Count -ne 1){'s'}))"

        if ($pack.Apps.Count -gt 0) {
            $cats = @($pack.Apps |
                ForEach-Object { $_.Category } | Sort-Object -Unique)
            foreach ($cat in $cats) {
                Write-Host " --- $cat ---" -ForegroundColor Cyan
                foreach ($a in @($pack.Apps | Where-Object { $_.Category -eq $cat })) {
                    Write-Host "   - $($a.Name)" -ForegroundColor White
                }
                Write-Host ""
            }
        } else {
            Write-Host " (empty pack)" -ForegroundColor DarkGray
            Write-Host ""
        }

        Show-PageFooter "[A] Add apps`n[Q] Remove apps`n[R] Rename pack`n[B] Delete pack`n[X] Export this pack`n[V] Back"

        switch ((Read-Host).Trim().ToUpper()) {

            # -- ADD APPS ---------------------------------------------------------
            "A" {
                if ($script:AppsConfig.Count -eq 0) {
                    Show-Message "The database is empty. Add apps from Management." "Warning"
                    Wait-KeyPress; continue
                }

                # Disable apps already in this pack
                $existingIDs = @($pack.Apps | ForEach-Object { $_.ID })
                $items = Get-AppItems -ExcludeIDs $existingIDs

                # If every app is already in the pack
                $available = @($items | Where-Object { -not $_.Disabled })
                if ($available.Count -eq 0) {
                    Show-Message "All apps in the database are already in this pack." "Info"
                    Wait-KeyPress; continue
                }

                $res = Invoke-SelectionMenu `
                    -Title   "ADD APPS TO: $($pack.Name)" `
                    -Items   $items `
                    -Actions @(@{ Key="G"; Text="Save selection to pack" }) `
                    -GroupByTag

                if ($res -and $res.Action -eq "G" -and $res.Items.Count -gt 0) {
                    foreach ($a in $res.Items) {
                        # Deep copy: editing the original app later must not mutate this pack's copy
                        $pack.Apps += (Copy-App $a)
                    }
                    if (Save-ListsToScript) {
                        Show-Message "$($res.Items.Count) app(s) added to pack '$($pack.Name)'." "Success"
                    }
                    Start-Sleep -Seconds 1
                }
            }

            # -- REMOVE APPS --------------------------------------------------------
            "Q" {
                if ($pack.Apps.Count -eq 0) {
                    Show-Message "The pack is empty, nothing to remove." "Warning"
                    Wait-KeyPress; continue
                }

                # Build items from the pack's own apps
                $packItems = @()
                foreach ($a in $pack.Apps) {
                    $packItems += [PSCustomObject]@{
                        Label    = $a.Name
                        Value    = $a
                        Tag      = if ($a.Category) { $a.Category } else { "General" }
                        Disabled = $false
                        Note     = $null
                    }
                }

                $res = Invoke-SelectionMenu `
                    -Title   "REMOVE APPS FROM: $($pack.Name)" `
                    -Items   $packItems `
                    -Actions @(@{ Key="Q"; Text="Remove selected from pack" }) `
                    -GroupByTag

                if ($res -and $res.Action -eq "Q" -and $res.Items.Count -gt 0) {
                    $confirm = (Read-Host " Remove $($res.Items.Count) app(s) from the pack? (YES)").Trim().ToUpper()
                    if ($confirm -eq "YES") {
                        $idsToRemove = @($res.Items | ForEach-Object { $_.ID })
                        $pack.Apps = @($pack.Apps |
                            Where-Object { $idsToRemove -notcontains $_.ID })
                        if (Save-ListsToScript) {
                            Show-Message "$($res.Items.Count) app(s) removed from the pack." "Success"
                        }
                        Start-Sleep -Seconds 1
                    }
                }
            }

            # -- RENAME PACK --------------------------------------------------------
            "R" {
                Show-Header
                Show-PageTitle "RENAME PACK"
                $nn = (Read-Host " New name [$($pack.Name)] (ENTER = cancel)").Trim()
                if ([string]::IsNullOrWhiteSpace($nn)) { continue }
                if ($nn -eq $pack.Name) { continue }

                if (@($script:AppLists | Where-Object { $_.Name -eq $nn }).Count -gt 0) {
                    Show-Message "A pack with that name already exists." "Error"
                    Wait-KeyPress; continue
                }

                $pack.Name = $nn
                $PackName  = $nn       # Update the local variable for the next iteration
                if (Save-ListsToScript) {
                    Show-Message "Pack renamed to '$nn'." "Success"
                }
                Start-Sleep -Seconds 1
            }

            # -- DELETE PACK --------------------------------------------------------
            "B" {
                $confirm = (Read-Host " Delete pack '$($pack.Name)'? (YES)").Trim().ToUpper()
                if ($confirm -eq "YES") {
                    $script:AppLists = @($script:AppLists |
                        Where-Object { $_.Name -ne $pack.Name })
                    if (Save-ListsToScript) {
                        Show-Message "Pack '$($pack.Name)' deleted." "Success"
                    }
                    Wait-KeyPress; return
                }
            }

            # -- EXPORT THIS PACK (single) -------------------------------------------
            "X" {
                $path = Show-SaveFileDialog `
                    -Title   "Export Pack: $($pack.Name)" `
                    -Default "$($pack.Name).json"
                if ($path) {
                    try {
                        Write-JsonFile -Path $path -Data ([ordered]@{
                            Format        = "ITToolBoxDB"
                            SchemaVersion = 1
                            ExportVersion = $SCRIPT_VERSION
                            List          = (ConvertTo-ExportPack $pack)
                        })
                        Show-Message "Pack exported to: $path" "Success"
                    }
                    catch {
                        Show-Message "Error exporting: $($_.Exception.Message)" "Error"
                    }
                    Wait-KeyPress
                }
            }

            "V" { return }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# EXPORT ONE OR SEVERAL PACKS AT ONCE
# Multi-select screen -> single JSON file with @{ Lists = @(pack, pack, ...) }
# -----------------------------------------------------------------------------
function Export-PacksMenu {
    if ($script:AppLists.Count -eq 0) {
        Show-Message "There are no packs to export." "Warning"
        Wait-KeyPress; return
    }

    $items = @()
    foreach ($p in $script:AppLists) {
        $items += [PSCustomObject]@{
            Label    = $p.Name
            Value    = $p
            Tag      = "Packs"
            Disabled = $false
            Note     = "$($p.Apps.Count) app$(if($p.Apps.Count -ne 1){'s'})"
        }
    }

    $res = Invoke-SelectionMenu `
        -Title   "EXPORT PACKS - select one or more" `
        -Items   $items `
        -Actions @(@{ Key="X"; Text="Export selected pack(s)" })

    if (-not $res -or $res.Action -ne "X" -or $res.Items.Count -eq 0) { return }

    $defaultName = if ($res.Items.Count -eq 1) {
        "$($res.Items[0].Name).json"
    } else {
        "ITToolBox_Packs_Export.json"
    }

    $path = Show-SaveFileDialog `
        -Title   "Export $($res.Items.Count) pack(s)" `
        -Default $defaultName

    if ($path) {
        try {
            $export = [ordered]@{
                Format        = "ITToolBoxDB"
                SchemaVersion = 1
                ExportVersion = $SCRIPT_VERSION
                ExportDate    = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
                Lists         = @(@($res.Items) | ForEach-Object { ConvertTo-ExportPack $_ })
            }
            Write-JsonFile -Path $path -Data $export
            Show-Message "$($res.Items.Count) pack(s) exported to: $path" "Success"
        }
        catch {
            Show-Message "Error exporting: $($_.Exception.Message)" "Error"
        }
        Wait-KeyPress
    }
}

# -----------------------------------------------------------------------------
# IMPORT ONE OR SEVERAL PACKS FROM A SINGLE JSON FILE
# Accepts both @{List=<pack>} (legacy single-pack export) and
# @{Lists=@(<pack>,...)} (multi-pack export). Handles name collisions
# individually for each incoming pack: Overwrite / Save as new name / Skip.
# -----------------------------------------------------------------------------
function Import-PacksFromJson {
    $path = Show-OpenFileDialog -Title "Import Pack(s) JSON"
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }

    try {
        $j = Read-JsonFile -Path $path
    }
    catch {
        Show-Message "Error reading JSON: $($_.Exception.Message)" "Error"
        Wait-KeyPress; return
    }

    # Same parser/validator the remote sync uses (accepts Lists[], a single List, or a full catalog)
    $parsed = ConvertFrom-CatalogObject -Json $j
    if (-not $parsed.Ok -or -not $parsed.HasLists) {
        $why = if (-not $parsed.Ok) { $parsed.Error } else { "no 'List' or 'Lists' object found." }
        Show-Message "Invalid JSON: $why" "Error"
        Wait-KeyPress; return
    }
    $candidates = @($parsed.Lists)

    if ($candidates.Count -eq 0) {
        Show-Message "The file contains no valid packs." "Warning"
        Wait-KeyPress; return
    }

    # -- Preview --------------------------------------------------------------
    Show-Header
    Show-PageTitle "IMPORT PREVIEW - $($candidates.Count) pack(s) found"
    foreach ($c in $candidates) {
        $ca = @($c.Apps).Count
        $tags = @($c.Apps | ForEach-Object { Get-AppRiskTag $_ } | Where-Object { $_ }) -join " "
        Write-Host "   - $($c.Name)  ($ca app$(if($ca -ne 1){'s'}))$(if($tags){'  [' + $tags + ']'})" -ForegroundColor White
    }
    if (@($parsed.Invalid).Count -gt 0) {
        Write-Host ""
        Show-Message "$(@($parsed.Invalid).Count) invalid entr$(if(@($parsed.Invalid).Count -eq 1){'y'}else{'ies'}) rejected:" "Warning"
        Write-PlanLines -Lines @($parsed.Invalid | ForEach-Object { "x $_" }) -Max 6 -Color Yellow
    }
    Write-Host ""
    Show-Separator
    $confirm = (Read-Host " Import these pack(s)? (YES)").Trim().ToUpper()
    if ($confirm -ne "YES") {
        Show-Message "Import cancelled." "Warning"
        Wait-KeyPress; return
    }

    # Remote scripts inside the packs must be vetted, exactly as in a catalog sync
    $vet = Confirm-ActionScripts -Act @{
        AddApps = @(); UpdateApps = @(); DeleteApps = @(); AddPacks = $candidates
        ReplacePacks = @(); DeletePacks = @()
    }
    $candidates = @($vet.Actions.AddPacks)
    if ($vet.Skipped -gt 0) {
        Show-Message "$($vet.Skipped) app(s) skipped because their script was not trusted." "Warning"
    }

    # -- Process each pack - per-pack collision handling ------------------------
    $imported = 0; $overwritten = 0; $skipped = 0; $renamed = 0

    foreach ($c in $candidates) {
        $cn   = $c.Name
        $apps = @($c.Apps)

        $exists = @($script:AppLists | Where-Object { $_.Name -eq $cn }) | Select-Object -First 1

        if (-not $exists) {
            $script:AppLists += @{ Name = $cn; Apps = $apps }
            $imported++
            continue
        }

        # Collision -> ask per pack
        Show-Header
        Show-PageTitle "COLLISION: '$cn'"
        Write-Host " A pack named '$cn' already exists." -ForegroundColor Yellow
        Show-PageFooter "[O] Overwrite`n[N] Save under a new name`n[S] Skip this pack"

        switch ((Read-Host).Trim().ToUpper()) {
            "O" {
                $script:AppLists = @($script:AppLists | Where-Object { $_.Name -ne $cn })
                $script:AppLists += @{ Name = $cn; Apps = $apps }
                $overwritten++
            }
            "N" {
                $nn = ConvertTo-SafeText (Read-Host " New name for '$cn'") 100
                if ([string]::IsNullOrWhiteSpace($nn) -or
                    (@($script:AppLists | Where-Object { $_.Name -eq $nn }).Count -gt 0)) {
                    Show-Message "Invalid or duplicate name - skipping '$cn'." "Warning"
                    $skipped++
                } else {
                    $script:AppLists += @{ Name = $nn; Apps = $apps }
                    $renamed++
                }
            }
            default { $skipped++ }
        }
    }

    if (Save-ListsToScript) {
        Show-Message "Import finished - Added: $imported  |  Overwritten: $overwritten  |  Renamed: $renamed  |  Skipped: $skipped" "Success"
    }
    Wait-KeyPress
}


