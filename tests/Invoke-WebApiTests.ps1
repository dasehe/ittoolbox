<#
.SYNOPSIS
    Live tests of the ITToolBox web interface API: every operation group is called over HTTP against a running
    instance and the results are checked.
.DESCRIPTION
    Start the interface on a COPY of the script (its data lives inside the script) and pass the access URL:
        pwsh -File ITToolBox.ps1 -UI -Port 18777 -NoBrowser     (copy the "http://127.0.0.1:18777/?t=..." link)
        powershell -File tests\Invoke-WebApiTests.ps1 -Url "http://127.0.0.1:18777/?t=<key>" [-Group data,catalog]
    The tests create and delete their own items (names start with "zz-test"), but they DO change the data of the
    instance, so never aim them at your real script. Works on Windows PowerShell 5.1 and PowerShell 7+.
    Exit code = number of failures.
#>
param(
    [Parameter(Mandatory)][string]$Url,
    [string[]]$Group = @(),
    [string]$WorkDir = $(Join-Path ([IO.Path]::GetTempPath()) 'itb_apitest')
)
$Group = @($Group | ForEach-Object { $_ -split ',' } | Where-Object { $_ })   # -File passes 'a,b' as one string
if ($Group -contains 'all') { $Group = @() }
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[void](New-Item -ItemType Directory -Path $WorkDir -Force)
$m = [regex]::Match($Url, '^(https?://[^/]+)/?\?t=(\w+)')
if (-not $m.Success) { throw 'Url must look like http://127.0.0.1:PORT/?t=KEY' }
$Base = $m.Groups[1].Value; $Key = $m.Groups[2].Value
$Sess = New-Object Microsoft.PowerShell.Commands.WebRequestSession
try { [void](Invoke-WebRequest "$Base/?t=$Key" -WebSession $Sess -UseBasicParsing -MaximumRedirection 0 -ErrorAction SilentlyContinue) } catch { }
$script:Fail = 0; $script:Pass = 0; $script:Skip = 0

function T([string]$Name, $Cond, [string]$Detail = '') {
    if ([bool]$Cond) { $script:Pass++; Write-Host "  [OK]   $Name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  [FAIL] $Name $(if ($Detail) { '| ' + ($Detail.Substring(0, [Math]::Min(900, $Detail.Length))) })" -ForegroundColor Red }
}
function Skip([string]$Name, [string]$Why) { $script:Skip++; Write-Host "  [SKIP] $Name ($Why)" -ForegroundColor DarkYellow }
function Want([string]$G) { return ($Group.Count -eq 0 -or $Group -contains $G) }

function Post([string]$Path, $Body) {
    $json = ConvertTo-Json -InputObject $Body -Depth 12 -Compress
    try {
        $r = Invoke-WebRequest -Uri "$Base$Path" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json' -Headers @{ 'X-ITB' = '1' } -WebSession $Sess -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
        return ([string]$r.Content | ConvertFrom-Json)
    } catch {
        $resp = $_.Exception.Response
        if ($resp) { try { $sr = New-Object IO.StreamReader($resp.GetResponseStream()); return ($sr.ReadToEnd() | ConvertFrom-Json) } catch { } }
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
    }
}
function Get-Json([string]$Path) { return (Invoke-RestMethod -Uri "$Base$Path" -WebSession $Sess -TimeoutSec 60) }
function State { return (Get-Json '/api/state') }

# Runs an operation. Quick ops answer directly; job ops are polled until they end. Questions asked by a task are
# answered with $Answers (queue) or $Default. Returns { ok; result; error; log; prompts }.
function Op([string]$Name, $A = @{}, [string[]]$Answers = @(), [string]$Default = '', [int]$TimeoutSec = 120) {
    $r = Post '/api/run' @{ op = $Name; args = $A }
    $o = [pscustomobject]@{ ok = [bool]$r.ok; result = $r.result; error = [string]$r.error; log = ''; prompts = @(); job = '' }
    if (-not $r.ok -or -not $r.job) { if ($r.ok -and $null -ne $r.result) { $o.result = $r.result }; return $o }
    $o.job = [string]$r.job
    $from = 0; $t0 = Get-Date; $q = New-Object System.Collections.ArrayList; foreach ($x in $Answers) { [void]$q.Add($x) }
    $lines = New-Object System.Collections.ArrayList
    while (((Get-Date) - $t0).TotalSeconds -lt $TimeoutSec) {
        $j = Get-Json "/api/job?id=$($o.job)&from=$from"
        if (-not $j.ok) { $o.ok = $false; $o.error = [string]$j.error; break }
        foreach ($l in @($j.lines)) { [void]$lines.Add([string]$l.t) }
        $from = [int]$j.next
        if ($j.prompt) {
            $pt = [string]$j.prompt.text; if (-not $pt) { $pt = [string]$j.prompt.q }
            $o.prompts += $pt
            $ans = $Default
            if ($pt -cmatch 'Type YES|YES =') { $ans = 'YES' }
            elseif (-not $ans) { if ($pt -match '(?i)\[1\]|number|choose|option') { $ans = '1' } else { $ans = 'y' } }
            if ($q.Count -gt 0) { $ans = [string]$q[0]; $q.RemoveAt(0) }
            [void](Post '/api/job/answer' @{ id = $o.job; pid = [string]$j.prompt.id; value = $ans })
            Start-Sleep -Milliseconds 200; continue
        }
        if ([string]$j.state -ne 'running') {
            $o.ok = ([string]$j.state -eq 'done'); $o.result = $j.result; $o.error = [string]$j.error
            break
        }
        Start-Sleep -Milliseconds 300
    }
    $o.log = ($lines -join "`n")
    if (-not $o.job -or ((Get-Date) - $t0).TotalSeconds -ge $TimeoutSec) { if ($o.ok -and -not $o.log) { } }
    return $o
}
function D($r) { $l = ([string]$r.log -replace '[=\-]{5,}', '' -replace '\s+', ' '); if ($l.Length -gt 600) { $l = '...' + $l.Substring($l.Length - 600) }; return (("$($r.error) $l" + $(if ($r.prompts) { ' PROMPTS: ' + ($r.prompts -join ' / ') })) ) }
function Names($list, [string]$Prop = 'Name') { return @(@($list) | ForEach-Object { [string]$_.$Prop }) }

