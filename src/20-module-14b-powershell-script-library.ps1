# ============================================================================
# MODULE 14b: POWERSHELL SCRIPT LIBRARY
#
# Stores your own PowerShell scripts (5.1 or 7) INSIDE this file (Module 4b, base64 so any
# code is stored safely) or as an https link, and runs them in a child process with the
# engine you choose. Scripts can be loaded from .ps1 files, typed/pasted, or from JSON
# (a scripts file, or a full catalog that has a "Scripts" section), local or remote.
#
# ConvertTo-CanonicalScript / Test-ScriptEntry / Copy-Script -> normalize + validate
# ConvertTo-ScriptLiteral / Save-ScriptsToScript               -> persistence (Module 4b)
# Resolve-PsExe / Invoke-LibraryScript                         -> engines (5.1 / 7 / current)
# Confirm-ScriptCodeTrust                                      -> human review of any new code
# ConvertFrom-ScriptsObject / Invoke-ScriptsImport             -> JSON import (preview + modes)
# Show-ScriptsMenu                                             -> the menu
#
# JSON entry: { Name, Category, Engine (Any|5.1|7), Source (Embedded|Url), Url, Params,
#               Description, Code }   (Code is plain text in JSON)
# ============================================================================

function Format-ScriptCode {
    param([object]$Code)
    $c = if ($null -eq $Code) { "" } else { "$Code" }
    $c = [regex]::Replace($c, '[\x00\uFEFF]', '')
    return [regex]::Replace($c, "`r`n?", "`n")
}

function ConvertTo-CanonicalScript {
    param([object]$s)
    $name = ConvertTo-SafeText $s.Name 120
    $cat  = ConvertTo-SafeText $s.Category 60
    if ([string]::IsNullOrWhiteSpace($cat)) { $cat = "General" }
    $eng   = ConvertTo-SafeText $s.Engine 10
    $known = $VALID_ENGINES | Where-Object { $_ -eq $eng } | Select-Object -First 1
    $eng   = if ($known) { $known } else { "Any" }
    $url   = ConvertTo-SafeText $s.Url 1000
    $src   = if (("$($s.Source)" -eq "Url") -and $url) { "Url" } else { "Embedded" }

    $code = ""
    if ($src -eq "Embedded") {
        $url = ""
        if ($null -ne $s.Code -and "$($s.Code)" -ne "") { $code = Format-ScriptCode $s.Code }
        elseif ($s.Code64) {
            try { $code = Format-ScriptCode ((New-Object System.Text.UTF8Encoding($false)).GetString([Convert]::FromBase64String("$($s.Code64)"))) }
            catch { $code = "" }
        }
    }
    return @{
        Name        = $name
        Category    = $cat
        Engine      = $eng
        Source      = $src
        Url         = $url
        Params      = (ConvertTo-SafeText $s.Params 500)
        Description = (ConvertTo-SafeText $s.Description 300)
        Code        = $code
    }
}

# Returns $null when OK, or the reason the script is rejected.
function Test-ScriptEntry {
    param([hashtable]$S)
    if ([string]::IsNullOrWhiteSpace($S.Name)) { return "missing name" }
    if ($S.Source -eq "Url") {
        if ($S.Url -notmatch '^https://[^\s]+$') { return "script URL must start with https://" }
    } else {
        if ([string]::IsNullOrWhiteSpace($S.Code)) { return "empty script" }
        if ($S.Code.Length -gt $SCRIPT_MAX_CHARS) { return "script too large (limit $SCRIPT_MAX_CHARS characters)" }
    }
    return $null
}

function Copy-Script {
    param([object]$s)
    return @{
        Name = "$($s.Name)"; Category = "$($s.Category)"; Engine = "$($s.Engine)"; Source = "$($s.Source)"
        Url = "$($s.Url)"; Params = "$($s.Params)"; Description = "$($s.Description)"; Code = "$($s.Code)"
    }
}

function ConvertTo-ExportScript {
    param([object]$s)
    $c = Copy-Script $s
    return [ordered]@{
        Name = $c.Name; Category = $c.Category; Engine = $c.Engine; Source = $c.Source
        Url = $c.Url; Params = $c.Params; Description = $c.Description; Code = $c.Code
    }
}

function Get-ScriptCategories {
    return @($script:Scripts | ForEach-Object { $_.Category } | Sort-Object -Unique)
}

function Get-ScriptItems {
    $items = @()
    foreach ($s in @($script:Scripts | Sort-Object Category, Name)) {
        $eng = if ($s.Engine -eq "Any") { "any" } else { "PS $($s.Engine)" }
        $src = if ($s.Source -eq "Url") { "link" } else { "embedded" }
        $items += [PSCustomObject]@{
            Label = $s.Name; Value = $s; Tag = $s.Category; Disabled = $false; Note = "$eng | $src"
        }
    }
    return $items
}

