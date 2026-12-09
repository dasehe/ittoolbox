# ============================================================================
# MODULE 14f: SERVICES, DATA TRANSFER AND MENUS
#
#   Services   : HTTP file server as a HIDDEN, persistent background process (state file,
#                re-adopted on the next start, "keep running on exit", auto-start, KILL).
#   Data       : ONE export / import for Apps, Packs, Scripts and Wake on LAN (any combination,
#                default = everything). Used by the classic menus and by the AI.
#   Scripts    : install / uninstall / run from a library script, a URL, a file or pasted code.
#   Menus      : main menu, Catalog and data, Tools, Services, Settings.
# Pure ASCII, PS 5.1 and 7+. Services settings live in %LOCALAPPDATA%\ITToolBox\services.
# ============================================================================

# ---- Services: settings and state files ------------------------------------
# ---- Close-window cleanup (v4.27.0) ------------------------------------------------------------
# Closing the console window with the X button skips every normal exit path, so hidden children
# (HTTP server, Ollama started by ITToolBox, Web UI workers) used to be left running. A console
# control handler (CTRL_CLOSE / LOGOFF / SHUTDOWN) kills the registered children (taskkill /T).
# Only children that are NOT persistent are registered: the HTTP server with "keep running on exit"
# and the agent startup task (a scheduled task, never a child of this window) are left alone.
function Initialize-ItbExitGuard {
    if ($script:ItbExitGuard) { return }
    $script:ItbExitGuard = $true
    if ([Environment]::OSVersion.Platform -ne 'Win32NT') { return }
    try {
        if (-not ('ItbExitGuard' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class ItbExitGuard {
    public delegate bool Handler(int ctrlType);
    [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(Handler h, bool add);
    static Handler _h;
    static readonly List<int> _pids = new List<int>();
    public static void Install() { if (_h == null) { _h = new Handler(OnCtrl); SetConsoleCtrlHandler(_h, true); } }
    public static void Add(int pid) { lock (_pids) { if (!_pids.Contains(pid)) _pids.Add(pid); } }
    public static void Remove(int pid) { lock (_pids) { _pids.Remove(pid); } }
    public static int Count() { lock (_pids) { return _pids.Count; } }
    public static void KillAll() {
        int[] a; lock (_pids) { a = _pids.ToArray(); }
        List<Process> ps = new List<Process>();
        foreach (int pid in a) {
            try { ProcessStartInfo psi = new ProcessStartInfo("taskkill.exe", "/PID " + pid + " /T /F"); psi.CreateNoWindow = true; psi.UseShellExecute = false; ps.Add(Process.Start(psi)); } catch { }
        }
        foreach (Process p in ps) { try { p.WaitForExit(3000); } catch { } }
    }
    static bool OnCtrl(int t) { if (t == 2 || t == 5 || t == 6) KillAll(); return false; }
}
'@
        }
        [ItbExitGuard]::Install()
        try { [void](Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { try { [ItbExitGuard]::KillAll() } catch { } }) } catch { }
    } catch { }
}
function Register-ItbChild { param([int]$ProcId) if ($ProcId -le 0) { return }; Initialize-ItbExitGuard; try { [ItbExitGuard]::Add($ProcId) } catch { } }
function Unregister-ItbChild { param([int]$ProcId) try { if ('ItbExitGuard' -as [type]) { [ItbExitGuard]::Remove($ProcId) } } catch { } }
# The HTTP server dies with the window unless "keep running on exit" is on.
function Sync-HttpSrvGuard {
    param([bool]$KeepAlive)
    $s = $script:HttpSrv
    if (-not $s -or -not $s.Proc) { return }
    if ($KeepAlive) { Unregister-ItbChild -ProcId $s.Proc.Id } else { Register-ItbChild -ProcId $s.Proc.Id }
}

function Get-SvcDir {
    $d = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ITToolBox\services'
    if (-not (Test-Path -LiteralPath $d)) { try { New-Item -ItemType Directory -Path $d -Force | Out-Null } catch { } }
    return $d
}

function Get-SvcConfig {
    $c = @{ Dir = ''; Port = 8080; Lan = $false; AutoStart = $false; KeepAlive = $false }
    $f = Join-Path (Get-SvcDir) 'config.json'
    if (Test-Path -LiteralPath $f) {
        try {
            $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.Dir)  { $c.Dir = [string]$j.Dir }
            $p = 0; if ([int]::TryParse([string]$j.Port, [ref]$p) -and $p -ge 1 -and $p -le 65535) { $c.Port = $p }
            $c.Lan = ([string]$j.Lan -eq 'True'); $c.AutoStart = ([string]$j.AutoStart -eq 'True'); $c.KeepAlive = ([string]$j.KeepAlive -eq 'True')
        } catch { }
    }
    return $c
}

function Save-SvcConfig {
    param($C)
    try {
        $o = [ordered]@{ Dir = [string]$C.Dir; Port = [int]$C.Port; Lan = [bool]$C.Lan; AutoStart = [bool]$C.AutoStart; KeepAlive = [bool]$C.KeepAlive }
        [System.IO.File]::WriteAllText((Join-Path (Get-SvcDir) 'config.json'), (ConvertTo-Json -InputObject $o), (New-Object System.Text.UTF8Encoding($false)))
        Sync-HttpSrvGuard -KeepAlive ([bool]$C.KeepAlive)
    } catch { Write-Host " Could not save the services settings: $($_.Exception.Message)" -ForegroundColor Yellow }
}

function Save-HttpStateFile {
    param($S)
    try {
        $o = [ordered]@{ Pid = [int]$S.Proc.Id; Port = [int]$S.Port; Dir = [string]$S.Dir; Lan = [bool]$S.Lan; Owner = [int]$PID; Started = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
        [System.IO.File]::WriteAllText((Join-Path (Get-SvcDir) 'http-state.json'), (ConvertTo-Json -InputObject $o), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Remove-HttpStateFile {
    try { $f = Join-Path (Get-SvcDir) 'http-state.json'; if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } } catch { }
}

# ---- HTTP server: state, start, stop, kill ----------------------------------
# Running server (started now or left running by a previous session), or $null.
# If it died, the state moves to $script:HttpSrvLast so the menu can restore the default source.
function Get-HttpSrvState {
    $s = $script:HttpSrv
    if ($s -and $s.Proc -and -not $s.Proc.HasExited) { return $s }
    if ($s) { $script:HttpSrvLast = $s; $script:HttpSrv = $null; Remove-HttpStateFile }
    $f = Join-Path (Get-SvcDir) 'http-state.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try {
        $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
        $p = Get-Process -Id ([int]$j.Pid) -ErrorAction Stop
        $cmd = ''
        try { $cmd = [string](Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop).CommandLine } catch { }
        if ($cmd -notmatch 'http\.server|ittoolbox-httpd' -or $cmd -notmatch ("\b" + [int]$j.Port + "\b")) { throw 'not an ITToolBox server' }
        $port = [int]$j.Port
        $script:HttpSrv = @{
            Proc = $p; Port = $port; Dir = [string]$j.Dir; Lan = ([string]$j.Lan -eq 'True'); Base = "http://127.0.0.1:$port/"
            LanBase = "http://$($env:COMPUTERNAME):$port/"; PrevDefault = $null; Adopted = $true; Owner = $(try { [int]$j.Owner } catch { 0 })
        }
        return $script:HttpSrv
    } catch { Remove-HttpStateFile; return $null }
}

# Native HTTP file server (replaces python http.server since v4.14.0). It is written to
# <data>\services\ittoolbox-httpd.ps1 and runs in a hidden PowerShell process (the same engine that
# runs ITToolBox: powershell.exe 5.1 or pwsh 7). Read-only: GET / HEAD of ONE folder, directory
# listing, no path traversal. Nothing to install.
$script:HTTPD_Code = @'
param([string]$Dir, [int]$Port = 8080, [int]$Lan = 0)
# ITToolBox native HTTP file server (ittoolbox-httpd). Generated by ITToolBox: do not edit.
$ErrorActionPreference = 'Stop'
$sep = [System.IO.Path]::DirectorySeparatorChar
$root = [System.IO.Path]::GetFullPath($Dir)
if (-not $root.EndsWith([string]$sep)) { $root = $root + $sep }
$cmp = $(if ($sep -eq '\') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal })
$mime = @{ '.json' = 'application/json; charset=utf-8'; '.ps1' = 'text/plain; charset=utf-8'; '.psm1' = 'text/plain; charset=utf-8'; '.txt' = 'text/plain; charset=utf-8'
    '.csv' = 'text/csv; charset=utf-8'; '.md' = 'text/plain; charset=utf-8'; '.log' = 'text/plain; charset=utf-8'; '.xml' = 'application/xml'; '.html' = 'text/html; charset=utf-8'
    '.htm' = 'text/html; charset=utf-8'; '.css' = 'text/css'; '.js' = 'text/javascript'; '.png' = 'image/png'; '.jpg' = 'image/jpeg'; '.jpeg' = 'image/jpeg'; '.gif' = 'image/gif'
    '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon'; '.pdf' = 'application/pdf'; '.zip' = 'application/zip'; '.msi' = 'application/octet-stream'; '.exe' = 'application/octet-stream'
    '.msix' = 'application/octet-stream'; '.bat' = 'text/plain; charset=utf-8'; '.cmd' = 'text/plain; charset=utf-8' }
function Send($ctx, [int]$code, [string]$text, [string]$ct) {
    $r = $ctx.Response
    try {
        $r.StatusCode = $code
        $r.ContentType = $ct
        $b = [System.Text.Encoding]::UTF8.GetBytes($text)
        $r.ContentLength64 = $b.Length
        if ($ctx.Request.HttpMethod -ne 'HEAD') { $r.OutputStream.Write($b, 0, $b.Length) }
    } finally { try { $r.Close() } catch { } }
}
function Serve($ctx) {
    $req = $ctx.Request; $res = $ctx.Response
    $res.AddHeader('Server', 'ITToolBox-httpd')
    $res.AddHeader('X-Content-Type-Options', 'nosniff')
    $res.AddHeader('Cache-Control', 'no-cache')
    if ($req.HttpMethod -ne 'GET' -and $req.HttpMethod -ne 'HEAD') { Send $ctx 405 'Method not allowed' 'text/plain'; return }
    $urlPath = $req.Url.AbsolutePath
    $rel = [Uri]::UnescapeDataString($urlPath).TrimStart('/').Replace('/', [string]$sep)
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $rel))
    $isRoot = ($full + $sep).Equals($root, $cmp) -or $full.Equals($root, $cmp)
    if (-not $isRoot -and -not $full.StartsWith($root, $cmp)) { Send $ctx 403 'Forbidden' 'text/plain'; return }
    if (Test-Path -LiteralPath $full -PathType Container) {
        if (-not $urlPath.EndsWith('/')) { $res.AddHeader('Location', $urlPath + '/'); Send $ctx 301 '' 'text/plain'; return }
        $disp = [System.Net.WebUtility]::HtmlEncode([Uri]::UnescapeDataString($urlPath))
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("<!DOCTYPE html><html><head><meta charset=`"utf-8`"><title>Directory listing for $disp</title></head><body><h1>Directory listing for $disp</h1><hr><ul>")
        foreach ($e in @(Get-ChildItem -LiteralPath $full -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $n = $e.Name + $(if ($e.PSIsContainer) { '/' } else { '' })
            [void]$sb.Append('<li><a href="' + [Uri]::EscapeDataString($e.Name) + $(if ($e.PSIsContainer) { '/' } else { '' }) + '">' + [System.Net.WebUtility]::HtmlEncode($n) + '</a></li>')
        }
        [void]$sb.Append('</ul><hr></body></html>')
        Send $ctx 200 $sb.ToString() 'text/html; charset=utf-8'
        return
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { Send $ctx 404 'Not found' 'text/plain'; return }
    $fi = Get-Item -LiteralPath $full -Force
    $ct = $mime[$fi.Extension.ToLowerInvariant()]
    if (-not $ct) { $ct = 'application/octet-stream' }
    $res.StatusCode = 200
    $res.ContentType = $ct
    $res.ContentLength64 = $fi.Length
    if ($req.HttpMethod -eq 'HEAD') { $res.Close(); return }
    $fs = [System.IO.File]::Open($full, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { $fs.CopyTo($res.OutputStream) } finally { $fs.Dispose(); try { $res.Close() } catch { } }
}
$l = New-Object System.Net.HttpListener
if ($Lan -eq 1) { $l.Prefixes.Add("http://+:$Port/") } else { $l.Prefixes.Add("http://127.0.0.1:$Port/"); $l.Prefixes.Add("http://localhost:$Port/") }
try { $l.Start() }
catch {
    if ($Lan -eq 1) { throw }
    $l = New-Object System.Net.HttpListener
    $l.Prefixes.Add("http://127.0.0.1:$Port/")
    $l.Start()
}
while ($l.IsListening) {
    $ctx = $null
    try { $ctx = $l.GetContext() } catch { break }
    try { Serve $ctx } catch { try { $ctx.Response.StatusCode = 500; $ctx.Response.Close() } catch { } }
}
'@

# Writes the server script next to the services settings (rewritten only when it changed).
function Get-HttpdScript {
    $f = Join-Path (Get-SvcDir) 'ittoolbox-httpd.ps1'
    $cur = $null
    if (Test-Path -LiteralPath $f) { try { $cur = [System.IO.File]::ReadAllText($f) } catch { } }
    if ($cur -ne $script:HTTPD_Code) { [System.IO.File]::WriteAllText($f, $script:HTTPD_Code, (New-Object System.Text.UTF8Encoding($true))) }
    return $f
}

# Hidden native HTTP file server serving ONE folder. Returns $true when it answers.
# -Py is still accepted (older callers) and ignored: no Python is needed any more.
function Start-HttpSrvCore {
    param([string]$Py = '', [string]$Dir, [int]$Port, [bool]$Lan, [switch]$NoSave)
    $file = Get-HttpdScript
    $exe = (Get-Process -Id $PID).Path
    $d2 = $Dir
    if ($d2.EndsWith('\') -or $d2.EndsWith('/')) { $d2 = $d2 + '.' }
    $argText = "-NoProfile -ExecutionPolicy Bypass -File `"$file`" -Dir `"$d2`" -Port $Port -Lan $(if ($Lan) { 1 } else { 0 })"
    $proc = Start-Process -FilePath $exe -ArgumentList "-WindowStyle Hidden $argText" -PassThru -WindowStyle Hidden
    $base = "http://127.0.0.1:$Port/"
    $ok = $false
    for ($i = 0; $i -lt 25 -and -not $ok; $i++) {
        Start-Sleep -Milliseconds 400
        if ($proc.HasExited) { break }
        try { $null = Invoke-WebRequest -Uri $base -UseBasicParsing -TimeoutSec 3 -Method Head -ErrorAction Stop; $ok = $true } catch { }
    }
    if (-not $ok) { if (-not $proc.HasExited) { UI-StopTree -ProcId $proc.Id }; return $false }
    if ($Lan) { [void](UI-FirewallOpen -Port $Port -Name 'ITToolBox HTTP server') }
    $script:HttpSrv = @{ Proc = $proc; Port = $Port; Dir = $Dir; Lan = $Lan; Base = $base; LanBase = "http://$([Environment]::MachineName):$Port/"; PrevDefault = $null }
    if (-not $NoSave) {
        Save-HttpStateFile $script:HttpSrv
        $c = Get-SvcConfig; $c.Dir = $Dir; $c.Port = $Port; $c.Lan = $Lan; Save-SvcConfig $c
    }
    try { Sync-HttpSrvGuard -KeepAlive ([bool](Get-SvcConfig).KeepAlive) } catch { }
    return $true
}

# Used by the startup sync and by auto-start (no prompts).
function Start-HttpSrvQuiet {
    param([string]$Py = '', [string]$Dir, [int]$Port, [bool]$Lan)
    return (Start-HttpSrvCore -Dir $Dir -Port $Port -Lan $Lan)
}

# Interactive start: remembers folder / port / LAN from the last time (ENTER = keep).
function Start-HttpSrv {
    $cfg = Get-SvcConfig
    $dir = ''
    if ($cfg.Dir -and (Test-Path -LiteralPath $cfg.Dir -PathType Container)) {
        $a = (Read-Host " Folder: $($cfg.Dir)  (ENTER = same, C = choose another)").Trim().ToUpper()
        if ($a -ne 'C') { $dir = $cfg.Dir }
    }
    if (-not $dir) {
        Write-Host " Select the folder to serve in the window that opens..." -ForegroundColor Cyan
        $dir = Show-FolderDialog -Title "Folder to serve over HTTP (apps, Wake on LAN and/or scripts JSON files)"
        if (-not $dir) { return }
    }
    Write-Host " Folder: $dir" -ForegroundColor White
    $files = @(Get-ServedCatalogs -Dir $dir)
    $useful = @($files | Where-Object { $_.Kinds.Count -gt 0 })
    foreach ($f in $files) {
        if ($f.Kinds.Count -gt 0) { Write-Host ("   [ok] {0}  -  {1}  ({2})" -f $f.Name, ($f.Kinds -join ' + '), $f.Info) -ForegroundColor Green }
        else                      { Write-Host ("   [--] {0}  -  not an ITToolBox catalog" -f $f.Name) -ForegroundColor DarkYellow }
    }
    if ($useful.Count -eq 0) {
        Show-Message "No valid catalog in that folder yet (Apps, Wake on LAN or Scripts JSON)." "Warning"
        if ((Read-Host " Start the server anyway? [y/N]").Trim().ToUpper() -ne "Y") { return }
    }
    $port = [int]$cfg.Port
    $pi = (Read-Host " Port (ENTER = $port)").Trim()
    if ($pi -ne "") {
        if ($pi -notmatch '^\d+$' -or [int]$pi -lt 1 -or [int]$pi -gt 65535) { Show-Message "Invalid port." "Error"; Wait-KeyPress; return }
        $port = [int]$pi
    }
    if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
        Show-Message "Port $port is already in use (use [K] Kill to remove a leftover server, or pick another port)." "Error"; Wait-KeyPress; return
    }
    $lanDef = if ($cfg.Lan) { 'Y/n' } else { 'y/N' }
    $la = (Read-Host " Allow other PCs on the network? [$lanDef]").Trim().ToUpper()
    $lan = if ($la -eq '') { [bool]$cfg.Lan } else { ($la -eq 'Y') }
    if (Start-HttpSrvCore -Dir $dir -Port $port -Lan $lan) {
        Show-Message "Server started in the background on port $port (hidden process, native server)." "Success"
    } else { Show-Message "The server did not respond on http://127.0.0.1:$port/." "Error"; Wait-KeyPress; return }
    Start-Sleep -Seconds 1
}

# Stops the tracked server (whole process tree) and offers to restore the default source.
function Stop-HttpSrv {
    param([switch]$Quiet)
    $s = $script:HttpSrv
    if (-not $s) { return }
    if ($s.Proc -and -not $s.Proc.HasExited) { & taskkill.exe /PID $s.Proc.Id /T /F 2>&1 | Out-Null }
    if ($s.Lan) { UI-FirewallClose -Port ([int]$s.Port) -Name 'ITToolBox HTTP server' }
    Unregister-ItbChild -ProcId $s.Proc.Id
    $script:HttpSrv = $null
    Remove-HttpStateFile
    if ($Quiet) { return }
    Show-Message "Server stopped." "Success"
    Restore-HttpDefault -S $s
}

# Every ITToolBox HTTP server process on this PC (native ittoolbox-httpd, or a python http.server
# left by an older version): @{ Pid; Port; Dir; Cmd }.
function Get-HttpServerProcesses {
    $out = @()
    try {
        $plist = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            ($_.CommandLine -match 'http\.server' -and $_.Name -match '^(python|pythonw|py)(\.exe)?$') -or
            ($_.CommandLine -match 'ittoolbox-httpd\.ps1' -and $_.Name -match '^(powershell|pwsh)(\.exe)?$') })
        foreach ($p in $plist) {
            if ([int]$p.ProcessId -eq $PID) { continue }
            $port = ''
            if ($p.CommandLine -match 'http\.server\s+(\d+)') { $port = $Matches[1] } elseif ($p.CommandLine -match '-Port\s+(\d+)') { $port = $Matches[1] }
            $dir = ''
            if ($p.CommandLine -match '--directory\s+"?([^"]+?)"?\s*$') { $dir = $Matches[1] } elseif ($p.CommandLine -match '-Dir\s+"([^"]+)"') { $dir = $Matches[1] }
            $out += [pscustomobject]@{ Pid = [int]$p.ProcessId; Port = $port; Dir = $dir; Cmd = [string]$p.CommandLine }
        }
    } catch { }
    return @($out)
}

# KILL: stops the tracked server AND any leftover HTTP server process (listed first, you confirm).
function Invoke-HttpKill {
    param([switch]$All)
    Stop-HttpSrv -Quiet
    $procs = @(Get-HttpServerProcesses)
    if ($procs.Count -eq 0) { Show-Message "No HTTP server process is running." "Success"; return 0 }
    Write-Host ""
    Write-Host " HTTP server processes found:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $procs.Count; $i++) { Write-Host ("   [{0}] PID {1}  port {2}  folder {3}" -f ($i + 1), $procs[$i].Pid, $procs[$i].Port, $procs[$i].Dir) -ForegroundColor White }
    $pick = if ($All) { 'A' } else { (Read-Host " Number to kill, A = all (ENTER = cancel)").Trim().ToUpper() }
    $kill = @()
    if ($pick -eq 'A') { $kill = $procs }
    elseif ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $procs.Count) { $kill = @($procs[[int]$pick - 1]) }
    foreach ($k in $kill) { & taskkill.exe /PID $k.Pid /T /F 2>&1 | Out-Null }
    if ($kill.Count -gt 0) { Remove-HttpStateFile; Show-Message "$($kill.Count) process(es) killed." "Success" }
    return $kill.Count
}

# Called when ITToolBox exits: stops the server unless "keep running on exit" is on.
function Invoke-ServicesShutdown {
    try {
        $c = Get-SvcConfig
        $s = Get-HttpSrvState
        if ($s -and -not $c.KeepAlive) { Stop-HttpSrv -Quiet }
    } catch { }
}

# Called once at startup: re-adopts a server left running and applies auto-start.
function Invoke-ServicesStartup {
    try {
        $c = Get-SvcConfig
        $s = Get-HttpSrvState
        if ($s) {
            # left by a window that was closed: not persistent and its owner is gone -> orphan, stop it
            $orphan = $false
            if (-not $c.KeepAlive -and $s.Adopted) { try { $orphan = (-not $s.Owner) -or (-not (Get-Process -Id ([int]$s.Owner) -ErrorAction SilentlyContinue)) } catch { $orphan = $true } }
            if ($orphan) { Stop-HttpSrv -Quiet; Write-Host " HTTP server left by a closed window: stopped." -ForegroundColor DarkYellow; $s = $null }
            else { Sync-HttpSrvGuard -KeepAlive ([bool]$c.KeepAlive); Write-Host " HTTP server already running in the background (port $($s.Port))." -ForegroundColor Green; return }
        }
        if (-not $c.AutoStart -or -not $c.Dir -or -not (Test-Path -LiteralPath $c.Dir -PathType Container)) { return }
        if (Get-NetTCPConnection -LocalPort $c.Port -State Listen -ErrorAction SilentlyContinue) { Write-Host " HTTP server auto-start skipped: port $($c.Port) is in use." -ForegroundColor DarkYellow; return }
        if (Start-HttpSrvCore -Dir $c.Dir -Port $c.Port -Lan $c.Lan) { Write-Host " HTTP server started in the background (port $($c.Port))." -ForegroundColor Green }
        else { Write-Host " HTTP server auto-start failed on port $($c.Port)." -ForegroundColor DarkYellow }
    } catch { Write-Host " Services: $($_.Exception.Message)" -ForegroundColor DarkYellow }
}

function Show-HttpServerMenu {
    do {
        $s = Get-HttpSrvState
        $cfg = Get-SvcConfig
        if (-not $s -and $script:HttpSrvLast) {
            $last = $script:HttpSrvLast; $script:HttpSrvLast = $null
            Show-Message "The server is no longer running." "Warning"
            Restore-HttpDefault -S $last
        }
        Show-Header
        Show-PageTitle "HTTP FILE SERVER"
        $ao = if ($cfg.AutoStart) { 'ON' } else { 'OFF' }
        $ka = if ($cfg.KeepAlive) { 'ON' } else { 'OFF' }
        if (-not $s) {
            Write-Host " Status : stopped" -ForegroundColor DarkGray
            Write-Host ""
            Write-Host " Serves a folder over HTTP (native server, no Python) in a hidden background process so this PC" -ForegroundColor Gray
            Write-Host " or others can sync the catalog (AppsDB.json) and import Wake on LAN data and scripts." -ForegroundColor Gray
            Write-Host " Nothing to install: it is built into ITToolBox (PowerShell + .NET HttpListener)." -ForegroundColor Gray
            Write-Host ""
            Write-Host " Folder : $(if ($cfg.Dir) { $cfg.Dir } else { '(not set)' })   Port: $($cfg.Port)   LAN: $(if ($cfg.Lan) { 'yes' } else { 'no' })" -ForegroundColor DarkGray
            Write-Host " Auto-start with ITToolBox: $ao   |   Keep running when ITToolBox exits: $ka" -ForegroundColor DarkGray
            Show-PageFooter "[1] Start the server`n[2] Auto-start with ITToolBox: $ao (toggle)`n[3] Keep running on exit: $ka (toggle)`n[K] Kill leftover http.server processes`n[V] Back"
            switch ((Read-Host).Trim().ToUpper()) {
                "1" { Start-HttpSrv }
                "2" { $cfg.AutoStart = -not $cfg.AutoStart; Save-SvcConfig $cfg }
                "3" { $cfg.KeepAlive = -not $cfg.KeepAlive; Save-SvcConfig $cfg }
                "K" { [void](Invoke-HttpKill); Wait-KeyPress }
                "V" { return }
            }
            continue
        }

        $files  = @(Get-ServedCatalogs -Dir $s.Dir)
        $isDef  = ($script:SyncSettings.DefaultUrl -like "$($s.Base)*") -or ($script:SyncSettings.DefaultUrl -like "$($s.LanBase)*")
        Write-Host " Status : RUNNING in the background (PID $($s.Proc.Id), port $($s.Port))$(if ($s.Adopted) { ' - left running by a previous session' })" -ForegroundColor Green
        Write-Host " Folder : $($s.Dir)" -ForegroundColor White
        Write-Host " URL    : $($s.Base)<file>" -ForegroundColor Green
        if ($s.Lan) {
            Write-Host " LAN    : $($s.LanBase)<file>  (firewall rule 'ITToolBox HTTP server (TCP $($s.Port))' added on Windows)" -ForegroundColor Cyan
            Write-Host " [!] Anyone on the network can read this folder while it runs." -ForegroundColor Yellow
        }
        Write-Host " Default apps source : $(if ($isDef) { 'YES - this server' } else { 'no' })" -ForegroundColor $(if ($isDef) { 'Green' } else { 'DarkGray' })
        Write-Host " Auto-start with ITToolBox: $ao   |   Keep running when ITToolBox exits: $ka" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host " Files served:" -ForegroundColor Cyan
        if ($files.Count -eq 0) { Write-Host "   (no .json files in the folder)" -ForegroundColor DarkGray }
        foreach ($f in $files) {
            if ($f.Kinds.Count -gt 0) { Write-Host ("   [ok] {0}  -  {1}  ({2})" -f $f.Name, ($f.Kinds -join ' + '), $f.Info) -ForegroundColor Green }
            else                      { Write-Host ("   [--] {0}  -  not an ITToolBox catalog" -f $f.Name) -ForegroundColor DarkGray }
        }
        foreach ($p1 in @(Get-ServedPs1 -Dir $s.Dir)) { Write-Host ("   [ok] {0}  -  PowerShell script" -f $p1.Name) -ForegroundColor Green }
        Show-PageFooter "[1] Import from a served file (Apps / Packs / Scripts / Wake on LAN)`n[2] Set as DEFAULT apps source (validates first)`n[3] Run a PowerShell script served here`n[4] Open the folder in Explorer`n[5] Auto-start with ITToolBox: $ao (toggle)`n[6] Keep running on exit: $ka (toggle)`n[S] Stop the server`n[K] KILL (force-stop it and any leftover http.server process)`n[V] Back (the server keeps running)"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" {
                $f = Select-ServedFile -Files $files -Kind $(if (@($files | Where-Object { $_.Kinds -contains 'Apps' }).Count -gt 0) { 'Apps' } elseif (@($files | Where-Object { $_.Kinds -contains 'WoL' }).Count -gt 0) { 'WoL' } else { 'Scripts' })
                if ($f) { $src = Resolve-CatalogSource ($s.Base + [Uri]::EscapeDataString($f.Name)); if ($src) { [void](Invoke-DataImport -Source $src) } }
            }
            "2" {
                $f = Select-ServedFile -Files $files -Kind "Apps"
                if ($f) {
                    $leaf   = [Uri]::EscapeDataString($f.Name)
                    $defUrl = if ($s.Lan) { $s.LanBase + $leaf } else { $s.Base + $leaf }
                    $chk = $null
                    try { $chk = Test-CatalogBytes -Bytes (Get-RemoteBytes -Url ($s.Base + $leaf) -MaxBytes $CATALOG_MAX_BYTES -TimeoutSec 10) }
                    catch { $chk = @{ Ok = $false; Error = $_.Exception.Message; Info = "" } }
                    if (-not $chk.Ok) { Show-Message "The server does not serve a valid catalog: $($chk.Error)" "Error"; Wait-KeyPress }
                    else {
                        Show-Message "Valid catalog served: $($chk.Info)." "Success"
                        if (-not $s.Lan) { Write-Host " Note: 127.0.0.1 only works on THIS PC while the server is running." -ForegroundColor DarkGray }
                        if ($null -eq $s.PrevDefault -and $script:SyncSettings.DefaultUrl -notlike "http://*:$($s.Port)/*") { $s.PrevDefault = $script:SyncSettings.DefaultUrl }
                        [void](Set-DefaultCatalogSource $defUrl)
                        Wait-KeyPress
                    }
                }
            }
            "3" {
                $n = Select-ServedPs1 -Dir $s.Dir
                if ($n) { $c = Get-ServedPs1Code -S $s -Name $n; if ($null -ne $c) { Invoke-AdHocScript -Name $n -Code $c } else { Wait-KeyPress } }
            }
            "4" { try { Start-Process -FilePath explorer.exe -ArgumentList "`"$($s.Dir)`"" | Out-Null } catch { Show-Message "Could not open the folder: $($_.Exception.Message)" "Error"; Wait-KeyPress } }
            "5" { $cfg.AutoStart = -not $cfg.AutoStart; Save-SvcConfig $cfg }
            "6" { $cfg.KeepAlive = -not $cfg.KeepAlive; Save-SvcConfig $cfg }
            "S" { Stop-HttpSrv; Wait-KeyPress }
            "K" { [void](Invoke-HttpKill); Wait-KeyPress }
            "V" { return }
        }
    } while ($true)
}

# ---- Services panel ---------------------------------------------------------
function Get-ServicesSummary {
    $h = Get-HttpSrvState
    $o = [ordered]@{}
    $o.Http = if ($h) { "RUNNING (PID $($h.Proc.Id), port $($h.Port)$(if ($h.Lan) { ', LAN' }), folder $($h.Dir))" } else { 'stopped' }
    $ai = 'not configured'
    try {
        if ($null -eq $script:AI_State) { AI-LoadState }
        $p = AI-ActiveProvider
        if ($p) { $ping = AI-ProvPing $p 2; $ai = "$($p.Name) - model $(if ($p.Model) { $p.Model } else { '(none)' }) - $(if ($ping.Ok) { 'online' } else { 'offline' })" }
    } catch { }
    $o.Ai = $ai
    $s = $script:SyncSettings
    $o.Sync = if ($s.StartupEnabled) { "ON ($($s.StartupMode))" } else { 'OFF' }
    return $o
}

function Show-ServicesMenu {
    do {
        Show-Header
        Show-PageTitle "BACKGROUND SERVICES"
        $sv = Get-ServicesSummary
        Write-Host "  HTTP server  : $($sv.Http)" -ForegroundColor $(if ($sv.Http -like 'RUNNING*') { 'Green' } else { 'DarkGray' })
        Write-Host "  AI           : $($sv.Ai)" -ForegroundColor $(if ($sv.Ai -like '*online') { 'Green' } else { 'DarkGray' })
        Write-Host "  Sched. tasks : $(@(Get-ItbTasks).Count) ITToolBox task(s) in the Task Scheduler" -ForegroundColor DarkGray
        Show-PageFooter "[1] HTTP file server (folder, port, LAN, start / stop / kill, auto-start)`n[T] Scheduled tasks (update all / catalog sync / inventory)`n[K] KILL the HTTP server and any leftover http.server process`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-HttpServerMenu }
            "T" { Show-ScheduledTasksMenu }
            "K" { [void](Invoke-HttpKill); Wait-KeyPress }
            "V" { return }
        }
    } while ($true)
}

