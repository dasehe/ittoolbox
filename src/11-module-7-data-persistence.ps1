# ============================================================================
# MODULE 7: DATA PERSISTENCE
#
# ConvertTo-SafeText        -> strips control / invisible / bidi characters from any text
# ConvertTo-CanonicalPrereq -> normalizes a prerequisite (accepts legacy string form)
# ConvertTo-CanonicalApp    -> normalizes an app (accepts legacy Spanish keys); sanitizes text
# Test-InstallTarget        -> validates an ID/URL against its install type
# Test-AppEntry             -> validates a whole canonical app (type, ID/URL, prerequisite)
# Convert-RawAppList        -> raw JSON entries -> validated canonical apps (+ rejects, dupes)
# Copy-App                  -> deep copy of an app (so edits never alias the database entry)
# ConvertTo-ExportApp / ConvertTo-ExportPack -> ordered objects for clean JSON export
# Initialize-Data           -> loads the script's literals into memory
# Get-Categories            -> sorted list of unique categories (A-Z)
# Get-AppItems              -> converts $script:AppsConfig into Items for Invoke-SelectionMenu
# ConvertTo-PsLiteral / ConvertTo-PrereqLiteral / ConvertTo-AppLiteral
#                           -> serialize values as SINGLE-QUOTED PowerShell literals
# Update-ScriptSection      -> the ONLY place that rewrites this .ps1: marker-anchored,
#                              parse-checked and atomic (temp file + move)
# Save-AppsToScript / Save-ListsToScript / Save-SyncConfigToScript
#                           -> rewrite the three data blocks (Modules 2, 3 and 4)
# ============================================================================

# Removes control characters, line breaks, zero-width and bidi-override characters
# (they can break the generated script or spoof what a name looks like) and
# optionally truncates. Always returns a trimmed string.
function ConvertTo-SafeText {
    param([object]$Value, [int]$MaxLength = 0)
    $s = if ($null -eq $Value) { "" } else { "$Value" }
    $s = [regex]::Replace($s, '[\x00-\x1F\x7F\u0085\u200B-\u200F\u2028-\u202E\u2060-\u2064\u2066-\u2069\uFEFF]', ' ')
    $s = $s.Trim()
    if ($MaxLength -gt 0 -and $s.Length -gt $MaxLength) { $s = $s.Substring(0, $MaxLength).TrimEnd() }
    return $s
}

# Normalizes a prerequisite entry into a canonical hashtable @{Type; ID; Params}.
# Accepts three shapes for backward/forward compatibility:
#   - $null / empty                -> no prerequisite
#   - a plain string                -> legacy format, assumed to be a Winget package ID
#   - a hashtable / PSCustomObject  -> new structured format with its own Type/ID/Params
# Type can be: "None" | "Winget" | "Download" | "Script"
function ConvertTo-CanonicalPrereq {
    param([object]$p)

    if (-not $p) { return @{ Type = "None"; ID = ""; Params = "" } }

    # Legacy format: prereq used to be a plain string holding a Winget package ID
    if ($p -is [string]) {
        $s = ConvertTo-SafeText $p 1000
        if ([string]::IsNullOrWhiteSpace($s)) { return @{ Type = "None"; ID = ""; Params = "" } }
        return @{ Type = "Winget"; ID = $s; Params = "" }
    }

    # New structured format (hashtable, or PSCustomObject after a JSON round-trip)
    $t  = if ($p.Type) { ConvertTo-SafeText $p.Type 20 } else { "Winget" }
    $id = ConvertTo-SafeText $p.ID 1000
    $pr = ConvertTo-SafeText $p.Params 500
    $sh = ConvertTo-Sha256Text $p.Sha256

    if ([string]::IsNullOrWhiteSpace($id) -or $t -eq "None") {
        return @{ Type = "None"; ID = ""; Params = "" }
    }
    $known = @("Winget", "Download", "Script") | Where-Object { $_ -eq $t } | Select-Object -First 1
    if ($known) { $t = $known }
    $o = @{ Type = $t; ID = $id; Params = $pr }
    if ($sh -and $t -eq "Download") { $o.Sha256 = $sh }
    return $o
}

