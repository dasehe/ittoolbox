# ============================================================================
# MODULE 14: REMOTE CATALOG SYNC
#
# ConvertFrom-CatalogObject -> parses + validates a catalog (new format, old exports, a
#                              single pack, or a bare array of apps)
# Get-AppDiff / Get-PackSignature / Get-CatalogPlan
#                           -> compares the catalog with this PC: new / changed / same /
#                              local-only, for apps AND packs (matched by ID / by name)
# Get-AppRiskTag            -> [SCRIPT] [DL] [HTTP] flags shown next to risky entries
# Confirm-ActionScripts     -> every remote .ps1 that would be added is previewed and must be
#                              trusted by you (once per URL per session) or it is skipped
# Invoke-CatalogApply       -> applies a prepared set of actions to the in-memory database
# Invoke-CatalogSync        -> the complete flow: download -> verify -> preview -> choose how
#                              to merge -> confirm -> apply -> save
# Show-SyncMenu             -> the menu (default source, other URL / file, settings, certificates)
#
# MERGE MODES
#   [A] Add new only            safest: nothing you already have is touched
#   [U] Add new + update        entries with the same ID take the catalog's values
#   [P] Pick one by one         checkbox list of every new / changed item
#   [M] Mirror                  your database becomes identical to the catalog; what is not in
#                               it is removed (needs typing MIRROR)
# Apps are matched by ID (case-insensitive), packs by name.
# ============================================================================

$CATALOG_MAX_APPS  = 2000
$CATALOG_MAX_LISTS = 200

# Converts a 'winget export' JSON into raw catalog apps + a pack name.
function ConvertFrom-WingetExport {
    param([object]$Json)
    $apps = @()
    foreach ($src in @($Json.Sources)) {
        $sn = "$($src.SourceDetails.Name)".ToLowerInvariant()
        foreach ($pk in @($src.Packages)) {
            $id = ConvertTo-SafeText $pk.PackageIdentifier 200
            if (-not $id) { continue }
            $tp = if ($sn -eq 'msstore' -or $id -match '^(9|XP)[A-Z0-9]{9,12}$') { 'MSStore' } else { 'Winget' }
            $nm = if ($tp -eq 'Winget' -and $id.Contains('.')) { ($id -split '\.', 2)[1] -replace '\.', ' ' } else { $id }
            $apps += [pscustomobject]@{ Name = $nm; ID = $id; Type = $tp; Category = 'Imported (winget export)'; Params = ''; Prereq = $null; Description = '' }
        }
    }
    $d = if ($Json.CreationDate -is [datetime]) { $Json.CreationDate.ToString('yyyy-MM-dd') } else { ConvertTo-SafeText $Json.CreationDate 40 }
    if ($d -match '^(\d{4}-\d{2}-\d{2})') { $d = $Matches[1] } elseif (-not $d) { $d = (Get-Date -Format 'yyyy-MM-dd') }
    return @{ Apps = $apps; PackName = "winget export $d" }
}

# Parses a catalog object (result of ConvertFrom-Json) into a validated structure:
#   @{ Ok; Error; Meta; HasApps; HasLists; Apps; Lists; Invalid; Duplicates }
# Apps / pack apps are normalized and validated (type, ID/URL format); invalid ones are
# dropped and listed in .Invalid - they are never applied.
function ConvertFrom-CatalogObject {
    param([object]$Json)

    $res = @{
        Ok = $false; Error = ""; Meta = @{}; HasApps = $false; HasLists = $false
        Apps = @(); Lists = @(); Invalid = @(); Duplicates = 0
    }
    if ($null -eq $Json) { $res.Error = "the file is empty."; return $res }

    $rawApps = @(); $rawLists = @()

    if ($Json -isnot [System.Management.Automation.PSCustomObject]) {
        # A bare JSON array of apps
        $rawApps = @($Json); $res.HasApps = $true
    }
    else {
        $props = @($Json.PSObject.Properties.Name)

        if (($props -contains "Format") -and (@("ITToolBoxDB","AppManagerDB") -notcontains "$($Json.Format)")) {
            $res.Error = "its 'Format' is '$(ConvertTo-SafeText $Json.Format 40)', not 'ITToolBoxDB'."
            return $res
        }
        if ($props -contains "SchemaVersion") {
            $sv = 0
            if ([int]::TryParse("$($Json.SchemaVersion)", [ref]$sv) -and $sv -gt 1) {
                $res.Meta.SchemaWarning = "Catalog schema v$sv is newer than this script understands (v1): unknown fields are ignored."
            }
        }
        if ($props -contains "ExportVersion") { $res.Meta.ExportVersion = ConvertTo-SafeText $Json.ExportVersion 20 }
        if ($props -contains "ExportDate")    { $res.Meta.ExportDate    = ConvertTo-SafeText $Json.ExportDate 30 }

        if ($props -contains "AppsConfig") { $rawApps  = @($Json.AppsConfig); $res.HasApps  = $true }
        if     ($props -contains "Lists")  { $rawLists = @($Json.Lists);      $res.HasLists = $true }
        elseif ($props -contains "List")   { $rawLists = @($Json.List);       $res.HasLists = $true }

        # 'winget export -o file.json' (v4.15.0): every package becomes a catalog app (category
        # "Imported (winget export)") and the whole set also a pack, ready to reinstall elsewhere.
        if (-not $res.HasApps -and ($props -contains "Sources") -and @($Json.Sources | Where-Object { $_.Packages }).Count -gt 0) {
            $we = ConvertFrom-WingetExport -Json $Json
            $rawApps = @($we.Apps); $res.HasApps = $true
            if ($we.Apps.Count -gt 0) { $rawLists = @([pscustomobject]@{ Name = $we.PackName; Apps = @($we.Apps) }); $res.HasLists = $true }
            $res.Meta.WingetExport = $true
        }

        if (-not $res.HasApps -and -not $res.HasLists) {
            if ($props -contains "ID") { $rawApps = @($Json); $res.HasApps = $true }   # a single bare app
            else { $res.Error = "it has no 'AppsConfig' or 'Lists' section."; return $res }
        }
    }

    if ($rawApps.Count -gt $CATALOG_MAX_APPS)   { $res.Error = "too many apps ($($rawApps.Count); the limit is $CATALOG_MAX_APPS)."; return $res }
    if ($rawLists.Count -gt $CATALOG_MAX_LISTS) { $res.Error = "too many packs ($($rawLists.Count); the limit is $CATALOG_MAX_LISTS)."; return $res }

    $conv = Convert-RawAppList -Raw $rawApps -Context "app"
    $res.Apps       = @($conv.Valid)
    $res.Invalid   += @($conv.Invalid)
    $res.Duplicates = $conv.Duplicates

    $seenPack = @{}
    foreach ($p in $rawLists) {
        if ($null -eq $p) { continue }
        if ($p -isnot [System.Management.Automation.PSCustomObject]) { $res.Invalid += "pack: not an object"; continue }
        $pn = ConvertTo-SafeText $p.Name 100
        if ([string]::IsNullOrWhiteSpace($pn)) { $res.Invalid += "pack without a name (skipped)"; continue }
        $pk = $pn.ToLowerInvariant()
        if ($seenPack.ContainsKey($pk)) { $res.Invalid += "pack '$pn': duplicated name (skipped)"; continue }
        $seenPack[$pk] = $true

        $pc = Convert-RawAppList -Raw @($p.Apps) -Context "pack '$pn'"
        foreach ($m in $pc.Invalid) { $res.Invalid += "pack '$pn' / $m" }
        $res.Lists += @{ Name = $pn; Apps = @($pc.Valid) }
    }

    $res.Ok = $true
    return $res
}