# ---- Data transfer: ONE export / import for Apps, Packs, Scripts, Wake on LAN ----
$script:DataSectionOrder = @('Apps', 'Packs', 'Scripts', 'WoL', 'Remote', 'Config')
$script:DataDefaultSections = @('Apps', 'Packs', 'Scripts', 'WoL')   # no section given = the catalog data (what AppsDB.json holds)
$script:SettingsGroups = @('WebUI', 'AI', 'NetAgent', 'Sync', 'HttpServer', 'Categories')

# ---- App settings: everything that can be customised (Web UI look, AI providers, NetAgent, sync, HTTP
# server, empty categories). Exported as the "Settings" object of the ITToolBoxDB JSON. API keys are only
# included (in clear text) when asked: DPAPI keys cannot be read on another PC / user.
function New-SettingsExport {
    param([switch]$IncludeKeys)
    if ($null -eq $script:AI_State) { AI-LoadState }
    if ($null -eq $script:NA_State) { NA-LoadState }
    $ai = $script:AI_State; $na = $script:NA_State; $s = $script:SyncSettings; $svc = Get-SvcConfig
    $provs = @(foreach ($p in @($ai.Providers)) {
        if (-not $p) { continue }
        $o = [ordered]@{ Name = [string]$p.Name; Type = [string]$p.Type; Url = [string]$p.Url; Model = [string]$p.Model }
        if ($IncludeKeys) { $k = AI-GetKey $p; if ($k) { $o['Key'] = $k } }
        $o
    })
    $wu = [ordered]@{ Port = 8765; Lan = $false; OpenBrowser = $true }; $pref = @{}
    try { $c = UI-GetServerCfg; $wu = [ordered]@{ Port = [int]$c.Port; Lan = [bool]$c.Lan; OpenBrowser = [bool]$c.OpenBrowser }; $pref = UI-GetPrefs } catch { }
    $nc = $na.Config
    return [ordered]@{
        WebUI      = [ordered]@{ Server = $wu; Prefs = $pref }
        AI         = [ordered]@{ StartupMode = [string]$ai.StartupMode; Lang = [string]$ai.Lang; MaxSteps = [int]$ai.MaxSteps; HistoryTurns = [int]$ai.HistoryTurns; AllTools = [bool]$ai.AllTools; ChatClear = [bool]$ai.ChatClear; Active = [string]$ai.Active; Providers = $provs }
        NetAgent   = [ordered]@{ Config = [ordered]@{ Url = [string]$nc.Url; Model = [string]$nc.Model; MaxSteps = [int]$nc.MaxSteps; HistoryTurns = [int]$nc.HistoryTurns; Detail = [bool]$nc.Detail; Iface = [string]$nc.Iface }; Custom = @(@($na.Custom) | Where-Object { $_ }); Deleted = @(@($na.Deleted) | Where-Object { $_ }); Presets = @(@($na.Presets) | Where-Object { $_ }) }
        Sync       = [ordered]@{ DefaultUrl = [string]$s.DefaultUrl; StartupEnabled = [bool]$s.StartupEnabled; StartupMode = [string]$s.StartupMode; StartupApps = [bool]$s.StartupApps; StartupScripts = [bool]$s.StartupScripts; StartupWol = [bool]$s.StartupWol
                                 StartupSourceMode = [string]$s.StartupSourceMode; StartupSource = [string]$s.StartupSource; StartupAppsUrl = [string]$s.StartupAppsUrl; StartupScriptsUrl = [string]$s.StartupScriptsUrl; StartupWolUrl = [string]$s.StartupWolUrl
                                 StartupServeEnabled = [bool]$s.StartupServeEnabled; StartupServeDir = [string]$s.StartupServeDir; StartupLocalHosts = [string]$s.StartupLocalHosts; PinnedCerts = @(@($s.PinnedCerts) | Where-Object { $_ }) }
        HttpServer = [ordered]@{ Dir = [string]$svc.Dir; Port = [int]$svc.Port; Lan = [bool]$svc.Lan; AutoStart = [bool]$svc.AutoStart; KeepAlive = [bool]$svc.KeepAlive }
        Categories = @($script:ExtraCategories)
    }
}