# Normalizes a SHA-256 written by hand or pasted from a vendor page ("SHA256: AB CD...",
# "sha256:abcd..."): lowercase hex without spaces. Anything that is not 64 hex chars is
# returned as typed (trimmed) so Test-AppEntry can reject it with a clear message.
function ConvertTo-Sha256Text {
    param([object]$Value)
    $s = ConvertTo-SafeText $Value 200
    if (-not $s) { return "" }
    $h = ($s -replace '(?i)^\s*sha-?256\s*[:=]?\s*', '' -replace '[\s:]', '').ToLowerInvariant()
    if ($h -match '^[0-9a-f]{64}$') { return $h }
    return $s
}

# Normalizes an app entry (accepts English or legacy Spanish keys) -> canonical hashtable.
# Every text field goes through ConvertTo-SafeText, so whatever comes from a JSON file
# or from the keyboard is safe to store and to display.
function ConvertTo-CanonicalApp {
    param([object]$a)

    $name = if ($a.Name)     { $a.Name }     elseif ($a.Nombre)    { $a.Nombre }    else { "" }
    $type = if ($a.Type)     { $a.Type }     elseif ($a.Tipo)      { $a.Tipo }      else { "Winget" }
    $cat  = if ($a.Category) { $a.Category } elseif ($a.Categoria) { $a.Categoria } else { "General" }

    $type = ConvertTo-SafeText $type 20
    $known = $VALID_APP_TYPES | Where-Object { $_ -eq $type } | Select-Object -First 1
    if ($known) { $type = $known }

    $cat = ConvertTo-SafeText $cat 60
    if ([string]::IsNullOrWhiteSpace($cat)) { $cat = "General" }

    $desc = if ($a.Description) { $a.Description } elseif ($a.Descripcion) { $a.Descripcion } else { "" }

    return @{
        Name        = ConvertTo-SafeText $name 120
        ID          = ConvertTo-SafeText $a.ID 1000
        Type        = $type
        Category    = $cat
        Params      = ConvertTo-SafeText $a.Params 500
        Prereq      = ConvertTo-CanonicalPrereq -p $a.Prereq
        Description = ConvertTo-SafeText $desc 300
        Sha256      = ConvertTo-Sha256Text $a.Sha256
        UninstallMatch = ConvertTo-SafeText $a.UninstallMatch 200
    }
}

# Validates an ID/URL against its install type. Returns $null when OK, or a short
# human-readable reason when not.
function Test-InstallTarget {
    param([string]$Type, [string]$ID)
    if ([string]::IsNullOrWhiteSpace($ID)) { return "missing ID / URL" }
    switch ($Type) {
        "Winget"   { if ($ID -notmatch '^[A-Za-z0-9][\w.+\-]*$')  { return "invalid Winget ID '$ID'" } }
        "MSStore"  { if ($ID -notmatch '^[A-Za-z0-9][\w.+\-]*$')  { return "invalid Store ID '$ID'" } }
        "Download" { if ($ID -notmatch '^https?://[^\s]+$')       { return "installer URL must start with http:// or https://" } }
        "Script"   { if ($ID -notmatch '^https://[^\s]+$')        { return "script URL must start with https://" } }
        "GitHub"   { if ($ID -notmatch '^[A-Za-z0-9][\w.\-]*/[\w.\-]+(\|[^\s|]+)?$') { return "GitHub source must be owner/repo or owner/repo|asset-pattern (e.g. rustdesk/rustdesk|*x86_64.msi)" } }
        default    { return "unknown install type '$Type'" }
    }
    return $null
}

# Validates a whole canonical app. Returns $null when OK, or the reason it is rejected.
function Test-AppEntry {
    param([hashtable]$App)
    if ($VALID_APP_TYPES -notcontains $App.Type) { return "unknown install type '$($App.Type)'" }
    $err = Test-InstallTarget -Type $App.Type -ID $App.ID
    if ($err) { return $err }
    if ("$($App.Sha256)" -and "$($App.Sha256)" -notmatch '^[0-9a-f]{64}$') { return "SHA-256 must be 64 hexadecimal characters" }

    $pt = "$($App.Prereq.Type)"
    if ($pt -ne "None") {
        if (@("Winget", "Download", "Script") -notcontains $pt) { return "prerequisite: unknown type '$pt'" }
        $err = Test-InstallTarget -Type $pt -ID $App.Prereq.ID
        if ($err) { return "prerequisite: $err" }
        if ("$($App.Prereq.Sha256)" -and "$($App.Prereq.Sha256)" -notmatch '^[0-9a-f]{64}$') { return "prerequisite: SHA-256 must be 64 hexadecimal characters" }
    }
    return $null
}