# Stored form: Code as base64 (pure ASCII, no quoting problems, any code is safe).
function ConvertTo-ScriptLiteral {
    param([object]$s)
    $b64 = [Convert]::ToBase64String((New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$s.Code))
    return "@{Name=$(ConvertTo-PsLiteral $s.Name); Category=$(ConvertTo-PsLiteral $s.Category); Engine=$(ConvertTo-PsLiteral $s.Engine); Source=$(ConvertTo-PsLiteral $s.Source); Url=$(ConvertTo-PsLiteral $s.Url); Params=$(ConvertTo-PsLiteral $s.Params); Description=$(ConvertTo-PsLiteral $s.Description); Code64='$b64'}"
}

function Save-ScriptsToScript {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("`n`$ScriptsConfig = @(`n")
    foreach ($cat in @(Get-ScriptCategories)) {
        [void]$sb.Append("`n    # --- $cat ---`n")
        foreach ($s in @($script:Scripts | Where-Object { $_.Category -eq $cat } | Sort-Object Name)) {
            [void]$sb.Append("    " + (ConvertTo-ScriptLiteral $s) + "`n")
        }
    }
    [void]$sb.Append(")`n")
    return (Update-ScriptSection -Name "SCRIPTS" -NewBlock $sb.ToString())
}

# Reads a .ps1 file as normalized text, or $null (after showing why).
function Read-ScriptFile {
    param([string]$Path)
    try {
        if ((Get-Item -LiteralPath $Path).Length -gt ($SCRIPT_MAX_CHARS * 4)) {
            Show-Message "The file is too large." "Error"; return $null
        }
        $t = Format-ScriptCode (Convert-BytesToText ([System.IO.File]::ReadAllBytes($Path)))
        if ($t.Length -gt $SCRIPT_MAX_CHARS) { Show-Message "The script exceeds $SCRIPT_MAX_CHARS characters." "Error"; return $null }
        return $t
    }
    catch { Show-Message "Could not read the file: $($_.Exception.Message)" "Error"; return $null }
}

function Write-CodePaged {
    param([string]$Code, [int]$PageSize = 30)
    $lines = $Code -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        Write-Host ("  {0,4} | {1}" -f ($i + 1), $lines[$i]) -ForegroundColor Gray
        if ((($i + 1) % $PageSize) -eq 0 -and ($i + 1) -lt $lines.Count) { Wait-KeyPress }
    }
}

# Every new/changed piece of code must be read by a human once (per session) before it is kept.
function Confirm-ScriptCodeTrust {
    param([hashtable]$S)

    if ($S.Source -eq "Url") {
        $k = $S.Url
        if (-not $script:ScriptTrustCache.ContainsKey($k)) {
            $script:ScriptTrustCache[$k] = [bool](Confirm-RemoteScriptTrust -Url $k)
        }
        return $script:ScriptTrustCache[$k]
    }

    $sha = Get-Sha256Hex -Bytes ((New-Object System.Text.UTF8Encoding($false)).GetBytes($S.Code))
    $k   = "sha:$sha"
    if ($script:ScriptTrustCache.ContainsKey($k)) { return $script:ScriptTrustCache[$k] }

    $lines = $S.Code -split "`n"
    $n     = [Math]::Min(25, $lines.Count)
    while ($true) {
        Show-Header
        Show-PageTitle "SCRIPT PREVIEW"
        Write-Host " Name  : $($S.Name)   [engine: $($S.Engine)]" -ForegroundColor Cyan
        Write-Host " Lines : $($lines.Count)    SHA-256: $sha"    -ForegroundColor DarkGray
        Write-Host ""
        for ($i = 0; $i -lt $n; $i++) { Write-Host "   $($lines[$i])" -ForegroundColor Gray }
        if ($lines.Count -gt $n) { Write-Host "   ... ($($lines.Count - $n) more line(s) not shown)" -ForegroundColor DarkGray }
        Write-Host ""
        Write-Host " This code runs with Administrator rights every time you run it from" -ForegroundColor Yellow
        Write-Host " ITToolBox. Only keep code you have read and trust." -ForegroundColor Yellow
        Show-Separator
        $c = (Read-Host " YES = trust and keep | F = read all | anything else = reject").Trim().ToUpper()
        if ($c -eq "F") { Show-Header; Write-CodePaged -Code $S.Code; Wait-KeyPress; continue }
        $ok = ($c -eq "YES")
        $script:ScriptTrustCache[$k] = $ok
        return $ok
    }
}

# Path of the executable for an engine: "5.1" -> powershell.exe, "7" -> pwsh.exe,
# anything else -> the host running ITToolBox. $null when not installed.
function Resolve-PsExe {
    param([string]$Engine)
    switch ($Engine) {
        "5.1" {
            $p = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
            if (Test-Path -LiteralPath $p) { return $p }
            return $null
        }
        "7" {
            $c = Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($c) { return $c.Source }
            $p = Join-Path $env:ProgramFiles "PowerShell\7\pwsh.exe"
            if (Test-Path -LiteralPath $p) { return $p }
            return $null
        }
        default { return (Get-Process -Id $PID).Path }
    }
}

