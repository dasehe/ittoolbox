# ============================================================================
# MODULE 9: INSTALL AND UNINSTALL ENGINES
#
# Install-App                -> installs an app (Winget or direct Download)
# Uninstall-App               -> uninstalls an app (Winget or registry lookup)
# Show-InstallMenu            -> multi-select install
# Show-UninstallMenu          -> multi-select uninstall
# Show-InstallCategoryMenu    -> installs every app in a category
# Show-InstallFromPackMenu    -> installs an entire pack
# Show-UninstallFromPackMenu  -> uninstalls an entire pack
# ============================================================================

# Detects the installer kind from the URL extension: "msi" | "msix" | "exe".
function Get-InstallerKind {
    param([string]$Url)
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return "exe" }
    if ($u.AbsolutePath -match '(?i)\.msi$')                              { return "msi" }
    if ($u.AbsolutePath -match '(?i)\.(msix|msixbundle|appx|appxbundle)$') { return "msix" }
    return "exe"
}

# Downloads an installer and runs it silently: .exe (own switches), .msi (msiexec /i) or
# .msix/.appx (Add-AppxPackage). Exit codes 0, 3010 and 1641 (reboot needed) are success.
# For .msi: if Params has no /qn|/qb|/quiet|/passive, "/qn /norestart" is added in front,
# so Params may hold only MSI properties (e.g. INSTALLDIR="C:\Apps\X").
function Invoke-DownloadedInstaller {
    param([string]$Url, [string]$Params = "", [string]$Sha256 = "")
    $kind = Get-InstallerKind $Url
    $ext  = if ($kind -eq "exe") { ".exe" } else { [System.IO.Path]::GetExtension(([Uri]$Url).AbsolutePath).ToLowerInvariant() }
    $tmp  = Join-Path $env:TEMP ("ittoolbox_inst_{0}{1}" -f ([System.IO.Path]::GetRandomFileName() -replace '\.', ''), $ext)
    if (-not (Download-File -Url $Url -Destination $tmp)) { return $false }
    try {
        # Integrity: with a SHA-256 in the catalog the installer only runs if it matches.
        $want = ("$Sha256" -replace '\s', '').ToLowerInvariant()
        $got  = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($want) {
            if ($got -ne $want) {
                Show-Message "SHA-256 MISMATCH - verification failed, the installer was NOT run." "Error"
                Write-Host "    expected: $want" -ForegroundColor Red
                Write-Host "    got     : $got" -ForegroundColor Red
                Write-Host "    The file changed (new version) or was tampered with. Verify it and update the hash in the catalog." -ForegroundColor Yellow
                return $false
            }
            Write-Host "    SHA-256 verified." -ForegroundColor Green
        } else {
            Write-Host "    SHA-256 (not verified, no hash in the catalog): $got" -ForegroundColor DarkGray
        }
        switch ($kind) {
            "msi" {
                $a  = if ($Params -match '(?i)(^|\s)/(qn|qb|quiet|passive)') { $Params } else { "/qn /norestart $Params".Trim() }
                $rc = (Start-Process -FilePath msiexec.exe -ArgumentList "/i `"$tmp`" $a" -Wait -PassThru -ErrorAction Stop).ExitCode
            }
            "msix" {
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Add-AppxPackage -Path '$tmp' -ErrorAction Stop"
                $rc = $LASTEXITCODE
            }
            default {
                $a  = if ([string]::IsNullOrWhiteSpace($Params)) { "/S /quiet /norestart" } else { $Params }
                $rc = (Start-Process -FilePath $tmp -ArgumentList $a -Wait -PassThru -ErrorAction Stop).ExitCode
            }
        }
        if (@(0, 3010, 1641) -contains $rc) { return $true }
        Show-Message "Installer finished with exit code $rc." "Warning"
        return $false
    }
    catch { Show-Message "Error running installer: $($_.Exception.Message)" "Error"; return $false }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Second upgrade pass WITHOUT Administrator rights (new window). Needed for packages
# installed in USER scope (portable apps such as Ventoy): winget refuses to uninstall
# the old version of those while elevated. Uses runas /trustlevel (basic-user token).
function Start-UserScopeUpgrade {
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ittoolbox_userupg_{0}.ps1" -f ([System.IO.Path]::GetRandomFileName() -replace '\.', ''))
    $lines = @(
        "winget upgrade --all --include-unknown --silent --accept-source-agreements --accept-package-agreements",
        "Write-Host ''",
        "Read-Host 'Done. Press ENTER to close this window'",
        "Remove-Item -LiteralPath '$tmp' -ErrorAction SilentlyContinue"
    )
    try {
        [System.IO.File]::WriteAllText($tmp, ($lines -join "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
        $exe = (Get-Process -Id $PID).Path
        $ra  = '/trustlevel:0x20000 "\"' + $exe + '\" -NoProfile -ExecutionPolicy Bypass -File \"' + $tmp + '\""'
        Start-Process -FilePath runas.exe -ArgumentList $ra -ErrorAction Stop
        Show-Message "A new window (no Administrator rights) is updating the remaining apps." "Info"
    }
    catch { Show-Message "Could not start the non-elevated pass: $($_.Exception.Message)" "Error" }
    Wait-KeyPress
}

# Parses `winget upgrade` into @{Name;Id} rows. Locates the Id column from the header
# position (works in any language) and reads every table, including the one winget prints
# for packages that "require explicit targeting".
function Get-PendingWingetUpgrades {
    $prev = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $lines = @(Invoke-Busy -Label "Reading pending upgrades (winget)" -Script { & winget upgrade --include-unknown --accept-source-agreements 2>&1 | ForEach-Object { ("$_" -split "`r")[-1] } })
    }
    catch { return @() }
    finally { [Console]::OutputEncoding = $prev }
    $rows = @{}; $idx = -1
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -match '^-{10,}\s*$') {
            $m = [regex]::Match($lines[$i - 1], '^\s*\S+\s+(\S)')
            $idx = if ($m.Success) { $m.Groups[1].Index } else { -1 }
            continue
        }
        if ($idx -lt 0) { continue }
        if ([string]::IsNullOrWhiteSpace($l)) { $idx = -1; continue }
        if ($l.Length -le $idx) { continue }
        $tok = @($l.Substring($idx).Trim() -split '\s+')
        if ($tok.Count -ge 3 -and $tok[0] -match '^[\w.+\-]+$' -and -not $rows.ContainsKey($tok[0])) {
            $rows[$tok[0]] = @{ Name = $l.Substring(0, $idx).Trim(); Id = $tok[0] }
        }
    }
    return @($rows.Values | Sort-Object { $_.Name })
}

# Lists pending upgrades and force-installs (--force) the ones the user picks. Fixes
# "No applicable upgrade found" and any app that needs a reinstall over itself.
function Invoke-ForcePending {
    Write-Host " Reading pending upgrades..." -ForegroundColor Cyan
    $p = @(Get-PendingWingetUpgrades)
    if ($p.Count -eq 0) { Show-Message "No pending upgrades found (or the list could not be read)." "Info"; Wait-KeyPress; return }
    Write-Host ""
    for ($i = 0; $i -lt $p.Count; $i++) { Write-Host ("   [{0}] {1}  ({2})" -f ($i + 1), $p[$i].Name, $p[$i].Id) -ForegroundColor White }
    Write-Host ""
    Write-Host " --force reinstalls over the current version. User-scope apps (e.g. Ventoy)" -ForegroundColor DarkGray
    Write-Host " are better handled with the non-elevated pass [U]." -ForegroundColor DarkGray
    $sel = (Read-Host " Numbers separated by commas, A = all, ENTER = cancel").Trim().ToUpper()
    if ($sel -eq "") { return }
    $pick = if ($sel -eq "A") { $p } else {
        @($sel -split '[,\s]+' | Where-Object { $_ -match '^\d+$' -and [int]$_ -ge 1 -and [int]$_ -le $p.Count } | ForEach-Object { $p[[int]$_ - 1] })
    }
    $fi = 0
    foreach ($a in $pick) {
        $fi++; Show-Progress -Activity 'Force-installing' -Status ("{0}/{1}: {2}" -f $fi, @($pick).Count, $a.Name) -Percent ([int](($fi - 1) * 100 / [Math]::Max(1, @($pick).Count))) -Id 2
        Write-Host ""
        Write-Host " Force-installing $($a.Name)..." -ForegroundColor Cyan
        & winget install --id $a.Id --exact --force --silent --accept-source-agreements --accept-package-agreements
        $fRc = $LASTEXITCODE; Write-ItbHistory -Action 'Force install' -App @{ Name = $a.Name; ID = $a.Id; Type = 'Winget' } -Result (Get-ExitResult $fRc) -Code $fRc; $global:LASTEXITCODE = $fRc
        Show-Message "$($a.Id): winget exit code $LASTEXITCODE." $(if ($LASTEXITCODE -eq 0) { "Success" } else { "Warning" })
    }
    Complete-Progress -Id 2
    Wait-KeyPress
}

# Main-menu option [3]: winget upgrade --all, with retry and the user-scope second pass.
function Invoke-WingetUpgradeAll {
    $wArgs = @('upgrade', '--all', '--include-unknown', '--silent', '--accept-source-agreements', '--accept-package-agreements')
    while ($true) {
        Show-Header
        Show-PageTitle "UPDATE EVERYTHING - WINGET UPGRADE"
        Write-Host " Running: winget $($wArgs -join ' ')" -ForegroundColor Cyan
        Write-Host " This can take several minutes: winget shows the progress of each package below." -ForegroundColor DarkGray
        Write-Host ""
        $upT0 = [datetime]::UtcNow
        Show-Progress -Activity 'Updating all apps' -Status 'winget upgrade --all (see the output below)' -Id 2
        try { & winget @wArgs } finally { Complete-Progress -Id 2 }
        $upRc = $LASTEXITCODE
        Write-ItbHistory -Action 'Update all' -Result (Get-ExitResult $upRc) -Code $upRc
        $global:LASTEXITCODE = $upRc
        Write-Host ""
        Write-Host " Elapsed: $(Format-Elapsed ([datetime]::UtcNow - $upT0).TotalSeconds)" -ForegroundColor DarkGray
        Show-Message "Update pass finished (winget exit code $LASTEXITCODE)." "Info"
        Write-Host " If some app failed: 'service busy/unavailable' = temporary server problem" -ForegroundColor DarkGray
        Write-Host " (retry); 'user scope cannot be uninstalled as administrator' = installed" -ForegroundColor DarkGray
        Write-Host " for your user (portable apps): use the non-elevated pass." -ForegroundColor DarkGray
        Show-PageFooter "[R] Retry as Administrator`n[U] Second pass WITHOUT Administrator rights (new window)`n[A] Pending upgrades: pick and force-install (fixes 'No applicable upgrade found')`n[F] Force-install ONE app by Winget ID (for 'No applicable upgrade found')`n[V] Back"
        $k = (Read-Host).Trim().ToUpper()
        if ($k -eq "A") { Invoke-ForcePending; continue }
        if ($k -eq "F") {
            $fid = (Read-Host " Winget ID to force-install (ENTER = cancel)").Trim()
            if ($fid -match '^[A-Za-z0-9][\w.+\-]*$') {
                & winget install --id $fid --exact --force --silent --accept-source-agreements --accept-package-agreements
                Show-Message "Finished (winget exit code $LASTEXITCODE)." "Info"
                Wait-KeyPress
            }
            continue
        }
        if ($k -eq "U") { Start-UserScopeUpgrade; return }
        if ($k -ne "R") { return }
    }
}

# Type "GitHub": ID = "owner/repo" or "owner/repo|asset-pattern" (wildcards * ?). At install
# time the LATEST release is read from the GitHub API and the matching asset is downloaded,
# so the catalog never goes stale. Without a pattern: the first .msi, else .exe, preferring
# x64 names. The SHA-256 is taken from the asset "digest" the API publishes (when present).
# Returns @{ Url; Name; Tag; Sha256 } or throws.
function Resolve-GitHubAsset {
    param([string]$Spec)
    $repo, $pat = @("$Spec" -split '\|', 2)
    if ($repo -notmatch '^[A-Za-z0-9][\w.\-]*/[\w.\-]+$') { throw "invalid GitHub source '$Spec'" }
    $bytes = Get-RemoteBytes -Url "https://api.github.com/repos/$repo/releases/latest" -MaxBytes 4194304 -TimeoutSec 30
    $rel = (Convert-BytesToText $bytes) | ConvertFrom-Json
    $assets = @($rel.assets | Where-Object { $_.browser_download_url })
    if ($assets.Count -eq 0) { throw "the latest release of $repo ($($rel.tag_name)) has no downloadable files" }
    $pick = $null
    if ($pat) { $pick = @($assets | Where-Object { $_.name -like $pat }) | Select-Object -First 1 }
    else {
        foreach ($ext in '.msi', '.exe') {
            $c = @($assets | Where-Object { $_.name -like "*$ext" -and $_.name -notmatch '(?i)arm64|aarch64|symbols|debug' })
            $pref = @($c | Where-Object { $_.name -match '(?i)x64|amd64|win64|x86_64' })
            $pick = @($pref + $c) | Select-Object -First 1
            if ($pick) { break }
        }
    }
    if (-not $pick) { throw "no file of $repo $($rel.tag_name) matches '$(if ($pat) { $pat } else { '*.msi / *.exe' })'. Files: $((@($assets | ForEach-Object { $_.name }) | Select-Object -First 12) -join ', ')" }
    $sha = ""
    if ("$($pick.digest)" -match '^sha256:([0-9a-fA-F]{64})$') { $sha = $Matches[1].ToLowerInvariant() }
    return @{ Url = [string]$pick.browser_download_url; Name = [string]$pick.name; Tag = [string]$rel.tag_name; Sha256 = $sha }
}

# Extra winget arguments for a catalog type: MSStore apps are pinned to the msstore source.
# Winget apps keep the default sources (private / company winget sources keep working).
function Get-WingetSourceArgs {
    param([string]$Type)
    if ($Type -eq 'MSStore') { return @('--source', 'msstore') }
    return @()
}

# Installs a prerequisite, which may itself be a Winget package, a downloadable
# installer, or a remote script. $Prereq is a canonical hashtable {Type, ID, Params}
# as produced by ConvertTo-CanonicalPrereq. Does nothing if Type is "None".
function Install-Prerequisite {
    param([hashtable]$Prereq)

    if (-not $Prereq -or $Prereq.Type -eq "None" -or [string]::IsNullOrWhiteSpace("$($Prereq.ID)")) {
        return
    }

    Write-Host "    Prerequisite [$($Prereq.Type)]: $($Prereq.ID)" -ForegroundColor Yellow

    switch ($Prereq.Type) {
        "Winget" {
            winget install --id $Prereq.ID --exact --silent `
                --accept-source-agreements --accept-package-agreements 2>&1 | Out-Null
        }
        "Download" {
            [void](Invoke-DownloadedInstaller -Url $Prereq.ID -Params $Prereq.Params -Sha256 "$($Prereq.Sha256)")
        }
        "Script" {
            Invoke-RemoteScript -Url $Prereq.ID -Arguments $Prereq.Params | Out-Null
        }
    }
}

# Installs an app. Supports type "Winget" (by ID), "Download" (direct URL),
# and "Script" (fetches and runs a remote .ps1).
# $App is a canonical hashtable {Name, ID, Type, Category, Params, Prereq}.
function Install-App {
    param([hashtable]$App)

    Write-Host ""
    Write-Host " >> Installing: $($App.Name)" -ForegroundColor Green

    # Install the prerequisite if required (Winget / Download / Script)
    Install-Prerequisite -Prereq $App.Prereq

    if ($App.Type -eq "Download") {
        # Direct download: .exe / .msi / .msix chosen by the URL extension
        Write-Host "    Running silent installer ($(Get-InstallerKind $App.ID))..." -ForegroundColor Cyan
        if (Invoke-DownloadedInstaller -Url $App.ID -Params $App.Params -Sha256 "$($App.Sha256)") {
            Show-Message "Installed successfully: $($App.Name)" "Success"
            Write-ItbHistory -Action 'Install' -App $App -Result 'OK'
        } else { Write-ItbHistory -Action 'Install' -App $App -Result 'FAILED' -Detail 'installer failed or SHA-256 mismatch' }
    }
    elseif ($App.Type -eq "GitHub") {
        # Latest GitHub release asset (resolved now, verified with the published digest)
        try {
            Write-Host "    Looking up the latest release of $(($App.ID -split '\|')[0])..." -ForegroundColor Cyan
            $gh = Resolve-GitHubAsset -Spec $App.ID
            Write-Host "    Release $($gh.Tag): $($gh.Name)" -ForegroundColor Gray
            if (-not $gh.Sha256) { Write-Host "    (GitHub publishes no digest for this file: integrity not verified)" -ForegroundColor DarkYellow }
            if (Invoke-DownloadedInstaller -Url $gh.Url -Params $App.Params -Sha256 $gh.Sha256) {
                Show-Message "Installed successfully: $($App.Name) $($gh.Tag)" "Success"
                Write-ItbHistory -Action 'Install' -App $App -Result 'OK' -Detail "$($gh.Tag) $($gh.Name)"
            } else { Write-ItbHistory -Action 'Install' -App $App -Result 'FAILED' -Detail "$($gh.Tag) $($gh.Name)" }
        } catch { Show-Message "GitHub release lookup failed: $($_.Exception.Message)" "Error"; Write-ItbHistory -Action 'Install' -App $App -Result 'FAILED' -Detail $_.Exception.Message }
    }
    elseif ($App.Type -eq "Script") {
        # Remote install script (already vetted when it was added to the database)
        Write-Host "    Fetching and running remote script..." -ForegroundColor Cyan
        if (Invoke-RemoteScript -Url $App.ID -Arguments $App.Params) {
            Show-Message "Script executed: $($App.Name)" "Success"
            Write-ItbHistory -Action 'Install' -App $App -Result 'OK'
        } else { Write-ItbHistory -Action 'Install' -App $App -Result 'FAILED' }
    }
    else {
        # Installation via Winget (also covers MSStore). --exact: never a "closest match" package;
        # MSStore apps are pinned to the msstore source.
        $srcArgs = @(Get-WingetSourceArgs -Type $App.Type)
        winget install --id $App.ID --exact @srcArgs --silent `
            --accept-source-agreements --accept-package-agreements --include-unknown
        $wgRc = $LASTEXITCODE
        Write-ItbHistory -Action 'Install' -App $App -Result (Get-ExitResult $wgRc) -Code $wgRc
        $global:LASTEXITCODE = $wgRc

        if ($LASTEXITCODE -eq 0) {
            Show-Message "Installed successfully: $($App.Name)" "Success"
        }
        elseif ($LASTEXITCODE -eq -1978335189 -or $LASTEXITCODE -eq -1978335135) {
            # 0x8A15002B (no applicable upgrade) / 0x8A150061 (already installed): nothing to do
            Show-Message "Already installed (no changes): $($App.Name)" "Info"
        }
        else {
            Show-Message "Completed with exit code $LASTEXITCODE : $($App.Name)" "Warning"
        }
    }
}

# Uninstalls an app. For type "Download" it looks up the uninstaller in the Windows registry.
function Uninstall-App {
    param([hashtable]$App)

    Write-Host ""
    Write-Host " >> Uninstalling: $($App.Name)" -ForegroundColor Red

    if ($App.Type -eq "Download" -or $App.Type -eq "GitHub") {
        # Find the uninstaller in the Windows registry (32/64-bit + current user). Order of trust:
        #  1. UninstallMatch = MSI ProductCode {GUID}  -> msiexec /x {GUID} /qn (exact, safest)
        #  2. UninstallMatch = exact DisplayName (wildcards * ? allowed)
        #  3. no UninstallMatch -> DisplayName containing the app name; if several programs
        #     match, the user picks one (never "the first one" silently).
        $um = "$($App.UninstallMatch)".Trim()
        if ($um -match '^\{[0-9A-Fa-f\-]{36}\}$') {
            Write-Host "    Running: msiexec /x $um /qn /norestart" -ForegroundColor DarkGray
            $rc = (Start-Process -FilePath msiexec.exe -ArgumentList "/x $um /qn /norestart" -Wait -PassThru).ExitCode
            Write-ItbHistory -Action 'Uninstall' -App $App -Result (Get-ExitResult $rc) -Code $rc -Detail "msiexec /x $um"
            if (@(0, 3010, 1641) -contains $rc) { Show-Message "Uninstalled: $($App.Name)" "Success" }
            elseif ($rc -eq 1605) { Show-Message "Not found in Windows registry (ProductCode $um): $($App.Name)" "Warning" }
            else { Show-Message "Completed with exit code $rc : $($App.Name)" "Warning" }
            return
        }
        $regPaths = @(
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
            "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
        )
        $all = @(Get-ItemProperty $regPaths -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and ($_.UninstallString -or $_.QuietUninstallString) })
        $cands = if ($um) { @($all | Where-Object { $_.DisplayName -like $um }) }
                 else     { @($all | Where-Object { $_.DisplayName -like "*$($App.Name)*" }) }
        $cands = @($cands | Sort-Object DisplayName -Unique)
        $entry = $null
        if ($cands.Count -eq 1) { $entry = $cands[0] }
        elseif ($cands.Count -gt 1) {
            Write-Host "    Several installed programs match '$(if ($um) { $um } else { $App.Name })':" -ForegroundColor Yellow
            for ($k = 0; $k -lt $cands.Count; $k++) { Write-Host ("      [{0}] {1}  {2}" -f ($k + 1), $cands[$k].DisplayName, $cands[$k].DisplayVersion) -ForegroundColor White }
            Write-Host "    Tip: set 'Uninstall match' in the app (exact name or MSI ProductCode) to skip this question." -ForegroundColor DarkGray
            $pick = (Read-Host "    Number to uninstall (ENTER = cancel)").Trim()
            if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $cands.Count) { $entry = $cands[[int]$pick - 1] }
            else { Show-Message "Uninstall cancelled: $($App.Name)" "Warning"; return }
        }

        if ($entry) {
            # Prefer QuietUninstallString when available
            $cmd = if (-not [string]::IsNullOrWhiteSpace($entry.QuietUninstallString)) {
                $entry.QuietUninstallString
            } else {
                $entry.UninstallString
            }
            if ($cmd -and $cmd -match '(?i)msiexec' -and $cmd -notmatch '(?i)/(qn|quiet|passive)') {
                $cmd = ($cmd -replace '(?i)/I\s*\{', '/X{') + ' /qn /norestart'
            }
            if ($cmd) {
                Write-Host "    Uninstalling: $($entry.DisplayName)" -ForegroundColor Cyan
                Write-Host "    Running: $cmd" -ForegroundColor DarkGray
                cmd /c $cmd
                $unRc = $LASTEXITCODE
                Write-ItbHistory -Action 'Uninstall' -App $App -Result (Get-ExitResult $unRc) -Code $unRc -Detail "$($entry.DisplayName)"
                Show-Message "Uninstalled: $($App.Name)" "Success"
            }
            else {
                Show-Message "No uninstall string found in registry." "Error"
            }
        }
        else {
            Show-Message "Not found in Windows registry: $($App.Name)" "Warning"
        }
    }
    else {
        $srcArgs = @(Get-WingetSourceArgs -Type $App.Type)
        winget uninstall --id $App.ID --exact @srcArgs --silent --accept-source-agreements
        $wgRc = $LASTEXITCODE
        Write-ItbHistory -Action 'Uninstall' -App $App -Result (Get-ExitResult $wgRc) -Code $wgRc
        $global:LASTEXITCODE = $wgRc

        if ($LASTEXITCODE -eq 0) {
            Show-Message "Uninstalled: $($App.Name)" "Success"
        }
        else {
            Show-Message "Completed with exit code $LASTEXITCODE : $($App.Name)" "Warning"
        }
    }
}