# Converts raw entries (from ConvertFrom-Json) into validated canonical apps.
# Returns @{ Valid = @(canonical apps); Invalid = @("name: reason", ...); Duplicates = n }.
# Duplicates (same ID, case-insensitive) keep the first occurrence.
function Convert-RawAppList {
    param([object[]]$Raw, [string]$Context = "app")

    $valid = @(); $invalid = @(); $dups = 0
    $seen  = @{}
    $i     = 0
    foreach ($r in @($Raw)) {
        $i++
        if ($null -eq $r) { continue }
        if ($r -isnot [System.Management.Automation.PSCustomObject] -and $r -isnot [hashtable]) {
            $invalid += "$Context #${i}: not an object"
            continue
        }
        $a     = ConvertTo-CanonicalApp -a $r
        $label = if ($a.Name) { $a.Name } elseif ($a.ID) { $a.ID } else { "$Context #$i" }
        $err   = Test-AppEntry -App $a
        if ($err) { $invalid += "${label}: $err"; continue }
        if ([string]::IsNullOrWhiteSpace($a.Name)) { $a.Name = $a.ID }

        $key = $a.ID.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { $dups++; continue }
        $seen[$key] = $true
        $valid += $a
    }
    return @{ Valid = $valid; Invalid = $invalid; Duplicates = $dups }
}

# Copy of a prerequisite hashtable (Sha256 only when set).
function Copy-Prereq {
    param([object]$p)
    if (-not $p) { return @{ Type = "None"; ID = ""; Params = "" } }
    $o = @{ Type = "$($p.Type)"; ID = "$($p.ID)"; Params = "$($p.Params)" }
    if ("$($p.Sha256)") { $o.Sha256 = "$($p.Sha256)" }
    return $o
}

# Deep copy of a canonical app (Prereq is a nested hashtable: hashtables are by-reference,
# so a shallow copy would silently share it with the original).
function Copy-App {
    param([object]$a)
    $pr = if ($a.Prereq) { $a.Prereq } else { @{ Type = "None"; ID = ""; Params = "" } }
    return @{
        Name     = "$($a.Name)"
        ID       = "$($a.ID)"
        Type     = "$($a.Type)"
        Category = "$($a.Category)"
        Params   = "$($a.Params)"
        Prereq   = (Copy-Prereq $pr)
        Description = "$($a.Description)"
        Sha256   = "$($a.Sha256)"
        UninstallMatch = "$($a.UninstallMatch)"
    }
}

# Ordered (readable, stable) representation of an app / a pack for JSON export.
function ConvertTo-ExportApp {
    param([object]$a)
    $c = Copy-App $a
    return [ordered]@{
        Name     = $c.Name
        ID       = $c.ID
        Type     = $c.Type
        Category = $c.Category
        Params   = $c.Params
        Prereq   = $(if ($c.Prereq.Sha256) { [ordered]@{ Type = $c.Prereq.Type; ID = $c.Prereq.ID; Params = $c.Prereq.Params; Sha256 = $c.Prereq.Sha256 } } else { [ordered]@{ Type = $c.Prereq.Type; ID = $c.Prereq.ID; Params = $c.Prereq.Params } })
        Description = $c.Description
        Sha256   = $c.Sha256
        UninstallMatch = $c.UninstallMatch
    }
}

function ConvertTo-ExportPack {
    param([object]$Pack)
    return [ordered]@{
        Name = "$($Pack.Name)"
        Apps = @(@($Pack.Apps) | ForEach-Object { ConvertTo-ExportApp $_ })
    }
}

