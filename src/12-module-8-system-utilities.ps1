# ============================================================================
# MODULE 8: SYSTEM UTILITIES
#
# Ensure-Winget            -> checks or installs Winget (with PS7 fallback)
# Search-Winget            -> searches Winget and returns parsed results
# Test-WingetId            -> verifies an exact Winget ID via 'winget show'
# Download-File            -> download with a progress bar (single request)
# Get-RemoteBytes          -> download to memory with timeout + size cap
# Get-RemoteScriptContent / Confirm-RemoteScriptTrust / Invoke-RemoteScript
#                          -> fetch, human-vet and run remote .ps1 (child process)
# Show-OpenFileDialog / Show-SaveFileDialog -> native file dialogs
# Get-Sha256Hex / Convert-BytesToText / Read-JsonFile / Write-JsonFile
#                          -> encoding-safe JSON I/O and integrity hashes
# Resolve-CatalogSource / Get-CatalogBytes
#                          -> classify and fetch a catalog (URL or local file)
# New-CatalogObject        -> catalog object for "Export full database"
# ============================================================================

# Checks whether Winget is available. If not, tries to install it.
# Compatible with PS5 (Add-AppxPackage) and PS7 (falls back to powershell.exe).
function Ensure-Winget {
    if (Get-Command winget -ErrorAction SilentlyContinue) { return $true }

    Show-Message "Winget not detected. Attempting to install..." "Warning"
    try {
        $pkg = "$env:TEMP\winget_setup.msixbundle"
        (New-Object System.Net.WebClient).DownloadFile("https://aka.ms/getwinget", $pkg)

        if (Get-Command Add-AppxPackage -ErrorAction SilentlyContinue) {
            Add-AppxPackage -Path $pkg -ForceUpdateFromAnyVersion
        } else {
            # PS7 doesn't always load the Appx module - delegate to Windows PowerShell
            powershell.exe -NoProfile -Command "Add-AppxPackage -Path '$pkg' -ForceUpdateFromAnyVersion"
        }
        Start-Sleep -Seconds 2
        return ($null -ne (Get-Command winget -ErrorAction SilentlyContinue))
    }
    catch {
        Show-Message "Could not install Winget: $($_.Exception.Message)" "Error"
        return $false
    }
}