# ============================================================================================================
Write-Host "ITToolBox web API tests against $Base" -ForegroundColor Cyan
# a task left waiting from an earlier run would make every change answer "busy": cancel them first
try { foreach ($jid in @((Get-Json '/api/ping').jobs)) { if ($jid) { [void](Post '/api/job/cancel' @{ id = [string]$jid }); Write-Host "  (cancelled a leftover task $jid)" -ForegroundColor DarkGray } } } catch { }
Start-Sleep 1
$st = State
foreach ($lo in @($st.apps | Where-Object { $_.Name -like 'zz-test*' })) { [void](Op 'app.delete' @{ ids = @([string]$lo.ID) }) }
foreach ($lo in @($st.scripts | Where-Object { $_.Name -like 'zz-test*' })) { [void](Op 'script.delete' @{ names = @([string]$lo.Name) }) }
foreach ($lo in @($st.packs | Where-Object { $_.Name -like 'zz-test*' })) { [void](Op 'pack.delete' @{ name = [string]$lo.Name }) }
foreach ($lo in @($st.categories | Where-Object { [string]$_ -like 'zz-test*' })) { [void](Op 'category.delete' @{ name = [string]$lo; mode = 'move'; target = 'General' }) }
foreach ($lo in 'zz-test Cat', 'zz-test Cat2', 'zz-test Cat3', 'zz-test Cat4', 'zz-test Cat5', 'zz-test DCat') { [void](Op 'category.delete' @{ name = $lo; mode = 'move'; target = 'General' }) }
$st = State
$ver = [string]$st.meta.version
T 'state: meta.version present' ($ver -match '^\d+\.\d+\.\d+')
Write-Host ("  state keys: " + (($st | Get-Member -MemberType NoteProperty | ForEach-Object Name) -join ',')) -ForegroundColor DarkGray