function Initialize-Data {
    # IMPORTANT: the literal '$AppsConfig' from Module 2 and '$script:AppsConfig' are the
    # SAME variable (script scope). It must be captured BEFORE being reset, otherwise the
    # loop below would iterate an empty array and the database would load empty.
    $srcApps  = @($script:AppsConfig)
    $srcLists = @($PredefinedLists)

    # -- Load empty categories (Module 2b) --
    $script:ExtraCategories = @(@($CategoriesConfig) | ForEach-Object { ConvertTo-SafeText ([string]$_) 60 } | Where-Object { $_ } | Sort-Object -Unique)

    # -- Load AppsConfig --
    $script:AppsConfig = @()
    foreach ($a in $srcApps) {
        $script:AppsConfig += ConvertTo-CanonicalApp -a $a
    }

    # -- Load PredefinedLists --
    $script:AppLists = @()
    foreach ($list in $srcLists) {
        $apps = @()
        foreach ($a in @($list.Apps)) {
            $apps += ConvertTo-CanonicalApp -a $a
        }
        $script:AppLists += @{ Name = (ConvertTo-SafeText $list.Name 100); Apps = $apps }
    }

    # -- Load SyncConfig (Module 4) --
    $cfg = $SyncConfig
    $url = ConvertTo-SafeText $cfg.DefaultUrl 1000
    if ([string]::IsNullOrWhiteSpace($url)) { $url = $BUILTIN_CATALOG_URL }
    $script:SyncSettings = @{
        DefaultUrl = $url
        LastUrl    = (ConvertTo-SafeText $cfg.LastUrl 1000)
        LastSync   = (ConvertTo-SafeText $cfg.LastSync 40)
        LastHash   = (ConvertTo-SafeText $cfg.LastHash 80)
        RecentUrls = @(@($cfg.RecentUrls) | ForEach-Object { ConvertTo-SafeText $_ 1000 } |
                        Where-Object { $_ } | Select-Object -First 5)
        PinnedCerts = @(@($cfg.PinnedCerts) | ForEach-Object { ConvertTo-SafeText $_ 200 } |
                        Where-Object { $_ -match '^[^|\s]+\|[0-9a-f]{64}$' })
        # Startup sync (ITToolBox Settings). Missing keys (older scripts) get safe defaults.
        StartupEnabled    = ("$($cfg.StartupEnabled)" -eq 'True')
        StartupMode       = $(if (@('Ask', 'Auto') -contains "$($cfg.StartupMode)") { "$($cfg.StartupMode)" } else { 'Ask' })
        StartupApps       = $(if ($null -eq $cfg.StartupApps) { $true } else { "$($cfg.StartupApps)" -eq 'True' })
        StartupScripts    = ("$($cfg.StartupScripts)" -eq 'True')
        StartupWol        = ("$($cfg.StartupWol)" -eq 'True')
        StartupSourceMode = $(if (@('Shared', 'Section') -contains "$($cfg.StartupSourceMode)") { "$($cfg.StartupSourceMode)" }
                              elseif ("$($cfg.StartupAppsUrl)$($cfg.StartupScriptsUrl)$($cfg.StartupWolUrl)") { 'Section' } else { 'Shared' })
        StartupSource     = (ConvertTo-SafeText $cfg.StartupSource 1000)
        StartupAppsUrl    = (ConvertTo-SafeText $cfg.StartupAppsUrl 1000)
        StartupScriptsUrl = (ConvertTo-SafeText $cfg.StartupScriptsUrl 1000)
        StartupWolUrl     = (ConvertTo-SafeText $cfg.StartupWolUrl 1000)
        StartupServeEnabled = ("$($cfg.StartupServeEnabled)" -eq 'True')
        StartupServeDir     = (ConvertTo-SafeText $cfg.StartupServeDir 500)
        StartupLocalHosts   = (ConvertTo-SafeText $cfg.StartupLocalHosts 300)
    }

    # -- Load ScriptsConfig (Module 4b) --
    $script:Scripts = @()
    foreach ($sc in @($ScriptsConfig)) {
        $c = ConvertTo-CanonicalScript $sc
        if (-not (Test-ScriptEntry -S $c)) { $script:Scripts += $c }
    }
}

# Returns an array of strings with the unique categories, sorted A-Z
function Get-Categories {
    return @(@(@($script:AppsConfig | ForEach-Object { $_.Category }) + @($script:ExtraCategories)) | Where-Object { $_ } | Sort-Object -Unique)
}

# Categories that have at least one app.
function Get-AppCategories {
    return @($script:AppsConfig | ForEach-Object { $_.Category } | Where-Object { $_ } | Sort-Object -Unique)
}