function Test-AnyAiKey {
    if ($null -eq $script:AI_State) { try { AI-LoadState } catch { return $false } }
    foreach ($p in @($script:AI_State.Providers)) { if ($p -and (AI-GetKey $p)) { return $true } }
    return $false
}

# Applies the chosen groups of an imported "Settings" object. Asks which groups, shows what changes and,
# when NetAgent custom actions (commands) are included, shows them and asks for YES. Returns $true if applied.
function Invoke-SettingsImport {
    param([hashtable]$Source, [string[]]$Groups = @())
    $b = Get-CatalogBytes -Source $Source -Quiet
    if ($null -eq $b -or $b.Length -eq 0) { Show-Message "Cannot read the source ($($script:LastCatalogError))." "Error"; Wait-KeyPress; return $false }
    try { $j = (Convert-BytesToText $b) | ConvertFrom-Json } catch { Show-Message "Invalid JSON: $($_.Exception.Message)" "Error"; Wait-KeyPress; return $false }
    if ($null -eq $j.Settings) { Show-Message "The file has no app settings." "Warning"; Wait-KeyPress; return $false }
    $CfgIn = AI-ToHash $j.Settings
    if ($CfgIn -isnot [System.Collections.IDictionary]) { Show-Message "The app settings of the file are not valid." "Error"; Wait-KeyPress; return $false }
    if ($null -eq $script:AI_State) { AI-LoadState }
    if ($null -eq $script:NA_State) { NA-LoadState }
    $have = @($script:SettingsGroups | Where-Object { $CfgIn.Contains($_) -and $null -ne $CfgIn[$_] })
    $provs = @(); if ($have -contains 'AI') { $provs = @(@($CfgIn.AI.Providers) | Where-Object { $_ -and $_.Name -and ([string]$_.Url -match '^https?://[^\s]+$') }) }
    $custom = @(); if ($have -contains 'NetAgent') { $custom = @(@($CfgIn.NetAgent.Custom) | Where-Object { $_ -and $_['name'] }) }
    $cats = @(); if ($have -contains 'Categories') { $cats = @(@($CfgIn.Categories) | ForEach-Object { ConvertTo-SafeText ([string]$_) 60 } | Where-Object { $_ }) }
    $label = @{
        WebUI = 'Web interface (theme, accent, density, text size, start page, terminal, port / LAN)'
        AI = "AI providers and settings ($($provs.Count) provider(s): $((@($provs | ForEach-Object { $_.Name }) -join ', ')))"
        NetAgent = "NetAgent (server, model, $($custom.Count) custom action(s), $(@(@($CfgIn.NetAgent.Presets) | Where-Object { $_ }).Count) preset(s))"
        Sync = 'Sync settings (default source, sync at startup, trusted certificates)'
        HttpServer = 'HTTP server (folder, port, LAN, auto-start)'
        Categories = "Empty categories ($($cats.Count))"
    }
    $sel = @()
    foreach ($g in @($Groups)) { foreach ($x in $have) { if ($x -ieq $g -or "$g" -match '^(all|todo|config|settings)$') { $sel += $x } } }
    $sel = @($sel | Select-Object -Unique)
    if (@($Groups).Count -eq 0) {
        $on = @{}; foreach ($g in $have) { $on[$g] = $true }
        while ($true) {
            Show-Header
            Show-PageTitle "IMPORT - APP SETTINGS"
            $i = 0
            foreach ($g in $have) { $i++; Write-Host ("  [{0}] [{1}] {2}" -f $i, $(if ($on[$g]) { 'x' } else { ' ' }), $label[$g]) -ForegroundColor White }
            Show-PageFooter "[1-$($have.Count)] Toggle`n[A] All   [N] None`n[G] Go (ENTER)   [V] Cancel"
            $in = (Read-Host).Trim().ToUpper()
            if ($in -match '^\d+$' -and [int]$in -ge 1 -and [int]$in -le $have.Count) { $g = $have[[int]$in - 1]; $on[$g] = -not $on[$g] }
            elseif ($in -eq 'A') { foreach ($g in $have) { $on[$g] = $true } }
            elseif ($in -eq 'N') { foreach ($g in $have) { $on[$g] = $false } }
            elseif ($in -eq 'V') { return $false }
            elseif ($in -eq 'G' -or $in -eq '') { $sel = @($have | Where-Object { $on[$_] }); if ($sel.Count) { break }; Show-Message "Select at least one section." "Warning"; Start-Sleep -Seconds 1 }
        }
    }
    if ($sel.Count -eq 0) { Show-Message "Nothing to import." "Warning"; Wait-KeyPress; return $false }
    Show-Header
    Show-PageTitle "CONFIRM - APP SETTINGS"
    foreach ($g in $sel) { Write-Host " - $($label[$g])" -ForegroundColor White }
    if ($sel -contains 'AI') {
        foreach ($p in $provs) { Write-Host ("     {0}  {1}  {2}{3}" -f $p.Name, $p.Url, $(if ($p.Model) { 'model ' + $p.Model } else { '' }), $(if ($p.Key) { '  (with API key)' } else { '' })) -ForegroundColor Gray }
    }
    if ($sel -contains 'NetAgent' -and $custom.Count) {
        Write-Host " NetAgent custom actions run commands on this PC - review them:" -ForegroundColor Yellow
        foreach ($c in $custom) { Write-Host ("     {0} [{1}]: {2}" -f $c['name'], $c['shell'], $c['command']) -ForegroundColor Yellow }
    }
    Write-Host " Current values of these sections are replaced (providers and categories are merged)." -ForegroundColor DarkGray
    if ((Read-Host " Type YES to apply").Trim().ToUpper() -ne 'YES') { Show-Message "Import cancelled." "Info"; Wait-KeyPress; return $false }
    $done = @()
    try {
        if ($sel -contains 'WebUI') {
            $w = $CfgIn.WebUI
            if ($w.Server) { $c = UI-GetServerCfg; $pt = 0; if ([int]::TryParse([string]$w.Server.Port, [ref]$pt) -and $pt -ge 1024 -and $pt -le 65535) { $c.Port = $pt }; $c.Lan = ([string]$w.Server.Lan -eq 'True'); $c.OpenBrowser = ([string]$w.Server.OpenBrowser -ne 'False'); UI-SaveServerCfg $c }
            if ($w.Prefs -is [System.Collections.IDictionary]) { UI-SavePrefs $w.Prefs }
            $done += 'Web interface'
        }
        if ($sel -contains 'AI') {
            $a = $CfgIn.AI
            foreach ($p in $provs) {
                $nm = ConvertTo-SafeText ([string]$p.Name) 60
                $t = $(if ([string]$p.Type -eq 'Ollama') { 'Ollama' } else { 'OpenAI' })
                $u = ([string]$p.Url).TrimEnd('/')
                $ex = AI-GetProvider $nm
                $keyEnc = $(if ($ex) { [string]$ex.KeyEnc } else { '' })
                if ($p.Key) { $keyEnc = AI-ProtectKey ([string]$p.Key); $script:AI_Keys[$nm] = [string]$p.Key }
                $np = [ordered]@{ Name = $nm; Type = $t; Url = $u; Model = (ConvertTo-SafeText ([string]$p.Model) 120); KeyEnc = $keyEnc }
                if ($ex) { $script:AI_State.Providers = @(foreach ($x in @($script:AI_State.Providers)) { if ($x.Name -eq $ex.Name) { $np } else { $x } }) }
                else { $script:AI_State.Providers = @(@($script:AI_State.Providers) + @($np)) }
            }
            foreach ($k in 'StartupMode', 'Lang', 'MaxSteps', 'HistoryTurns', 'AllTools', 'ChatClear') { if ($a.Contains($k) -and $null -ne $a[$k]) { $script:AI_State[$k] = $a[$k] } }
            if ($a.Active -and (AI-GetProvider ([string]$a.Active))) { $script:AI_State.Active = [string]$a.Active }
            AI-SaveState; AI-LoadState; try { AI-ApplyLanguage -LocalOnly } catch { }
            $script:UI_AiReady = $false
            $done += 'AI'
        }
        if ($sel -contains 'NetAgent') {
            $n = $CfgIn.NetAgent
            if ($n.Config -is [System.Collections.IDictionary]) {
                foreach ($k in 'Url', 'Model', 'MaxSteps', 'HistoryTurns', 'Detail', 'Iface') { if ($n.Config.Contains($k) -and $null -ne $n.Config[$k]) { $script:NA_State.Config[$k] = $n.Config[$k] } }
                if ([string]$script:NA_State.Config.Url -notmatch '^https?://[^\s]+$') { $script:NA_State.Config.Url = 'http://localhost:11434' }
                if ($n.Config.Contains('ModuleVersion')) { $mv = [string]$n.Config['ModuleVersion']; $script:NA_State.Config.ModuleVersion = $(if ($mv -match '^v\d+\.\d+\.\d+$') { $mv } else { '' }) }
            }
            if (@($custom).Count -gt 0 -and -not (Use-NetAgent -Quiet)) { Write-Host " NetAgent custom actions skipped: $($script:NA_LoadError)" -ForegroundColor Yellow; $custom = @() }
            foreach ($c in $custom) {
                try { $v = NA-ValidateAction $c; $script:NA_State.Custom = @(@($script:NA_State.Custom) | Where-Object { $_ -and $_['name'] -ne $v['name'] }) + @($v) }
                catch { Write-Host " NetAgent action skipped ($($c['name'])): $($_.Exception.Message)" -ForegroundColor Yellow }
            }
            $script:NA_State.Deleted = @(@($script:NA_State.Deleted) + @(@($n.Deleted) | Where-Object { $_ } | ForEach-Object { [string]$_ }) | Select-Object -Unique)
            foreach ($pr in @(@($n.Presets) | Where-Object { $_ -and $_['name'] -and $_['action'] })) {
                try { $ha = [ordered]@{}; if ($pr['args'] -is [System.Collections.IDictionary]) { foreach ($k in @($pr['args'].Keys)) { $ha[[string]$k] = [string]$pr['args'][$k] } }
                    $script:NA_State.Presets = @(@($script:NA_State.Presets) | Where-Object { $_ -and $_['name'] -ne (ConvertTo-SafeText ([string]$pr['name']) 40) }) + @([ordered]@{ name = (ConvertTo-SafeText ([string]$pr['name']) 40); action = (ConvertTo-SafeText ([string]$pr['action']) 60); args = $ha }) } catch { }
            }
            NA-SaveState
            $done += 'NetAgent'
        }
        if ($sel -contains 'Sync') {
            $y = $CfgIn.Sync; $s = $script:SyncSettings
            foreach ($k in 'StartupEnabled', 'StartupApps', 'StartupScripts', 'StartupWol', 'StartupServeEnabled') { if ($y.Contains($k)) { $s[$k] = ([string]$y[$k] -eq 'True') } }
            foreach ($k in 'StartupSource', 'StartupAppsUrl', 'StartupScriptsUrl', 'StartupWolUrl', 'StartupServeDir', 'StartupLocalHosts') { if ($y.Contains($k)) { $s[$k] = ConvertTo-SafeText ([string]$y[$k]) 2000 } }
            if ($y.Contains('StartupMode') -and @('Ask', 'Auto') -contains [string]$y.StartupMode) { $s.StartupMode = [string]$y.StartupMode }
            if ($y.Contains('StartupSourceMode') -and @('Shared', 'Section') -contains [string]$y.StartupSourceMode) { $s.StartupSourceMode = [string]$y.StartupSourceMode }
            if ([string]$y.DefaultUrl) { $s.DefaultUrl = ConvertTo-SafeText ([string]$y.DefaultUrl) 2000 }
            $pins = @(@($y.PinnedCerts) | Where-Object { [string]$_ -match '^[^|\s]+\|[0-9A-Fa-f]{64}$' } | ForEach-Object { [string]$_ })
            $s.PinnedCerts = @(@($s.PinnedCerts) + $pins | Where-Object { $_ } | Select-Object -Unique)
            [void](Save-SyncConfigToScript)
            $done += 'Sync'
        }
        if ($sel -contains 'HttpServer') {
            $h = $CfgIn.HttpServer; $c = Get-SvcConfig
            if ($h.Contains('Dir')) { $c.Dir = ConvertTo-SafeText ([string]$h.Dir) 500 }
            $pt = 0; if ([int]::TryParse([string]$h.Port, [ref]$pt) -and $pt -ge 1 -and $pt -le 65535) { $c.Port = $pt }
            foreach ($k in 'Lan', 'AutoStart', 'KeepAlive') { if ($h.Contains($k)) { $c[$k] = ([string]$h[$k] -eq 'True') } }
            Save-SvcConfig $c
            $done += 'HTTP server'
        }
        if ($sel -contains 'Categories') {
            $used = @(Get-AppCategories)
            $script:ExtraCategories = @(@($script:ExtraCategories) + $cats | Where-Object { $_ -and ($used -notcontains $_) } | Sort-Object -Unique)
            [void](Save-CategoriesToScript)
            $done += 'Categories'
        }
    } catch { Show-Message "Error applying the settings: $($_.Exception.Message)" "Error" }
    if ($done.Count) { Show-Message "App settings imported: $($done -join ', ')." "Success"; if ($done -contains 'Web interface') { Write-Host "   Web interface: reload the page to see the new look." -ForegroundColor DarkGray } }
    Wait-KeyPress
    return [bool]$done.Count
}