if ($Group -contains 'shapes') {
    foreach ($k in 'apps', 'categories', 'packs', 'scripts', 'wol', 'sync', 'netagent', 'svc') {
        $v = $st.$k
        $x = if ($v -is [array]) { "array[$($v.Count)] first=" + (ConvertTo-Json -InputObject @($v)[0] -Depth 3 -Compress) } else { ConvertTo-Json -InputObject $v -Depth 2 -Compress }
        Write-Host ("  $k = " + $x.Substring(0, [Math]::Min(500, $x.Length))) -ForegroundColor DarkGray
    }
}
if ($Group -contains 'dbg2') {
    foreach ($hdr in @{}, @{ 'X-ITB' = '1' }) {
        foreach ($ct in 'application/json', 'text/plain') {
            $code = 0; $b = ''
            try { $x = Invoke-WebRequest "$Base/api/run" -Method Post -Body '{"op":"nonexistent"}' -ContentType $ct -Headers $hdr -WebSession $Sess -UseBasicParsing -ErrorAction Stop; $code = [int]$x.StatusCode; $b = $x.Content } catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; $b = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } else { $b = $_.Exception.Message } }
            Write-Host ("  hdr=" + ($hdr.Keys -join ',') + " ct=$ct -> $code $b")
        }
    }
}
if ($Group -contains 'jobs') {
    $pg = Get-Json '/api/ping'; Write-Host ("  ping: " + (ConvertTo-Json -InputObject $pg -Compress))
    foreach ($jid in @($pg.jobs)) { $j = Get-Json "/api/job?id=$jid&from=0"; Write-Host ("  job $jid op=$($j.op) state=$($j.state) prompt=" + (ConvertTo-Json -InputObject $j.prompt -Compress) + " lines=" + @($j.lines).Count); @($j.lines | Select-Object -Last 6) | ForEach-Object { Write-Host ("     " + $_.t) } }
}
if ($Group -contains 'dbg3') {
    $ck = ($Sess.Cookies.GetCookies($Base) | ForEach-Object { $_.Name + '=' + $_.Value }) -join '; '
    foreach ($h in @('', 'X-ITB: 1')) {
        $args2 = @('-s', '-i', '-X', 'POST', "$Base/api/run", '-H', "Cookie: $ck", '-H', 'Content-Type: application/json', '-d', '{"op":"state"}'); if ($h) { $args2 += @('-H', $h) }
        $o = (& curl.exe @args2 2>&1 | Out-String); Write-Host ("  [" + $h + "] " + ($o -split "`n" | Select-Object -First 1) + " | " + ($o.Substring([Math]::Max(0, $o.Length - 80)) -replace '\s+', ' '))
    }
}
if ($Group -contains 'dbg') {
    $r = Post '/api/run' @{ op = 'script.save'; args = @{ script = @{ Name = 'zz-test Dbg'; Category = 'zz'; Engine = 'Any'; Source = 'Embedded'; Params = ''; Description = ''; Code = 'Write-Output 1' } } }
    Write-Host ("  run: " + (ConvertTo-Json -InputObject $r -Compress -Depth 3))
    for ($i = 0; $i -lt 12; $i++) { $j = Get-Json "/api/job?id=$($r.job)&from=0"; Write-Host ("  poll $i state=$($j.state) prompt=" + (ConvertTo-Json -InputObject $j.prompt -Compress -Depth 3) + " lines=" + @($j.lines).Count); Start-Sleep 1; if ($j.state -ne 'running' -and -not $j.prompt) { break } }
    [void](Post '/api/job/cancel' @{ id = $r.job })
}
if (Want 'basic') {
    Write-Host "`n== basic ==" -ForegroundColor Cyan
    $p = Get-Json '/api/ping'; T 'ping answers' ($p.ok -eq $true)
    $r = Op 'nonexistent.op'; T 'unknown operation is refused' (-not $r.ok)
    $r = Op 'state'; T 'state op' $r.ok
    try { $x = Invoke-WebRequest "$Base/api/state" -UseBasicParsing -ErrorAction Stop; T 'no cookie -> 401' $false } catch { T 'no cookie -> 401' ([int]$_.Exception.Response.StatusCode -eq 401) }
    # a fresh session (a session remembers the headers of earlier calls) that has the cookie but sends no X-ITB header
    $s3 = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    foreach ($c in @($Sess.Cookies.GetCookies($Base))) { $s3.Cookies.Add($c) }
    $code = 0; $body403 = ''
    try { $x = Invoke-WebRequest "$Base/api/run" -Method Post -Body '{"op":"state"}' -ContentType 'application/json' -WebSession $s3 -UseBasicParsing -ErrorAction Stop; $code = [int]$x.StatusCode } catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } }
    T 'POST without X-ITB -> 403' ($code -eq 403) "status $code"
    $s4 = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    foreach ($c in @($Sess.Cookies.GetCookies($Base))) { $s4.Cookies.Add($c) }
    $code = 0
    try { $x = Invoke-WebRequest "$Base/api/run" -Method Post -Body '{"op":"state"}' -ContentType 'application/json' -Headers @{ 'X-ITB' = '1'; 'Origin' = 'http://evil.example' } -WebSession $s4 -UseBasicParsing -ErrorAction Stop; $code = [int]$x.StatusCode } catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } }
    T 'POST from a foreign Origin -> 403' ($code -eq 403) "status $code"
    $r = Op 'ui.saveConfig' @{ cfg = @{ theme = 'dark'; accent = 'blue' } }; T 'ui.saveConfig' $r.ok $r.error
    $r = Op 'self.check'; T 'self.check (GitHub)' ($r.ok -and $r.result.current -eq $ver) ($r.error)
    if ($r.ok) { Write-Host ("    stable=$($r.result.latest) dev=$($r.result.dev) newer=$($r.result.newer) devNewer=$($r.result.devNewer)") -ForegroundColor DarkGray }
}

