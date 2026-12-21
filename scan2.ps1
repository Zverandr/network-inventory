$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$ProgressPreference = 'SilentlyContinue'
$subnet = '192.168.1.'

$keyPorts = 80,443,445,139,135,22,23,3389,9100,554,8000,37777,8080,62078,631,5985
$allPorts = 21,22,23,53,80,81,88,135,139,161,443,445,515,554,631,902,1883,1900,3389,5000,5001,5060,5555,5900,5985,7547,8000,8080,8081,8443,8554,8888,9000,9100,9101,37777,49152,62078

# ---------- 1. Ping sweep ----------
Write-Host '[*] Ping sweep...'
$tasks = @()
foreach ($i in 1..254) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $tasks += [pscustomobject]@{ ip = "$subnet$i"; task = $p.SendPingAsync("$subnet$i", 1000) }
}
[System.Threading.Tasks.Task]::WaitAll(($tasks | ForEach-Object { $_.task }), 4000) | Out-Null
$alive = @{}
foreach ($t in $tasks) { if ($t.task.IsCompleted -and $t.task.Result.Status -eq 'Success') { $alive[$t.ip] = $true } }
Write-Host ("[*] ICMP alive: {0}" -f $alive.Count)

# ---------- 2. Parallel TCP scan ----------
function Scan-TcpBatch {
    param([object[]]$Targets, [int]$TimeoutMs = 500)
    $items = @()
    foreach ($t in $Targets) {
        $c = New-Object System.Net.Sockets.TcpClient
        $items += [pscustomobject]@{ ip = $t.ip; port = $t.port; client = $c; task = $c.ConnectAsync($t.ip, $t.port) }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $pending = $false
        foreach ($it in $items) { if (-not $it.task.IsCompleted) { $pending = $true; break } }
        if (-not $pending) { break }
        Start-Sleep -Milliseconds 25
    }
    $ok = @()
    foreach ($it in $items) {
        if ($it.task.IsCompleted -and -not $it.task.IsFaulted -and $it.client.Connected) { $ok += $it.port }
        $it.client.Close()
    }
    return $ok
}

Write-Host '[*] TCP scan (key ports, all hosts)...'
$openPorts = @{}
$hosts = 1..254 | ForEach-Object { "$subnet$_" }
for ($b = 0; $b -lt $hosts.Count; $b += 40) {
    $batchHosts = $hosts[$b..([Math]::Min($b + 39, $hosts.Count - 1))]
    $targets = @()
    foreach ($h in $batchHosts) { foreach ($p in $keyPorts) { $targets += [pscustomobject]@{ ip = $h; port = $p } } }
    # group results per ip
    $res = @{}
    foreach ($h in $batchHosts) { $res[$h] = @() }
    foreach ($t in $targets) { }
    # scan per host in parallel chunks: run whole batch at once but map by index
    $items = @()
    foreach ($t in $targets) {
        $c = New-Object System.Net.Sockets.TcpClient
        $items += [pscustomobject]@{ ip = $t.ip; port = $t.port; client = $c; task = $c.ConnectAsync($t.ip, $t.port) }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 700) {
        $pending = $false
        foreach ($it in $items) { if (-not $it.task.IsCompleted) { $pending = $true; break } }
        if (-not $pending) { break }
        Start-Sleep -Milliseconds 25
    }
    foreach ($it in $items) {
        if ($it.task.IsCompleted -and -not $it.task.IsFaulted -and $it.client.Connected) { $res[$it.ip] += $it.port; $alive[$it.ip] = $true }
        $it.client.Close()
    }
    foreach ($h in $batchHosts) { if ($res[$h].Count -gt 0) { $openPorts[$h] = $res[$h] } }
    Write-Host "    ... $([Math]::Min($b+40,254))/254"
}

Write-Host '[*] TCP scan (full ports, alive hosts)...'
$aliveList = @($alive.Keys)
for ($b = 0; $b -lt $aliveList.Count; $b += 20) {
    $batchHosts = $aliveList[$b..([Math]::Min($b + 19, $aliveList.Count - 1))]
    $items = @()
    foreach ($h in $batchHosts) {
        foreach ($p in $allPorts) {
            if ($openPorts[$h] -contains $p) { continue }
            $c = New-Object System.Net.Sockets.TcpClient
            $items += [pscustomobject]@{ ip = $h; port = $p; client = $c; task = $c.ConnectAsync($h, $p) }
        }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 800) {
        $pending = $false
        foreach ($it in $items) { if (-not $it.task.IsCompleted) { $pending = $true; break } }
        if (-not $pending) { break }
        Start-Sleep -Milliseconds 25
    }
    foreach ($it in $items) {
        if ($it.task.IsCompleted -and -not $it.task.IsFaulted -and $it.client.Connected) {
            if ($openPorts[$it.ip] -notcontains $it.port) { $openPorts[$it.ip] = @($openPorts[$it.ip]) + $it.port }
        }
        $it.client.Close()
    }
}

# ---------- 3. ARP ----------
$arp = @{}
(arp -a) | ForEach-Object {
    if ($_ -match '^\s*(\d+\.\d+\.\d+\.\d+)\s+([0-9a-fA-F-]{17})\s+') { $arp[$matches[1]] = ($matches[2] -replace '-', ':').ToLower() }
}