# -----------------------------------------------------------------------------
# MENU: Select and Install Apps (multi-select with checkboxes)
# -----------------------------------------------------------------------------
function Show-InstallMenu {
    $items = Get-AppItems
    if ($items.Count -eq 0) {
        Show-Message "The database is empty. Add apps from Management." "Warning"
        Wait-KeyPress; return
    }

    $res = Invoke-SelectionMenu `
        -Title   "INSTALL APPLICATIONS" `
        -Items   $items `
        -Actions @(@{ Key="I"; Text="Install selected" }, @{ Key="R"; Text="Install selected on OTHER PCs (WinRM)" }) `
        -GroupByTag

    if ($res -and $res.Action -eq "R") {
        if ($res.Items.Count -eq 0) { Show-Message "You didn't select any app." "Warning"; Start-Sleep -Seconds 1; return }
        Show-RemoteDeployMenu -Apps $res.Items -Verb Install
        return
    }
    if ($res -and $res.Action -eq "I") {
        if ($res.Items.Count -eq 0) {
            Show-Message "You didn't select any app." "Warning"
            Start-Sleep -Seconds 1; return
        }
        Show-Header
        Show-PageTitle "INSTALLING $($res.Items.Count) APPLICATION(S)"
        Invoke-AppBatch -Verb Install -Apps $res.Items
        Wait-KeyPress
    }
}