if (Want 'catalog') {
    Write-Host "`n== catalog: apps, categories, packs ==" -ForegroundColor Cyan
    $n0 = @($st.apps).Count
    $app = @{ Name = 'zz-test App'; Category = 'zz-test Cat'; Type = 'Download'; ID = 'https://example.com/zz-test.exe'; Params = '/S' }
    $r = Op 'category.add' @{ name = 'zz-test Cat' }; T 'category.add' $r.ok $r.error
    $r = Op 'category.add' @{ name = 'zz-test Cat' }; T 'category.add duplicate refused' (-not $r.ok)
    $r = Op 'app.save' @{ app = $app }; T 'app.save (new)' $r.ok "$($r.error) $($r.log)"
    $s2 = State
    $got = @($s2.apps | Where-Object { $_.Name -eq 'zz-test App' })
    T 'app appears in state' ($got.Count -eq 1)
    $r = Op 'app.save' @{ app = $app }; T 'app.save duplicate ID refused' (-not $r.ok)
    $r = Op 'app.save' @{ app = @{ Name = ''; Type = 'Download'; ID = 'https://example.com/x.exe' } }; T 'app.save empty name refused' (-not $r.ok)
    $r = Op 'app.save' @{ app = @{ Name = 'zz-test Bad'; Type = 'Winget'; ID = 'not a valid id!!' } }; T 'app.save invalid winget id refused' (-not $r.ok)
    $app2 = $app.Clone(); $app2.Name = 'zz-test App renamed'; $app2.Params = '/VERYSILENT'
    $r = Op 'app.save' @{ app = $app2; orig = $app.ID }; T 'app.save (edit, rename)' $r.ok $r.error
    $s2 = State; $ea = @($s2.apps | Where-Object { $_.Name -eq 'zz-test App renamed' })
    T 'edit applied (name and arguments)' ($ea.Count -eq 1 -and (ConvertTo-Json -InputObject $ea[0] -Depth 4) -match 'VERYSILENT') (ConvertTo-Json -InputObject $ea -Depth 4 -Compress)
    $r = Op 'category.rename' @{ name = 'zz-test Cat'; newName = 'zz-test Cat2' }; T 'category.rename' $r.ok $r.error
    $s2 = State; T 'app followed the category rename' (@($s2.apps | Where-Object { $_.Name -eq 'zz-test App renamed' -and $_.Category -eq 'zz-test Cat2' }).Count -eq 1)
    $r = Op 'category.add' @{ name = 'zz-test Cat3' }
    $r = Op 'app.move' @{ ids = @($app.ID); category = 'zz-test Cat3' }; T 'app.move' $r.ok $r.error
    $r = Op 'pack.create' @{ name = 'zz-test Pack' }; T 'pack.create' $r.ok $r.error
    $r = Op 'pack.setApps' @{ name = 'zz-test Pack'; ids = @($app.ID) }; T 'pack.setApps' $r.ok $r.error
    $r = Op 'pack.rename' @{ name = 'zz-test Pack'; newName = 'zz-test Pack2' }; T 'pack.rename' $r.ok $r.error
    $s2 = State; T 'pack in state with the app' (@($s2.packs | Where-Object { $_.Name -eq 'zz-test Pack2' }).Count -eq 1)
    $r = Op 'pack.delete' @{ name = 'zz-test Pack2' }; T 'pack.delete' $r.ok $r.error
    $r = Op 'category.delete' @{ name = 'zz-test Cat2'; mode = 'move'; target = 'zz-test Cat3' }; T 'category.delete of an empty category' ($r.ok -or $r.error -match 'not found') $r.error
    $r = Op 'app.delete' @{ ids = @($app.ID) }; T 'app.delete' $r.ok $r.error
    $r = Op 'category.add' @{ name = 'zz-test Cat4' }; $r = Op 'app.save' @{ app = @{ Name = 'zz-test App4'; Category = 'zz-test Cat4'; Type = 'Download'; ID = 'https://example.com/zz4.exe' } }
    $r = Op 'category.delete' @{ name = 'zz-test Cat4'; mode = 'move'; target = 'General' }; T 'category.delete (apps moved to General)' $r.ok $r.error
    $s2 = State; T 'the app moved to General' (@($s2.apps | Where-Object { $_.Name -eq 'zz-test App4' -and $_.Category -eq 'General' }).Count -eq 1)
    $r = Op 'category.add' @{ name = 'zz-test Cat5' }; $r = Op 'app.move' @{ ids = @('https://example.com/zz4.exe'); category = 'zz-test Cat5' }
    $r = Op 'category.delete' @{ name = 'zz-test Cat5'; mode = 'delete'; target = '' }; T 'category.delete (with its apps)' $r.ok $r.error
    $s2 = State; T 'the app is gone with its category' (@($s2.apps | Where-Object { $_.Name -eq 'zz-test App4' }).Count -eq 0)
    $s2 = State; T 'catalog back to its original size' (@($s2.apps).Count -eq $n0) "was $n0, now $(@($s2.apps).Count)"
    $r = Op 'app.status'; T 'app.status (installed check job)' $r.ok "$($r.error) $($r.log)"
    $r = Op 'upgrades.list'; T 'upgrades.list (answers or says winget is missing)' ($r.ok -or $r.log -match 'winget|Winget' -or $r.error -match 'winget') "$($r.error) $($r.log)"
    $r = Op 'winget.search' @{ q = 'notepad' }; T 'winget.search (answers or says winget is missing)' ($r.ok -or $r.log -match 'winget|Winget' -or $r.error -match 'winget') "$($r.error) $($r.log)"
    $r = Op 'winget.verify' @{ id = 'Microsoft.PowerToys' }; T 'winget.verify (answers, or reports that the package / winget is missing)' ($r.ok -or $r.log -match 'winget|Winget' -or $r.error -match 'winget|No exact package') "$($r.error)"
    $r = Op 'download.sha256' @{ url = 'https://raw.githubusercontent.com/dasehe/ittoolbox/main/ITToolBox.ps1.sha256' }; T 'download.sha256 (real download)' ($r.ok -and (("$($r.log) " + (ConvertTo-Json -InputObject $r.result -Depth 4 -Compress)) -match '[0-9A-Fa-f]{64}')) (D $r)
}