# ---------- 4. Names ----------
Write-Host '[*] Names...'
$nameWorker = {
    param($ip)
    $name = ''
    try {
        $h = [System.Net.Dns]::GetHostEntry($ip)
        if ($h.HostName -and $h.HostName -ne $ip) { $name = $h.HostName }
    } catch {}
    if (-not $name) {
        try {
            $nb = (nbtstat -A $ip 2>$null | Out-String)
            $m = [regex]::Match($nb, '<00>\s+UNIQUE\s+<\w+>\s+(\S+)')
            if ($m.Success) { $name = $m.Groups[1].Value }
        } catch {}
    }
    return [pscustomobject]@{ ip = $ip; name = $name }
}

$pool = [runspacefactory]::CreateRunspacePool(1, 24)
$pool.Open()
$jobs = @()
foreach ($ip in $alive.Keys) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($nameWorker.ToString())
    [void]$ps.AddArgument($ip)
    $jobs += [pscustomobject]@{ ip = $ip; ps = $ps; h = $ps.BeginInvoke() }
}
$names = @{}
foreach ($j in $jobs) {
    $r = $null
    if ($j.h.AsyncWaitHandle.WaitOne(25000)) {
        try { $r = $j.ps.EndInvoke($j.h) } catch {}
    } else {
        try { $j.ps.Stop() } catch {}
    }
    try { $j.ps.Dispose() } catch {}
    if ($r) {
        $o = $r | Select-Object -First 1
        if ($o) { $names[$o.ip] = $o.name }
    }
}
$pool.Close(); $pool.Dispose()

$info = @{}
foreach ($ip in $alive.Keys) {
    $info[$ip] = [pscustomobject]@{ ip = $ip; name = $names[$ip]; mac = $arp[$ip]; ports = (@($openPorts[$ip] | Sort-Object) -join ',') }
}

# ---------- 5. HTTP / RTSP banners ----------
$bannerWorker = {
    param($ip, $portsCsv)

    function Get-Banner {
        param([string]$IP, [int]$Port, [string]$Request)
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            if (-not $client.ConnectAsync($IP, $Port).Wait(1000)) { return $null }
            $st = $client.GetStream()
            $st.ReadTimeout = 1200
            $bytes = [Text.Encoding]::ASCII.GetBytes($Request)
            $st.Write($bytes, 0, $bytes.Length)
            $buf = New-Object byte[] 4096
            $n = $st.Read($buf, 0, $buf.Length)
            if ($n -gt 0) { return [Text.Encoding]::UTF8.GetString($buf, 0, $n) }
        } catch {} finally { $client.Close() }
        return $null
    }

    $p = @()
    if ($portsCsv) { $p = @($portsCsv -split ',') }
    $srv = ''; $title = ''; $rtsp = ''
    foreach ($webPort in @(80, 8080, 8000, 81, 443)) {
        if ($p -contains [string]$webPort) {
            $r = Get-Banner -IP $ip -Port $webPort -Request "GET / HTTP/1.0`r`nHost: $ip`r`nUser-Agent: Mozilla/5.0`r`nConnection: close`r`n`r`n"
            if ($r) {
                $sm = [regex]::Match($r, '(?im)^Server:\s*(.+)$'); if ($sm.Success) { $srv = $sm.Groups[1].Value.Trim() }
                $tm = [regex]::Match($r, '(?is)<title[^>]*>(.*?)</title>'); if ($tm.Success) { $title = ($tm.Groups[1].Value -replace '\s+', ' ').Trim() }
                if ($srv -or $title) { break }
            }
        }
    }
    if ($p -contains '554') {
        $r = Get-Banner -IP $ip -Port 554 -Request "OPTIONS rtsp://$ip/ RTSP/1.0`r`nCSeq: 1`r`nUser-Agent: LibVLC`r`n`r`n"
        if ($r) { $m = [regex]::Match($r, '(?im)^Server:\s*(.+)$'); if ($m.Success) { $rtsp = $m.Groups[1].Value.Trim() } }
    }
    return [pscustomobject]@{ ip = $ip; server = $srv; title = $title; rtsp = $rtsp }
}

Write-Host '[*] Banners...'
$pool = [runspacefactory]::CreateRunspacePool(1, 24)
$pool.Open()
$jobs = @()
foreach ($ip in $alive.Keys) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($bannerWorker.ToString())
    [void]$ps.AddArgument($ip)
    [void]$ps.AddArgument([string]$info[$ip].ports)
    $jobs += [pscustomobject]@{ ip = $ip; ps = $ps; h = $ps.BeginInvoke() }
}
foreach ($j in $jobs) {
    $r = $null
    if ($j.h.AsyncWaitHandle.WaitOne(30000)) {
        try { $r = $j.ps.EndInvoke($j.h) } catch {}
    } else {
        try { $j.ps.Stop() } catch {}
    }
    try { $j.ps.Dispose() } catch {}
    if ($r) {
        $o = $r | Select-Object -First 1
        if ($o) {
            $info[$o.ip] | Add-Member -NotePropertyName server -NotePropertyValue $o.server -Force
            $info[$o.ip] | Add-Member -NotePropertyName title -NotePropertyValue $o.title -Force
            $info[$o.ip] | Add-Member -NotePropertyName rtsp -NotePropertyValue $o.rtsp -Force
        }
    }
}
$pool.Close(); $pool.Dispose()

$out = $info.Values | Sort-Object { [int]($_.ip -split '\.')[3] }
$out | ConvertTo-Json -Depth 3 | Out-File -Encoding utf8 "$PSScriptRoot\hosts.json"
$out | Format-Table ip,name,mac,ports,server,rtsp,title -AutoSize | Out-String -Width 400 | Write-Host
Write-Host ("[*] Hosts: {0}" -f $out.Count)