function ConvertTo-DataSections {
    param($Value)
    $r = @()
    foreach ($v in @($Value)) {
        foreach ($t in ([string]$v -split '[,;\s]+')) {
            switch -regex ($t.Trim().ToLowerInvariant()) {
                (AI-VocabRx 'sec.all' '^(all|everything)$') { $r += $script:DataSectionOrder }
                (AI-VocabRx 'sec.config' '^(config|settings|configuration|preferences)$') { $r += 'Config' }
                (AI-VocabRx 'sec.apps' '^apps?$') { $r += 'Apps' }
                (AI-VocabRx 'sec.packs' '^packs?$|^lists?$') { $r += 'Packs' }
                '^scripts?$'                     { $r += 'Scripts' }
                (AI-VocabRx 'sec.wol' '^wol$|^wake') { $r += 'WoL' }
                (AI-VocabRx 'sec.remote' '^remote(box)?$|^fleet$|^pcs?$') { $r += 'Remote' }
                (AI-VocabRx 'sec.catalog' '^catalog$') { $r += 'Apps'; $r += 'Packs' }
            }
        }
    }
    return @($script:DataSectionOrder | Where-Object { $r -contains $_ })
}

function Get-DataCounts {
    return @{ Apps = @($script:AppsConfig).Count; Packs = @($script:AppLists).Count; Scripts = @($script:Scripts).Count; WoL = (@($script:WolDevices).Count + @($script:WolPacks).Count); Remote = (@(Get-FleetPcs).Count + @(Get-FleetCreds).Count); Config = $script:SettingsGroups.Count }
}