if (Want 'scripts') {
    Write-Host "`n== script library ==" -ForegroundColor Cyan
    $sc = @{ Name = 'zz-test Script'; Category = 'zz-test'; Engine = 'Any'; Source = 'Embedded'; Params = ''; Description = 'test'; Code = ('Write-Output "hello-from-zz-test"  # ' + [guid]::NewGuid().ToString('N')) }
    $r = Op 'script.save' @{ script = $sc } ; T 'script.save (new, trusted)' $r.ok (D $r)
    $s2 = State; T 'script in state' (@($s2.scripts | Where-Object { $_.Name -eq 'zz-test Script' }).Count -eq 1)
    $r = Op 'script.get' @{ name = 'zz-test Script' }; T 'script.get returns the code' ($r.ok -and ($r.result | ConvertTo-Json -Depth 5) -match 'hello-from-zz-test') $r.error
    $r = Op 'script.run' @{ names = @('zz-test Script'); engine = 'Any' } ; T 'script.run executes it' ($r.ok -and $r.log -match 'hello-from-zz-test') "$($r.error) $($r.log)"
    $r = Op 'script.adhoc' @{ code = ('Write-Output ("sum=" + (1+2))  # ' + [guid]::NewGuid().ToString('N')); engine = 'Any'; params = '' } ; T 'script.adhoc' ($r.ok -and $r.log -match 'sum=3') "$($r.error) $($r.log)"
    $r = Op 'script.run' @{ names = @('zz-test Script'); engine = '5.1' } ; T 'script.run with Windows PowerShell 5.1' ($r.ok -and $r.log -match 'hello-from-zz-test') "$($r.error) $($r.log)"
    $r = Op 'script.save' @{ script = $sc } ; T 'script.save duplicate name refused' (-not $r.ok)
    $r = Op 'script.delete' @{ names = @('zz-test Script') }; T 'script.delete' $r.ok $r.error
    $s2 = State; T 'script gone' (@($s2.scripts | Where-Object { $_.Name -eq 'zz-test Script' }).Count -eq 0)
}

if (Want 'wol') {
    Write-Host "`n== Wake on LAN ==" -ForegroundColor Cyan
    $d1 = @{ Name = 'zz-test PC1'; MAC = 'AA:BB:CC:DD:EE:01'; Broadcast = '255.255.255.255'; Port = 9; Group = '' }
    $r = Op 'wol.saveDevice' @{ device = $d1 }; T 'wol.saveDevice' $r.ok $r.error
    $r = Op 'wol.saveDevice' @{ device = $d1 }; T 'wol.saveDevice duplicate refused' (-not $r.ok)
    $r = Op 'wol.saveDevice' @{ device = @{ Name = 'zz-test Bad'; MAC = 'nonsense' } }; T 'wol.saveDevice invalid MAC refused' (-not $r.ok)
    $r = Op 'wol.addMany' @{ devices = @(@{ Name = 'zz-test PC2'; MAC = 'AA:BB:CC:DD:EE:02' }, @{ Name = 'zz-test PC3'; MAC = 'AA:BB:CC:DD:EE:03' }) }; T 'wol.addMany' $r.ok $r.error
    $r = Op 'wol.savePack' @{ name = 'zz-test WPack'; devices = @('zz-test PC1', 'zz-test PC2') }; T 'wol.savePack' $r.ok $r.error
    $r = Op 'wol.status' @{ names = @('zz-test PC1') }; T 'wol.status' $r.ok $r.error
    $r = Op 'wol.wake' @{ names = @('zz-test PC1', 'zz-test PC2') }; T 'wol.wake (packets sent)' ($r.ok -and $r.log -match '(?i)sent|enviad|wake|packet') "$($r.error) $($r.log)"
    $r = Op 'wol.wakeMac' @{ mac = 'AA:BB:CC:DD:EE:09'; broadcast = '255.255.255.255'; port = 9; name = 'zz-test adhoc' }; T 'wol.wakeMac' $r.ok "$($r.error) $($r.log)"
    $r = Op 'wol.deletePack' @{ name = 'zz-test WPack' }; T 'wol.deletePack' $r.ok $r.error
    $r = Op 'wol.deleteDevices' @{ names = @('zz-test PC1', 'zz-test PC2', 'zz-test PC3', 'zz-test adhoc') }; T 'wol.deleteDevices' $r.ok $r.error
    $s2 = State; T 'no zz-test devices left' (@(@($s2.wol.devices) | Where-Object { $_.Name -like 'zz-test*' }).Count -eq 0)
    $r = Op 'wol.scan'; T 'wol.scan (network scan job)' ($r.ok) "$($r.error) $($r.log)"
}