# Which fields differ between the local app and the catalog's version of it.
function Get-AppDiff {
    param([hashtable]$Local, [hashtable]$Remote)
    $d = @()
    if ($Local.Name     -cne $Remote.Name)     { $d += "name" }
    if ($Local.Category -cne $Remote.Category) { $d += "category" }
    if ($Local.Type     -cne $Remote.Type)     { $d += "type" }
    if ($Local.Params   -cne $Remote.Params)   { $d += "parameters" }
    # An older catalog without descriptions never blanks the local ones
    if ("$($Remote.Description)" -and ("$($Local.Description)" -cne "$($Remote.Description)")) { $d += "description" }
    if (($Local.Prereq.Type   -cne $Remote.Prereq.Type) -or
        ($Local.Prereq.ID     -cne $Remote.Prereq.ID)   -or
        ($Local.Prereq.Params -cne $Remote.Prereq.Params) -or
        ("$($Local.Prereq.Sha256)" -cne "$($Remote.Prereq.Sha256)")) { $d += "prerequisite" }
    if ("$($Remote.Sha256)" -and ("$($Local.Sha256)" -cne "$($Remote.Sha256)")) { $d += "SHA-256" }
    if ("$($Remote.UninstallMatch)" -and ("$($Local.UninstallMatch)" -cne "$($Remote.UninstallMatch)")) { $d += "uninstall match" }
    return @($d)
}

# A comparable text fingerprint of a pack's contents (order-insensitive).
function Get-PackSignature {
    param([hashtable]$Pack)
    # The description is informative only: it does not make a pack "different"
    $lines = @(@($Pack.Apps) | Sort-Object { $_.ID.ToLowerInvariant() } | ForEach-Object { $c = Copy-App $_; $c.Description = ""; ConvertTo-AppLiteral $c })
    return ($lines -join "`n")
}

# Compares a validated catalog with this PC's database.
function Get-CatalogPlan {
    param([hashtable]$Catalog)

    $plan = @{
        NewApps = @(); ChangedApps = @(); SameApps = 0; LocalOnlyApps = @()
        NewPacks = @(); ChangedPacks = @(); SamePacks = 0; LocalOnlyPacks = @()
    }

    $localById = @{}
    foreach ($a in $script:AppsConfig) { $localById[$a.ID.ToLowerInvariant()] = $a }

    $remoteIds = @{}
    foreach ($ra in $Catalog.Apps) {
        $k = $ra.ID.ToLowerInvariant()
        $remoteIds[$k] = $true
        if (-not $localById.ContainsKey($k)) { $plan.NewApps += $ra; continue }
        $diff = @(Get-AppDiff -Local $localById[$k] -Remote $ra)
        if ($diff.Count -gt 0) {
            $plan.ChangedApps += @{ Local = $localById[$k]; Remote = $ra; Diff = $diff }
        } else { $plan.SameApps++ }
    }
    if ($Catalog.HasApps) {
        foreach ($a in $script:AppsConfig) {
            if (-not $remoteIds.ContainsKey($a.ID.ToLowerInvariant())) { $plan.LocalOnlyApps += $a }
        }
    }

    $localPacks = @{}
    foreach ($p in $script:AppLists) { $localPacks[$p.Name.ToLowerInvariant()] = $p }
    $remotePackNames = @{}
    foreach ($rp in $Catalog.Lists) {
        $k = $rp.Name.ToLowerInvariant()
        $remotePackNames[$k] = $true
        if (-not $localPacks.ContainsKey($k)) { $plan.NewPacks += $rp; continue }
        if ((Get-PackSignature $localPacks[$k]) -cne (Get-PackSignature $rp)) {
            $plan.ChangedPacks += @{ Local = $localPacks[$k]; Remote = $rp }
        } else { $plan.SamePacks++ }
    }
    if ($Catalog.HasLists) {
        foreach ($p in $script:AppLists) {
            if (-not $remotePackNames.ContainsKey($p.Name.ToLowerInvariant())) { $plan.LocalOnlyPacks += $p }
        }
    }
    return $plan
}

# Remote .ps1 URLs an app would execute (the app itself and/or its prerequisite).
function Get-AppScriptUrls {
    param([hashtable]$App)
    $u = [System.Collections.Generic.List[object]]::new()
    if ($App.Type -eq "Script")         { $u.Add($App.ID) }
    if ($App.Prereq.Type -eq "Script")  { $u.Add($App.Prereq.ID) }
    return @($u)
}

# Short risk flags for lists: [SCRIPT] runs a remote .ps1, [DL] runs a downloaded installer,
# [HTTP] downloads over an unencrypted connection.
function Get-AppRiskTag {
    param([hashtable]$App)
    # same result as before, without growing arrays or pipelines (called for every app on every UI refresh)
    $pt = if ($App.Prereq) { "$($App.Prereq.Type)" } else { '' }
    $dl = $false; $http = $false
    if ($App.Type -eq "Download") { $dl = $true; if ("$($App.ID)" -match '^http://') { $http = $true } }
    if ($App.Type -eq "GitHub")   { $dl = $true }
    if ($pt -eq "Download")       { $dl = $true; if ("$($App.Prereq.ID)" -match '^http://') { $http = $true } }
    $t = @(); if ($App.Type -eq "Script" -or $pt -eq "Script") { $t += "SCRIPT" }
    if ($dl) { $t += "DL" }; if ($http) { $t += "HTTP" }
    return ($t -join " ")
}

# Makes sure every remote script that is about to enter the database has been reviewed by
# the user. Returns the actions without the apps whose script was not trusted, plus a count:
#   @{ Actions = <filtered>; Skipped = <n> }
function Confirm-ActionScripts {
    param([hashtable]$Act)

    # Collect every app that will be added/updated (directly or inside a pack)
    $cands = @()
    $cands += @($Act.AddApps)
    $cands += @(@($Act.UpdateApps) | ForEach-Object { $_.Remote })
    foreach ($p in @($Act.AddPacks))     { $cands += @($p.Apps) }
    foreach ($p in @($Act.ReplacePacks)) { $cands += @($p.Apps) }

    $urls = @($cands | ForEach-Object { Get-AppScriptUrls $_ } | Where-Object { $_ } |
              Sort-Object -Unique)

    if ($urls.Count -gt 0) {
        Show-Header
        Show-PageTitle "REMOTE SCRIPTS IN THIS CATALOG"
        Write-Host " $($urls.Count) remote PowerShell script(s) would run as Administrator when" -ForegroundColor Yellow
        Write-Host " the matching apps are installed. Each one is shown to you now; any" -ForegroundColor Yellow
        Write-Host " script you do not trust is skipped together with the app that uses it." -ForegroundColor Yellow
        foreach ($u in $urls) { Write-Host "   - $u" -ForegroundColor White }
        Wait-KeyPress

        foreach ($u in $urls) {
            if (-not $script:ScriptTrustCache.ContainsKey($u)) {
                $script:ScriptTrustCache[$u] = [bool](Confirm-RemoteScriptTrust -Url $u)
            }
        }
    }

    $skipped = 0
    $isOk = {
        param($app)
        foreach ($u in (Get-AppScriptUrls $app)) {
            if (-not $script:ScriptTrustCache[$u]) { return $false }
        }
        return $true
    }

    $out = @{ AddApps = @(); UpdateApps = @(); DeleteApps = @($Act.DeleteApps)
              AddPacks = @(); ReplacePacks = @(); DeletePacks = @($Act.DeletePacks) }

    foreach ($a in @($Act.AddApps)) {
        if (& $isOk $a) { $out.AddApps += $a } else { $skipped++ }
    }
    foreach ($u in @($Act.UpdateApps)) {
        if (& $isOk $u.Remote) { $out.UpdateApps += $u } else { $skipped++ }
    }
    foreach ($p in @($Act.AddPacks)) {
        $keep = @(@($p.Apps) | Where-Object { & $isOk $_ })
        $skipped += (@($p.Apps).Count - $keep.Count)
        $out.AddPacks += @{ Name = $p.Name; Apps = $keep }
    }
    foreach ($p in @($Act.ReplacePacks)) {
        $keep = @(@($p.Apps) | Where-Object { & $isOk $_ })
        $skipped += (@($p.Apps).Count - $keep.Count)
        $out.ReplacePacks += @{ Name = $p.Name; Apps = $keep }
    }
    return @{ Actions = $out; Skipped = $skipped }
}