# Runs a library script in a CHILD process (-File): 'exit' cannot close ITToolBox and
# arguments are real arguments (never Invoke-Expression). Returns $true on exit code 0.
function Invoke-LibraryScript {
    param([hashtable]$S, [string]$Engine = "")
    if (-not $Engine) { $Engine = $S.Engine }
    $label = if ($Engine -eq "Any") { "current host" } else { "PowerShell $Engine" }
    Write-Host ""
    Write-Host " >> Running: $($S.Name)  [$label]" -ForegroundColor Green

    $exe = Resolve-PsExe $Engine
    if (-not $exe -and $Engine -eq "7") {
        Show-Message "PowerShell 7 is not installed." "Warning"
        if ((Read-Host " Install it now with Winget? Type YES").Trim().ToUpper() -eq "YES") {
            winget install --id Microsoft.PowerShell --exact --silent --accept-source-agreements --accept-package-agreements
            $exe = Resolve-PsExe "7"
        }
    }
    if (-not $exe) { Show-Message "Engine not available: $label." "Error"; return $false }

    $code = if ($S.Source -eq "Url") { Get-RemoteScriptContent -Url $S.Url } else { $S.Code }
    if ($null -eq $code) { return $false }

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ittoolbox_lib_{0}.ps1" -f [System.IO.Path]::GetRandomFileName())
    try {
        [System.IO.File]::WriteAllText($tmp, $code, (New-Object System.Text.UTF8Encoding($true)))
        $argList = @(Split-ArgumentString $S.Params)
        & $exe -NoProfile -ExecutionPolicy Bypass -File $tmp @argList | Out-Host   # shown, and kept out of the return value
        $rc = $LASTEXITCODE
        if ($rc -ne 0) { Show-Message "Finished with exit code $rc : $($S.Name)" "Warning"; return $false }
        Show-Message "Finished OK: $($S.Name)" "Success"
        return $true
    }
    catch { Show-Message "Error running script: $($_.Exception.Message)" "Error"; return $false }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

# Asks for an engine. Returns "Any" | "5.1" | "7", or $null for ENTER (no change).
function Read-EngineChoice {
    Write-Host ""
    Write-Host "   [1] Any (the PowerShell that runs ITToolBox)" -ForegroundColor White
    Write-Host "   [2] Windows PowerShell 5.1"                    -ForegroundColor White
    Write-Host "   [3] PowerShell 7+"                             -ForegroundColor White
    switch ((Read-Host " Engine [1-3 / ENTER = default]").Trim()) {
        "1" { return "Any" }
        "2" { return "5.1" }
        "3" { return "7" }
        default { return $null }
    }
}

# -----------------------------------------------------------------------------
function Show-RunScriptsMenu {
    $items = Get-ScriptItems
    if ($items.Count -eq 0) {
        Show-Message "The script library is empty. Add scripts first." "Warning"
        Wait-KeyPress; return
    }
    $res = Invoke-SelectionMenu `
        -Title   "RUN POWERSHELL SCRIPTS" `
        -Items   $items `
        -Actions @(
            @{ Key = "R"; Text = "Run with each script's own engine" },
            @{ Key = "W"; Text = "Run all in Windows PowerShell 5.1" },
            @{ Key = "P"; Text = "Run all in PowerShell 7" }
        ) `
        -GroupByTag
    if (-not $res) { return }
    if ($res.Items.Count -eq 0) { Show-Message "You didn't select any script." "Warning"; Start-Sleep -Seconds 1; return }

    $force = switch ($res.Action) { "W" { "5.1" } "P" { "7" } default { "" } }
    Show-Header
    Show-PageTitle "CONFIRM RUN"
    foreach ($s in $res.Items) {
        $e = if ($force) { $force } else { $s.Engine }
        Write-Host "   - $($s.Name)  [engine: $e]" -ForegroundColor White
    }
    Write-Host ""
    if ((Read-Host " Type YES to run (Administrator rights)").Trim().ToUpper() -ne "YES") { return }

    Show-Header
    Show-PageTitle "RUNNING $($res.Items.Count) SCRIPT(S)"
    foreach ($s in $res.Items) { [void](Invoke-LibraryScript -S $s -Engine $force) }
    Wait-KeyPress
}

function Show-ViewScript {
    $items = Get-ScriptItems
    if ($items.Count -eq 0) { Show-Message "The script library is empty." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "VIEW SCRIPT" -Items $items -GroupByTag -Single `
        -Actions @(@{ Key = "S"; Text = "Show selected" })
    if (-not $res -or $res.Action -ne "S" -or $res.Items.Count -eq 0) { return }
    $s = $res.Items[0]
    Show-Header
    Show-PageTitle "SCRIPT: $($s.Name)"
    Write-Host "  Category   : $($s.Category)" -ForegroundColor White
    Write-Host "  Engine     : $($s.Engine)"   -ForegroundColor White
    Write-Host "  Source     : $($s.Source)$(if($s.Url){'  ' + $s.Url})" -ForegroundColor White
    Write-Host "  Parameters : $(if($s.Params){$s.Params}else{'(none)'})" -ForegroundColor Gray
    Write-Host "  Description: $(if($s.Description){$s.Description}else{'(none)'})" -ForegroundColor Gray
    if ($s.Source -eq "Embedded") { Write-Host ""; Write-CodePaged -Code $s.Code }
    Wait-KeyPress
}

# -----------------------------------------------------------------------------
function Show-AddScript {
    Show-Header
    Show-PageTitle "ADD POWERSHELL SCRIPT"
    Write-Host "  [1] From a local .ps1 file   (a copy is stored inside ITToolBox)" -ForegroundColor White
    Write-Host "  [2] Type / paste the code    (finish with a line containing only :END)" -ForegroundColor White
    Write-Host "  [3] From an https URL        (stored as a copy or as a link)" -ForegroundColor White
    $m = (Read-Host " Option [1-3 / ENTER = cancel]").Trim()

    $code = $null; $url = ""; $source = "Embedded"; $defName = ""
    switch ($m) {
        "1" {
            $p = Show-OpenFileDialog -Title "Select a PowerShell script" -Filter "PowerShell (*.ps1)|*.ps1|All files (*.*)|*.*"
            if (-not $p) { return }
            $code = Read-ScriptFile -Path $p
            $defName = [System.IO.Path]::GetFileNameWithoutExtension($p)
        }
        "2" {
            Write-Host " Paste your code now. Type :END on its own line to finish." -ForegroundColor Gray
            $buf = New-Object System.Collections.Generic.List[string]
            while ($true) {
                $l = Read-Host
                if ($l.Trim() -eq ":END") { break }
                $buf.Add($l)
            }
            $code = Format-ScriptCode ($buf -join "`n")
        }
        "3" {
            $u = (Read-Host " Script URL (https://)").Trim()
            if ($u -notmatch '^https://[^\s]+$') { Show-Message "The URL must start with https://." "Error"; Wait-KeyPress; return }
            $mode = (Read-Host " [E] Store a copy inside ITToolBox  |  [L] Keep only the link (fetched at run time)").Trim().ToUpper()
            if ($mode -eq "L") { $source = "Url"; $url = $u; $code = "" }
            else {
                $raw = Get-RemoteScriptContent -Url $u
                if ($null -eq $raw) { Wait-KeyPress; return }
                $code = Format-ScriptCode $raw
            }
            try { $defName = [System.IO.Path]::GetFileNameWithoutExtension(([Uri]$u).AbsolutePath) } catch {}
        }
        default { return }
    }
    if ($source -eq "Embedded" -and [string]::IsNullOrWhiteSpace($code)) {
        Show-Message "No code to store." "Error"; Wait-KeyPress; return
    }

    $name = (Read-Host " Script name$(if($defName){" [$defName]"}) ").Trim()
    if (-not $name) { $name = $defName }
    if ([string]::IsNullOrWhiteSpace($name)) { Show-Message "Invalid name. Cancelled." "Error"; Wait-KeyPress; return }
    if (@($script:Scripts | Where-Object { $_.Name -ieq $name }).Count -gt 0) {
        Show-Message "A script named '$name' already exists." "Warning"; Wait-KeyPress; return
    }

    $cat = Read-CategoryChoice -Pool @(Get-ScriptCategories)
    if (-not $cat) { Show-Message "Operation cancelled." "Warning"; Wait-KeyPress; return }
    $eng = Read-EngineChoice
    if (-not $eng) { $eng = "Any" }
    $prm  = (Read-Host " Default arguments (ENTER = none)").Trim()
    $desc = (Read-Host " Description (ENTER = none)").Trim()

    $s = ConvertTo-CanonicalScript @{ Name = $name; Category = $cat; Engine = $eng; Source = $source; Url = $url
                                      Params = $prm; Description = $desc; Code = $code }
    $err = Test-ScriptEntry -S $s
    if ($err) { Show-Message "Cannot add: $err." "Error"; Wait-KeyPress; return }
    if (-not (Confirm-ScriptCodeTrust -S $s)) { Show-Message "Script not trusted - not saved." "Warning"; Wait-KeyPress; return }

    $script:Scripts += $s
    if (Save-ScriptsToScript) { Show-Message "Script '$($s.Name)' added to '$($s.Category)'." "Success" }
    Wait-KeyPress
}

