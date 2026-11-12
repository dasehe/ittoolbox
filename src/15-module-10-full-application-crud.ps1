# ============================================================================
# MODULE 10: FULL APPLICATION CRUD
#
# Show-ViewAppDetails  -> view every field of an app (incl. Description)
# Read-AppDescription  -> optional one-line description asked when an app is added
# Show-AddAppByWinget  -> search Winget and add the result to the script
# Show-AddAppManual    -> add a manually-downloaded app (URL-based installer only)
# Show-EditAppMenu     -> edit any field of an existing app
# Show-DeleteAppsMenu  -> delete one or more apps from the script
# Show-MoveAppsMenu    -> move selected apps to another category
# ============================================================================

# -----------------------------------------------------------------------------
# VIEW APP DETAILS
# -----------------------------------------------------------------------------
function Show-ViewAppDetails {
    do {
        Show-Header
        Show-PageTitle "VIEW APP DETAILS"

        if ($script:AppsConfig.Count -eq 0) {
            Write-Host " There are no apps in the database." -ForegroundColor Yellow
            Show-PageFooter "[V] Back"
            (Read-Host) | Out-Null; return
        }

        # Flat list sorted by category and name, globally numbered
        $flat    = @($script:AppsConfig | Sort-Object Category, Name)
        $lastCat = ""
        for ($i = 0; $i -lt $flat.Count; $i++) {
            $a = $flat[$i]
            if ($a.Category -ne $lastCat) {
                Write-Host " --- $($a.Category) ---" -ForegroundColor Cyan
                $lastCat = $a.Category
            }
            Write-Host "   $($i+1). $($a.Name)  [$($a.Type)]" -ForegroundColor White -NoNewline
            Write-SelectionDesc ([PSCustomObject]@{ Desc = $a.Description }) ("   $($i+1). $($a.Name)  [$($a.Type)]").Length
        }

        Show-PageFooter "[No.] View full detail`n[V] Back"
        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }

        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $flat.Count) {
                $a = $flat[$n - 1]
                Show-Header
                Show-PageTitle "DETAILS: $($a.Name)"
                Write-Host ""
                Write-Host "  Name        : $($a.Name)"     -ForegroundColor White
                Write-Host "  Description : $(if($a.Description) {$a.Description} else{'(none)'})" -ForegroundColor Cyan
                Write-Host "  Category    : $($a.Category)" -ForegroundColor White
                Write-Host "  ID / URL    : $($a.ID)"       -ForegroundColor White
                Write-Host "  Type        : $($a.Type)"     -ForegroundColor White
                Write-Host "  Parameters  : $(if($a.Params)  {$a.Params}  else{'(none)'})" -ForegroundColor Gray
                Write-Host "  Prerequisite: $(if($a.Prereq -and $a.Prereq.Type -ne 'None'){"[$($a.Prereq.Type)] $($a.Prereq.ID)"} else {'(none)'})" -ForegroundColor Gray
                if ($a.Type -eq 'Download') {
                    Write-Host "  SHA-256     : $(if($a.Sha256) {$a.Sha256} else{'(not verified)'})" -ForegroundColor Gray
                    Write-Host "  Uninstall   : $(if($a.UninstallMatch) {$a.UninstallMatch} else{'(by name)'})" -ForegroundColor Gray
                }
                Wait-KeyPress
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# Lets the user pick a known installer type to auto-fill its standard silent
# install switches, instead of typing them from memory. Returns the resulting
# parameter string (possibly with extra user-typed flags appended).
# -----------------------------------------------------------------------------
function Select-InstallerParamsTemplate {
    Write-Host ""
    Write-Host " INSTALL PARAMETERS" -ForegroundColor Yellow
    Write-Host "   Pick your installer type for ready-made silent-install switches," -ForegroundColor Gray
    Write-Host "   or choose Custom to type your own from scratch." -ForegroundColor Gray
    Write-Host ""
    Write-Host "   [1] NSIS            -> /S"                                         -ForegroundColor White
    Write-Host "   [2] Inno Setup      -> /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-" -ForegroundColor White
    Write-Host "   [3] MSI / Generic   -> /quiet /norestart"                          -ForegroundColor White
    Write-Host "   [4] InstallShield   -> /s /v`"/qn`""                                -ForegroundColor White
    Write-Host "   [5] Custom - type my own"                                          -ForegroundColor White
    Write-Host "   [ENTER] Skip - use the generic default (/S /quiet /norestart)"     -ForegroundColor DarkGray
    $choice = (Read-Host " Installer type [1-5 / ENTER]").Trim()

    if ($choice -eq "5") {
        return (Read-Host " Custom install parameters").Trim()
    }

    $template = switch ($choice) {
        "1" { "/S" }
        "2" { "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-" }
        "3" { "/quiet /norestart" }
        "4" { '/s /v"/qn"' }
        default { "" }
    }

    if ($template) {
        Write-Host "   Base parameters: $template" -ForegroundColor DarkGray
        $extra = (Read-Host " Extra parameters to append (ENTER = none)").Trim()
        if ($extra) { return "$template $extra" }
        return $template
    }

    # ENTER / unrecognized choice -> empty; Install-App falls back to its own default
    return ""
}

# -----------------------------------------------------------------------------
# Asks the user to define a prerequisite for an app: none, a Winget package,
# another downloadable installer, or a remote script. Returns the canonical
# hashtable @{Type; ID; Params} expected by Install-Prerequisite.
# When the chosen type is "Script", the source is vetted on the spot via
# Confirm-RemoteScriptTrust before it's accepted.
# -----------------------------------------------------------------------------
function Read-PrereqDefinition {
    Write-Host ""
    Write-Host " PREREQUISITE (optional)" -ForegroundColor Yellow
    Write-Host "   A dependency that must be installed/run BEFORE this app." -ForegroundColor Gray
    Write-Host "   It can be a Winget package, another downloadable installer," -ForegroundColor Gray
    Write-Host "   or a remote script (e.g. hosted on GitHub)." -ForegroundColor Gray
    Write-Host ""
    Write-Host "   [1] Winget package      (e.g. Microsoft.DotNet.DesktopRuntime.8)" -ForegroundColor White
    Write-Host "   [2] Download installer  (URL to an .exe / .msi)"                  -ForegroundColor White
    Write-Host "   [3] Remote script       (URL to a .ps1, e.g. raw.githubusercontent.com/...)" -ForegroundColor White
    Write-Host "   [ENTER] No prerequisite" -ForegroundColor DarkGray
    $choice = (Read-Host " Prerequisite type [1-3 / ENTER]").Trim()

    switch ($choice) {
        "1" {
            $id = (Read-Host " Winget package ID").Trim()
            if ([string]::IsNullOrWhiteSpace($id)) { return @{ Type = "None"; ID = ""; Params = "" } }
            if ($id -notmatch '^[A-Za-z0-9][\w.+\-]*$') {
                Show-Message "'$id' is not a valid Winget package ID. Prerequisite discarded." "Error"
                return @{ Type = "None"; ID = ""; Params = "" }
            }
            return @{ Type = "Winget"; ID = $id; Params = "" }
        }
        "2" {
            $id = (Read-Host " Installer URL").Trim()
            if ([string]::IsNullOrWhiteSpace($id)) { return @{ Type = "None"; ID = ""; Params = "" } }
            if ($id -notmatch '^https?://[^\s]+$') {
                Show-Message "The URL must start with http:// or https://. Prerequisite discarded." "Error"
                return @{ Type = "None"; ID = ""; Params = "" }
            }
            $prm = Select-InstallerParamsTemplate
            $o = @{ Type = "Download"; ID = $id; Params = $prm }
            $sh = Read-Sha256 -Url $id
            if ($sh) { $o.Sha256 = $sh }
            return $o
        }
        "3" {
            $id = (Read-Host " Script URL (must start with https://)").Trim()
            if ([string]::IsNullOrWhiteSpace($id)) { return @{ Type = "None"; ID = ""; Params = "" } }
            if ($id -notmatch '^https://') {
                Show-Message "Only HTTPS URLs are allowed. Prerequisite discarded." "Error"
                return @{ Type = "None"; ID = ""; Params = "" }
            }
            Write-Host ""
            Write-Host " This script will be downloaded and executed automatically every" -ForegroundColor Yellow
            Write-Host " time this app is installed. Let's review it once before saving it." -ForegroundColor Yellow
            if (-not (Confirm-RemoteScriptTrust -Url $id)) {
                Show-Message "Prerequisite discarded - script was not trusted/saved." "Warning"
                return @{ Type = "None"; ID = ""; Params = "" }
            }
            $sArgs = (Read-Host " Arguments to pass to the script (ENTER = none)").Trim()
            return @{ Type = "Script"; ID = $id; Params = $sArgs }
        }
        default { return @{ Type = "None"; ID = ""; Params = "" } }
    }
}

# -----------------------------------------------------------------------------
# Asks for the optional SHA-256 of a downloaded installer. The user can paste it from
# the vendor's page, type C to download the file now and compute it, or leave it empty.
# Returns "" or 64 lowercase hex characters.
# -----------------------------------------------------------------------------
function Get-UrlSha256 {
    param([string]$Url)
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ittoolbox_hash_{0}.bin" -f ([System.IO.Path]::GetRandomFileName() -replace '\.', ''))
    try {
        if (-not (Download-File -Url $Url -Destination $tmp)) { return "" }
        return (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
    } catch { return "" } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
function Read-Sha256 {
    param([string]$Url, [string]$Current = "")
    Write-Host ""
    Write-Host " SHA-256 OF THE INSTALLER (optional, recommended)" -ForegroundColor Yellow
    Write-Host "   With a hash the installer only runs if the downloaded file matches it." -ForegroundColor Gray
    Write-Host "   Paste the vendor's SHA-256, type C to download the file now and compute it," -ForegroundColor Gray
    Write-Host "   '-' to clear it, or ENTER for none / no change." -ForegroundColor Gray
    while ($true) {
        $v = (Read-Host " SHA-256 [C = compute]").Trim()
        if (-not $v) { return $Current }
        if ($v -eq '-') { return "" }
        if ($v.ToUpper() -eq 'C') {
            $h = Get-UrlSha256 -Url $Url
            if ($h) { Write-Host "   Computed: $h" -ForegroundColor Green; Write-Host "   Check it against the vendor's published hash if there is one." -ForegroundColor DarkGray; return $h }
            Show-Message "Could not download the file to compute its hash." "Error"; continue
        }
        $h = ConvertTo-Sha256Text $v
        if ($h -match '^[0-9a-f]{64}$') { return $h }
        Show-Message "A SHA-256 has 64 hexadecimal characters." "Error"
    }
}

# -----------------------------------------------------------------------------
# Asks for the optional one-line description of an app (what it does / what it
# is for). Shown in the install lists, the Web UI and the AI assistant.
# -----------------------------------------------------------------------------
function Read-AppDescription {
    param([string]$Suggested = "")
    Write-Host ""
    Write-Host " DESCRIPTION (optional)" -ForegroundColor Yellow
    Write-Host "   One line: what the app does or what it is for." -ForegroundColor Gray
    if ($Suggested) {
        Write-Host "   From winget: $Suggested" -ForegroundColor Cyan
        $v = (Read-Host " Description (ENTER = use the winget one, - = none)").Trim()
        if (-not $v) { return $Suggested }
        if ($v -eq '-') { return "" }
        return (ConvertTo-SafeText $v 300)
    }
    return (ConvertTo-SafeText (Read-Host " Description (ENTER = none)") 300)
}

# -----------------------------------------------------------------------------
# ADD APP FROM WINGET (built-in search)
# -----------------------------------------------------------------------------
function Show-AddAppByWinget {
    do {
        Show-Header
        Show-PageTitle "ADD APP FROM WINGET"
        Write-Host " Type a search term (ENTER = go back)." -ForegroundColor Gray
        Write-Host " Already know the exact Winget ID? Type M to enter it directly." -ForegroundColor DarkGray
        Write-Host ""
        $q = (Read-Host " Search (or M)").Trim()
        if ($q -eq "") { return }

        # --- Manual ID entry, verified against Winget itself ------------------------
        if ($q.ToUpper() -eq "M") {
            $manualId = (Read-Host " Exact Winget package ID").Trim()
            if ([string]::IsNullOrWhiteSpace($manualId)) { continue }

            if (@($script:AppsConfig | Where-Object { $_.ID -eq $manualId }).Count -gt 0) {
                Show-Message "An app with ID '$manualId' already exists." "Warning"
                Wait-KeyPress; continue
            }

            Write-Host " Verifying ID with Winget..." -ForegroundColor Cyan
            $foundName = Test-WingetId -Id $manualId
            if (-not $foundName) {
                Show-Message "Winget could not find an exact package with ID '$manualId'." "Error"
                Wait-KeyPress; continue
            }

            Show-Header
            Show-PageTitle "CONFIGURE: $foundName"
            Write-Host "  ID: $manualId" -ForegroundColor White

            $cat = Read-CategoryChoice
            if (-not $cat) { Show-Message "Operation cancelled." "Warning"; continue }

            $prm = (Read-Host " Extra install parameters (ENTER = none)").Trim()
            $pre = Read-PrereqDefinition
            $dsc = Read-AppDescription -Suggested (Get-WingetDescription -Id $manualId)

            $script:AppsConfig += @{
                Name     = $foundName
                ID       = $manualId
                Type     = "Winget"
                Category = $cat
                Params   = $prm
                Prereq   = $pre
                Description = $dsc
            }

            if (Save-AppsToScript) {
                Show-Message "'$foundName' added to category '$cat'." "Success"
            }
            Wait-KeyPress; return
        }

        $results = @(Search-Winget -SearchTerm $q)
        if ($results.Count -eq 0) {
            Show-Message "No results for '$q'. Type M next time to enter an exact ID directly." "Warning"
            Start-Sleep -Seconds 2; continue
        }

        # Show results using Invoke-SelectionMenu in Single mode
        $items = @()
        foreach ($r in $results) {
            $items += [PSCustomObject]@{
                Label    = $r.Name
                Value    = $r
                Tag      = $r.Source
                Disabled = $false
                Note     = $r.ID
            }
        }

        $res = Invoke-SelectionMenu `
            -Title   "RESULTS: '$q'" `
            -Items   $items `
            -Actions @(@{ Key="A"; Text="Add to script" }) `
            -GroupByTag `
            -Single

        if ($res -and $res.Action -eq "A" -and $res.Items.Count -gt 0) {
            $sel = $res.Items[0]

            # Check for a duplicate by ID
            if (@($script:AppsConfig | Where-Object { $_.ID -eq $sel.ID }).Count -gt 0) {
                Show-Message "An app with ID '$($sel.ID)' already exists." "Warning"
                Wait-KeyPress; continue
            }

            Show-Header
            Show-PageTitle "CONFIGURE: $($sel.Name)"
            Write-Host "  ID    : $($sel.ID)"     -ForegroundColor White
            Write-Host "  Source: $($sel.Source)" -ForegroundColor White

            $cat = Read-CategoryChoice
            if (-not $cat) { Show-Message "Operation cancelled." "Warning"; continue }

            $prm = (Read-Host " Extra install parameters (ENTER = none)").Trim()
            $pre = Read-PrereqDefinition
            $sug = if ($sel.Source -ne "MS Store") { Get-WingetDescription -Id $sel.ID } else { "" }
            $dsc = Read-AppDescription -Suggested $sug

            $script:AppsConfig += @{
                Description = $dsc
                Name     = $sel.Name
                ID       = $sel.ID
                Type     = if ($sel.Source -eq "MS Store") { "MSStore" } else { "Winget" }
                Category = $cat
                Params   = $prm
                Prereq   = $pre
            }

            if (Save-AppsToScript) {
                Show-Message "'$($sel.Name)' added to category '$cat'." "Success"
            }
            Wait-KeyPress; return
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# ADD APP MANUALLY - direct-download installers or remote install scripts.
# Winget apps are NOT added here: use "Add app from Winget" instead, which
# looks up the correct package ID automatically.
# -----------------------------------------------------------------------------
function Show-AddAppManual {
    Show-Header
    Show-PageTitle "ADD APP - MANUAL INSTALL"
    Write-Host " Use this for apps that aren't on Winget. Looking for a Winget" -ForegroundColor Gray
    Write-Host " package instead? Use 'Add app from Winget' - it finds the" -ForegroundColor DarkGray
    Write-Host " correct package ID automatically, no need to type it." -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "   [1] Direct download installer  (.exe / .msi)"           -ForegroundColor White
    Write-Host "   [2] Remote install script       (.ps1, e.g. on GitHub)" -ForegroundColor White
    Write-Host "   [3] GitHub release (always the latest version of owner/repo)" -ForegroundColor White
    $methodChoice = (Read-Host " Install method [1/2/3]").Trim()
    $type = switch ($methodChoice) { "2" { "Script" } "3" { "GitHub" } default { "Download" } }

    $name = (Read-Host " App name").Trim()
    if ([string]::IsNullOrWhiteSpace($name)) {
        Show-Message "Invalid name. Operation cancelled." "Error"
        Wait-KeyPress; return
    }

    if ($type -eq "GitHub") {
        # --- Latest GitHub release ---------------------------------------------------
        Write-Host ""
        Write-Host " GITHUB SOURCE" -ForegroundColor Yellow
        Write-Host "   owner/repo, optionally |pattern of the file to install (wildcards * ?)." -ForegroundColor Gray
        Write-Host "   Examples: rustdesk/rustdesk|*x86_64.msi   or   PowerShell/Win32-OpenSSH|*Win64*.msi" -ForegroundColor DarkGray
        $id = (Read-Host " GitHub source").Trim() -replace '^https?://(www\.)?github\.com/', '' -replace '/releases.*$', '' -replace '/$', ''
        $e = Test-InstallTarget -Type "GitHub" -ID $id
        if ($e) { Show-Message "Invalid: $e. Operation cancelled." "Error"; Wait-KeyPress; return }
        if (@($script:AppsConfig | Where-Object { $_.ID -ieq $id }).Count -gt 0) { Show-Message "An app with that source already exists." "Warning"; Wait-KeyPress; return }
        try {
            $gh = Resolve-GitHubAsset -Spec $id
            Write-Host "   Latest release $($gh.Tag): $($gh.Name)$(if ($gh.Sha256) { '  (SHA-256 published)' } else { '  (no digest published)' })" -ForegroundColor Green
        } catch { Show-Message "Could not read the latest release: $($_.Exception.Message)" "Error"; Wait-KeyPress; return }
        $cat = Read-CategoryChoice
        if (-not $cat) { Show-Message "Operation cancelled." "Warning"; return }
        $prm = Select-InstallerParamsTemplate
        $pre = Read-PrereqDefinition
        $dsc = Read-AppDescription
        $script:AppsConfig += @{ Name = $name; ID = $id; Type = "GitHub"; Category = $cat; Params = $prm; Prereq = $pre; Description = $dsc }
        if (Save-AppsToScript) { Show-Message "'$name' added successfully to '$cat'." "Success" }
        Wait-KeyPress
        return
    }

    if ($type -eq "Script") {
        # --- Remote install script -------------------------------------------------
        Write-Host ""
        Write-Host " SCRIPT URL" -ForegroundColor Yellow
        Write-Host "   Direct link to the raw script content (must start with https://)." -ForegroundColor Gray
        Write-Host "   Example: https://raw.githubusercontent.com/user/repo/main/install.ps1" -ForegroundColor DarkGray
        $id = (Read-Host " Script URL").Trim()
        if ([string]::IsNullOrWhiteSpace($id) -or $id -notmatch '^https://') {
            Show-Message "Invalid URL - must start with https://. Operation cancelled." "Error"
            Wait-KeyPress; return
        }

        if (@($script:AppsConfig | Where-Object { $_.ID -eq $id }).Count -gt 0) {
            Show-Message "An app with that URL already exists." "Warning"
            Wait-KeyPress; return
        }

        Write-Host ""
        Write-Host " This script will be downloaded and executed automatically every" -ForegroundColor Yellow
        Write-Host " time this app is installed. Let's review it once before saving it." -ForegroundColor Yellow
        if (-not (Confirm-RemoteScriptTrust -Url $id)) {
            Show-Message "Operation cancelled - script was not trusted/saved." "Warning"
            Wait-KeyPress; return
        }

        $cat = Read-CategoryChoice
        if (-not $cat) { Show-Message "Operation cancelled." "Warning"; return }

        Write-Host ""
        Write-Host " SCRIPT ARGUMENTS (optional)" -ForegroundColor Yellow
        Write-Host "   Extra arguments passed to the script when it runs, if it accepts any." -ForegroundColor Gray
        $prm = (Read-Host " Arguments (ENTER = none)").Trim()

        $pre = Read-PrereqDefinition
        $dsc = Read-AppDescription

        $script:AppsConfig += @{
            Description = $dsc
            Name     = $name
            ID       = $id
            Type     = "Script"
            Category = $cat
            Params   = $prm
            Prereq   = $pre
        }

        if (Save-AppsToScript) {
            Show-Message "'$name' added successfully to '$cat'." "Success"
        }
        Wait-KeyPress
        return
    }

    # --- Direct download installer ----------------------------------------------
    Write-Host ""
    Write-Host " INSTALLER URL" -ForegroundColor Yellow
    Write-Host "   Direct download link to the installer file (.exe / .msi)." -ForegroundColor Gray
    Write-Host "   Example: https://example.com/downloads/app-setup.exe" -ForegroundColor DarkGray
    $id = (Read-Host " Installer URL").Trim()
    $urlErr = Test-InstallTarget -Type "Download" -ID $id
    if ($urlErr) {
        Show-Message "Invalid URL: $urlErr. Operation cancelled." "Error"
        Wait-KeyPress; return
    }

    # Check for a duplicate by ID/URL
    if (@($script:AppsConfig | Where-Object { $_.ID -eq $id }).Count -gt 0) {
        Show-Message "An app with that URL already exists." "Warning"
        Wait-KeyPress; return
    }

    $cat = Read-CategoryChoice
    if (-not $cat) { Show-Message "Operation cancelled." "Warning"; return }

    $prm = Select-InstallerParamsTemplate
    $sha = Read-Sha256 -Url $id
    $pre = Read-PrereqDefinition
    $dsc = Read-AppDescription

    $script:AppsConfig += @{
        Description = $dsc
        Sha256   = $sha
        Name     = $name
        ID       = $id
        Type     = "Download"
        Category = $cat
        Params   = $prm
        Prereq   = $pre
    }

    if (Save-AppsToScript) {
        Show-Message "'$name' added successfully to '$cat'." "Success"
    }
    Wait-KeyPress
}

# -----------------------------------------------------------------------------
# EDIT AN APP (select + field-by-field editing)
# -----------------------------------------------------------------------------
function Show-EditAppMenu {
    $items = Get-AppItems
    if ($items.Count -eq 0) {
        Show-Message "No apps available to edit." "Warning"
        Wait-KeyPress; return
    }

    # Step 1: select which app to edit (Single mode)
    $res = Invoke-SelectionMenu `
        -Title   "EDIT APP - select the app" `
        -Items   $items `
        -Actions @(@{ Key="E"; Text="Edit selected app" }) `
        -GroupByTag `
        -Single

    if (-not $res -or $res.Action -ne "E" -or $res.Items.Count -eq 0) { return }

    # $orig is the entry inside $script:AppsConfig. The user edits a COPY ($app): nothing
    # reaches the database until [G], so [V] "Cancel without saving" really discards it.
    $orig = $res.Items[0]
    $app  = Copy-App $orig

    # Step 2: field-by-field editing loop until Save or Cancel
    do {
        Show-Header
        Show-PageTitle "EDITING: $($app.Name)"
        Write-Host "  [1] Name        : $($app.Name)"     -ForegroundColor White
        Write-Host "  [2] Category    : $($app.Category)" -ForegroundColor White
        Write-Host "  [3] ID / URL    : $($app.ID)"       -ForegroundColor White
        Write-Host "  [4] Type        : $($app.Type)   (Winget / MSStore / Download / Script / GitHub)" -ForegroundColor White
        Write-Host "  [5] Parameters  : $(if($app.Params) {$app.Params} else{'(none)'})" -ForegroundColor Gray
        Write-Host "  [6] Prerequisite: $(if($app.Prereq -and $app.Prereq.Type -ne 'None'){"[$($app.Prereq.Type)] $($app.Prereq.ID)"} else {'(none)'})" -ForegroundColor Gray
        Write-Host "  [7] Description : $(if($app.Description) {$app.Description} else{'(none)'})" -ForegroundColor Gray
        Write-Host "  [8] SHA-256     : $(if($app.Sha256) {$app.Sha256} else{'(none - Download installers only)'})" -ForegroundColor Gray
        Write-Host "  [9] Uninstall match: $(if($app.UninstallMatch) {$app.UninstallMatch} else{'(by name - exact name or MSI {ProductCode})'})" -ForegroundColor Gray
        Show-PageFooter "[1-9] Edit field`n[G] Save changes`n[V] Cancel without saving"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" {
                $v = (Read-Host " Name [$($app.Name)] (ENTER = no change)").Trim()
                if ($v) { $app.Name = ConvertTo-SafeText $v 120 }
            }
            "2" {
                $nc = Read-CategoryChoice
                if ($nc) { $app.Category = ConvertTo-SafeText $nc 60 }
            }
            "3" {
                $v = (Read-Host " ID/URL [$($app.ID)] (ENTER = no change)").Trim()
                if ($v) { $app.ID = ConvertTo-SafeText $v 1000 }
            }
            "4" {
                Write-Host "  Current type: $($app.Type)" -ForegroundColor DarkGray
                $v = (Read-Host " New type [1=Winget / 2=Download / 3=Script / 4=MSStore / 5=GitHub] (ENTER = no change)").Trim()
                if     ($v -eq "5") { $app.Type = "GitHub"   }
                elseif ($v -eq "1") { $app.Type = "Winget"   }
                elseif ($v -eq "2") { $app.Type = "Download" }
                elseif ($v -eq "3") { $app.Type = "Script"   }
                elseif ($v -eq "4") { $app.Type = "MSStore"  }
            }
            "5" {
                $v = (Read-Host " Parameters - type directly, or T for a template (ENTER = leave empty)").Trim()
                if ($v.ToUpper() -eq "T") {
                    $app.Params = ConvertTo-SafeText (Select-InstallerParamsTemplate) 500
                } else {
                    $app.Params = ConvertTo-SafeText $v 500    # Allows deliberately clearing the field
                }
            }
            "6" {
                $app.Prereq = ConvertTo-CanonicalPrereq -p (Read-PrereqDefinition)
            }
            "7" {
                $v = (Read-Host " Description (use `"-`" to clear)").Trim()
                if ($v -eq "-") { $app.Description = "" } elseif ($v) { $app.Description = ConvertTo-SafeText $v 300 }
            }
            "8" {
                if ($app.Type -ne 'Download') { Show-Message "The SHA-256 applies to Download installers only." "Info"; Wait-KeyPress }
                else { $app.Sha256 = Read-Sha256 -Url $app.ID -Current $app.Sha256 }
            }
            "9" {
                Write-Host "  Exact name as shown in Apps and Features (wildcards * ? allowed) or the MSI ProductCode {GUID}." -ForegroundColor DarkGray
                $v = (Read-Host " Uninstall match (use `"-`" to clear)").Trim()
                if ($v -eq "-") { $app.UninstallMatch = "" } elseif ($v) { $app.UninstallMatch = ConvertTo-SafeText $v 200 }
            }
            "G" {
                # -- validate before touching the database ---------------------------------
                if ([string]::IsNullOrWhiteSpace($app.Name)) {
                    Show-Message "Cannot save: the name is empty." "Error"
                    Wait-KeyPress; continue
                }
                $err = Test-AppEntry -App $app
                if ($err) {
                    Show-Message "Cannot save: $err." "Error"
                    Wait-KeyPress; continue
                }
                $dup = @($script:AppsConfig | Where-Object {
                    -not [object]::ReferenceEquals($_, $orig) -and $_.ID -ieq $app.ID })
                if ($dup.Count -gt 0) {
                    Show-Message "Cannot save: another app already uses that ID / URL ('$($dup[0].Name)')." "Error"
                    Wait-KeyPress; continue
                }
                # A remote script that is new or changed must be reviewed once before it is stored
                if ($app.Type -eq "Script" -and ($orig.Type -ne "Script" -or $orig.ID -ne $app.ID)) {
                    if (-not (Confirm-RemoteScriptTrust -Url $app.ID)) {
                        Show-Message "Script not trusted - changes not saved." "Warning"
                        Wait-KeyPress; continue
                    }
                }

                # -- commit the copy back into the database entry ----------------------------
                $orig.Name     = $app.Name
                $orig.Category = $app.Category
                $orig.ID       = $app.ID
                $orig.Type     = $app.Type
                $orig.Params   = $app.Params
                $orig.Prereq   = (Copy-Prereq $app.Prereq)
                $orig.Description = $app.Description
                $orig.Sha256   = $app.Sha256
                $orig.UninstallMatch = $app.UninstallMatch

                if (Save-AppsToScript) {
                    Show-Message "App '$($orig.Name)' saved successfully." "Success"
                }
                Wait-KeyPress; return
            }
            "V" { return }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# DELETE APPS (multi-select + confirmation)
# -----------------------------------------------------------------------------
function Show-DeleteAppsMenu {
    $items = Get-AppItems
    if ($items.Count -eq 0) {
        Show-Message "There are no apps in the database." "Warning"
        Wait-KeyPress; return
    }

    $res = Invoke-SelectionMenu `
        -Title   "DELETE APPS FROM SCRIPT" `
        -Items   $items `
        -Actions @(@{ Key="E"; Text="Delete selected from script" }) `
        -GroupByTag `
        -FooterHint "WARNING: this action is irreversible"

    if ($res -and $res.Action -eq "E" -and $res.Items.Count -gt 0) {
        Show-Header
        Show-PageTitle "CONFIRM DELETION"
        Write-Host " The following will be permanently removed from the script:" -ForegroundColor Red
        foreach ($a in $res.Items) {
            Write-Host "   - $($a.Name)  ($($a.Category))" -ForegroundColor White
        }
        Write-Host ""
        $confirm = (Read-Host " Type YES to confirm").Trim().ToUpper()
        if ($confirm -eq "YES") {
            $idsToRemove = @($res.Items | ForEach-Object { $_.ID })
            $script:AppsConfig = @($script:AppsConfig |
                Where-Object { $idsToRemove -notcontains $_.ID })

            if (Save-AppsToScript) {
                Show-Message "$($res.Items.Count) app(s) deleted from the script." "Success"
            }
            Wait-KeyPress
        }
    }
}

# -----------------------------------------------------------------------------
# MOVE APPS TO ANOTHER CATEGORY (multi-select)
# -----------------------------------------------------------------------------
function Show-MoveAppsMenu {
    $items = Get-AppItems
    if ($items.Count -eq 0) {
        Show-Message "There are no apps in the database." "Warning"
        Wait-KeyPress; return
    }

    # Items show the current category in brackets as a note
    $itemsWithCat = @()
    foreach ($item in $items) {
        $itemsWithCat += [PSCustomObject]@{
            Label    = $item.Label
            Value    = $item.Value
            Tag      = $item.Tag
            Disabled = $item.Disabled
            Note     = $item.Tag      # Shows the current category, e.g. [Documents]
        }
    }

    $res = Invoke-SelectionMenu `
        -Title   "MOVE APPS TO ANOTHER CATEGORY" `
        -Items   $itemsWithCat `
        -Actions @(@{ Key="M"; Text="Move selected to a new category" }) `
        -GroupByTag

    if ($res -and $res.Action -eq "M" -and $res.Items.Count -gt 0) {
        Show-Header
        Show-PageTitle "SELECT TARGET CATEGORY"
        Write-Host " Apps to move:" -ForegroundColor Cyan
        foreach ($a in $res.Items) {
            Write-Host "   - $($a.Name)  [from: $($a.Category)]" -ForegroundColor White
        }

        $targetCat = Read-CategoryChoice
        if (-not $targetCat) {
            Show-Message "Operation cancelled." "Warning"; return
        }

        # Modify Category directly on the hashtables (they're references)
        foreach ($app in $res.Items) { $app.Category = $targetCat }

        if (Save-AppsToScript) {
            Show-Message "$($res.Items.Count) app(s) moved to '$targetCat'." "Success"
        }
        Wait-KeyPress
    }
}