# Applies prepared actions to the in-memory database (no saving here).
function Invoke-CatalogApply {
    param([hashtable]$Act)

    foreach ($a in @($Act.AddApps)) { $script:AppsConfig += (Copy-App $a) }

    foreach ($u in @($Act.UpdateApps)) {
        $t = $u.Local            # reference to the entry inside $script:AppsConfig
        $r = $u.Remote
        $t.Name = $r.Name; $t.Category = $r.Category; $t.Type = $r.Type; $t.Params = $r.Params
        $t.Prereq = (Copy-Prereq $r.Prereq)
        if ("$($r.Description)") { $t.Description = "$($r.Description)" }
        if ("$($r.Sha256)") { $t.Sha256 = "$($r.Sha256)" }
        if ("$($r.UninstallMatch)") { $t.UninstallMatch = "$($r.UninstallMatch)" }
    }

    if (@($Act.DeleteApps).Count -gt 0) {
        $ids = @(@($Act.DeleteApps) | ForEach-Object { $_.ID.ToLowerInvariant() })
        $script:AppsConfig = @($script:AppsConfig | Where-Object { $ids -notcontains $_.ID.ToLowerInvariant() })
    }

    $dropNames = @()
    $dropNames += @(@($Act.ReplacePacks) | ForEach-Object { $_.Name.ToLowerInvariant() })
    $dropNames += @(@($Act.DeletePacks)  | ForEach-Object { $_.Name.ToLowerInvariant() })
    if ($dropNames.Count -gt 0) {
        $script:AppLists = @($script:AppLists | Where-Object { $dropNames -notcontains $_.Name.ToLowerInvariant() })
    }
    foreach ($p in @($Act.ReplacePacks) + @($Act.AddPacks)) {
        if ($null -eq $p) { continue }
        $script:AppLists += @{ Name = $p.Name; Apps = @(@($p.Apps) | ForEach-Object { Copy-App $_ }) }
    }
}

# True when the URL looks like a Nextcloud/ownCloud share page (.../s/<token>, any token).
function Test-ShareLikeUrl {
    param([string]$Url)
    return [bool](Get-ShareDirectUrl -Url $Url)
}

# Explains why a server certificate was rejected (details in $Failure, captured by Module 8)
# and offers to trust THAT EXACT certificate, pinned by its SHA-256 fingerprint for that
# host:port. Returns $true when the pin was stored (the caller should retry the download).
function Confirm-PinCertificate {
    param([hashtable]$Failure)

    Write-Host ""
    Show-Message "The server's HTTPS certificate was rejected by Windows:" "Warning"
    Write-Host "   Server      : $($Failure.HostPort)" -ForegroundColor White
    Write-Host "   Problem     : $($Failure.Errors)"   -ForegroundColor Yellow
    if ($Failure.Subject)   { Write-Host "   Subject     : $($Failure.Subject)" -ForegroundColor Gray }
    if ($Failure.Issuer)    { Write-Host "   Issuer      : $($Failure.Issuer)"  -ForegroundColor Gray }
    if ($Failure.NotBefore) { Write-Host "   Valid       : $($Failure.NotBefore)  to  $($Failure.NotAfter)" -ForegroundColor Gray }
    Write-Host "   SHA-256     : $($Failure.Sha256)" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "   Typical causes: a self-signed certificate, an expired one, or one issued for" -ForegroundColor DarkGray
    Write-Host "   another name (the QNAP/Nextcloud app on that port has its own certificate)." -ForegroundColor DarkGray
    Write-Host ""
    Write-Host " Best fix: install a valid certificate on the server. Alternatively you can trust" -ForegroundColor Gray
    Write-Host " THIS exact certificate: ITToolBox stores its fingerprint and accepts only a" -ForegroundColor Gray
    Write-Host " certificate with that same fingerprint for $($Failure.HostPort) (any other one is" -ForegroundColor Gray
    Write-Host " rejected). Compare the SHA-256 above with the one shown by your own server" -ForegroundColor Gray
    Write-Host " (browser > certificate details) BEFORE accepting." -ForegroundColor Gray
    Write-Host ""
    $c = (Read-Host " Trust this certificate for $($Failure.HostPort)? Type YES").Trim().ToUpper()
    if ($c -ne "YES") { return $false }
    if (-not $Failure.Sha256 -or $Failure.Sha256 -notmatch '^[0-9a-f]{64}$') {
        Show-Message "The certificate fingerprint could not be read - cannot pin it." "Error"
        return $false
    }
    $entry = "$($Failure.HostPort)|$($Failure.Sha256)"
    $script:SyncSettings.PinnedCerts = @(@($entry) + @($script:SyncSettings.PinnedCerts |
        Where-Object { $_ -and -not $_.StartsWith("$($Failure.HostPort)|") }))
    [void](Save-SyncConfigToScript)
    Show-Message "Certificate pinned for $($Failure.HostPort)." "Success"
    return $true
}

# Prints "  - Name  [flags]" lines, at most $Max of them.
function Write-PlanLines {
    param([object[]]$Lines, [int]$Max = 12, [string]$Color = "White")
    $n = 0
    foreach ($l in $Lines) {
        if ($n -ge $Max) {
            Write-Host "     ... and $($Lines.Count - $Max) more (use [P] to browse them all)" -ForegroundColor DarkGray
            break
        }
        Write-Host "     $l" -ForegroundColor $Color
        $n++
    }
}

