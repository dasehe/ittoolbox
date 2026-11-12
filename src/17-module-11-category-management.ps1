# ============================================================================
# MODULE 11: CATEGORY MANAGEMENT
#
# Show-CategoryMenu   -> lists categories with app counts, lets you pick one
# Show-CategoryDetail -> submenu for one category: view apps, rename, delete
#
# Renaming propagates the change to every app AND every pack that references
# that category, and saves both blocks of the script in a single operation.
#
# Deleting offers three options if the category has apps:
#   [M] Move apps to another category   (no app is lost)
#   [E] Delete the apps too             (full purge)
#   [C] Cancel
# If the category is already empty it simply says so.
# ============================================================================

function Show-CategoryMenu {
    do {
        $cats = @(Get-Categories)

        Show-Header
        Show-PageTitle "MANAGE CATEGORIES"

        if ($cats.Count -eq 0) {
            Write-Host " No categories defined." -ForegroundColor Yellow
            Write-Host " Create one with [N] or add an app (its category is created with it)." -ForegroundColor DarkGray
        }

        # List categories with app counts
        for ($i = 0; $i -lt $cats.Count; $i++) {
            $cnt = @($script:AppsConfig | Where-Object { $_.Category -eq $cats[$i] }).Count
            $appsLabel = if ($cnt -eq 1) { "1 app" } else { "$cnt apps" }
            Write-Host "   $($i+1). $($cats[$i])  ($appsLabel)" -ForegroundColor White
        }

        Show-PageFooter "[No.] View and manage category`n[N] New category`n[V] Back"

        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }
        if ($inp -eq "N") {
            $nn = (Read-Host " New category name (ENTER = cancel)").Trim()
            if ($nn) {
                $err = Add-Category $nn
                if ($err) { Show-Message $err "Error" } else { Show-Message "Category '$(ConvertTo-SafeText $nn 60)' created (empty: add apps to it from Catalog)." "Success" }
                Wait-KeyPress
            }
            continue
        }

        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $cats.Count) {
                Show-CategoryDetail -Category $cats[$n - 1]
                # On return, the list refreshes (the category may have been renamed or deleted)
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
function Show-CategoryDetail {
    param([string]$Category)

    do {
        # Re-read this category's apps every iteration (it can change)
        [array]$appsInCat = @($script:AppsConfig |
            Where-Object { $_.Category -eq $Category } | Sort-Object Name)

        Show-Header
        Show-PageTitle "CATEGORY: $Category  ($($appsInCat.Count) app$(if($appsInCat.Count -ne 1){'s'}))"

        if ($appsInCat.Count -gt 0) {
            foreach ($a in $appsInCat) {
                Write-Host "   - $($a.Name)  [$($a.Type)]" -ForegroundColor White
            }
        } else {
            Write-Host "   (empty)" -ForegroundColor DarkGray
        }

        Show-PageFooter "[R] Rename category`n[D] Delete category`n[V] Back"

        switch ((Read-Host).Trim().ToUpper()) {

            # -- RENAME ---------------------------------------------------------
            "R" {
                Show-Header
                Show-PageTitle "RENAME: $Category"

                $nn = (Read-Host " New name (ENTER = cancel)").Trim()
                if ([string]::IsNullOrWhiteSpace($nn)) {
                    Show-Message "Operation cancelled." "Warning"; continue
                }
                if ($nn -eq $Category) {
                    Show-Message "The name is identical, no changes made." "Info"
                    Start-Sleep -Seconds 1; continue
                }
                # Avoid collision with an already-existing category
                if (@(Get-Categories | Where-Object { $_ -eq $nn }).Count -gt 0) {
                    Show-Message "A category named '$nn' already exists." "Error"
                    Wait-KeyPress; continue
                }

                # Propagate to every app in memory
                foreach ($app in $script:AppsConfig) {
                    if ($app.Category -eq $Category) { $app.Category = $nn }
                }

                # Propagate to every pack in memory
                foreach ($list in $script:AppLists) {
                    foreach ($a in $list.Apps) {
                        if ($a.Category -eq $Category) { $a.Category = $nn }
                    }
                }

                Rename-ExtraCategory $Category $nn
                # Save both blocks in the script
                $okApps  = Save-AppsToScript
                $okLists = Save-ListsToScript
                if ($okApps -and $okLists) {
                    Show-Message "Category renamed from '$Category' to '$nn' (apps and packs updated)." "Success"
                } elseif ($okApps) {
                    Show-Message "Apps updated, but there was an error saving packs." "Warning"
                } else {
                    Show-Message "Error saving changes." "Error"
                }

                Wait-KeyPress
                return   # Return to Show-CategoryMenu so it refreshes the list
            }

            # -- DELETE -----------------------------------------------------------
            "D" {
                # Case 1: empty category -> nothing to do in the DB
                if ($appsInCat.Count -eq 0) {
                    Remove-ExtraCategory $Category
                    Show-Message "Empty category '$Category' deleted." "Success"
                    Wait-KeyPress; return
                }

                # Case 2: has apps -> ask what to do with them
                Show-Header
                Show-PageTitle "DELETE CATEGORY: $Category"
                Write-Host " This category contains $($appsInCat.Count) app(s):" -ForegroundColor Yellow
                foreach ($a in $appsInCat) {
                    Write-Host "   - $($a.Name)" -ForegroundColor White
                }
                Write-Host ""

                Show-PageFooter "[M] Move apps to another category`n[E] Delete the apps too`n[C] Cancel"

                switch ((Read-Host).Trim().ToUpper()) {

                    "M" {
                        # Select target category (excluding the current one)
                        Show-Header
                        Show-PageTitle "MOVE APPS FROM '$Category'"
                        $targetCat = Read-CategoryChoice -ExcludeCategory $Category

                        if (-not $targetCat) {
                            Show-Message "No target category, operation cancelled." "Warning"
                            continue
                        }

                        foreach ($app in $script:AppsConfig) {
                            if ($app.Category -eq $Category) { $app.Category = $targetCat }
                        }

                        if (Save-AppsToScript) {
                            Show-Message "$($appsInCat.Count) app(s) moved to '$targetCat'. Category '$Category' deleted." "Success"
                        }
                        Wait-KeyPress; return
                    }

                    "E" {
                        $confirm = (Read-Host " Delete '$Category' AND its $($appsInCat.Count) app(s)? Type YES").Trim().ToUpper()
                        if ($confirm -eq "YES") {
                            $idsToRemove = @($appsInCat | ForEach-Object { $_.ID })
                            $script:AppsConfig = @($script:AppsConfig |
                                Where-Object { $idsToRemove -notcontains $_.ID })

                            if (Save-AppsToScript) {
                                Show-Message "Category '$Category' and $($appsInCat.Count) app(s) deleted." "Success"
                            }
                            Wait-KeyPress; return
                        }
                    }

                    default { continue }    # "C" or any other key -> back to detail
                }
            }

            "V" { return }
        }
    } while ($true)
}