# -----------------------------------------------------------------------------
# MENU: Select and Uninstall Apps
# -----------------------------------------------------------------------------
function Show-UninstallMenu {
    $items = Get-AppItems
    if ($items.Count -eq 0) {
        Show-Message "The database is empty." "Warning"
        Wait-KeyPress; return
    }

    $res = Invoke-SelectionMenu `
        -Title   "UNINSTALL APPLICATIONS" `
        -Items   $items `
        -Actions @(@{ Key="D"; Text="Uninstall selected" }, @{ Key="R"; Text="Uninstall selected on OTHER PCs (WinRM)" }) `
        -GroupByTag

    if ($res -and $res.Action -eq "R") {
        if ($res.Items.Count -eq 0) { Show-Message "You didn't select any app." "Warning"; Start-Sleep -Seconds 1; return }
        Show-RemoteDeployMenu -Apps $res.Items -Verb Uninstall
        return
    }
    if ($res -and $res.Action -eq "D") {
        if ($res.Items.Count -eq 0) {
            Show-Message "You didn't select any app." "Warning"
            Start-Sleep -Seconds 1; return
        }
        # Explicit confirmation screen before uninstalling
        Show-Header
        Show-PageTitle "CONFIRM UNINSTALL"
        Write-Host " The following $($res.Items.Count) application(s) will be uninstalled:" -ForegroundColor Red
        foreach ($app in $res.Items) {
            Write-Host "   - $($app.Name)  [$($app.Type)]" -ForegroundColor White
        }
        Write-Host ""
        $confirm = (Read-Host " Type YES to confirm").Trim().ToUpper()
        if ($confirm -eq "YES") {
            Show-Header
            Show-PageTitle "UNINSTALLING $($res.Items.Count) APPLICATION(S)"
            Invoke-AppBatch -Verb Uninstall -Apps $res.Items
            Wait-KeyPress
        }
    }
}