# THE complete flow. $Source = @{Kind; Value; Secure} from Resolve-CatalogSource.
# Returns $true when the database was changed.
function Invoke-CatalogSync {
    param([hashtable]$Source)

    Show-Header
    Show-PageTitle "REMOTE CATALOG SYNC"
    Write-Host " Source: $($Source.Value)" -ForegroundColor Cyan
    if ($Source.Note) { Show-Message $Source.Note "Info" }
    Write-Host ""

    # --- 1. Plain-HTTP warning + optional integrity check ---------------------------
    $expected = ""
    if ($Source.Kind -eq "Url" -and -not $Source.Secure) {
        Show-Message "This source uses plain HTTP (no encryption, no authentication)." "Warning"
        Write-Host "   Anyone on the network path could alter the catalog in transit, and the" -ForegroundColor Yellow
        Write-Host "   apps it lists are installed silently with Administrator rights." -ForegroundColor Yellow
        Write-Host "   Safest: serve the file over HTTPS, or paste the SHA-256 that the catalog's" -ForegroundColor Gray
        Write-Host "   owner published and the download will be verified against it." -ForegroundColor Gray
        Write-Host ""
        $expected = (Read-Host " Expected SHA-256 (ENTER = skip verification)").Trim().ToLowerInvariant()
        if ($expected -and $expected -notmatch '^[0-9a-f]{64}$') {
            Show-Message "That is not a valid SHA-256 (64 hex characters). Nothing was changed." "Error"
            Wait-KeyPress; return $false
        }
        Write-Host ""
    }

    # --- 2. Download (+ one retry for a share page, + certificate pinning) ------------------
    $tries = 0
    $bytes = $null; $hash = ""; $text = ""
    while ($true) {
        $tries++
        Write-Host " Reading catalog..." -ForegroundColor Cyan
        $bytes = Get-CatalogBytes -Source $Source
        if ($null -eq $bytes) {
            if ($script:LastCertFailure -and $tries -lt 3 -and (Confirm-PinCertificate -Failure $script:LastCertFailure)) {
                Write-Host ""; continue
            }
            Wait-KeyPress; return $false
        }
        if ($bytes.Length -eq 0) {
            Show-Message "The catalog is empty. Nothing was changed." "Error"
            Wait-KeyPress; return $false
        }
        $hash = Get-Sha256Hex -Bytes $bytes
        if ($expected -and $hash -ne $expected) {
            Show-Message "SHA-256 MISMATCH - the catalog is not the file its owner published." "Error"
            Write-Host "   Expected : $expected" -ForegroundColor Gray
            Write-Host "   Received : $hash"     -ForegroundColor Gray
            Show-Message "Nothing was changed." "Info"
            Wait-KeyPress; return $false
        }

        # --- 3. Is it JSON at all? ----------------------------------------------------
        $text  = Convert-BytesToText $bytes
        $first = $text.TrimStart()
        if ($first.Length -gt 0 -and ($first[0] -eq '{' -or $first[0] -eq '[')) { break }

        # HTML instead of JSON: a Nextcloud/ownCloud share page? retry once with /download
        if ($tries -lt 3 -and $Source.Kind -eq "Url" -and -not $Source.Note -and (Test-ShareLikeUrl $Source.Value)) {
            $Source = @{
                Kind = "Url"; Value = (Get-ShareDirectUrl -Url $Source.Value); Secure = $Source.Secure
                Note = "That address returned a web page; retrying with the share's direct download address (/download)."
            }
            Show-Message $Source.Note "Info"
            Write-Host " Source: $($Source.Value)" -ForegroundColor Cyan
            continue
        }
        Show-Message "The source did not return JSON (wrong URL? it looks like a web page)." "Error"
        if ($Source.Kind -eq "Url") {
            Write-Host "   Nextcloud/ownCloud: use the public share link (.../s/<token>). Shares protected" -ForegroundColor Yellow
            Write-Host "   by a password, or with 'Hide download' enabled, cannot be downloaded directly." -ForegroundColor Yellow
            Write-Host "   Google Drive / OneDrive / Dropbox: share the file as 'Anyone with the link' (viewer)." -ForegroundColor Yellow
        }
        Wait-KeyPress; return $false
    }

    try { $json = $text | ConvertFrom-Json }
    catch {
        Show-Message "Invalid JSON: $($_.Exception.Message)" "Error"
        Wait-KeyPress; return $false
    }
    $cat = ConvertFrom-CatalogObject -Json $json
    if (-not $cat.Ok) {
        Show-Message "Not a usable ITToolBox catalog: $($cat.Error)" "Error"
        Wait-KeyPress; return $false
    }
    $plan = Get-CatalogPlan -Catalog $cat

    # --- 4. Preview ----------------------------------------------------------------------
    Show-Header
    Show-PageTitle "SYNC PREVIEW"
    Write-Host " Source   : $($Source.Value)" -ForegroundColor White
    Write-Host " SHA-256  : $hash" -ForegroundColor DarkGray
    if ($cat.Meta.ExportVersion -or $cat.Meta.ExportDate) {
        Write-Host " Exported : $($cat.Meta.ExportDate)  (ITToolBox v$($cat.Meta.ExportVersion))" -ForegroundColor DarkGray
    }
    if ($cat.Meta.SchemaWarning) { Show-Message $cat.Meta.SchemaWarning "Warning" }
    if ($hash -eq $script:SyncSettings.LastHash -and $Source.Value -eq $script:SyncSettings.LastUrl) {
        Show-Message "Identical to the catalog applied on $($script:SyncSettings.LastSync)." "Info"
    }
    Write-Host ""
    Write-Host " Catalog contains $($cat.Apps.Count) app(s) and $($cat.Lists.Count) pack(s)." -ForegroundColor White
    if ($cat.Duplicates -gt 0) { Write-Host " $($cat.Duplicates) duplicate entr$(if($cat.Duplicates -eq 1){'y'}else{'ies'}) ignored." -ForegroundColor DarkGray }
    if ($cat.Invalid.Count -gt 0) {
        Show-Message "$($cat.Invalid.Count) invalid entr$(if($cat.Invalid.Count -eq 1){'y'}else{'ies'}) rejected (never applied):" "Warning"
        Write-PlanLines -Lines @($cat.Invalid | ForEach-Object { "x $_" }) -Max 6 -Color Yellow
    }
    Show-Separator

    $nNew = $plan.NewApps.Count; $nChg = $plan.ChangedApps.Count; $nLoc = $plan.LocalOnlyApps.Count
    $pNew = $plan.NewPacks.Count; $pChg = $plan.ChangedPacks.Count; $pLoc = $plan.LocalOnlyPacks.Count

    Write-Host " APPS   new: $nNew   changed: $nChg   identical: $($plan.SameApps)   only on this PC: $nLoc" -ForegroundColor White
    Write-Host " PACKS  new: $pNew   changed: $pChg   identical: $($plan.SamePacks)   only on this PC: $pLoc" -ForegroundColor White
    Write-Host ""

    if ($nNew -gt 0) {
        Write-Host "   NEW apps" -ForegroundColor Green
        Write-PlanLines -Lines @($plan.NewApps | Sort-Object Category, Name | ForEach-Object {
            $tag = Get-AppRiskTag $_
            "+ $($_.Name)  ($($_.Category))" + $(if ($tag) { "  [$tag]" } else { "" })
        }) -Color Green
    }
    if ($nChg -gt 0) {
        Write-Host "   CHANGED apps" -ForegroundColor Yellow
        Write-PlanLines -Lines @($plan.ChangedApps | ForEach-Object {
            $tag = Get-AppRiskTag $_.Remote
            "~ $($_.Remote.Name)  [changes: $($_.Diff -join ', ')]" + $(if ($tag) { "  [$tag]" } else { "" })
        }) -Color Yellow
    }
    if ($pNew -gt 0) {
        Write-Host "   NEW packs" -ForegroundColor Green
        Write-PlanLines -Lines @($plan.NewPacks | ForEach-Object { "+ $($_.Name)  ($(@($_.Apps).Count) apps)" }) -Color Green
    }
    if ($pChg -gt 0) {
        Write-Host "   CHANGED packs" -ForegroundColor Yellow
        Write-PlanLines -Lines @($plan.ChangedPacks | ForEach-Object { "~ $($_.Remote.Name)  ($(@($_.Remote.Apps).Count) apps)" }) -Color Yellow
    }
    if ($nLoc -gt 0 -or $pLoc -gt 0) {
        Write-Host "   Only on this PC (kept, unless you choose Mirror): $nLoc app(s), $pLoc pack(s)" -ForegroundColor DarkGray
    }

    $canAdd    = ($nNew + $pNew) -gt 0
    $canUpdate = ($nChg + $pChg) -gt 0
    $canMirror = ($nLoc + $pLoc) -gt 0

    if (-not ($canAdd -or $canUpdate -or $canMirror)) {
        Write-Host ""
        Show-Message "This PC is already in sync with the catalog. Nothing to do." "Success"
        $script:SyncSettings.LastUrl  = $Source.Value
        $script:SyncSettings.LastSync = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        $script:SyncSettings.LastHash = $hash
        [void](Save-SyncConfigToScript)
        Wait-KeyPress; return $false
    }

    # --- 5. Choose how to merge ------------------------------------------------------
    $opts = @()
    if ($canAdd)             { $opts += "[A] Add new only  (nothing you already have is touched)" }
    if ($canAdd -or $canUpdate) { $opts += "[U] Add new + update changed" }
    if ($canAdd -or $canUpdate) { $opts += "[P] Pick items one by one" }
    if ($canMirror -or $canAdd -or $canUpdate) { $opts += "[M] MIRROR - make this PC identical to the catalog (removes $nLoc app(s), $pLoc pack(s))" }
    $opts += "[V] Cancel"
    Show-PageFooter ($opts -join "`n")
    $mode = (Read-Host).Trim().ToUpper()

    $act = @{ AddApps = @(); UpdateApps = @(); DeleteApps = @(); AddPacks = @(); ReplacePacks = @(); DeletePacks = @() }

    switch ($mode) {
        "A" {
            if (-not $canAdd) { Show-Message "There is nothing new to add." "Info"; Wait-KeyPress; return $false }
            $act.AddApps  = @($plan.NewApps)
            $act.AddPacks = @($plan.NewPacks)
        }
        "U" {
            if (-not ($canAdd -or $canUpdate)) { Show-Message "There is nothing to add or update." "Info"; Wait-KeyPress; return $false }
            $act.AddApps      = @($plan.NewApps)
            $act.UpdateApps   = @($plan.ChangedApps)
            $act.AddPacks     = @($plan.NewPacks)
            $act.ReplacePacks = @($plan.ChangedPacks | ForEach-Object { $_.Remote })
        }
        "M" {
            if ($cat.HasApps -and $cat.Apps.Count -eq 0 -and $script:AppsConfig.Count -gt 0) {
                Show-Message "The catalog has no valid apps - Mirror would wipe your database, so it is blocked." "Error"
                Wait-KeyPress; return $false
            }
            $act.AddApps      = @($plan.NewApps)
            $act.UpdateApps   = @($plan.ChangedApps)
            $act.DeleteApps   = @($plan.LocalOnlyApps)
            $act.AddPacks     = @($plan.NewPacks)
            $act.ReplacePacks = @($plan.ChangedPacks | ForEach-Object { $_.Remote })
            $act.DeletePacks  = @($plan.LocalOnlyPacks)
        }
        "P" {
            if (-not ($canAdd -or $canUpdate)) { Show-Message "There is nothing to pick." "Info"; Wait-KeyPress; return $false }
            $items = @()
            foreach ($a in $plan.NewApps) {
                $tag = Get-AppRiskTag $a
                $items += [PSCustomObject]@{ Label = "$($a.Name)  ($($a.Category))"; Value = @{ Kind = "NewApp"; Item = $a }
                    Tag = "New apps"; Disabled = $false; Note = $(if ($tag) { $tag } else { $null }) }
            }
            foreach ($c in $plan.ChangedApps) {
                $tag = Get-AppRiskTag $c.Remote
                $note = "changes: $($c.Diff -join ', ')" + $(if ($tag) { "  $tag" } else { "" })
                $items += [PSCustomObject]@{ Label = $c.Remote.Name; Value = @{ Kind = "ChangedApp"; Item = $c }
                    Tag = "Changed apps"; Disabled = $false; Note = $note }
            }
            foreach ($p in $plan.NewPacks) {
                $items += [PSCustomObject]@{ Label = $p.Name; Value = @{ Kind = "NewPack"; Item = $p }
                    Tag = "New packs"; Disabled = $false; Note = "$(@($p.Apps).Count) apps" }
            }
            foreach ($c in $plan.ChangedPacks) {
                $items += [PSCustomObject]@{ Label = $c.Remote.Name; Value = @{ Kind = "ChangedPack"; Item = $c }
                    Tag = "Changed packs"; Disabled = $false; Note = "$(@($c.Remote.Apps).Count) apps" }
            }
            $pick = Invoke-SelectionMenu `
                -Title   "PICK ITEMS TO APPLY" `
                -Items   $items `
                -Actions @(@{ Key = "G"; Text = "Apply selected" }) `
                -GroupByTag
            if (-not $pick -or $pick.Action -ne "G" -or @($pick.Items).Count -eq 0) {
                Show-Message "Nothing selected. Nothing was changed." "Info"
                Wait-KeyPress; return $false
            }
            foreach ($v in @($pick.Items)) {
                switch ($v.Kind) {
                    "NewApp"      { $act.AddApps      += $v.Item }
                    "ChangedApp"  { $act.UpdateApps   += $v.Item }
                    "NewPack"     { $act.AddPacks     += $v.Item }
                    "ChangedPack" { $act.ReplacePacks += $v.Item.Remote }
                }
            }
        }
        default { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }
    }

    # --- 6. Remote scripts must be vetted by a human ---------------------------------------
    $vet = Confirm-ActionScripts -Act $act
    $act = $vet.Actions

    $nAdd = @($act.AddApps).Count;  $nUpd = @($act.UpdateApps).Count;  $nDel = @($act.DeleteApps).Count
    $pAdd = @($act.AddPacks).Count; $pRep = @($act.ReplacePacks).Count; $pDel = @($act.DeletePacks).Count
    if (($nAdd + $nUpd + $nDel + $pAdd + $pRep + $pDel) -eq 0) {
        Show-Message "Nothing left to apply. Nothing was changed." "Info"
        Wait-KeyPress; return $false
    }

    # --- 7. Final confirmation -------------------------------------------------------------
    Show-Header
    Show-PageTitle "CONFIRM"
    Write-Host " Apps  : +$nAdd added   ~$nUpd updated   -$nDel removed" -ForegroundColor White
    Write-Host " Packs : +$pAdd added   ~$pRep replaced  -$pDel removed" -ForegroundColor White
    if ($vet.Skipped -gt 0) { Write-Host " Skipped (script not trusted): $($vet.Skipped) app(s)" -ForegroundColor Yellow }

    $risky = @(@($act.AddApps) + @(@($act.UpdateApps) | ForEach-Object { $_.Remote }))
    $nDl   = @($risky | Where-Object { $_.Type -eq "Download" -or $_.Prereq.Type -eq "Download" }).Count
    $nScr  = @($risky | Where-Object { (Get-AppScriptUrls $_).Count -gt 0 }).Count
    $nHttp = @($risky | Where-Object { ($_.Type -eq "Download" -and $_.ID -match '^http://') -or ($_.Prereq.Type -eq "Download" -and $_.Prereq.ID -match '^http://') }).Count
    if ($nDl + $nScr -gt 0) {
        Write-Host ""
        Write-Host " Of those, $nDl download an installer and $nScr run a remote script;" -ForegroundColor Yellow
        Write-Host " $nHttp use plain HTTP. They only run when you install them." -ForegroundColor Yellow
    }
    Write-Host ""
    $isMirror = ($mode -eq "M")
    if ($isMirror) {
        Write-Host " MIRROR removes $nDel app(s) and $pDel pack(s) that are not in the catalog." -ForegroundColor Red
        Write-Host " This cannot be undone from ITToolBox (Catalog and data > [E] Export makes a copy first)." -ForegroundColor Gray
        $word = "MIRROR"
    } else { $word = "YES" }
    $confirm = (Read-Host " Type $word to apply").Trim().ToUpper()
    if ($confirm -ne $word) { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }

    # --- 8. Apply + save ---------------------------------------------------------------------
    Invoke-CatalogApply -Act $act
    $okApps  = if ($nAdd + $nUpd + $nDel -gt 0)    { Save-AppsToScript }  else { $true }
    $okLists = if ($pAdd + $pRep + $pDel -gt 0)    { Save-ListsToScript } else { $true }

    $script:SyncSettings.LastUrl  = $Source.Value
    $script:SyncSettings.LastSync = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    $script:SyncSettings.LastHash = $hash
    $defSrc    = Resolve-CatalogSource $script:SyncSettings.DefaultUrl
    $isDefault = ($defSrc -and ($Source.Value -ieq $defSrc.Value))
    if (-not $isDefault) {
        $script:SyncSettings.RecentUrls = @(@($Source.Value) + @($script:SyncSettings.RecentUrls |
            Where-Object { $_ -ine $Source.Value }) | Select-Object -First 5)
    }
    [void](Save-SyncConfigToScript)

    Write-Host ""
    if ($okApps -and $okLists) {
        Show-Message "Done. Apps +$nAdd ~$nUpd -$nDel | Packs +$pAdd ~$pRep -$pDel" "Success"
    } else {
        Show-Message "Applied in memory, but saving to the script failed (see the message above)." "Warning"
    }
    Wait-KeyPress
    return $true
}