# Builds the export object for the chosen sections (default: all four).
function New-DataExportObject {
    param([string[]]$Sections, [switch]$IncludeKeys)
    $Sections = @(ConvertTo-DataSections $Sections); if ($Sections.Count -eq 0) { $Sections = $script:DataDefaultSections }
    $o = [ordered]@{ Format = "ITToolBoxDB"; SchemaVersion = 1; ExportVersion = $SCRIPT_VERSION; ExportDate = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") }
    if ($Sections -contains 'Apps') {
        $apps = @(@($script:AppsConfig | Sort-Object Category, Name) | ForEach-Object { ConvertTo-ExportApp $_ })
        $o["TotalApps"] = $apps.Count; $o["AppsConfig"] = $apps
    }
    if ($Sections -contains 'Packs') {
        $lists = @(@($script:AppLists) | ForEach-Object { ConvertTo-ExportPack $_ })
        $o["TotalLists"] = $lists.Count; $o["Lists"] = $lists
    }
    if ($Sections -contains 'Scripts') {
        $scr = @(@($script:Scripts | Sort-Object Category, Name) | ForEach-Object { ConvertTo-ExportScript $_ })
        $o["TotalScripts"] = $scr.Count; $o["Scripts"] = $scr
    }
    if ($Sections -contains 'WoL') {
        $o["TotalWolDevices"] = @($script:WolDevices).Count
        $o["WolDevices"] = @(@($script:WolDevices | Sort-Object Name) | ForEach-Object { ConvertTo-ExportWolDevice $_ })
        $o["TotalWolPacks"] = @($script:WolPacks).Count
        $o["WolPacks"] = @(@($script:WolPacks | Sort-Object Name) | ForEach-Object { ConvertTo-ExportWolPack $_ })
    }
    if ($Sections -contains 'Remote') {
        # Remote Box: the PCs (name, address, MAC, group, default login) and the login DEFINITIONS. Passwords are never
        # exported (they are encrypted for this Windows user and would be useless elsewhere): enter them again after importing.
        $o["RemotePcs"] = @(@(Get-FleetPcs) | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; Target = "$($_.Target)"; Ip = "$($_.Ip)"; Mac = "$($_.Mac)"; Bcast = "$($_.Bcast)"; Group = "$($_.Group)"; Cred = "$($_.Cred)" } })
        $o["RemoteCreds"] = @(@(Get-FleetCreds) | ForEach-Object { [ordered]@{ Name = "$($_.Name)"; User = "$($_.User)"; Pcs = @($_.Pcs); Note = "$($_.Note)" } })
        $o["RemoteSettings"] = [ordered]@{ CheckSec = (Get-FleetCheckSec) }
    }
    if ($Sections -contains 'Config') { $o["Settings"] = New-SettingsExport -IncludeKeys:$IncludeKeys }
    return $o
}

function Get-DataExportDefaultName {
    param([string[]]$Sections)
    $s = @($Sections)
    if ($s.Count -eq 4 -and $s -notcontains 'Config') { return 'AppsDB.json' }
    if ($s.Count -ge 5) { return ('ITToolBox_Backup_' + (Get-Date -Format 'yyyyMMdd') + '.json') }
    if ($s.Count -eq 1 -and $s[0] -eq 'Config') { return 'ITToolBox_Settings.json' }
    return ('ITToolBox_' + ($s -join '_') + '.json')
}

# Writes the export. Returns @{ Ok; Path; Text; Hash; Error }.
function Export-DataToFile {
    param([string]$Path, [string[]]$Sections, [switch]$IncludeKeys)
    $r = @{ Ok = $false; Path = $Path; Text = ''; Hash = ''; Error = '' }
    $Sections = @(ConvertTo-DataSections $Sections); if ($Sections.Count -eq 0) { $Sections = $script:DataDefaultSections }
    $cnt = Get-DataCounts
    $have = @($Sections | Where-Object { $cnt[$_] -gt 0 })
    if ($have.Count -eq 0) { $r.Error = 'There is nothing to export in the chosen section(s).'; return $r }
    try {
        $obj = New-DataExportObject -Sections $Sections -IncludeKeys:$IncludeKeys
        Write-JsonFile -Path $Path -Data $obj
        $r.Hash = Get-Sha256Hex -Bytes ([System.IO.File]::ReadAllBytes($Path))
        $r.Text = (($Sections | ForEach-Object { "$_ $($cnt[$_])" }) -join ', ')
        $r.Ok = $true
    } catch { $r.Error = $_.Exception.Message }
    return $r
}