# -----------------------------------------------------------------------------
# MENU: Install an entire category (every app in one category)
# -----------------------------------------------------------------------------
function Show-InstallCategoryMenu {
    do {
        $cats = @(Get-Categories)
        if ($cats.Count -eq 0) {
            Show-Message "No categories defined." "Warning"
            Wait-KeyPress; return
        }

        Show-Header
        Show-PageTitle "INSTALL ENTIRE CATEGORY"
        for ($i = 0; $i -lt $cats.Count; $i++) {
            $cnt = @($script:AppsConfig | Where-Object { $_.Category -eq $cats[$i] }).Count
            Write-Host "   $($i+1). $($cats[$i])  ($cnt app$(if($cnt -ne 1){'s'}))" -ForegroundColor White
        }
        Show-PageFooter "[No.] Select category`n[V] Back"

        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }

        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $cats.Count) {
                $cat          = $cats[$n - 1]
                $appsToInstall = @($script:AppsConfig | Where-Object { $_.Category -eq $cat })

                Show-Header
                Show-PageTitle "INSTALLING CATEGORY: $cat  ($($appsToInstall.Count) apps)"
                Invoke-AppBatch -Verb Install -Apps $appsToInstall
                Wait-KeyPress
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# MENU: Install from a Pack (shows contents grouped by category)
# -----------------------------------------------------------------------------
function Show-InstallFromPackMenu {
    do {
        if ($script:AppLists.Count -eq 0) {
            Show-Message "No packs defined. Create them from Catalog and data > Packs." "Warning"
            Wait-KeyPress; return
        }

        Show-Header
        Show-PageTitle "INSTALL FROM PACK"
        for ($i = 0; $i -lt $script:AppLists.Count; $i++) {
            $cnt = $script:AppLists[$i].Apps.Count
            Write-Host "   $($i+1). $($script:AppLists[$i].Name)  ($cnt app$(if($cnt -ne 1){'s'}))" -ForegroundColor White
        }
        Show-PageFooter "[No.] Select pack`n[V] Back"

        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }

        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $script:AppLists.Count) {
                $pack = $script:AppLists[$n - 1]

                Show-Header
                Show-PageTitle "PACK: $($pack.Name)  ($($pack.Apps.Count) apps)"

                # Show contents grouped by category
                $cats = @($pack.Apps | ForEach-Object { $_.Category } | Sort-Object -Unique)
                foreach ($cat in $cats) {
                    Write-Host " --- $cat ---" -ForegroundColor Cyan
                    foreach ($a in @($pack.Apps | Where-Object { $_.Category -eq $cat })) {
                        Write-Host "   - $($a.Name)" -ForegroundColor White
                    }
                    Write-Host ""
                }

                Show-PageFooter "[I] Install entire pack`n[V] Cancel"
                if ((Read-Host).Trim().ToUpper() -eq "I") {
                    Show-Header
                    Show-PageTitle "INSTALLING PACK: $($pack.Name)"
                    Invoke-AppBatch -Verb Install -Apps $pack.Apps
                    Wait-KeyPress
                }
            }
        }
    } while ($true)
}