# Changes (or resets) the default catalog source stored in the script.
# Default source of THIS PC: the catalog served by the local HTTP server (running now, or the folder
# and port saved in Services). If there is no local catalog, the built-in source (shared link).
# Returns @{ Url; Running; Local }.
function Get-LocalDefaultSource {
    $dir = ''; $port = 8080; $run = $false
    try {
        $st = Get-HttpSrvState
        if ($st) { $dir = $st.Dir; $port = [int]$st.Port; $run = $true }
        else { $c = Get-SvcConfig; if ($c.Dir) { $dir = $c.Dir }; $port = [int]$c.Port }
    } catch { }
    $name = 'AppsDB.json'
    try {
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $apps = @(Get-ServedCatalogs -Dir $dir | Where-Object { $_.Kinds -contains 'Apps' })
            if ($apps.Count -gt 0 -and -not ($apps | Where-Object { $_.Name -eq $name })) { $name = $apps[0].Name }
        }
    } catch { }
    $has = $run
    try { if (-not $has -and $dir -and (Test-Path -LiteralPath $dir -PathType Container)) { $has = (@(Get-ServedCatalogs -Dir $dir | Where-Object { $_.Kinds -contains 'Apps' }).Count -gt 0) } } catch { }
    if (-not $has) { return @{ Url = $BUILTIN_CATALOG_URL; Running = $true; Local = $false } }
    return @{ Url = "http://127.0.0.1:$port/$([Uri]::EscapeDataString($name))"; Running = $run; Local = $true }
}