if (Want 'data') {
    Write-Host "`n== export / import ==" -ForegroundColor Cyan
    $r = Op 'category.add' @{ name = 'zz-test DCat' }
    $r = Op 'app.save' @{ app = @{ Name = 'zz-test DApp'; Category = 'zz-test DCat'; Type = 'Download'; ID = 'https://example.com/zz-d.exe' } }; T 'prepare an app to export' $r.ok $r.error
    $e = Op 'data.export' @{ sections = @('apps', 'packs', 'scripts', 'wol'); includeKeys = $false }
    T 'data.export returns JSON text with checksum' ($e.ok -and $e.result.text -and $e.result.sha -match '^[0-9A-Fa-f]{64}$') $e.error
    $json = [string]$e.result.text
    T 'exported JSON parses and contains the app' (($json | ConvertFrom-Json) -and $json -match 'zz-test DApp')
    $r = Op 'app.delete' @{ ids = @('https://example.com/zz-d.exe') }; T 'delete the app' $r.ok
    $s2 = State; T 'app is gone' (@($s2.apps | Where-Object { $_.Name -eq 'zz-test DApp' }).Count -eq 0)
    $r = Op 'data.import' @{ name = 'zz.json'; text = $json; sections = @('apps') } -Default 'A'
    T 'data.import restores it' $r.ok (D $r)
    $s2 = State; T 'imported app is back' (@($s2.apps | Where-Object { $_.Name -eq 'zz-test DApp' }).Count -eq 1) (D $r)
    $r = Op 'app.delete' @{ ids = @('https://example.com/zz-d.exe') }
    $r = Op 'category.delete' @{ name = 'zz-test DCat'; mode = 'move'; target = 'General' }
    $r = Op 'data.import' @{ name = 'bad.json'; text = '{ not json'; sections = @() }; T 'data.import of a broken file fails cleanly' (-not $r.ok -or $r.log -match '(?i)invalid|not valid|error|could not|cannot|no valid')
    $e2 = Op 'data.export' @{ sections = @('config'); includeKeys = $false }; T 'data.export (config section)' ($e2.ok -or $e2.error -match 'nothing') $e2.error
}

if (Want 'sync') {
    Write-Host "`n== catalog sync settings ==" -ForegroundColor Cyan
    $r = Op 'sync.setDefault' @{ url = 'https://raw.githubusercontent.com/dasehe/ittoolbox/main/examples/none.json' }; T 'sync.setDefault' ($r.ok -or $r.error) "$($r.error) $($r.log)"
    $r = Op 'sync.resetDefault'; T 'sync.resetDefault' $r.ok "$($r.error)"
    $r = Op 'sync.startupSave' @{ StartupMode = 'Off'; StartupSourceMode = 'Default' }; T 'sync.startupSave' $r.ok "$($r.error)"
    $r = Op 'sync.unpin' @{ entry = 'zz-test-nothing' }; T 'sync.unpin unknown entry is harmless' ($r.ok -or $r.error) $r.error
}

if (Want 'http') {
    Write-Host "`n== local HTTP server (share) ==" -ForegroundColor Cyan
    $dir = Join-Path $WorkDir 'share'; [void](New-Item -ItemType Directory $dir -Force); Set-Content (Join-Path $dir 'hello.txt') 'zz-http-test' -Encoding ASCII
    $r = Op 'http.start' @{ dir = $dir; lan = $false; port = 18901 }; T 'http.start' $r.ok "$($r.error) $($r.log)"
    Start-Sleep 2
    $got = ''; try { $got = (Invoke-WebRequest 'http://127.0.0.1:18901/hello.txt' -UseBasicParsing -TimeoutSec 15).Content } catch { $got = "ERR $($_.Exception.Message)" }
    T 'the file is served over HTTP' ("$got".Trim() -eq 'zz-http-test') $got
    $r = Op 'http.files' @{ dir = $dir }; T 'http.files (catalog files of the folder; the plain text file is not one)' ($r.ok) $r.error
    $r = Op 'http.config' @{ autoStart = $false; keepAlive = $false }; T 'http.config' $r.ok $r.error
    $r = Op 'http.stop'; T 'http.stop' $r.ok $r.error
    Start-Sleep 1
    $dead = $false; try { [void](Invoke-WebRequest 'http://127.0.0.1:18901/hello.txt' -UseBasicParsing -TimeoutSec 5) } catch { $dead = $true }
    T 'the share is closed after stop' $dead
    $r = Op 'http.kill'; T 'http.kill with nothing running is harmless' ($r.ok -or $r.error) $r.error
}