# Searches Winget for a term and returns an array of PSCustomObject {Name, ID, Source}.
#
# Winget has no machine-readable output for 'search' (still text-only as of
# the current stable release), so this parses the rendered console table.
# Instead of splitting on whitespace runs - which breaks whenever a long Name
# leaves only a single space before the Id column (e.g. "Burp Suite Community
# Edition" butting up against "PortSwigger.BurpSuite.Community", corrupting
# both fields) - it locates the "Id" header's character offset and slices
# every row at that fixed position. Winget renders this as a true fixed-width
# table, so every row's columns start at the same offset as the header label,
# regardless of content length on any individual row.
function Search-Winget {
    param([string]$SearchTerm)
    Write-Host " Searching Winget for '$SearchTerm'..." -ForegroundColor Cyan

    # Preserve and restore encoding so we don't break the rest of the session
    $origEnc = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8

    $raw = (@(Invoke-Busy -Label "Searching Winget" -Script {
        param($q) winget search "$q" --accept-source-agreements --disable-interactivity 2>&1 | Out-String -Width 500
    } -ArgumentList @($SearchTerm)) -join "")

    [Console]::OutputEncoding = $origEnc

    $lines = @($raw -split "[\r\n]+")

    # Locate the header row by finding "Id" as a whole word preceded by one or
    # two other words (the Name/Nombre/Nom/... column label). This avoids
    # hardcoding every language Winget ships in, since "Id" itself is never
    # translated.
    $headerIdx = -1
    for ($i = 0; $i -lt [Math]::Min(15, $lines.Count); $i++) {
        if ($lines[$i] -match '^\S+(\s+\S+)?\s+Id\s') { $headerIdx = $i; break }
    }
    if ($headerIdx -lt 0) { return @() }   # No results table found (likely zero matches)

    $header = $lines[$headerIdx]

    $idHeaderMatch = [regex]::Match($header, '(?<=\s)Id(?=\s|$)')
    if (-not $idHeaderMatch.Success) { return @() }
    $idStart = $idHeaderMatch.Index

    # Find where the NEXT column (Version/Version/...) starts, so we know
    # where the Id column ends. This stays constant for every row because
    # Winget computes one fixed width per column across the whole table.
    $tail         = $header.Substring($idStart + $idHeaderMatch.Length)
    $nextColMatch = [regex]::Match($tail, '\S')
    $idEnd        = if ($nextColMatch.Success) { $idStart + $idHeaderMatch.Length + $nextColMatch.Index } else { -1 }

    $results = @()
    for ($i = $headerIdx + 1; $i -lt $lines.Count; $i++) {
        $l       = $lines[$i]
        $trimmed = $l.Trim()

        if ([string]::IsNullOrWhiteSpace($trimmed))                         { continue }
        if ($trimmed -match "^-+$")                                         { continue }   # separator row
        if ($trimmed -match "^(Check|Buscando|Searching|Found|Encontrado)") { continue }
        if ($trimmed -match "^\d+\s*%$")                                    { continue }
        if ($trimmed -match "^No se encontraron")                          { continue }
        if ($trimmed -match "^No package found")                           { continue }

        if ($l.Length -le $idStart) { continue }   # row shorter than the Id column start - not real data

        $name = $l.Substring(0, $idStart).Trim()
        $id   = if ($idEnd -gt $idStart -and $idEnd -le $l.Length) {
            $l.Substring($idStart, $idEnd - $idStart).Trim()
        } else {
            $l.Substring($idStart).Trim()
        }

        if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($id)) { continue }

        $src = if ($l -match "(?i)msstore|\bstore\b") { "MS Store" } else { "Winget" }
        $results += [PSCustomObject]@{ Name = $name; ID = $id; Source = $src }
    }

    return $results
}

# Verifies that an exact Winget package ID exists, via 'winget show --exact'.
# Returns the package's display name on success, or $null if not found.
# Used as a manual-entry fallback when search can't find a given app, and to
# validate user-typed IDs before they're saved to the database.
function Test-WingetId {
    param([string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $null }

    try {
        $origEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $raw = (@(Invoke-Busy -Label "Verifying the ID with Winget" -Script {
            param($i) winget show --id "$i" --exact --accept-source-agreements --disable-interactivity 2>&1 | Out-String
        } -ArgumentList @($Id)) -join "")
        [Console]::OutputEncoding = $origEnc
    }
    catch { return $null }

    # The Id is always echoed verbatim in brackets, e.g. "Found Burp Suite
    # Community Edition [PortSwigger.BurpSuite.Community]" - locale-independent,
    # unlike the surrounding "Found"/"Encontrado" wording.
    $marker = "[$Id]"
    $idx = $raw.IndexOf($marker)
    if ($idx -lt 0) { return $null }

    $lineStart = $raw.LastIndexOf("`n", $idx) + 1
    $name = $raw.Substring($lineStart, $idx - $lineStart).Trim()
    $name = $name -replace '^\S+\s+', ''   # drop a leading locale word like "Found "/"Encontrado "
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $Id }
    # Description of the package (label translated by winget: English, Spanish, French, German,
    # Italian, Portuguese). First line only, at most 300 chars. Kept for the "add app" flows.
    $desc = ""
    $m = [regex]::Match($raw, '(?im)^\s*(Description|Short Description|Descripci.n|Beschreibung|Descrizione|Descri..o)\s*:\s*(.+)$')
    if ($m.Success) { $desc = ConvertTo-SafeText $m.Groups[2].Value 300 }
    $script:WingetLastInfo = @{ Id = $Id; Name = $name; Description = $desc }
    return $name
}

# Description of a winget package (from 'winget show'), "" when unknown. Reuses the last lookup.
function Get-WingetDescription {
    param([string]$Id)
    if ($script:WingetLastInfo -and $script:WingetLastInfo.Id -eq $Id) { return [string]$script:WingetLastInfo.Description }
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return "" }
    [void](Test-WingetId -Id $Id)
    if ($script:WingetLastInfo -and $script:WingetLastInfo.Id -eq $Id) { return [string]$script:WingetLastInfo.Description }
    return ""
}