function Show-EditScript {
    $items = Get-ScriptItems
    if ($items.Count -eq 0) { Show-Message "No scripts to edit." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "EDIT SCRIPT - select it" -Items $items -GroupByTag -Single `
        -Actions @(@{ Key = "E"; Text = "Edit selected" })
    if (-not $res -or $res.Action -ne "E" -or $res.Items.Count -eq 0) { return }

    $orig = $res.Items[0]
    $s    = Copy-Script $orig            # edit a copy: [V] really discards
    $codeChanged = $false

    do {
        Show-Header
        Show-PageTitle "EDITING: $($s.Name)"
        Write-Host "  [1] Name       : $($s.Name)"     -ForegroundColor White
        Write-Host "  [2] Category   : $($s.Category)" -ForegroundColor White
        Write-Host "  [3] Engine     : $($s.Engine)"   -ForegroundColor White
        Write-Host "  [4] Arguments  : $(if($s.Params){$s.Params}else{'(none)'})" -ForegroundColor Gray
        Write-Host "  [5] Description: $(if($s.Description){$s.Description}else{'(none)'})" -ForegroundColor Gray
        Write-Host "  [6] $(if($s.Source -eq 'Url'){'URL        : ' + $s.Url}else{'Code       : ' + (@($s.Code -split "`n").Count) + ' line(s) - replace from a .ps1 file'})" -ForegroundColor White
        Show-PageFooter "[1-6] Edit field`n[G] Save changes`n[V] Cancel without saving"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" { $v = (Read-Host " Name (ENTER = no change)").Trim(); if ($v) { $s.Name = ConvertTo-SafeText $v 120 } }
            "2" { $c = Read-CategoryChoice -Pool @(Get-ScriptCategories); if ($c) { $s.Category = ConvertTo-SafeText $c 60 } }
            "3" { $e = Read-EngineChoice; if ($e) { $s.Engine = $e } }
            "4" { $s.Params = ConvertTo-SafeText (Read-Host " Arguments (ENTER = empty)") 500 }
            "5" { $s.Description = ConvertTo-SafeText (Read-Host " Description (ENTER = empty)") 300 }
            "6" {
                if ($s.Source -eq "Url") {
                    $v = (Read-Host " New https URL (ENTER = no change)").Trim()
                    if ($v) { $s.Url = ConvertTo-SafeText $v 1000; $codeChanged = $true }
                } else {
                    $p = Show-OpenFileDialog -Title "Select the new .ps1" -Filter "PowerShell (*.ps1)|*.ps1|All files (*.*)|*.*"
                    if ($p) {
                        $t = Read-ScriptFile -Path $p
                        if ($null -ne $t) { $s.Code = $t; $codeChanged = $true }
                    }
                }
            }
            "G" {
                $s = ConvertTo-CanonicalScript $s
                $err = Test-ScriptEntry -S $s
                if ($err) { Show-Message "Cannot save: $err." "Error"; Wait-KeyPress; continue }
                $dup = @($script:Scripts | Where-Object { -not [object]::ReferenceEquals($_, $orig) -and $_.Name -ieq $s.Name })
                if ($dup.Count -gt 0) { Show-Message "Cannot save: another script already uses that name." "Error"; Wait-KeyPress; continue }
                if ($codeChanged -and -not (Confirm-ScriptCodeTrust -S $s)) {
                    Show-Message "Code not trusted - changes not saved." "Warning"; Wait-KeyPress; continue
                }
                foreach ($k in @("Name","Category","Engine","Source","Url","Params","Description","Code")) { $orig[$k] = $s[$k] }
                if (Save-ScriptsToScript) { Show-Message "Script '$($orig.Name)' saved." "Success" }
                Wait-KeyPress; return
            }
            "V" { return }
        }
    } while ($true)
}