# -----------------------------------------------------------------------------
# MENU: Uninstall from a Pack
# -----------------------------------------------------------------------------
function Show-UninstallFromPackMenu {
    do {
        if ($script:AppLists.Count -eq 0) {
            Show-Message "No packs defined." "Warning"
            Wait-KeyPress; return
        }

        Show-Header
        Show-PageTitle "UNINSTALL FROM PACK"
        for ($i = 0; $i -lt $script:AppLists.Count; $i++) {
            $cnt = $script:AppLists[$i].Apps.Count
            Write-Host "   $($i+1). $($script:AppLists[$i].Name)  ($cnt app$(if($cnt -ne 1){'s'}))" -ForegroundColor White
        }
        Show-PageFooter "[No.] Select pack`n[V] Back"

        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }

        if ($inp -match '^\d+$') {
            $n = [int]$inp
            if ($n -ge 1 -and $n -le $script:AppLists.Count) {
                $pack = $script:AppLists[$n - 1]

                Show-Header
                Show-PageTitle "PACK: $($pack.Name)  ($($pack.Apps.Count) apps)"

                $cats = @($pack.Apps | ForEach-Object { $_.Category } | Sort-Object -Unique)
                foreach ($cat in $cats) {
                    Write-Host " --- $cat ---" -ForegroundColor Cyan
                    foreach ($a in @($pack.Apps | Where-Object { $_.Category -eq $cat })) {
                        Write-Host "   - $($a.Name)" -ForegroundColor White
                    }
                    Write-Host ""
                }

                Show-PageFooter "[D] Uninstall entire pack`n[V] Cancel"
                if ((Read-Host).Trim().ToUpper() -eq "D") {
                    $confirm = (Read-Host " Are you sure? Type YES to confirm").Trim().ToUpper()
                    if ($confirm -eq "YES") {
                        Show-Header
                        Show-PageTitle "UNINSTALLING PACK: $($pack.Name)"
                        Invoke-AppBatch -Verb Uninstall -Apps $pack.Apps
                        Wait-KeyPress
                    }
                }
            }
        }
    } while ($true)
}