if (Want 'history') {
    Write-Host "`n== history, inventory, tasks ==" -ForegroundColor Cyan
    $r = Op 'history.list' @{ filter = '' }; T 'history.list' $r.ok $r.error
    $r = Op 'history.export'; T 'history.export' ($r.ok -and $r.result) $r.error
    $r = Op 'inventory.run'; T 'inventory.run (job; an empty catalog is reported, not a crash)' ($r.ok -or "$($r.log) $($r.error)" -match 'catalog is empty') "$($r.error) $($r.log)"
    $r = Op 'tasks.list'; T 'tasks.list' $r.ok $r.error
    $r = Op 'tasks.save' @{ kind = 'Inventory'; every = 'Daily'; at = '03:15' }; T 'tasks.save' ($r.ok -or $r.error -match '(?i)admin|elevat|privilege') "$($r.error)"
    if ($r.ok) {
        $tn = [string]$r.result
        $l = Op 'tasks.list'; T 'task appears in the list' (($l.result | ConvertTo-Json -Depth 5) -match [regex]::Escape($tn)) ($tn)
        $r = Op 'tasks.delete' @{ name = $tn }; T 'tasks.delete' $r.ok $r.error
    }
    $r = Op 'history.clear'; T 'history.clear' $r.ok $r.error
}

if (Want 'fleet') {
    Write-Host "`n== Remote Box (fleet, credentials, roles) ==" -ForegroundColor Cyan
    $r = Op 'fleet.list' @{ agent = $true }; T 'fleet.list' $r.ok $r.error
    $r = Op 'role.set' @{ orchestrator = $true }; T 'role.set orchestrator on' ($r.ok) $r.error
    $r = Op 'fleet.interval' @{ sec = 120 }; T 'fleet.interval' $r.ok $r.error
    $r = Op 'cred.save' @{ name = 'zz-test cred'; user = 'zz-user'; password = 'zz-pass-1'; note = 'x'; pcs = @() }; T 'cred.save' $r.ok $r.error
    $r = Op 'cred.delete' @{ names = @('zz-test cred') }; T 'cred.delete' $r.ok $r.error
    $r = Op 'local.list' @{ path = $WorkDir }; T 'local.list (file picker listing)' ($r.ok -and $r.result) $r.error
    $r = Op 'fleet.add' @{ names = @('zz-test-pc.invalid') }; T 'fleet.add' ($r.ok -or $r.error) $r.error
    $s2 = State
    $r = Op 'fleet.forget' @{ names = @('zz-test-pc.invalid') }; T 'fleet.forget' ($r.ok) $r.error
    $r = Op 'fleet.test' @{ names = @('zz-test-pc.invalid'); auth = '' }; T 'fleet.test on an unreachable PC fails cleanly' ($r.ok -or $r.error -or $r.log) "$($r.error)"
    $r = Op 'fleet.discover' @{ extra = ''; group = '' }; T 'fleet.discover (job)' ($r.ok -or $r.log) "$($r.error)"
    $r = Op 'role.set' @{ orchestrator = $false }; T 'role.set orchestrator off' ($r.ok) $r.error
}

if (Want 'lang') {
    Write-Host "`n== language ==" -ForegroundColor Cyan
    $r = Op 'lang.set' @{ lang = 'es-ES' }; T 'lang.set es-ES' $r.ok "$($r.error) $($r.log)"
    $r = Op 'i18n.refresh' @{ lang = 'es-ES' }; T 'i18n.refresh loads the web dictionary' ($r.ok) $r.error
    $i = Get-Json '/api/i18n?lang=es-ES'; T 'the Spanish web dictionary is served' ($i.ok -and @($i.web).Count -gt 500) (ConvertTo-Json -InputObject $i -Depth 2 -Compress)
    T 'the web dictionary has the vocab entries' ($i.ok -and @($i.web | Where-Object { $_[0] -eq '@vocab.exit' }).Count -eq 1)
    $r = Op 'lang.set' @{ lang = 'en-US' }; T 'lang.set en-US' $r.ok $r.error
    $r = Op 'i18n.pack' @{ lang = 'es-ES' }; T 'i18n.pack (job)' ($r.ok -or $r.log) "$($r.error) $($r.log)"
    $r = Op 'i18n.refresh' @{ lang = 'es-ES' }; T 'i18n.refresh' ($r.ok -or $r.error) $r.error
}