function Show-DeleteScripts {
    $items = Get-ScriptItems
    if ($items.Count -eq 0) { Show-Message "The script library is empty." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "DELETE SCRIPTS" -Items $items -GroupByTag `
        -Actions @(@{ Key = "E"; Text = "Delete selected" }) -FooterHint "WARNING: this action is irreversible"
    if (-not $res -or $res.Action -ne "E" -or $res.Items.Count -eq 0) { return }
    Show-Header
    Show-PageTitle "CONFIRM DELETION"
    foreach ($s in $res.Items) { Write-Host "   - $($s.Name)  ($($s.Category))" -ForegroundColor White }
    Write-Host ""
    if ((Read-Host " Type YES to confirm").Trim().ToUpper() -eq "YES") {
        $gone = @($res.Items | ForEach-Object { $_.Name.ToLowerInvariant() })
        $script:Scripts = @($script:Scripts | Where-Object { $gone -notcontains $_.Name.ToLowerInvariant() })
        if (Save-ScriptsToScript) { Show-Message "$($res.Items.Count) script(s) deleted." "Success" }
        Wait-KeyPress
    }
}

function Export-ScriptsMenu {
    $items = Get-ScriptItems
    if ($items.Count -eq 0) { Show-Message "The script library is empty." "Warning"; Wait-KeyPress; return }
    $res = Invoke-SelectionMenu -Title "EXPORT SCRIPTS - select one or more" -Items $items -GroupByTag `
        -Actions @(@{ Key = "X"; Text = "Export selected" })
    if (-not $res -or $res.Action -ne "X" -or $res.Items.Count -eq 0) { return }
    $path = Show-SaveFileDialog -Title "Export $($res.Items.Count) script(s)" -Default "ITToolBox_Scripts.json"
    if (-not $path) { return }
    try {
        Write-JsonFile -Path $path -Data ([ordered]@{
            Format = "ITToolBoxDB"; SchemaVersion = 1; ExportVersion = $SCRIPT_VERSION
            ExportDate = (Get-Date -Format "yyyy-MM-dd HH:mm:ss"); TotalScripts = $res.Items.Count
            Scripts = @(@($res.Items) | ForEach-Object { ConvertTo-ExportScript $_ })
        })
        Show-Message "$($res.Items.Count) script(s) exported to: $path" "Success"
    }
    catch { Show-Message "Error exporting: $($_.Exception.Message)" "Error" }
    Wait-KeyPress
}

# -----------------------------------------------------------------------------
# Parses JSON into validated scripts. Accepts: { Scripts:[...] } (scripts file or full
# catalog), a bare array, or a single script object.
# Returns @{ Ok; Error; HasScripts; Scripts; Invalid; Duplicates }
function ConvertFrom-ScriptsObject {
    param([object]$Json)
    $res = @{ Ok = $false; Error = ""; HasScripts = $false; Scripts = @(); Invalid = @(); Duplicates = 0 }
    if ($null -eq $Json) { $res.Error = "the file is empty."; return $res }

    $raw = @()
    if ($Json -isnot [System.Management.Automation.PSCustomObject]) { $raw = @($Json); $res.HasScripts = $true }
    else {
        $props = @($Json.PSObject.Properties.Name)
        if (($props -contains "Format") -and (@("ITToolBoxDB","AppManagerDB") -notcontains "$($Json.Format)")) {
            $res.Error = "its 'Format' is '$(ConvertTo-SafeText $Json.Format 40)', not 'ITToolBoxDB'."; return $res
        }
        if     ($props -contains "Scripts") { $raw = @($Json.Scripts); $res.HasScripts = $true }
        elseif (($props -contains "Name") -and (($props -contains "Code") -or ($props -contains "Url"))) { $raw = @($Json); $res.HasScripts = $true }
        elseif (($props -contains "AppsConfig") -or ($props -contains "Lists")) { $res.Ok = $true; return $res }
        else { $res.Error = "it has no 'Scripts' section."; return $res }
    }
    if ($raw.Count -gt $CATALOG_MAX_SCRIPTS) { $res.Error = "too many scripts ($($raw.Count); the limit is $CATALOG_MAX_SCRIPTS)."; return $res }

    $seen = @{}; $i = 0
    foreach ($r in $raw) {
        $i++
        if ($null -eq $r) { continue }
        if ($r -isnot [System.Management.Automation.PSCustomObject]) { $res.Invalid += "script #${i}: not an object"; continue }
        $s = ConvertTo-CanonicalScript $r
        $label = if ($s.Name) { $s.Name } else { "script #$i" }
        $err = Test-ScriptEntry -S $s
        if ($err) { $res.Invalid += "${label}: $err"; continue }
        $k = $s.Name.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { $res.Duplicates++; continue }
        $seen[$k] = $true
        $res.Scripts += $s
    }
    $res.Ok = $true
    return $res
}

function Get-ScriptDiff {
    param([hashtable]$L, [hashtable]$R)
    $d = @()
    foreach ($k in @("Category","Engine","Source","Url","Params","Description","Code")) {
        if ("$($L[$k])" -cne "$($R[$k])") { $d += $k.ToLower() }
    }
    return @($d)
}

# Download/read -> validate -> preview -> choose mode -> vet code -> confirm -> apply -> save.
function Invoke-ScriptsImport {
    param([hashtable]$Source)

    Show-Header
    Show-PageTitle "IMPORT SCRIPTS"
    Write-Host " Source: $($Source.Value)" -ForegroundColor Cyan
    if ($Source.Note) { Show-Message $Source.Note "Info" }
    if ($Source.Kind -eq "Url" -and -not $Source.Secure) {
        Show-Message "Plain HTTP: the content can be altered in transit. Every script is still shown to you before it is kept." "Warning"
    }

    $tries = 0; $text = ""
    while ($true) {
        $tries++
        $bytes = Get-CatalogBytes -Source $Source
        if ($null -eq $bytes) {
            if ($script:LastCertFailure -and $tries -lt 3 -and (Confirm-PinCertificate -Failure $script:LastCertFailure)) { continue }
            Wait-KeyPress; return $false
        }
        $text  = Convert-BytesToText $bytes
        $first = $text.TrimStart()
        if ($first.Length -gt 0 -and ($first[0] -eq '{' -or $first[0] -eq '[')) { break }
        if ($tries -lt 3 -and $Source.Kind -eq "Url" -and -not $Source.Note -and (Test-ShareLikeUrl $Source.Value)) {
            $Source = @{ Kind = "Url"; Value = (Get-ShareDirectUrl -Url $Source.Value); Secure = $Source.Secure
                         Note = "That address returned a web page; retrying with the share's direct download address (/download)." }
            Show-Message $Source.Note "Info"; continue
        }
        Show-Message "The source did not return JSON." "Error"
        Wait-KeyPress; return $false
    }

    try { $json = $text | ConvertFrom-Json }
    catch { Show-Message "Invalid JSON: $($_.Exception.Message)" "Error"; Wait-KeyPress; return $false }
    $p = ConvertFrom-ScriptsObject -Json $json
    if (-not $p.Ok)         { Show-Message "Not usable: $($p.Error)" "Error"; Wait-KeyPress; return $false }
    if (-not $p.HasScripts) { Show-Message "This file has no 'Scripts' section." "Warning"; Wait-KeyPress; return $false }

    # -- plan: matched by name (case-insensitive) ------------------------------------
    $local = @{}
    foreach ($s in $script:Scripts) { $local[$s.Name.ToLowerInvariant()] = $s }
    $new = @(); $chg = @(); $same = 0
    foreach ($r in $p.Scripts) {
        $k = $r.Name.ToLowerInvariant()
        if (-not $local.ContainsKey($k)) { $new += $r; continue }
        $d = @(Get-ScriptDiff -L $local[$k] -R $r)
        if ($d.Count -gt 0) { $chg += @{ Local = $local[$k]; Remote = $r; Diff = $d } } else { $same++ }
    }

    Show-Header
    Show-PageTitle "SCRIPTS PREVIEW"
    Write-Host " Source: $($Source.Value)" -ForegroundColor White
    Write-Host " Contains $($p.Scripts.Count) script(s):  new $($new.Count)   changed $($chg.Count)   identical $same" -ForegroundColor White
    if ($p.Duplicates -gt 0) { Write-Host " $($p.Duplicates) duplicate name(s) ignored." -ForegroundColor DarkGray }
    if ($p.Invalid.Count -gt 0) {
        Show-Message "$($p.Invalid.Count) invalid entr$(if($p.Invalid.Count -eq 1){'y'}else{'ies'}) rejected (never applied):" "Warning"
        Write-PlanLines -Lines @($p.Invalid | ForEach-Object { "x $_" }) -Max 6 -Color Yellow
    }
    Write-Host ""
    if ($new.Count -gt 0) {
        Write-Host "   NEW" -ForegroundColor Green
        Write-PlanLines -Lines @($new | Sort-Object Category, Name | ForEach-Object { "+ $($_.Name)  ($($_.Category), engine $($_.Engine), $($_.Source))" }) -Color Green
    }
    if ($chg.Count -gt 0) {
        Write-Host "   CHANGED" -ForegroundColor Yellow
        Write-PlanLines -Lines @($chg | ForEach-Object { "~ $($_.Remote.Name)  [changes: $($_.Diff -join ', ')]" }) -Color Yellow
    }
    if (($new.Count + $chg.Count) -eq 0) {
        Show-Message "Nothing to import: the library already has these scripts." "Success"
        Wait-KeyPress; return $false
    }
    Write-Host ""
    Write-Host " Scripts only on this PC are never removed by an import." -ForegroundColor DarkGray

    $opts = @()
    if ($new.Count -gt 0) { $opts += "[A] Add new only" }
    $opts += "[U] Add new + update changed"
    $opts += "[P] Pick one by one"
    $opts += "[V] Cancel"
    Show-PageFooter ($opts -join "`n")

    $addList = @(); $updList = @()
    switch ((Read-Host).Trim().ToUpper()) {
        "A" { $addList = @($new) }
        "U" { $addList = @($new); $updList = @($chg) }
        "P" {
            $items = @()
            foreach ($r in $new) { $items += [PSCustomObject]@{ Label = "$($r.Name)  ($($r.Category))"; Value = @{ K = "N"; I = $r }; Tag = "New"; Disabled = $false; Note = "engine $($r.Engine)" } }
            foreach ($c in $chg) { $items += [PSCustomObject]@{ Label = $c.Remote.Name; Value = @{ K = "C"; I = $c }; Tag = "Changed"; Disabled = $false; Note = "changes: $($c.Diff -join ', ')" } }
            $pick = Invoke-SelectionMenu -Title "PICK SCRIPTS TO APPLY" -Items $items -GroupByTag -Actions @(@{ Key = "G"; Text = "Apply selected" })
            if (-not $pick -or $pick.Action -ne "G" -or @($pick.Items).Count -eq 0) { Show-Message "Nothing selected. Nothing was changed." "Info"; Wait-KeyPress; return $false }
            foreach ($v in @($pick.Items)) { if ($v.K -eq "N") { $addList += $v.I } else { $updList += $v.I } }
        }
        default { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }
    }

    # -- every new/changed piece of code is vetted by a human --------------------------
    $skipped = 0; $okAdd = @(); $okUpd = @()
    foreach ($r in $addList) { if (Confirm-ScriptCodeTrust -S $r) { $okAdd += $r } else { $skipped++ } }
    foreach ($c in $updList) {
        $needs = @($c.Diff | Where-Object { @("code","url","source","params","engine") -contains $_ }).Count -gt 0
        if (-not $needs -or (Confirm-ScriptCodeTrust -S $c.Remote)) { $okUpd += $c } else { $skipped++ }
    }
    if (($okAdd.Count + $okUpd.Count) -eq 0) { Show-Message "Nothing left to apply. Nothing was changed." "Info"; Wait-KeyPress; return $false }

    Show-Header
    Show-PageTitle "CONFIRM"
    Write-Host " Scripts: +$($okAdd.Count) added   ~$($okUpd.Count) updated" -ForegroundColor White
    if ($skipped -gt 0) { Write-Host " Skipped (not trusted): $skipped" -ForegroundColor Yellow }
    if ((Read-Host " Type YES to apply").Trim().ToUpper() -ne "YES") { Show-Message "Cancelled. Nothing was changed." "Info"; Start-Sleep -Seconds 1; return $false }

    foreach ($r in $okAdd) { $script:Scripts += (Copy-Script $r) }
    foreach ($c in $okUpd) { foreach ($k in @("Category","Engine","Source","Url","Params","Description","Code")) { $c.Local[$k] = $c.Remote[$k] } }
    if (Save-ScriptsToScript) { Show-Message "Done. Scripts +$($okAdd.Count) ~$($okUpd.Count)" "Success" }
    else { Show-Message "Applied in memory, but saving to the script failed." "Warning" }
    Wait-KeyPress
    return $true
}

function Show-ScriptsImportMenu {
    Show-Header
    Show-PageTitle "IMPORT SCRIPTS FROM JSON"
    Write-Host " Accepts a scripts file or a full catalog that has a 'Scripts' section." -ForegroundColor Gray
    Write-Host " Type a URL (https://) or file path, F = browse, D = default catalog source:" -ForegroundColor Gray
    Write-Host "   $($script:SyncSettings.DefaultUrl)" -ForegroundColor DarkGray
    $t = (Read-Host " Source (ENTER = cancel)").Trim()
    if ($t -eq "") { return }
    if ($t.ToUpper() -eq "F") {
        $t = Show-OpenFileDialog -Title "Select a scripts / catalog JSON"
        if (-not $t) { return }
    }
    elseif ($t.ToUpper() -eq "D") { $t = $script:SyncSettings.DefaultUrl }
    $src = Resolve-CatalogSource $t
    if (-not $src) { Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"; Wait-KeyPress; return }
    [void](Invoke-ScriptsImport -Source $src)
}

function Show-ScriptsMenu {
    do {
        Show-Header
        Show-PageTitle "POWERSHELL SCRIPTS"
        $n5 = @($script:Scripts | Where-Object { $_.Engine -eq "5.1" }).Count
        $n7 = @($script:Scripts | Where-Object { $_.Engine -eq "7" }).Count
        Write-Host " Library: $($script:Scripts.Count) script(s)  (PS 5.1: $n5 | PS 7: $n7 | any: $($script:Scripts.Count - $n5 - $n7))" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host "  [1] Run scripts"                         -ForegroundColor Green
        Write-Host "  [2] View script code"                    -ForegroundColor White
        Write-Host "  [3] Add script (file / paste / URL)"     -ForegroundColor Yellow
        Write-Host "  [4] Edit script"                         -ForegroundColor Cyan
        Write-Host "  [5] Delete script(s)"                    -ForegroundColor Red
        Write-Host "  [6] Run a script without saving it  (URL | file | paste)" -ForegroundColor Yellow
        Show-PageFooter "[1-6] Choose`n[V] Back to main menu"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-RunScriptsMenu }
            "2" { Show-ViewScript }
            "3" { Show-AddScript }
            "4" { Show-EditScript }
            "5" { Show-DeleteScripts }
            "6" { Show-ScriptSourceMenu -Mode Run }
            "V" { return }
        }
    } while ($true)
}