# Toggle screen. Returns the chosen section names, or $null when cancelled.
# Export: Apps / Packs / Scripts / WoL.  Import: Catalog (Apps + Packs) / Scripts / WoL.
function Select-DataSections {
    param([string]$Title, [hashtable]$Counts, [switch]$ForImport)
    $keys = if ($ForImport) { @('Catalog', 'Scripts', 'WoL', 'Remote', 'Config') } else { $script:DataSectionOrder }
    $label = @{ Apps = 'Apps'; Packs = 'Packs'; Scripts = 'Scripts'; WoL = 'Wake on LAN (devices + packs)'; Remote = 'Remote Box (PCs + login definitions; no passwords)'; Catalog = 'Apps and Packs'; Config = 'App settings (Web UI look, AI providers, NetAgent, sync, HTTP server, categories)' }
    $on = @{}; foreach ($k in $keys) { $on[$k] = ($Counts[$k] -gt 0) -and ($ForImport -or $k -ne 'Config') }
    while ($true) {
        Show-Header
        Show-PageTitle $Title
        $i = 0
        foreach ($k in $keys) {
            $i++
            $mark = if ($on[$k]) { 'x' } else { ' ' }
            $col = if ($Counts[$k] -gt 0) { 'White' } else { 'DarkGray' }
            Write-Host ("  [{0}] [{1}] {2}  ({3})" -f $i, $mark, $label[$k], $Counts[$k]) -ForegroundColor $col
        }
        Show-PageFooter "[1-$($keys.Count)] Toggle`n[A] All   [N] None`n[G] Go (ENTER)   [V] Cancel"
        $in = (Read-Host).Trim().ToUpper()
        if ($in -match '^\d+$' -and [int]$in -ge 1 -and [int]$in -le $keys.Count) {
            $k = $keys[[int]$in - 1]
            if ($Counts[$k] -gt 0) { $on[$k] = -not $on[$k] } else { Show-Message "Nothing to select in that section." "Warning"; Start-Sleep -Seconds 1 }
        }
        elseif ($in -eq 'A') { foreach ($k in $keys) { $on[$k] = ($Counts[$k] -gt 0) } }
        elseif ($in -eq 'N') { foreach ($k in $keys) { $on[$k] = $false } }
        elseif ($in -eq 'V') { return $null }
        elseif ($in -eq 'G' -or $in -eq '') {
            $sel = @($keys | Where-Object { $on[$_] })
            if ($sel.Count -eq 0) { Show-Message "Select at least one section." "Warning"; Start-Sleep -Seconds 1 } else { return $sel }
        }
    }
}

function Show-DataExportMenu {
    $sel = Select-DataSections -Title "EXPORT - WHAT DO YOU WANT TO EXPORT?" -Counts (Get-DataCounts)
    if (-not $sel) { return }
    $keys = $false
    if ($sel -contains 'Config' -and (Test-AnyAiKey)) {
        Write-Host ""
        Write-Host " The AI providers have API keys. They are NOT exported (they are encrypted for this Windows user)." -ForegroundColor Yellow
        $keys = ((Read-Host " Include them in CLEAR TEXT in the file? (y/N)").Trim().ToUpper() -in @('Y', 'YES'))
    }
    $path = Show-SaveFileDialog -Title "Export $($sel -join ' + ')" -Default (Get-DataExportDefaultName $sel)
    if (-not $path) { return }
    $r = Export-DataToFile -Path $path -Sections $sel -IncludeKeys:$keys
    if ($r.Ok) {
        Show-Message "Exported ($($r.Text)) to: $($r.Path)" "Success"
        Write-Host "   SHA-256: $($r.Hash)" -ForegroundColor DarkGray
        if ($keys) { Write-Host "   The file contains API keys in clear text: keep it private." -ForegroundColor Yellow }
        if (@($sel).Count -eq 4 -and $sel -notcontains 'Config' -and $sel -notcontains 'Remote') {
            Write-Host "   To share it: upload the file as AppsDB.json to your web server." -ForegroundColor DarkGray
            Write-Host "   Publish the SHA-256 too, so people can verify the download." -ForegroundColor DarkGray
        }
    } else { Show-Message "Error exporting: $($r.Error)" "Error" }
    Wait-KeyPress
}

# Which sections does a catalog / data file contain?
function Get-DataFileSections {
    param([hashtable]$Source)
    $r = @{ Ok = $false; Apps = 0; Packs = 0; Scripts = 0; WoL = 0; Remote = 0; Catalog = 0; Config = 0; Error = '' }
    $b = Get-CatalogBytes -Source $Source -Quiet
    if ($null -eq $b -or $b.Length -eq 0) { $r.Error = "could not read the source ($($script:LastCatalogError))"; return $r }
    $json = $null
    try { $json = (Convert-BytesToText $b) | ConvertFrom-Json } catch { $r.Error = "invalid JSON: $($_.Exception.Message)"; return $r }
    $c = ConvertFrom-CatalogObject -Json $json
    if ($c.Ok) { $r.Apps = @($c.Apps).Count; $r.Packs = @($c.Lists).Count }
    $w = ConvertFrom-WolObject -Json $json
    if ($w.Ok -and $w.HasWol) { $r.WoL = @($w.Devices).Count + @($w.Packs).Count }
    $sc = ConvertFrom-ScriptsObject -Json $json
    if ($sc.Ok -and $sc.HasScripts) { $r.Scripts = @($sc.Scripts).Count }
    $r.Remote = @($json.RemotePcs).Count + @($json.RemoteCreds).Count
    $r.Catalog = $r.Apps + $r.Packs
    if ($null -ne $json.Settings) { $r.Config = @($script:SettingsGroups | Where-Object { $null -ne $json.Settings.$_ }).Count }
    $r.Ok = (($r.Catalog + $r.Scripts + $r.WoL + $r.Remote + $r.Config) -gt 0)
    if (-not $r.Ok) { $r.Error = 'the file has no apps, packs, scripts, Wake on LAN data, Remote Box data or app settings.' }
    return $r
}

# Imports the chosen sections of a source (each one keeps its own preview / merge modes / script review).
# Sections: Catalog (Apps + Packs), Scripts, WoL. Empty = ask. Returns $true when something was applied.
# Remote Box import: merges PCs (by name) and login definitions (by name). Existing data is never overwritten
# with empty values; new logins come WITHOUT password (they are marked and ask for it in the Credentials manager).
function Invoke-RemoteImport {
    param([hashtable]$Source)
    Show-Header
    Show-PageTitle "IMPORT REMOTE BOX"
    Write-Host " Source: $($Source.Value)" -ForegroundColor Cyan
    $b = Get-CatalogBytes -Source $Source -Quiet
    if ($null -eq $b -or $b.Length -eq 0) { Show-Message "Cannot read the source ($($script:LastCatalogError))." "Error"; Wait-KeyPress; return $false }
    try { $j = (Convert-BytesToText $b) | ConvertFrom-Json } catch { Show-Message "Invalid JSON: $($_.Exception.Message)" "Error"; Wait-KeyPress; return $false }
    $res = Merge-FleetImport -Pcs @($j.RemotePcs) -Creds @($j.RemoteCreds) -CheckSec $j.RemoteSettings.CheckSec -WhatIfOnly
    if (-not $res.Ok) { Show-Message $res.Error "Warning"; Wait-KeyPress; return $false }
    Write-Host (" PCs: {0} new, {1} updated.   Logins: {2} new, {3} already exist." -f $res.NewPcs, $res.UpdPcs, $res.NewCreds, $res.OldCreds) -ForegroundColor White
    Write-Host " Passwords are never exported: new logins must be completed in Credentials manager." -ForegroundColor DarkGray
    if ((Read-Host " Apply? (Y/N)").Trim().ToUpper() -notin @('Y', 'YES')) { return $false }
    $res = Merge-FleetImport -Pcs @($j.RemotePcs) -Creds @($j.RemoteCreds) -CheckSec $j.RemoteSettings.CheckSec
    Write-ItbHistory -Action 'Import Remote Box' -Result 'OK' -Detail ("{0} PC(s), {1} login(s)" -f ($res.NewPcs + $res.UpdPcs), $res.NewCreds)
    Show-Message ("Remote Box imported: {0} new PC(s), {1} updated, {2} new login(s) (password pending)." -f $res.NewPcs, $res.UpdPcs, $res.NewCreds) "Success"
    Wait-KeyPress
    return $true
}
function Merge-FleetImport {
    param([object[]]$Pcs = @(), [object[]]$Creds = @(), $CheckSec = $null, [switch]$WhatIfOnly)
    $r = @{ Ok = $false; Error = ''; NewPcs = 0; UpdPcs = 0; NewCreds = 0; OldCreds = 0 }
    $Pcs = @($Pcs | Where-Object { $_ -and $_.Name -and "$($_.Name)" -match '^[A-Za-z0-9][A-Za-z0-9\.\-]{0,252}$' })
    $Creds = @($Creds | Where-Object { $_ -and $_.Name -and (Test-FleetCredName "$($_.Name)") -and "$($_.User)" })
    if ($Pcs.Count -eq 0 -and $Creds.Count -eq 0) { $r.Error = 'The file has no valid Remote Box data.'; return $r }
    $have = @(Get-FleetPcs); $out = New-Object System.Collections.ArrayList
    foreach ($h in $have) { [void]$out.Add($h) }
    foreach ($n in $Pcs) {
        $e = $out | Where-Object { $_.Name -ieq "$($n.Name)" } | Select-Object -First 1
        $mac = ''; try { $mac = ConvertTo-WolMac "$($n.Mac)" } catch { }
        if (-not $e) {
            $r.NewPcs++
            [void]$out.Add([pscustomobject]@{ Name = "$($n.Name)"; Target = $(if ("$($n.Target)") { "$($n.Target)" } else { "$($n.Name)" }); Ip = "$($n.Ip)"; Version = ''; OS = ''; WinRM = $false; Group = "$($n.Group)"; LastSeen = ''; Manual = $true; Mac = $mac; Bcast = "$($n.Bcast)"; Cred = "$($n.Cred)" })
        } else {
            $ch = $false
            foreach ($f in 'Mac', 'Bcast', 'Group', 'Cred', 'Ip') {
                $v = $(if ($f -eq 'Mac') { $mac } else { "$($n.$f)" })
                if ($v -and -not "$($e.$f)") { $e | Add-Member -NotePropertyName $f -NotePropertyValue $v -Force; $ch = $true }
            }
            if ($ch) { $r.UpdPcs++ }
        }
    }
    $have2 = @(Get-FleetCreds); $newc = @()
    foreach ($c in $Creds) {
        if ($have2 | Where-Object { $_.Name -ieq "$($c.Name)" }) { $r.OldCreds++; continue }
        $r.NewCreds++
        $newc += [pscustomobject]@{ Name = "$($c.Name)"; User = "$($c.User)"; Secret = ''; Pcs = @(@($c.Pcs) | ForEach-Object { "$_" } | Where-Object { $_ }); Note = $(if ("$($c.Note)") { "$($c.Note)" } else { '(password pending)' }) }
    }
    $r.Ok = $true
    if ($WhatIfOnly) { return $r }
    if ($Pcs.Count -gt 0) { Save-FleetPcs @($out) }
    if ($newc.Count -gt 0) { Save-FleetCreds (@($have2) + $newc) }
    if ($null -ne $CheckSec -and "$CheckSec" -match '^\d+$') { [void](Set-FleetCheckSec $CheckSec) }
    return $r
}