function Set-DefaultCatalogSource {
    param([string]$Text)
    $src = Resolve-CatalogSource $Text
    if (-not $src) {
        Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"
        return $false
    }
    $script:SyncSettings.DefaultUrl = $src.Value
    if (Save-SyncConfigToScript) {
        Show-Message "Default source set to: $($src.Value)" "Success"
        if ($src.Note) { Show-Message $src.Note "Info" }
        if ($src.Kind -eq "Url" -and -not $src.Secure) {
            Show-Message "It is plain HTTP: prefer HTTPS when your server supports it." "Warning"
        }
        return $true
    }
    return $false
}

# Lists the certificates you chose to trust and lets you remove them.
function Show-PinnedCertsMenu {
    do {
        $pins = @(@($script:SyncSettings.PinnedCerts) | Where-Object { $_ })
        Show-Header
        Show-PageTitle "TRUSTED CERTIFICATES (pinned by SHA-256)"
        if ($pins.Count -eq 0) {
            Write-Host " None. A certificate is pinned only when you accept it during a sync." -ForegroundColor DarkGray
            Show-PageFooter "[V] Back"
            (Read-Host) | Out-Null; return
        }
        for ($i = 0; $i -lt $pins.Count; $i++) {
            $parts = $pins[$i] -split '\|', 2
            Write-Host "   $($i+1). $($parts[0])" -ForegroundColor White
            Write-Host "       SHA-256: $($parts[1])" -ForegroundColor DarkGray
        }
        Show-PageFooter "[No.] Remove that pin`n[V] Back"
        $inp = (Read-Host).Trim().ToUpper()
        if ($inp -eq "V") { return }
        if ($inp -match '^\d+$' -and [int]$inp -ge 1 -and [int]$inp -le $pins.Count) {
            $gone = $pins[[int]$inp - 1]
            $script:SyncSettings.PinnedCerts = @($pins | Where-Object { $_ -ne $gone })
            if (Save-SyncConfigToScript) { Show-Message "Pin removed." "Success"; Start-Sleep -Seconds 1 }
        }
    } while ($true)
}

# Validates raw bytes as a usable ITToolBox catalog (same checks as the real sync:
# JSON, 'Format', apps/packs). Returns @{Ok; Error; Info}.
function Test-CatalogBytes {
    param([byte[]]$Bytes)
    $r = @{ Ok = $false; Error = ""; Info = "" }
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { $r.Error = "the file is empty."; return $r }
    if ($Bytes.Length -gt $CATALOG_MAX_BYTES)     { $r.Error = "the file is larger than the allowed maximum."; return $r }
    $text  = Convert-BytesToText $Bytes
    $first = $text.TrimStart()
    if (-not ($first.Length -gt 0 -and ($first[0] -eq '{' -or $first[0] -eq '['))) { $r.Error = "it is not JSON."; return $r }
    try { $json = $text | ConvertFrom-Json }
    catch { $r.Error = "invalid JSON: $($_.Exception.Message)"; return $r }
    $cat = ConvertFrom-CatalogObject -Json $json
    if (-not $cat.Ok) { $r.Error = $cat.Error; return $r }
    if (@($cat.Apps).Count + @($cat.Lists).Count -eq 0) { $r.Error = "it contains no apps or packs."; return $r }
    $r.Ok = $true
    $r.Info = "$(@($cat.Apps).Count) app(s), $(@($cat.Lists).Count) pack(s)"
    return $r
}