# Rewrites Module 2b (empty categories).
function Save-CategoriesToScript {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$CategoriesConfig = @(`n")
    foreach ($c in @($script:ExtraCategories | Sort-Object -Unique)) { [void]$sb.Append("    " + (ConvertTo-PsLiteral $c) + "`n") }
    [void]$sb.Append(")`n")
    return (Update-ScriptSection -Name "CATEGORIES" -NewBlock $sb.ToString())
}

# Creates an empty category. Returns '' (saved) or the reason it was not created.
function Add-Category {
    param([string]$Name)
    $n = ConvertTo-SafeText $Name 60
    if ([string]::IsNullOrWhiteSpace($n)) { return 'The name is empty.' }
    if (@(Get-Categories | Where-Object { $_ -ieq $n }).Count -gt 0) { return "A category named '$n' already exists." }
    if (@($script:ExtraCategories).Count -ge 500) { return 'Too many empty categories (max. 500).' }
    $script:ExtraCategories = @(@($script:ExtraCategories) + $n | Sort-Object -Unique)
    if (-not (Save-CategoriesToScript)) { return 'The category could not be saved in the script.' }
    return ''
}

# Keeps Module 2b in step after a rename / delete (no-op when the category is not an empty one).
function Rename-ExtraCategory {
    param([string]$Old, [string]$New)
    if (@($script:ExtraCategories) -notcontains $Old) { return }
    $script:ExtraCategories = @(@($script:ExtraCategories | Where-Object { $_ -ne $Old }) + $New | Sort-Object -Unique)
    [void](Save-CategoriesToScript)
}
function Remove-ExtraCategory {
    param([string]$Name)
    if (@($script:ExtraCategories) -notcontains $Name) { return }
    $script:ExtraCategories = @($script:ExtraCategories | Where-Object { $_ -ne $Name })
    [void](Save-CategoriesToScript)
}

# Builds the array of Items for Invoke-SelectionMenu from $script:AppsConfig.
# ExcludeIDs: app IDs that should appear disabled (e.g. already in a pack).
function Get-AppItems {
    param([string[]]$ExcludeIDs = @())
    $items = @()
    foreach ($app in @($script:AppsConfig | Sort-Object Category, Name)) {
        $excl = ($ExcludeIDs -contains $app.ID)
        $items += [PSCustomObject]@{
            Label    = $app.Name
            Value    = $app
            Tag      = $app.Category
            Disabled = $excl
            Note     = if ($excl) { "already in list" } else { $null }
            Desc     = "$($app.Description)"
        }
    }
    return $items
}

# Serializes a value as a SINGLE-QUOTED PowerShell literal. Single-quoted strings are
# never expanded ($var, $( ), backticks are plain text); only the apostrophe needs
# doubling. PowerShell also treats the typographic quotes U+2018..U+201B as apostrophes,
# so those are doubled as well. Line breaks are flattened.
function ConvertTo-PsLiteral {
    param([object]$Value)
    $s = if ($null -eq $Value) { "" } else { "$Value" }
    $s = [regex]::Replace($s, '[\r\n]+', ' ')
    $s = [regex]::Replace($s, "['\u2018\u2019\u201A\u201B]", '$0$0')
    return "'" + $s + "'"
}

# Serializes a canonical Prereq hashtable into a literal PowerShell expression
# (e.g. @{Type='Winget'; ID='...'; Params=''}) for embedding in the .ps1 source.
function ConvertTo-PrereqLiteral {
    param([object]$p)
    if (-not $p -or $p.Type -eq "None" -or [string]::IsNullOrWhiteSpace("$($p.ID)")) {
        return "@{Type='None'; ID=''; Params=''}"
    }
    $sh = if ("$($p.Sha256)") { "; Sha256=$(ConvertTo-PsLiteral $p.Sha256)" } else { "" }
    return "@{Type=$(ConvertTo-PsLiteral $p.Type); ID=$(ConvertTo-PsLiteral $p.ID); Params=$(ConvertTo-PsLiteral $p.Params)$sh}"
}

# Serializes one canonical app as a one-line hashtable literal.
function ConvertTo-AppLiteral {
    param([object]$a)
    $cat = if ($a.Category) { $a.Category } else { "General" }
    return "@{Name=$(ConvertTo-PsLiteral $a.Name); ID=$(ConvertTo-PsLiteral $a.ID); Type=$(ConvertTo-PsLiteral $a.Type); Category=$(ConvertTo-PsLiteral $cat); Params=$(ConvertTo-PsLiteral $a.Params); Prereq=$(ConvertTo-PrereqLiteral -p $a.Prereq); Description=$(ConvertTo-PsLiteral $a.Description)$(if ("$($a.Sha256)") { "; Sha256=" + (ConvertTo-PsLiteral $a.Sha256) })$(if ("$($a.UninstallMatch)") { "; UninstallMatch=" + (ConvertTo-PsLiteral $a.UninstallMatch) })}"
}

# Rewrites ONE marker-delimited data block of this very script.
#   $Name     : marker name, e.g. "APPSCONFIG"  (markers: "# <<NAME_START>>" / "# <<NAME_END>>")
#   $NewBlock : text to place between the markers
# Safety nets, in order: (1) markers are matched ONLY at the start of a line, so text
# inside a data field can never be mistaken for a marker; (2) the complete new script
# is run through the PowerShell parser and NOTHING is written if it has errors;
# (3) the file is written to a temp file and moved over the original (no half-written
# script on a crash); (4) UTF-8 WITH BOM, so Windows PowerShell 5.1 reads any non-ASCII
# data correctly.
# Returns $true on success, $false otherwise (after showing the reason).
function Update-ScriptSection {
    param([string]$Name, [string]$NewBlock)

    if ([string]::IsNullOrEmpty($ScriptPath) -or -not (Test-Path -LiteralPath $ScriptPath)) {
        Show-Message "Script path unavailable - changes will only persist in memory." "Warning"
        return $false
    }
    $mtx = $null; $owned = $false
    try {
        try {
            $hk = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes(([string]$ScriptPath).ToLowerInvariant()))).Replace('-', '').Substring(0, 16)
            $mtx = New-Object System.Threading.Mutex($false, ('ITToolBoxWrite_' + $hk))
            try { $owned = $mtx.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        } catch { $mtx = $null }
        $content = [System.IO.File]::ReadAllText($ScriptPath, [System.Text.Encoding]::UTF8)

        $mS = @([regex]::Matches($content, '(?m)^# <<' + $Name + '_START>>'))
        $mE = @([regex]::Matches($content, '(?m)^# <<' + $Name + '_END>>'))
        if ($mS.Count -ne 1 -or $mE.Count -ne 1) {
            throw "the <<$Name>> markers were not found exactly once in the script."
        }
        $i1 = $mS[0].Index + $mS[0].Length
        $i2 = $mE[0].Index
        if ($i2 -le $i1) { throw "the <<$Name>> markers are out of order." }

        # Keep the file's own line-ending style (CRLF or LF)
        $nl    = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
        $block = [regex]::Replace($NewBlock, '\r?\n', $nl)
        $newContent = $content.Substring(0, $i1) + $nl + $block + $content.Substring($i2)

        # (2) never write a script that does not parse
        $tokens = $null; $perr = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($newContent, [ref]$tokens, [ref]$perr)
        if ($perr -and $perr.Count -gt 0) {
            throw "the generated data block is not valid PowerShell ($($perr[0].Message)). The script file was left untouched."
        }

        # (3) + (4) atomic write, UTF-8 with BOM
        $tmp = "$ScriptPath.tmp"
        [System.IO.File]::WriteAllText($tmp, $newContent, (New-Object System.Text.UTF8Encoding($true)))
        for ($try = 1; ; $try++) {
            try { Move-Item -LiteralPath $tmp -Destination $ScriptPath -Force -ErrorAction Stop; break }
            catch { if ($try -ge 10) { throw }; Start-Sleep -Milliseconds 200 }   # another process may be reading the file
        }
        return $true
    }
    catch {
        Show-Message "Error saving '$Name' data: $($_.Exception.Message)" "Error"
        return $false
    }
    finally { if ($mtx) { if ($owned) { try { $mtx.ReleaseMutex() } catch { } }; $mtx.Dispose() } }
}