function Invoke-DataImport {
    param([hashtable]$Source, [string[]]$Sections = @())
    $info = Get-DataFileSections -Source $Source
    if (-not $info.Ok) { Show-Message "Cannot import: $($info.Error)" "Error"; Wait-KeyPress; return $false }
    $sel = @()
    foreach ($t in @($Sections)) { switch -regex ("$t".ToLowerInvariant()) { (AI-VocabRx 'sec.catalog2' '^(apps?|packs?|catalog)$') { $sel += 'Catalog' } '^scripts?$' { $sel += 'Scripts' } '^wol$|^wake' { $sel += 'WoL' } '^remote(box)?$|^fleet$' { $sel += 'Remote' } (AI-VocabRx 'sec.config2' '^(config|settings)$') { $sel += 'Config' } (AI-VocabRx 'sec.all2' '^all$') { $sel += 'Catalog'; $sel += 'Scripts'; $sel += 'WoL'; $sel += 'Remote'; $sel += 'Config' } } }
    $sel = @($sel | Select-Object -Unique | Where-Object { $info[$_] -gt 0 })
    if (@($Sections).Count -eq 0) {
        $sel = Select-DataSections -Title "IMPORT - SECTIONS FOUND IN THE FILE" -Counts $info -ForImport
        if (-not $sel) { return $false }
    }
    if ($sel.Count -eq 0) { Show-Message "The file has none of the requested sections." "Warning"; Wait-KeyPress; return $false }
    $changed = $false
    if ($sel -contains 'Catalog') { if (Invoke-CatalogSync -Source $Source) { $changed = $true } }
    if ($sel -contains 'Scripts') { if (Invoke-ScriptsImport -Source $Source) { $changed = $true } }
    if ($sel -contains 'WoL')     { if (Invoke-WolImport -Source $Source) { $changed = $true } }
    if ($sel -contains 'Remote')  { if (Invoke-RemoteImport -Source $Source) { $changed = $true } }
    if ($sel -contains 'Config')  { if (Invoke-SettingsImport -Source $Source) { $changed = $true } }
    return $changed
}

function Show-DataImportMenu {
    Show-Header
    Show-PageTitle "IMPORT"
    Write-Host " Accepts any ITToolBox JSON: apps, packs, scripts, Wake on LAN and/or app settings in one file." -ForegroundColor Gray
    Write-Host " Also a 'winget export -o file.json' of another PC: its apps go to the catalog and to a pack." -ForegroundColor Gray
    Write-Host " Type a URL (http:// or https://) or a file path. F = browse, D = default catalog source:" -ForegroundColor Gray
    Write-Host "   $($script:SyncSettings.DefaultUrl)" -ForegroundColor DarkGray
    $t = (Read-Host " Source (ENTER = cancel)").Trim()
    if ($t -eq "") { return }
    if ($t.ToUpper() -eq "F") { $t = Show-OpenFileDialog -Title "Import ITToolBox JSON"; if (-not $t) { return } }
    elseif ($t.ToUpper() -eq "D") { $t = $script:SyncSettings.DefaultUrl }
    $src = Resolve-CatalogSource $t
    if (-not $src) { Show-Message "Not a valid source. Use http(s)://... or a file path." "Error"; Wait-KeyPress; return }
    [void](Invoke-DataImport -Source $src)
}

function Invoke-ResetDatabase {
    Show-Header
    Show-PageTitle "RESET DATABASE"
    Write-Host " WARNING: this action will delete ALL apps from the script." -ForegroundColor Red
    Write-Host " Packs are not affected, but will be left without any associated apps." -ForegroundColor Yellow
    Write-Host " This cannot be undone. Export first if you want a copy." -ForegroundColor Gray
    Write-Host ""
    Write-Host " Current apps: $($script:AppsConfig.Count)" -ForegroundColor White
    Write-Host ""
    $confirm = (Read-Host " Type DELETE to confirm").Trim().ToUpper()
    if ($confirm -eq "DELETE") {
        $script:AppsConfig = @()
        if (Save-AppsToScript) { Show-Message "Database cleared. The script no longer contains any apps." "Warning" }
    } else { Show-Message "Reset cancelled." "Info" }
    Wait-KeyPress
}

# FACTORY RESET: empties everything that is not essential and restores the defaults (apps, packs,
# scripts, Wake on LAN, trusted certificates, sync history and settings, AI providers, NetAgent state,
# HTTP server settings). The default catalog source becomes the built-in shared link.
function Invoke-FactoryReset {
    param([switch]$Force)
    $cnt = Get-DataCounts
    if (-not $Force) {
        Show-Header
        Show-PageTitle "FACTORY RESET"
        Write-Host " This will DELETE and restore the defaults of:" -ForegroundColor Red
        Write-Host "   - $($cnt.Apps) app(s), $($cnt.Packs) pack(s), $($cnt.Scripts) script(s), $($cnt.WoL) Wake on LAN item(s)" -ForegroundColor Yellow
        Write-Host "   - Trusted certificates ($(@($script:SyncSettings.PinnedCerts).Count)), recent sources, sync history and startup sync" -ForegroundColor Yellow
        Write-Host "   - AI providers, models, API keys and chat settings; NetAgent state" -ForegroundColor Yellow
        Write-Host "   - HTTP server settings (a running server is stopped)" -ForegroundColor Yellow
        Write-Host ""
        Write-Host " Default source afterwards:" -ForegroundColor Gray
        Write-Host "   $BUILTIN_CATALOG_URL" -ForegroundColor Cyan
        Write-Host " This cannot be undone. Export first if you want a copy (Catalog and data > Export)." -ForegroundColor Gray
        Write-Host ""
        if ((Read-Host " Type RESET to confirm").Trim().ToUpper() -ne "RESET") { Show-Message "Factory reset cancelled." "Info"; Wait-KeyPress; return $false }
    }
    $ok = $true
    try { Stop-HttpSrv -Quiet } catch { }
    $script:AppsConfig = @(); $script:AppLists = @(); $script:Scripts = @(); $script:WolDevices = @(); $script:WolPacks = @()
    $script:ExtraCategories = @()
    if (-not (Save-AppsToScript)) { $ok = $false }
    if (-not (Save-CategoriesToScript)) { $ok = $false }
    if (-not (Save-ListsToScript)) { $ok = $false }
    if (-not (Save-ScriptsToScript)) { $ok = $false }
    if (-not (Save-WolToScript)) { $ok = $false }
    $s = $script:SyncSettings
    $s.DefaultUrl = $BUILTIN_CATALOG_URL; $s.LastUrl = ''; $s.LastSync = ''; $s.LastHash = ''; $s.RecentUrls = @(); $s.PinnedCerts = @()
    $s.StartupEnabled = $false; $s.StartupMode = 'Ask'; $s.StartupApps = $true; $s.StartupScripts = $false; $s.StartupWol = $false
    $s.StartupSourceMode = 'Shared'; $s.StartupSource = ''; $s.StartupAppsUrl = ''; $s.StartupScriptsUrl = ''; $s.StartupWolUrl = ''
    $s.StartupServeEnabled = $false; $s.StartupServeDir = ''; $s.StartupLocalHosts = ''
    if (-not (Save-SyncConfigToScript)) { $ok = $false }
    try { $script:AI_State = AI-NewState; AI-SaveState; AI-LoadState; AI-ApplyLanguage -LocalOnly } catch { $ok = $false }
    try { $script:NA_State = NA-NewState; NA-SaveState } catch { }
    try { Save-SvcConfig @{ Dir = ''; Port = 8080; Lan = $false; AutoStart = $false; KeepAlive = $false }; Remove-HttpStateFile } catch { }
    if ($ok) { Show-Message "Factory reset done. Apps, packs, scripts, Wake on LAN, certificates, providers and settings were cleared; the default source is the built-in link." "Success" }
    else { Show-Message "Factory reset finished with errors (some section could not be saved)." "Warning" }
    if (-not $Force) { Wait-KeyPress }
    return $ok
}

function Show-DataTransferMenu {
    do {
        Show-Header
        Show-PageTitle "EXPORT / IMPORT"
        Write-Host "  [1] Export  (Apps, Packs, Scripts, Wake on LAN, app settings - any combination)" -ForegroundColor Green
        Write-Host "      (the full export is also what you publish as AppsDB.json)" -ForegroundColor DarkGray
        Write-Host "  [2] Import  (file / URL; the sections found are detected automatically)" -ForegroundColor Cyan
        Show-PageFooter "[1-2] Choose`n[V] Back"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-DataExportMenu }
            "2" { Show-DataImportMenu }
            "V" { return }
        }
    } while ($true)
}

# ---- Scripts as installers: library / URL / file / pasted code ----------------
function Read-PastedCode {
    Write-Host " Paste your code now. Type :END on its own line to finish." -ForegroundColor Gray
    $lines = New-Object System.Collections.ArrayList
    while ($true) { $l = Read-Host; if ($null -eq $l -or $l.Trim() -eq ":END") { break }; [void]$lines.Add($l) }
    return (Format-ScriptCode (($lines.ToArray()) -join "`n"))
}

# Mode: Run | Install | Uninstall. The script IS the installer: every path shows the code, needs YES
# and runs in a child process with Administrator rights. Offers to keep it in the library.
function Show-ScriptSourceMenu {
    param([ValidateSet('Run', 'Install', 'Uninstall')][string]$Mode = 'Run')
    $title = switch ($Mode) { 'Install' { 'INSTALL FROM A SCRIPT' } 'Uninstall' { 'UNINSTALL WITH A SCRIPT' } default { 'RUN A POWERSHELL SCRIPT' } }
    do {
        Show-Header
        Show-PageTitle $title
        Write-Host " Every script is shown first and needs YES; it runs as Administrator in a child process." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  [1] A script from the library  ($(@($script:Scripts).Count) saved: files and links)" -ForegroundColor Magenta
        Write-Host "  [2] A script from an https URL" -ForegroundColor Cyan
        Write-Host "  [3] A local .ps1 file (browse)" -ForegroundColor Cyan
        Write-Host "  [4] Paste the code" -ForegroundColor Cyan
        Show-PageFooter "[1-4] Choose`n[V] Back"
        $name = ''; $code = $null; $fromLib = $false
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-RunScriptsMenu; $fromLib = $true }
            "2" {
                $u = (Read-Host " Script URL (https://)").Trim()
                if ($u -ne "") {
                    $raw = Get-RemoteScriptContent -Url $u
                    if ($null -ne $raw) { $name = "script"; try { $name = [System.IO.Path]::GetFileName(([Uri]$u).AbsolutePath) } catch { }; $code = Format-ScriptCode $raw } else { Wait-KeyPress }
                }
            }
            "3" {
                $p = Show-OpenFileDialog -Title "Select a PowerShell script" -Filter "PowerShell (*.ps1)|*.ps1|All files (*.*)|*.*"
                if ($p) { $c = Read-ScriptFile -Path $p; if ($null -ne $c) { $name = [System.IO.Path]::GetFileName($p); $code = $c } else { Wait-KeyPress } }
            }
            "4" { $name = "pasted"; $code = Read-PastedCode }
            "V" { return }
        }
        if (-not $fromLib -and $null -ne $code) {
            Invoke-AdHocScript -Name $name -Code $code
            if ((Read-Host " Save this script in the library to reuse it? [y/N]").Trim().ToUpper() -eq "Y") { Add-ServedScriptToLibrary -Name $name -Code $code }
        }
    } while ($true)
}