# Returns the path of a WORKING python (not the Microsoft Store alias stub), or $null.
# Refreshes PATH from the registry first so a Python installed a moment ago is found.
function Get-RealPython {
    $env:Path = ((@($env:Path, [Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User')) -join ';') -split ';' |
        Where-Object { $_ } | Select-Object -Unique) -join ';'
    foreach ($n in @('python', 'py')) {
        foreach ($c in @(Get-Command $n -CommandType Application -All -ErrorAction SilentlyContinue)) {
            try {
                $out = (& $c.Source --version 2>&1 | Out-String)
                if ($LASTEXITCODE -eq 0 -and $out -match 'Python 3') { return $c.Source }
            } catch { }
        }
    }
    return $null
}

# ----------------------------------------------------------------------------
# LOCAL HTTP SYNC (HTTP server, see Module 14f: Background services [6])
# A native HTTP file server (hidden process, see Module 14f) that serves ONE folder. It keeps
# running while you use the rest of ITToolBox (sync apps, import Wake on LAN, ...) until
# you stop it here or close its window. Binds to localhost unless LAN access is chosen.
# ----------------------------------------------------------------------------

# Returns the running server state, or $null. If its window was closed the state is
# moved to $script:HttpSrvLast so the menu can restore the default source.

# Offers to restore the default source that was active before the server was set as default.
function Restore-HttpDefault {
    param($S)
    if ($S -and $S.PrevDefault -and ($script:SyncSettings.DefaultUrl -like "http://*:$($S.Port)/*")) {
        Write-Host " The default apps source still points to the Local HTTP server." -ForegroundColor Yellow
        if ((Read-Host " Restore the previous default ($($S.PrevDefault))? [Y/n]").Trim().ToUpper() -ne "N") {
            [void](Set-DefaultCatalogSource $S.PrevDefault); Wait-KeyPress
        }
    }
}

# Looks at every .json in the folder: Apps catalog, Wake on LAN file and/or Scripts (any mix).
function Get-ServedCatalogs {
    param([string]$Dir)
    $out = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Filter *.json -File -ErrorAction SilentlyContinue | Select-Object -First 30)) {
        $kinds = @(); $info = @()
        try {
            if ($f.Length -gt 0 -and $f.Length -le $CATALOG_MAX_BYTES) {
                $b = [System.IO.File]::ReadAllBytes($f.FullName)
                $a = Test-CatalogBytes -Bytes $b
                if ($a.Ok) { $kinds += "Apps"; $info += $a.Info }
                $json = $null
                try { $json = (Convert-BytesToText $b) | ConvertFrom-Json } catch { }
                if ($null -ne $json) {
                    $w = ConvertFrom-WolObject -Json $json
                    if ($w.Ok -and $w.HasWol -and (@($w.Devices).Count + @($w.Packs).Count) -gt 0) {
                        $kinds += "WoL"; $info += "$(@($w.Devices).Count) device(s), $(@($w.Packs).Count) pack(s)"
                    }
                    $sc = ConvertFrom-ScriptsObject -Json $json
                    if ($sc.Ok -and $sc.HasScripts -and @($sc.Scripts).Count -gt 0) {
                        $kinds += "Scripts"; $info += "$(@($sc.Scripts).Count) script(s)"
                    }
                }
            }
        } catch { }
        $out += [pscustomobject]@{ Name = $f.Name; Kinds = $kinds; Info = ($info -join ' | ') }
    }
    return @($out)
}

# Lets the user pick one of the served files that has the wanted kind ("Apps", "WoL" or "Scripts").
function Select-ServedFile {
    param([object[]]$Files, [string]$Kind)
    $c = @($Files | Where-Object { $_.Kinds -contains $Kind })
    if ($c.Count -eq 0) { Show-Message "No valid $Kind file is being served." "Warning"; Wait-KeyPress; return $null }
    if ($c.Count -eq 1) { return $c[0] }
    Write-Host ""
    for ($i = 0; $i -lt $c.Count; $i++) { Write-Host ("   [{0}] {1}" -f ($i + 1), $c[$i].Name) -ForegroundColor White }
    $n = (Read-Host " Number (ENTER = cancel)").Trim()
    if ($n -notmatch '^\d+$' -or [int]$n -lt 1 -or [int]$n -gt $c.Count) { return $null }
    return $c[[int]$n - 1]
}

# Asks for folder / port / LAN and starts the server in its own window.

# Stops the server (hidden process) and offers to restore the default source.

# ----------------------------------------------------------------------------
# Running .ps1 files from Local HTTP Sync. Every code path goes through the same gate as
# the script library: the code is shown, you must type YES, and it runs in a CHILD process
# (never Invoke-Expression) with Administrator rights. Nothing is kept unless you add it
# to the library. Sources: a .ps1 served by THIS server (fetched over HTTP from itself),
# an https URL, a local file, or a script already in the library.
# ----------------------------------------------------------------------------

# .ps1 files in the served folder (up to 2 MB each).
function Get-ServedPs1 {
    param([string]$Dir)
    return @(Get-ChildItem -LiteralPath $Dir -Filter *.ps1 -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 0 -and $_.Length -le 2097152 } | Select-Object -First 50)
}

# Picks one of the served .ps1 files. Returns its file name, or $null.
function Select-ServedPs1 {
    param([string]$Dir)
    $c = @(Get-ServedPs1 -Dir $Dir)
    if ($c.Count -eq 0) { Show-Message "No .ps1 file is being served (put one in the folder)." "Warning"; Wait-KeyPress; return $null }
    Write-Host ""
    for ($i = 0; $i -lt $c.Count; $i++) { Write-Host ("   [{0}] {1}  ({2} KB)" -f ($i + 1), $c[$i].Name, [math]::Max(1, [math]::Round($c[$i].Length / 1KB))) -ForegroundColor White }
    $n = (Read-Host " Number (ENTER = cancel)").Trim()
    if ($n -notmatch '^\d+$' -or [int]$n -lt 1 -or [int]$n -gt $c.Count) { return $null }
    return $c[[int]$n - 1].Name
}

# Downloads a served .ps1 THROUGH the server (what is served is what runs).
function Get-ServedPs1Code {
    param($S, [string]$Name)
    try {
        $b = Get-RemoteBytes -Url ($S.Base + [Uri]::EscapeDataString($Name)) -MaxBytes 2097152 -TimeoutSec 15
        $code = Format-ScriptCode (Convert-BytesToText $b)
        if ($code.Length -gt $SCRIPT_MAX_CHARS) { Show-Message "The script exceeds $SCRIPT_MAX_CHARS characters." "Error"; return $null }
        return $code
    }
    catch { Show-Message "Could not download it from the server: $($_.Exception.Message)" "Error"; return $null }
}

# Preview + YES, then run once in a child process. Nothing is stored.
function Invoke-AdHocScript {
    param([string]$Name, [string]$Code)
    if ([string]::IsNullOrWhiteSpace($Code)) { Show-Message "The script is empty." "Error"; Wait-KeyPress; return }
    $eng = Read-EngineChoice; if (-not $eng) { $eng = "Any" }
    $prm = (Read-Host " Arguments (ENTER = none)").Trim()
    $s = ConvertTo-CanonicalScript @{ Name = $Name; Category = "Ad hoc"; Engine = $eng; Source = "Embedded"; Url = ""; Params = $prm; Description = ""; Code = $Code }
    $err = Test-ScriptEntry -S $s
    if ($err) { Show-Message "Cannot run: $err." "Error"; Wait-KeyPress; return }
    if (-not (Confirm-ScriptCodeTrust -S $s)) { Show-Message "Script not trusted - not run." "Warning"; Wait-KeyPress; return }
    [void](Invoke-LibraryScript -S $s)
    Wait-KeyPress
}

# Adds a served .ps1 to the script library as an embedded copy (a link would need https).
function Add-ServedScriptToLibrary {
    param([string]$Name, [string]$Code)
    if ([string]::IsNullOrWhiteSpace($Code)) { Show-Message "The script is empty." "Error"; Wait-KeyPress; return }
    $defName = [System.IO.Path]::GetFileNameWithoutExtension($Name)
    $n = (Read-Host " Script name [$defName]").Trim(); if (-not $n) { $n = $defName }
    if (@($script:Scripts | Where-Object { $_.Name -ieq $n }).Count -gt 0) { Show-Message "A script named '$n' already exists." "Warning"; Wait-KeyPress; return }
    $cat = Read-CategoryChoice -Pool @(Get-ScriptCategories)
    if (-not $cat) { Show-Message "Operation cancelled." "Warning"; Wait-KeyPress; return }
    $eng = Read-EngineChoice; if (-not $eng) { $eng = "Any" }
    $prm  = (Read-Host " Default arguments (ENTER = none)").Trim()
    $desc = (Read-Host " Description (ENTER = none)").Trim()
    $s = ConvertTo-CanonicalScript @{ Name = $n; Category = $cat; Engine = $eng; Source = "Embedded"; Url = ""; Params = $prm; Description = $desc; Code = $Code }
    $err = Test-ScriptEntry -S $s
    if ($err) { Show-Message "Cannot add: $err." "Error"; Wait-KeyPress; return }
    if (-not (Confirm-ScriptCodeTrust -S $s)) { Show-Message "Script not trusted - not saved." "Warning"; Wait-KeyPress; return }
    $script:Scripts += $s
    if (Save-ScriptsToScript) { Show-Message "Script '$($s.Name)' added to '$($s.Category)'." "Success" }
    Wait-KeyPress
}