# Downloads a file from a URL showing a console progress bar.
# Returns $true on success, $false on failure (a partial file is deleted).
# One single request: the same stream gives the size (progress bar) and the data.
function Download-File {
    param(
        [string]$Url,
        [string]$Destination
    )
    $wc = $null; $stream = $null; $fs = $null; $ok = $false
    try {
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "ITToolBox/$SCRIPT_VERSION")

        $stream = $wc.OpenRead($Url)
        $total  = [int64]0
        [void][int64]::TryParse("$($wc.ResponseHeaders['Content-Length'])", [ref]$total)
        $fs = [System.IO.File]::Create($Destination)

        if ($total -le 0) {
            # No Content-Length: plain copy without a progress bar
            Write-Host "    Downloading (unknown size)..." -ForegroundColor DarkGray
            $stream.CopyTo($fs)
            $ok = $true
            return $true
        }

        # Streamed download with progress
        $buf = New-Object byte[] 1048576
        $dl  = [int64]0
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $fs.Write($buf, 0, $read)
            $dl  += $read
            $pct  = [math]::Min(100, [math]::Round(($dl / $total) * 100))
            $mbDl = [math]::Round($dl    / 1MB, 1)
            $mbTo = [math]::Round($total / 1MB, 1)
            Write-Progress `
                -Activity "Downloading $(Split-Path $Url -Leaf)" `
                -Status   "$pct%  ($mbDl MB / $mbTo MB)" `
                -PercentComplete $pct
        }
        $ok = $true
        return $true
    }
    catch {
        Show-Message "Download error: $($_.Exception.Message)" "Error"
        return $false
    }
    finally {
        # Guarantee streams are closed even if an exception occurred
        try { if ($fs)     { $fs.Close()     } } catch {}
        try { if ($stream) { $stream.Close() } } catch {}
        try { if ($wc)     { $wc.Dispose()   } } catch {}
        try { Write-Progress -Activity "Downloading" -Completed } catch {}
        if (-not $ok) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }
    }
}

# Certificate validation helper (compiled once per session). It behaves exactly like the
# default validation EXCEPT for one thing: when the certificate is rejected it records why
# (so we can tell you), and accepts it only if its SHA-256 fingerprint equals the pin you
# explicitly approved for that host:port. No pin -> same result as the default (reject).
function Initialize-CertHelper {
    if ('AMCert' -as [type]) { return }
    $src = @'
using System;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
public static class AMCert {
    public static string Pin = "";
    public static bool Rejected = false;
    public static string Errors = "";
    public static string Subject = "";
    public static string Issuer = "";
    public static string NotBefore = "";
    public static string NotAfter = "";
    public static string Sha256 = "";
    public static void Reset() {
        Rejected = false; Errors = ""; Subject = ""; Issuer = "";
        NotBefore = ""; NotAfter = ""; Sha256 = "";
    }
    public static bool Validate(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors) {
        if (errors == SslPolicyErrors.None) { return true; }
        string fp = "";
        try {
            using (SHA256 sha = SHA256.Create()) {
                fp = BitConverter.ToString(sha.ComputeHash(cert.GetRawCertData())).Replace("-", "").ToLowerInvariant();
            }
        } catch (Exception) { }
        if (Pin.Length > 0 && fp == Pin) { return true; }
        Rejected = true;
        Errors = errors.ToString();
        try {
            if (chain != null) {
                string cs = "";
                foreach (X509ChainStatus st in chain.ChainStatus) { cs += st.Status.ToString() + " "; }
                if (cs.Trim().Length > 0) { Errors += " (chain: " + cs.Trim() + ")"; }
            }
        } catch (Exception) { }
        try {
            X509Certificate2 c2 = new X509Certificate2(cert);
            Subject = c2.Subject; Issuer = c2.Issuer;
            NotBefore = c2.NotBefore.ToString("yyyy-MM-dd");
            NotAfter = c2.NotAfter.ToString("yyyy-MM-dd");
        } catch (Exception) { }
        Sha256 = fp;
        return false;
    }
    public static RemoteCertificateValidationCallback GetCallback() {
        return new RemoteCertificateValidationCallback(Validate);
    }
}
'@
    Add-Type -TypeDefinition $src -Language CSharp
}

# Returns the approved certificate fingerprint for "host:port" ("" when none).
function Get-CertPin {
    param([string]$HostPort)
    foreach ($e in @($script:SyncSettings.PinnedCerts)) {
        if ($e -and $e.StartsWith($HostPort.ToLowerInvariant() + "|")) { return $e.Substring($HostPort.Length + 1) }
    }
    return ""
}

# Downloads a URL into memory with a timeout and a hard size cap (HTTP/HTTPS only).
# Returns a [byte[]] (wrapped so PowerShell does not unroll it). Throws on any failure.
function Get-RemoteBytes {
    param([string]$Url, [int64]$MaxBytes = 5242880, [int]$TimeoutSec = 20)

    $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
    $req.UserAgent         = "ITToolBox/$SCRIPT_VERSION"
    $req.Timeout           = $TimeoutSec * 1000
    $req.ReadWriteTimeout  = $TimeoutSec * 1000
    $req.AllowAutoRedirect = $true
    $req.CachePolicy       = New-Object System.Net.Cache.RequestCachePolicy([System.Net.Cache.RequestCacheLevel]::NoCacheNoStore)

    if ($Url -match '^https://') {
        Initialize-CertHelper
        $uri = [Uri]$Url
        [AMCert]::Reset()
        [AMCert]::Pin = (Get-CertPin -HostPort ("{0}:{1}" -f $uri.Host.ToLowerInvariant(), $uri.Port))
        $req.ServerCertificateValidationCallback = [AMCert]::GetCallback()
    }

    $dlHost = try { ([Uri]$Url).Host } catch { $Url }
    Show-Progress -Activity "Downloading" -Status "Connecting to $dlHost..." -Id 5
    try { $resp = $req.GetResponse() } catch { Complete-Progress -Id 5; throw }
    $st   = $null
    try {
        if ($resp.ContentLength -gt $MaxBytes) {
            throw "the response is larger than the allowed maximum ($([math]::Round($MaxBytes / 1MB, 1)) MB)."
        }
        $st  = $resp.GetResponseStream()
        $ms  = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 65536
        $len = [int64]$resp.ContentLength
        while (($n = $st.Read($buf, 0, $buf.Length)) -gt 0) {
            $ms.Write($buf, 0, $n)
            $kb = [int]($ms.Length / 1KB)
            if ($len -gt 0) { Show-Progress -Activity "Downloading" -Status ("{0}: {1} / {2} KB" -f $dlHost, $kb, [int]($len / 1KB)) -Percent ([int]($ms.Length * 100 / $len)) -Id 5 }
            else { Show-Progress -Activity "Downloading" -Status ("{0}: {1} KB" -f $dlHost, $kb) -Id 5 }
            if ($ms.Length -gt $MaxBytes) {
                throw "the response is larger than the allowed maximum ($([math]::Round($MaxBytes / 1MB, 1)) MB)."
            }
        }
        return ,$ms.ToArray()
    }
    finally {
        Complete-Progress -Id 5
        try { if ($st) { $st.Close() } } catch {}
        try { $resp.Close() } catch {}
    }
}

# Downloads the raw text content of a remote script. Does NOT execute it.
# Only accepts https:// URLs. Returns $null on failure.
function Get-RemoteScriptContent {
    param([string]$Url)
    if ($Url -notmatch '^https://') {
        Show-Message "Only HTTPS script URLs are allowed for safety." "Error"
        return $null
    }
    try {
        $bytes = Get-RemoteBytes -Url $Url -MaxBytes 2097152 -TimeoutSec 30
        return (Convert-BytesToText $bytes)
    }
    catch {
        Show-Message "Could not download the script: $($_.Exception.Message)" "Error"
        return $null
    }
}

# Shows a preview of a remote script's content and asks the user to confirm they
# trust the source. Used ONLY at curation time (adding/editing an app or a
# prerequisite, or accepting one from a synced catalog) - it never executes
# anything, it just lets a human vet the code before it's saved to the database
# for later unattended use.
function Confirm-RemoteScriptTrust {
    param([string]$Url)

    $code = Get-RemoteScriptContent -Url $Url
    if ($null -eq $code) { return $false }

    Show-Header
    Show-PageTitle "REMOTE SCRIPT PREVIEW"
    Write-Host " Source: $Url" -ForegroundColor Cyan
    Write-Host ""
    $lines = $code -split "`r?`n"
    $n = [Math]::Min(25, $lines.Count)
    for ($i = 0; $i -lt $n; $i++) { Write-Host "   $($lines[$i])" -ForegroundColor Gray }
    if ($lines.Count -gt $n) {
        Write-Host "   ... ($($lines.Count - $n) more line(s) not shown)" -ForegroundColor DarkGray
    }
    Write-Host ""
    Write-Host " This script will run automatically and unattended every time this" -ForegroundColor Yellow
    Write-Host " app or prerequisite is installed. ITToolBox does not re-check the" -ForegroundColor Yellow
    Write-Host " remote content before each run - only add sources you fully trust." -ForegroundColor Yellow
    Show-Separator
    $confirm = (Read-Host " Do you trust this source and want to save it? (YES)").Trim().ToUpper()
    return ($confirm -eq "YES")
}

# Splits an argument string into separate arguments, honouring "double" and 'single'
# quotes:  -Name "My App" -Silent   ->   @('-Name','My App','-Silent')
function Split-ArgumentString {
    param([string]$Text)
    $out = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    foreach ($m in [regex]::Matches($Text, '"[^"]*"|''[^'']*''|\S+')) {
        $v = $m.Value
        if ($v.Length -ge 2 -and (($v[0] -eq '"' -and $v[$v.Length - 1] -eq '"') -or ($v[0] -eq "'" -and $v[$v.Length - 1] -eq "'"))) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $out += $v
    }
    return @($out)
}

# Downloads and EXECUTES a remote script. Used at install time, where the source is
# assumed already vetted via Confirm-RemoteScriptTrust when it was added to the database.
# The script runs in a CHILD PowerShell process (-File): an 'exit' inside it cannot close
# ITToolBox, its variables cannot leak into this session, and the arguments are passed
# as real arguments - never through Invoke-Expression, so a malicious catalog entry cannot
# smuggle extra commands into the Params field.
# Returns $true when the script ends with exit code 0.
function Invoke-RemoteScript {
    param(
        [string]$Url,
        [string]$Arguments = ""
    )

    $code = Get-RemoteScriptContent -Url $Url
    if ($null -eq $code) { return $false }

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ittoolbox_script_{0}.ps1" -f [System.IO.Path]::GetRandomFileName())
    try {
        # UTF-8 with BOM so Windows PowerShell 5.1 reads non-ASCII content correctly
        [System.IO.File]::WriteAllText($tmp, $code, (New-Object System.Text.UTF8Encoding($true)))
        $exe     = (Get-Process -Id $PID).Path          # powershell.exe or pwsh(.exe), whichever is running us
        $argList = @(Split-ArgumentString $Arguments)
        & $exe -NoProfile -ExecutionPolicy Bypass -File $tmp @argList | Out-Host   # shown, and kept out of the return value
        $rc = $LASTEXITCODE
        if ($rc -ne 0) {
            Show-Message "The script finished with exit code $rc." "Warning"
            return $false
        }
        return $true
    }
    catch {
        Show-Message "Error executing script: $($_.Exception.Message)" "Error"
        return $false
    }
    finally {
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}

# Native Windows dialog to open a file.
# Returns the selected path, or $null if cancelled.
function Show-OpenFileDialog {
    param(
        [string]$Title  = "Select file",
        [string]$Filter = "JSON (*.json)|*.json|All files (*.*)|*.*"
    )
    Add-Type -AssemblyName System.Windows.Forms
    $d = New-Object System.Windows.Forms.OpenFileDialog
    $d.Title  = $Title
    $d.Filter = $Filter
    $d.InitialDirectory = if ($ScriptPath -and (Test-Path $ScriptPath)) {
        Split-Path -Parent $ScriptPath
    } else { $env:USERPROFILE }

    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.FileName }
    return $null
}

# Native Windows dialog to pick a folder. Returns the path, or $null if cancelled.
function Show-FolderDialog {
    param([string]$Title = "Select folder")
    Add-Type -AssemblyName System.Windows.Forms
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description         = $Title
    $d.ShowNewFolderButton = $false
    $d.SelectedPath = if ($ScriptPath -and (Test-Path $ScriptPath)) { Split-Path -Parent $ScriptPath } else { $env:USERPROFILE }
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.SelectedPath }
    return $null
}

# Native Windows dialog to save a file.
# Returns the chosen path, or $null if cancelled.
function Show-SaveFileDialog {
    param(
        [string]$Title   = "Save file",
        [string]$Filter  = "JSON (*.json)|*.json|All files (*.*)|*.*",
        [string]$Default = "export.json"
    )
    Add-Type -AssemblyName System.Windows.Forms
    $d = New-Object System.Windows.Forms.SaveFileDialog
    $d.Title    = $Title
    $d.Filter   = $Filter
    $d.FileName = $Default
    $d.InitialDirectory = if ($ScriptPath -and (Test-Path $ScriptPath)) {
        Split-Path -Parent $ScriptPath
    } else { $env:USERPROFILE }

    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.FileName }
    return $null
}

# ---------------------------------------------------------------------------
# Catalog / JSON helpers
# ---------------------------------------------------------------------------

# SHA-256 of a byte array, as 64 lowercase hex characters.
function Get-Sha256Hex {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try   { return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

# Decodes bytes to text: UTF-8 (with or without BOM) or UTF-16 (with BOM).
# Windows PowerShell 5.1's Get-Content would read a BOM-less UTF-8 file as ANSI and
# corrupt accents; decoding explicitly behaves the same on 5.1 and 7+.
function Convert-BytesToText {
    param([byte[]]$Bytes)
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return [System.Text.Encoding]::Unicode.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    $start = 0
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { $start = 3 }
    return (New-Object System.Text.UTF8Encoding($false)).GetString($Bytes, $start, $Bytes.Length - $start)
}

# Reads and parses a JSON file (encoding-safe). Throws if the file is not valid JSON.
function Read-JsonFile {
    param([string]$Path)
    $txt = Convert-BytesToText ([System.IO.File]::ReadAllBytes($Path))
    return ($txt | ConvertFrom-Json)
}

# Writes an object as JSON, UTF-8 WITHOUT BOM (the right format for a file you publish
# on a web server: every JSON parser accepts it).
function Write-JsonFile {
    param([string]$Path, [object]$Data)
    $json = $Data | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

# Builds the direct-download URL of a Nextcloud / ownCloud public share from any of its
# addresses, or returns $null when the URL is not a share address:
#   https://host:port/s/<token>                                   -> .../s/<token>/download
#   https://host/index.php/s/<token>/                             -> .../s/<token>/download
#   https://host:port/s/AppDB?dir=/&editing=false&openfile=true   -> .../s/AppDB/download
#       (the address your browser shows when it opens the file inside Nextcloud)
# The /s/<token> address is the web PAGE of the share (HTML); only /download returns the
# file. -Strict requires a token of 6+ letters/digits (used for the automatic up-front
# conversion); without it any token is accepted (used for the retry after an HTML answer).
function Get-ShareDirectUrl {
    param([string]$Url, [switch]$Strict)
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return $null }
    $pattern = if ($Strict) { '^(.*/)?s/[A-Za-z0-9]{6,}/?$' } else { '^(.*/)?s/[^/]+/?$' }
    if ($u.AbsolutePath -notmatch $pattern) { return $null }
    return ($u.GetLeftPart([UriPartial]::Path).TrimEnd('/') + "/download")
}

# Direct-download address of a Google Drive / OneDrive / SharePoint / Dropbox / GitHub share link.
# Returns @{ Url; Note } or $null when the address is not one of those. The file must be shared
# as "Anyone with the link" (viewer); private files cannot be downloaded without signing in.
function Get-CloudDirectUrl {
    param([string]$Url)
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return $null }
    $h = $u.Host.ToLowerInvariant()
    if ($h -eq 'drive.google.com') {
        $id = $null
        if ($u.AbsolutePath -match '^/file/d/([A-Za-z0-9_-]{10,})') { $id = $Matches[1] }
        elseif ($u.Query -match '[?&]id=([A-Za-z0-9_-]{10,})') { $id = $Matches[1] }
        if ($id) { return @{ Url = "https://drive.google.com/uc?export=download&id=$id"; Note = "Google Drive link detected - using the direct download address." } }
        return $null
    }
    if ($h -eq '1drv.ms' -or $h -eq 'onedrive.live.com') {
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Url)).TrimEnd('=').Replace('/', '_').Replace('+', '-')
        return @{ Url = "https://api.onedrive.com/v1.0/shares/u!$b64/root/content"; Note = "OneDrive link detected - using the direct download address." }
    }
    if ($h -like '*.sharepoint.com') {
        if ($u.Query -match '(^|[?&])download=1') { return $null }
        $sep = if ($u.Query) { '&' } else { '?' }
        return @{ Url = ($Url + $sep + 'download=1'); Note = "SharePoint / OneDrive for Business link detected - using the direct download address." }
    }
    if ($h -eq 'www.dropbox.com' -or $h -eq 'dropbox.com') {
        $d = $Url -replace '([?&])dl=0', '$1dl=1'
        if ($d -notmatch '[?&]dl=1') { $d = $d + $(if ($d -match '\?') { '&' } else { '?' }) + 'dl=1' }
        if ($d -ne $Url) { return @{ Url = $d; Note = "Dropbox link detected - using the direct download address." } }
        return $null
    }
    if (($h -eq 'github.com' -or $h -eq 'www.github.com') -and $u.AbsolutePath -match '^/([^/]+)/([^/]+)/blob/(.+)$') {
        return @{ Url = "https://raw.githubusercontent.com/$($Matches[1])/$($Matches[2])/$($Matches[3])"; Note = "GitHub link detected - using the raw file address." }
    }
    return $null
}

# Converts a share address into its direct-download URL (Nextcloud / ownCloud with a strict token
# check, or Google Drive / OneDrive / Dropbox / GitHub). Returns @{ Url; Changed; Note }.
# Anything that is not a share address is returned unchanged.
function ConvertTo-DirectShareUrl {
    param([string]$Url)
    $direct = Get-ShareDirectUrl -Url $Url -Strict
    if ($direct) { return @{ Url = $direct; Changed = $true; Note = "Nextcloud/ownCloud share link detected - using the direct download address (/download)." } }
    $cloud = Get-CloudDirectUrl -Url $Url
    if ($cloud) { return @{ Url = $cloud.Url; Changed = $true; Note = $cloud.Note } }
    return @{ Url = $Url; Changed = $false; Note = "" }
}

# Classifies a catalog source typed by the user.
# Returns @{ Kind = "Url"|"File"; Value; Secure; Note } or $null when it is not usable.
# Note is non-empty when the address was adjusted (e.g. a Nextcloud share link).
#   http://... and https://...   -> Url   (Secure only for https)
#   file:///C:/x.json, C:\x.json, \\nas\share\x.json  -> File
#   ftp:// and any other scheme  -> rejected
function Resolve-CatalogSource {
    param([string]$Text)
    $s = (ConvertTo-SafeText $Text 2000).Trim([char]34, [char]39).Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }

    if ($s -match '^https?://') {
        $u = $null
        if (-not [Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u)) { return $null }
        if ([string]::IsNullOrWhiteSpace($u.Host)) { return $null }
        $note = ""
        $conv = ConvertTo-DirectShareUrl -Url $s
        if ($conv.Changed) {
            $s    = $conv.Url
            $note = $conv.Note
        }
        return @{ Kind = "Url"; Value = $s; Secure = ($u.Scheme -eq "https"); Note = $note }
    }
    if ($s -match '^file://') {
        $u = $null
        if (-not [Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u)) { return $null }
        return @{ Kind = "File"; Value = $u.LocalPath; Secure = $true; Note = "" }
    }
    if ($s -match '^[A-Za-z][A-Za-z0-9+.\-]*://') { return $null }    # ftp://, etc.
    return @{ Kind = "File"; Value = $s; Secure = $true; Note = "" }
}

# Fetches the raw catalog bytes from a resolved source (URL or local file).
# Returns the [byte[]] (possibly empty) or $null after showing the reason.
function Get-CatalogBytes {
    param([hashtable]$Source, [switch]$Quiet)
    $script:LastCertFailure = $null
    $script:LastCatalogError = ""
    try {
        if ($Source.Kind -eq "File") {
            if (-not (Test-Path -LiteralPath $Source.Value -PathType Leaf)) {
                throw "file not found: $($Source.Value)"
            }
            if ((Get-Item -LiteralPath $Source.Value).Length -gt $CATALOG_MAX_BYTES) {
                throw "the file is larger than the allowed maximum ($([math]::Round($CATALOG_MAX_BYTES / 1MB, 1)) MB)."
            }
            return ,[System.IO.File]::ReadAllBytes($Source.Value)
        }
        return ,(Get-RemoteBytes -Url $Source.Value -MaxBytes $CATALOG_MAX_BYTES -TimeoutSec $CATALOG_TIMEOUT_SEC)
    }
    catch {
        $inner = @()
        $ex = $_.Exception.InnerException
        while ($ex) { $inner += $ex.Message; $ex = $ex.InnerException }
        $all = $_.Exception.Message + " " + ($inner -join " ")

        $script:LastCatalogError = $all.Trim()
        $innerU = @($inner | Select-Object -Unique)
        if (-not $Quiet) {
            Show-Message "Could not get the catalog: $($_.Exception.Message)" "Error"
            if ($innerU.Count -gt 0) { Write-Host "   Detail: $($innerU -join ' | ')" -ForegroundColor DarkGray }
        }

        $certRejected = $false
        if ($Source.Kind -eq "Url" -and $Source.Value -match '^https://' -and ('AMCert' -as [type])) {
            $certRejected = [AMCert]::Rejected
        }
        if ($certRejected) {
            $uri = [Uri]$Source.Value
            $script:LastCertFailure = @{
                HostPort  = ("{0}:{1}" -f $uri.Host.ToLowerInvariant(), $uri.Port)
                Errors    = [AMCert]::Errors
                Subject   = [AMCert]::Subject
                Issuer    = [AMCert]::Issuer
                NotBefore = [AMCert]::NotBefore
                NotAfter  = [AMCert]::NotAfter
                Sha256    = [AMCert]::Sha256
            }
        }
        elseif (-not $Quiet -and $all -match '(?i)trust|certificate|SSL|TLS|secure channel') {
            Write-Host "   The secure (HTTPS) connection could not be established. Besides an untrusted" -ForegroundColor Yellow
            Write-Host "   certificate, the server may only offer TLS versions this PC does not enable." -ForegroundColor Yellow
        }
        return $null
    }
}

# Builds the catalog object (the exact structure of "Export full database", which is also
# what you publish on the web and what Sync reads). -AppsOnly omits the packs.
function New-CatalogObject {
    param([switch]$AppsOnly)
    $apps = @(@($script:AppsConfig | Sort-Object Category, Name) | ForEach-Object { ConvertTo-ExportApp $_ })
    $o = [ordered]@{
        Format        = "ITToolBoxDB"
        SchemaVersion = 1
        ExportVersion = $SCRIPT_VERSION
        ExportDate    = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        TotalApps     = $apps.Count
        AppsConfig    = $apps
    }
    if (-not $AppsOnly) {
        $lists = @(@($script:AppLists) | ForEach-Object { ConvertTo-ExportPack $_ })
        $o["TotalLists"] = $lists.Count
        $o["Lists"]      = $lists
        $scr = @(@($script:Scripts | Sort-Object Category, Name) | ForEach-Object { ConvertTo-ExportScript $_ })
        $o["TotalScripts"] = $scr.Count
        $o["Scripts"]      = $scr
    }
    return $o
}