# ---- Menus ---------------------------------------------------------------------
function Show-InstallAppsMenu {
    do {
        Show-Header
        Show-PageTitle "INSTALL APPLICATIONS"
        Write-Host "  [1] Select and install apps"   -ForegroundColor Green
        Write-Host "  [2] Install entire category"    -ForegroundColor Cyan
        Write-Host "  [3] Install from pack"           -ForegroundColor Magenta
        Write-Host "  [4] Install from a script  (library | URL | file | paste)" -ForegroundColor Yellow
        Show-PageFooter "[1-4] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-InstallMenu }
            "2" { Show-InstallCategoryMenu }
            "3" { Show-InstallFromPackMenu }
            "4" { Show-ScriptSourceMenu -Mode Install }
            "V" { return }
        }
    } while ($true)
}

function Show-UninstallAppsMenu {
    do {
        Show-Header
        Show-PageTitle "UNINSTALL APPLICATIONS"
        Write-Host "  [1] Select and uninstall apps" -ForegroundColor Red
        Write-Host "  [2] Uninstall from pack"        -ForegroundColor Magenta
        Write-Host "  [3] Uninstall with a script  (library | URL | file | paste)" -ForegroundColor Yellow
        Show-PageFooter "[1-3] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-UninstallMenu }
            "2" { Show-UninstallFromPackMenu }
            "3" { Show-ScriptSourceMenu -Mode Uninstall }
            "V" { return }
        }
    } while ($true)
}

function Show-CatalogDataMenu {
    do {
        Show-Header
        Show-PageTitle "CATALOG"
        $cnt = Get-DataCounts
        Write-Host " DB: $($cnt.Apps) app(s) | $(@(Get-Categories).Count) categories | $($cnt.Packs) pack(s)" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host " APPLICATIONS" -ForegroundColor Green
        Write-Host "   [1] View app details"                  -ForegroundColor White
        Write-Host "   [2] Add app - search Winget"            -ForegroundColor Yellow
        Write-Host "   [3] Add app - manual install"            -ForegroundColor Yellow
        Write-Host "   [4] Edit app (any field)"                -ForegroundColor Cyan
        Write-Host "   [5] Delete app(s)"                       -ForegroundColor Red
        Write-Host "   [6] Move app(s) to another category"    -ForegroundColor Magenta
        Write-Host ""
        Write-Host " ORGANIZE" -ForegroundColor Green
        Write-Host "   [C] Categories" -ForegroundColor Cyan
        Write-Host "   [L] Packs" -ForegroundColor Cyan
        Show-PageFooter "[1-6 / C / L] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-ViewAppDetails }
            "2" { Show-AddAppByWinget }
            "3" { Show-AddAppManual }
            "4" { Show-EditAppMenu }
            "5" { Show-DeleteAppsMenu }
            "6" { Show-MoveAppsMenu }
            "C" { Show-CategoryMenu }
            "L" { Show-PackManagementMenu }
            "V" { return }
        }
    } while ($true)
}

# Data and sync: export / import, remote catalog sync (with its certificates), startup sync, resets.
function Show-DataSyncMenu {
    do {
        Show-Header
        Show-PageTitle "DATA AND SYNC"
        $cnt = Get-DataCounts
        $ss = $script:SyncSettings
        Write-Host " DB: $($cnt.Apps) app(s) | $($cnt.Packs) pack(s) | $($cnt.Scripts) script(s) | $(@($script:WolDevices).Count) WoL device(s)" -ForegroundColor DarkGray
        Write-Host ""
        Write-Host "   [1] Remote catalog sync  (default source | URL | file | trusted certificates)" -ForegroundColor Yellow
        Write-Host "   [2] Export / Import  (Apps, Packs, Scripts, Wake on LAN)" -ForegroundColor Magenta
        Write-Host "   [3] Sync at startup  ($(if ($ss.StartupEnabled) { "ON, $($ss.StartupMode)" } else { 'OFF' }))" -ForegroundColor Green
        Write-Host "   [H] History of installs / uninstalls / updates" -ForegroundColor Cyan
        Write-Host "   [I] Inventory report (installed and available versions, CSV + HTML)" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "   [R] Reset database (delete all apps)" -ForegroundColor Red
        Write-Host "   [X] FACTORY RESET - clean everything (apps, packs, scripts, WoL, certificates, providers, settings)" -ForegroundColor Red
        Show-PageFooter "[1-3 / H / I / R / X] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "H" { Show-HistoryMenu }
            "I" { Show-InventoryReport; Wait-KeyPress }
            "1" { Show-SyncMenu }
            "2" { Show-DataTransferMenu }
            "3" { Show-StartupSyncSettings }
            "R" { Invoke-ResetDatabase }
            "X" { [void](Invoke-FactoryReset) }
            "V" { return }
        }
    } while ($true)
}

function Show-NetAgentMenu {
    if (-not (Use-NetAgent -Refresh)) {
        # the chosen / latest version could not be loaded: let the user pick another one
        if ((Read-Host "  [5] Choose another module version, Enter to go back").Trim() -eq '5') { Show-NetAgentModuleMenu }
        if (-not $script:NA_Loaded) { return }
    }
    do {
        Show-Header
        Show-PageTitle "NETAGENT"
        Write-Host "  AI network agent via Ollama: ping, discovery, nmap, Wi-Fi APs..." -ForegroundColor DarkGray
        Write-Host ""
        Write-Host "  [1] Quick actions and presets  (no AI needed: pick, answer the prompts, done)" -ForegroundColor Green
        Write-Host "  [2] Open NetAgent with AI  (natural language via Ollama; /rapido returns to the quick menu)" -ForegroundColor Yellow
        Write-Host "  [3] NetAgent self-test  (offline checks, no Ollama needed)" -ForegroundColor DarkGray
        Write-Host "  [4] Advanced options  (create, edit, duplicate and delete actions)" -ForegroundColor DarkGray
        Write-Host ("  [5] Module version  (loaded: {0}{1})" -f $script:NA_ModuleTag, $(if (Get-NetAgentPref) { ', fixed' } else { ', latest published' })) -ForegroundColor DarkGray
        Show-PageFooter "[1-5] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Invoke-NetAgent -NoAI }
            "2" { Invoke-NetAgent }
            "3" { [void](Invoke-NetAgent -SelfTest); [void](Read-Host "  Press Enter to continue") }
            "4" { NA-LoadState; NA-LoadActions; NA-AdvMenu }
            "5" { Show-NetAgentModuleMenu }
            "V" { return }
        }
    } while ($true)
}

function Show-SettingsMenu {
    do {
        Show-Header
        Show-PageTitle "ITTOOLBOX SETTINGS"
        if ($null -eq $script:AI_State) { try { AI-LoadState } catch { } }
        $lg = if ($script:AI_State -and $script:AI_State.Lang) { $script:AI_State.Lang } else { 'en-US' }
        $sm = if ($script:AI_State -and $script:AI_State.StartupMode) { $script:AI_State.StartupMode } else { 'Ask' }
        Write-Host "  [1] Language  ($lg)" -ForegroundColor Green
        $smName = @{ ask = 'Ask'; ui = 'UI Mode'; classic = 'Verbose Mode'; ai = 'AI Mode'; agent = 'Agent Mode' }[([string]$sm).ToLowerInvariant()]
        if (-not $smName) { $smName = $sm }
        Write-Host "  [2] Start mode  ($smName)" -ForegroundColor Green
        Write-Host "  [3] Update ITToolBox  (v$SCRIPT_VERSION)" -ForegroundColor Green
        Write-Host ""
        Write-Host "  Elsewhere: sync at startup and certificates -> Data and sync | HTTP auto-start -> Services | AI providers -> AI mode" -ForegroundColor DarkGray
        Show-PageFooter "[1-3] Choose`n[V] Back to main menu"
        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-LanguageMenu }
            "3" { Show-UpdateSelfMenu }
            "2" {
                $pk = AI-PickFromList 'On program start:' @('Always ask (UI / Verbose / AI / Agent)', 'UI Mode (web interface)', 'Verbose Mode (console menus)', 'AI Mode', 'Agent Mode (receive orders)')
                if ($pk) { $script:AI_State.StartupMode = @{ 'Always ask (UI / Verbose / AI / Agent)' = 'Ask'; 'UI Mode (web interface)' = 'UI'; 'Verbose Mode (console menus)' = 'Classic'; 'AI Mode' = 'AI'; 'Agent Mode (receive orders)' = 'Agent' }[$pk]; AI-SaveState }
            }
            "V" { return }
        }
    } while ($true)
}

function Show-MainMenu {
    do {
        Show-Header
        Show-PageTitle "MAIN MENU"

        $numApps  = $script:AppsConfig.Count
        $numCats  = @(Get-Categories).Count
        $numPacks = $script:AppLists.Count
        $catWord  = if ($numCats -eq 1) { "category" } else { "categories" }
        Write-Host " DB: $numApps app(s) across $numCats $catWord  |  $numPacks pack(s)  |  $($script:Scripts.Count) script(s)" -ForegroundColor DarkGray
        $hs = Get-HttpSrvState
        if ($hs) { Write-Host " Background: HTTP server on port $($hs.Port)" -ForegroundColor DarkGreen }
        Write-Host ""

        Write-Host " SOFTWARE" -ForegroundColor DarkGray
        Write-Host "   [1] Install applications  (catalog | category | pack | script)" -ForegroundColor Green
        Write-Host "   [2] Uninstall applications" -ForegroundColor Red
        Write-Host "   [3] Update apps on this PC  (winget upgrade)" -ForegroundColor Magenta
        Write-Host "   [4] Catalog  (apps | categories | packs)" -ForegroundColor Cyan
        Write-Host " TOOLS" -ForegroundColor DarkGray
        Write-Host "   [5] PowerShell scripts  (library | run from URL / file / paste)" -ForegroundColor Yellow
        Write-Host "   [6] Wake on LAN  ($(@($script:WolDevices).Count) device(s), $(@($script:WolPacks).Count) pack(s))" -ForegroundColor Yellow
        Write-Host "   [7] NetAgent  (AI network agent)" -ForegroundColor Yellow
        Write-Host "   [R] Remote Box  (find PCs running ITToolBox | install | power | Wake on LAN | agent mode)" -ForegroundColor Yellow
        Write-Host " SYSTEM" -ForegroundColor DarkGray
        Write-Host "   [8] Data and sync  (remote sync | export / import | sync at startup | reset)" -ForegroundColor Cyan
        Write-Host "   [9] Background services  (HTTP file server)" -ForegroundColor DarkCyan
        Write-Host "   [S] Settings  (language | start mode)" -ForegroundColor White
        Write-Host " INTERFACES" -ForegroundColor DarkGray
        Write-Host "   [A] AI mode  (natural language | Ollama / LM Studio / network)" -ForegroundColor Cyan
        Write-Host "   [W] Web interface  (browser: the whole program in one modern screen)" -ForegroundColor Green
        Show-PageFooter "[1-9 / R / S / A / W] Choose`n[Q] Quit"

        switch ((Read-Host).Trim().ToUpper()) {
            "1" { Show-InstallAppsMenu }
            "2" { Show-UninstallAppsMenu }
            "3" { Invoke-WingetUpgradeAll }
            "4" { Show-CatalogDataMenu }
            "5" { Show-ScriptsMenu }
            "6" { Show-WolMenu }
            "7" { Show-NetAgentMenu }
            "R" { Show-FleetMenu }
            "8" { Show-DataSyncMenu }
            "9" { Show-ServicesMenu }
            "S" { Show-SettingsMenu }
            "A" { Show-AIMenu }
            "W" { [void](Start-WebUI) }
            "Q" {
                Invoke-ServicesShutdown
                Write-Host ""
                Write-Host " Exiting ITToolBox. See you soon!" -ForegroundColor Cyan
                Write-Host ""
                exit
            }
        }
    } while ($true)
}