function Show-RunPs1Menu {
    param($S)
    do {
        Show-Header
        Show-PageTitle "RUN A POWERSHELL SCRIPT"
        Write-Host " Every script is shown first and needs YES; it runs as Administrator in a" -ForegroundColor Yellow
        Write-Host " child process. Nothing is stored unless you add it to the library." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  [1] A .ps1 served by this server ($(@(Get-ServedPs1 -Dir $S.Dir).Count) found)" -ForegroundColor Green
        Write-Host "  [2] A .ps1 from an https URL"                       -ForegroundColor Cyan
        Write-Host "  [3] A local .ps1 file (browse)"                     -ForegroundColor Cyan
        Write-Host "  [4] A script from the library"                      -ForegroundColor Magenta
        Write-Host "  [5] Add a served .ps1 to the library (copy)"        -ForegroundColor Yellow
        Show-PageFooter "[1-5] Choose`n[V] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" {
                $n = Select-ServedPs1 -Dir $S.Dir
                if ($n) { $c = Get-ServedPs1Code -S $S -Name $n; if ($null -ne $c) { Invoke-AdHocScript -Name $n -Code $c } else { Wait-KeyPress } }
            }
            "2" {
                $u = (Read-Host " Script URL (https://)").Trim()
                if ($u -ne "") {
                    $raw = Get-RemoteScriptContent -Url $u
                    if ($null -ne $raw) {
                        $nm = "script"; try { $nm = [System.IO.Path]::GetFileName(([Uri]$u).AbsolutePath) } catch { }
                        Invoke-AdHocScript -Name $nm -Code (Format-ScriptCode $raw)
                    } else { Wait-KeyPress }
                }
            }
            "3" {
                $p = Show-OpenFileDialog -Title "Select a PowerShell script" -Filter "PowerShell (*.ps1)|*.ps1|All files (*.*)|*.*"
                if ($p) { $c = Read-ScriptFile -Path $p; if ($null -ne $c) { Invoke-AdHocScript -Name ([System.IO.Path]::GetFileName($p)) -Code $c } else { Wait-KeyPress } }
            }
            "4" { Show-RunScriptsMenu }
            "5" {
                $n = Select-ServedPs1 -Dir $S.Dir
                if ($n) { $c = Get-ServedPs1Code -S $S -Name $n; if ($null -ne $c) { Add-ServedScriptToLibrary -Name $n -Code $c } else { Wait-KeyPress } }
            }
            "V" { return }
        }
    } while ($true)
}


function Show-SyncMenu {
    do {
        $s = $script:SyncSettings
        Show-Header
        Show-PageTitle "REMOTE CATALOG SYNC"
        Write-Host " Default source : $($s.DefaultUrl)" -ForegroundColor White
        if ($s.LastSync) {
            Write-Host " Last sync      : $($s.LastSync)" -ForegroundColor Gray
            Write-Host " From           : $($s.LastUrl)"  -ForegroundColor DarkGray
        } else {
            Write-Host " Last sync      : never" -ForegroundColor Gray
        }
        Write-Host " This PC        : $($script:AppsConfig.Count) app(s), $($script:AppLists.Count) pack(s)" -ForegroundColor Gray
        Write-Host ""
        Write-Host "   [1] Sync from the default source"                      -ForegroundColor Green
        Write-Host "   [2] Sync from another URL or a local file"             -ForegroundColor Cyan
        Write-Host "   [3] Change the default source"                         -ForegroundColor Yellow
        Write-Host "   [4] Reset the default source (this PC's HTTP server, or the built-in link)" -ForegroundColor Yellow
        Write-Host "   [5] Trusted certificates ($(@($s.PinnedCerts).Count) pinned)" -ForegroundColor Magenta
        Show-PageFooter "[1-5] Choose`n[V] Back"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" {
                $src = Resolve-CatalogSource $s.DefaultUrl
                if (-not $src) { Show-Message "The default source is not valid. Use option [3] to fix it." "Error"; Wait-KeyPress }
                else { [void](Invoke-CatalogSync -Source $src) }
            }
            "2" {
                Show-Header
                Show-PageTitle "SYNC FROM ANOTHER SOURCE"
                $recent = @($s.RecentUrls)
                if ($recent.Count -gt 0) {
                    Write-Host " Recent sources:" -ForegroundColor Cyan
                    for ($i = 0; $i -lt $recent.Count; $i++) { Write-Host "   $($i+1). $($recent[$i])" -ForegroundColor White }
                    Write-Host ""
                }
                Write-Host " Type a URL (http:// or https://) or a file path." -ForegroundColor Gray
                Write-Host " Nextcloud / ownCloud public share links (.../s/<token>) work as they are." -ForegroundColor DarkGray
                Write-Host " Google Drive / OneDrive / Dropbox / GitHub links are converted automatically (share as 'Anyone with the link')." -ForegroundColor DarkGray
                Write-Host " Type F to browse for a local JSON file$(if($recent.Count -gt 0){', or a number to reuse a recent source'})." -ForegroundColor DarkGray
                $t = (Read-Host " Source (ENTER = cancel)").Trim()
                if ($t -eq "") { continue }
                if ($t.ToUpper() -eq "F") {
                    $fp = Show-OpenFileDialog -Title "Select a catalog JSON"
                    if (-not $fp) { continue }
                    $t = $fp
                }
                elseif ($t -match '^\d+$' -and [int]$t -ge 1 -and [int]$t -le $recent.Count) {
                    $t = $recent[[int]$t - 1]
                }
                $src = Resolve-CatalogSource $t
                if (-not $src) { Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"; Wait-KeyPress }
                else { [void](Invoke-CatalogSync -Source $src) }
            }
            "3" {
                Show-Header
                Show-PageTitle "CHANGE THE DEFAULT SOURCE"
                Write-Host " Current: $($s.DefaultUrl)" -ForegroundColor Gray
                Write-Host " Nextcloud / ownCloud share links (.../s/<token>) are accepted as they are." -ForegroundColor DarkGray
                Write-Host " Google Drive / OneDrive / Dropbox / GitHub links are converted automatically (share as 'Anyone with the link')." -ForegroundColor DarkGray
                $t = (Read-Host " New URL or file path (ENTER = cancel)").Trim()
                if ($t -ne "") { [void](Set-DefaultCatalogSource $t); Wait-KeyPress }
            }
            "4" {
                $loc = Get-LocalDefaultSource
                [void](Set-DefaultCatalogSource $loc.Url)
                if ($loc.Local -and -not $loc.Running) { Show-Message "The local HTTP server is not running: start it in Services > HTTP server for this source to answer." "Warning" }
                Wait-KeyPress
            }
            "5" { Show-PinnedCertsMenu }
            "V" { return }
        }
    } while ($true)
}