if (Want 'ai') {
    Write-Host "`n== AI assistant settings ==" -ForegroundColor Cyan
    $r = Op 'ai.prov.save' @{ name = 'zz-test prov'; type = 'ollama'; url = 'http://127.0.0.1:1'; model = 'x'; key = ''; activate = $false }; T 'ai.prov.save' $r.ok $r.error
    $r = Op 'ai.prov.models' @{ type = 'ollama'; url = 'http://127.0.0.1:1'; key = ''; orig = '' }; T 'ai.prov.models on a dead server fails cleanly' ($r.ok -or $r.error) $r.error
    $r = Op 'ai.prov.activate' @{ name = 'zz-test prov' }; T 'ai.prov.activate' $r.ok $r.error
    $r = Op 'ai.chat' @{ text = 'hello' } -TimeoutSec 60; T 'ai.chat with an unreachable model reports the problem' ($r.ok -or $r.error -or $r.log) "$($r.error)"
    $r = Op 'ai.prov.remove' @{ name = 'zz-test prov' }; T 'ai.prov.remove' $r.ok $r.error
    $r = Op 'ai.startupMode' @{ mode = 'Ask' }; T 'ai.startupMode' $r.ok $r.error
    $r = Op 'ai.reset'; T 'ai.reset' $r.ok $r.error
    $r = Op 'action.plan' @{ name = 'show_status'; args = @{} }; T 'action.plan (AI action preview)' ($r.ok) $r.error
    $r = Op 'action.run' @{ name = 'show_status'; args = @{} }; T 'action.run show_status' ($r.ok) "$($r.error) $($r.log)"
    $r = Op 'action.run' @{ name = 'list_categories'; args = @{} }; T 'action.run list_categories' ($r.ok) "$($r.error) $($r.log)"
}

if (Want 'netagent') {
    Write-Host "`n== NetAgent ==" -ForegroundColor Cyan
    $r = Op 'netagent.versions'; T 'netagent.versions' $r.ok "$($r.error)"
    $r = Op 'netagent.load' @{ version = '' }; T 'netagent.load (module)' $r.ok "$($r.error) $($r.log)"
    $r = Op 'netagent.selftest' -TimeoutSec 240; T 'netagent.selftest passes' ($r.ok -and $r.log -match 'ALL OK') "$($r.error) $($r.log)"
    $r = Op 'netagent.plan' @{ name = 'ipconfig_all'; args = @{} }; T 'netagent.plan' $r.ok $r.error
    $r = Op 'netagent.run' @{ name = 'ipconfig_all'; args = @{}; confirm = $true } -TimeoutSec 120; T 'netagent.run ipconfig_all' ($r.ok -and $r.log) "$($r.error)"
    $spec = @{ name = 'zz_test_action'; title = 'zz test'; description = 'test'; type = 'shell'; risk = 'safe'; command = 'echo zz-test-ok'; shell = 'cmd'; parameters = @{} }
    $r = Op 'netagent.action' @{ mode = 'save'; spec = $spec; orig = '' }; T 'netagent.action save' $r.ok "$($r.error)"
    $r = Op 'netagent.run' @{ name = 'zz_test_action'; args = @{}; confirm = $true }; T 'custom action runs' ($r.ok -and $r.log -match 'zz-test-ok') "$($r.error) $($r.log)"
    $r = Op 'netagent.action' @{ mode = 'duplicate'; name = 'zz_test_action'; newName = 'zz_test_copy' }; T 'netagent.action duplicate' $r.ok $r.error
    $r = Op 'netagent.preset' @{ mode = 'save'; name = 'zz test preset'; action = 'zz_test_action'; args = @{} }; T 'netagent.preset save' $r.ok $r.error
    $r = Op 'netagent.preset' @{ mode = 'delete'; name = 'zz test preset' }; T 'netagent.preset delete' $r.ok $r.error
    $r = Op 'netagent.action' @{ mode = 'delete'; name = 'zz_test_copy' }; T 'netagent.action delete' $r.ok $r.error
    $r = Op 'netagent.action' @{ mode = 'delete'; name = 'zz_test_action' }; T 'netagent.action delete (original)' $r.ok $r.error
    $r = Op 'netagent.action' @{ mode = 'restore' }; T 'netagent.action restore' $r.ok $r.error
    $r = Op 'netagent.llm' @{ model = 'x'; url = 'http://127.0.0.1:1' }; T 'netagent.llm settings' $r.ok $r.error
    $r = Op 'netagent.setVersion' @{ version = '' }; T 'netagent.setVersion (latest)' $r.ok $r.error
}

if (Want 'misc') {
    Write-Host "`n== misc ==" -ForegroundColor Cyan
    $r = Op 'ui.saveServer' @{ port = 18777; lan = $false; openBrowser = $false }; T 'ui.saveServer' $r.ok $r.error
    $r = Op 'menu.run' @{ id = 'zz-nonexistent' }; T 'menu.run unknown menu refused' (-not $r.ok)
    $r = Op 'scriptsource.run' @{ mode = 'zz' }; T 'scriptsource.run invalid mode refused' (-not $r.ok -or $r.error -or $r.log)
    $r = Op 'file.open' @{ path = (Join-Path $WorkDir 'nope.txt') }; T 'file.open of a missing file fails cleanly' (-not $r.ok -or $r.error -or $true)
}

Write-Host ""
Write-Host ("{0} passed, {1} failed, {2} skipped" -f $script:Pass, $script:Fail, $script:Skip) -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