# Rewrites the AppsConfig section (Module 2).
# Groups by category (A-Z) and sorts apps by name (A-Z) within each category.
function Save-AppsToScript {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$AppsConfig = @(`n")
    foreach ($cat in @(Get-AppCategories)) {
        [void]$sb.Append("`n    # --- $cat ---`n")
        $appsInCat = @($script:AppsConfig | Where-Object { $_.Category -eq $cat } | Sort-Object Name)
        foreach ($a in $appsInCat) {
            [void]$sb.Append("    " + (ConvertTo-AppLiteral $a) + "`n")
        }
    }
    [void]$sb.Append(")`n")
    $ok = Update-ScriptSection -Name "APPSCONFIG" -NewBlock $sb.ToString()
    if ($ok -and @($script:ExtraCategories).Count) {
        $used = @(Get-AppCategories)
        $left = @($script:ExtraCategories | Where-Object { $used -notcontains $_ })
        if ($left.Count -ne @($script:ExtraCategories).Count) { $script:ExtraCategories = $left; [void](Save-CategoriesToScript) }
    }
    return $ok
}

# Rewrites the PredefinedLists section (Module 3).
function Save-ListsToScript {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$PredefinedLists = @(`n")
    foreach ($list in $script:AppLists) {
        [void]$sb.Append("`n    @{`n        Name = $(ConvertTo-PsLiteral $list.Name)`n        Apps = @(`n")
        foreach ($a in @($list.Apps)) {
            [void]$sb.Append("            " + (ConvertTo-AppLiteral $a) + "`n")
        }
        [void]$sb.Append("        )`n    }`n")
    }
    [void]$sb.Append(")`n")
    return (Update-ScriptSection -Name "LISTS" -NewBlock $sb.ToString())
}

# Rewrites the SyncConfig section (Module 4).
function Save-SyncConfigToScript {
    $s      = $script:SyncSettings
    $recent = @(@($s.RecentUrls) | Where-Object { $_ } | Select-Object -First 5)
    $recentLit = if ($recent.Count -gt 0) {
        "@(" + ((@($recent | ForEach-Object { ConvertTo-PsLiteral $_ })) -join ", ") + ")"
    } else { "@()" }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$SyncConfig = @{`n")
    [void]$sb.Append("    DefaultUrl = $(ConvertTo-PsLiteral $s.DefaultUrl)`n")
    [void]$sb.Append("    LastUrl    = $(ConvertTo-PsLiteral $s.LastUrl)`n")
    [void]$sb.Append("    LastSync   = $(ConvertTo-PsLiteral $s.LastSync)`n")
    [void]$sb.Append("    LastHash   = $(ConvertTo-PsLiteral $s.LastHash)`n")
    [void]$sb.Append("    RecentUrls = $recentLit`n")
    $pins = @(@($s.PinnedCerts) | Where-Object { $_ })
    $pinLit = if ($pins.Count -gt 0) {
        "@(" + ((@($pins | ForEach-Object { ConvertTo-PsLiteral $_ })) -join ", ") + ")"
    } else { "@()" }
    [void]$sb.Append("    PinnedCerts = $pinLit`n")
    [void]$sb.Append("    StartupEnabled    = $(if ($s.StartupEnabled) { '$true' } else { '$false' })`n")
    [void]$sb.Append("    StartupMode       = $(ConvertTo-PsLiteral $s.StartupMode)`n")
    [void]$sb.Append("    StartupApps       = $(if ($s.StartupApps) { '$true' } else { '$false' })`n")
    [void]$sb.Append("    StartupScripts    = $(if ($s.StartupScripts) { '$true' } else { '$false' })`n")
    [void]$sb.Append("    StartupWol        = $(if ($s.StartupWol) { '$true' } else { '$false' })`n")
    [void]$sb.Append("    StartupSourceMode = $(ConvertTo-PsLiteral $s.StartupSourceMode)`n")
    [void]$sb.Append("    StartupSource     = $(ConvertTo-PsLiteral $s.StartupSource)`n")
    [void]$sb.Append("    StartupAppsUrl    = $(ConvertTo-PsLiteral $s.StartupAppsUrl)`n")
    [void]$sb.Append("    StartupScriptsUrl = $(ConvertTo-PsLiteral $s.StartupScriptsUrl)`n")
    [void]$sb.Append("    StartupWolUrl     = $(ConvertTo-PsLiteral $s.StartupWolUrl)`n")
    [void]$sb.Append("    StartupServeEnabled = $(if ($s.StartupServeEnabled) { '$true' } else { '$false' })`n")
    [void]$sb.Append("    StartupServeDir     = $(ConvertTo-PsLiteral $s.StartupServeDir)`n")
    [void]$sb.Append("    StartupLocalHosts   = $(ConvertTo-PsLiteral $s.StartupLocalHosts)`n")
    [void]$sb.Append("}`n")
    return (Update-ScriptSection -Name "SYNCCONFIG" -NewBlock $sb.ToString())
}

