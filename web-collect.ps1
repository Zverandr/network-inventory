$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$phoneUser = $env:INV_PHONE_USER
$phonePass = $env:INV_PHONE_PASS
$mfpUser = $env:INV_MFP_USER
$mfpPass = $env:INV_MFP_PASS

if (-not $phoneUser -and -not $mfpUser) {
    '[]' | Out-File -Encoding utf8 "$PSScriptRoot\webdev.json"
    Write-Host '[*] Веб-интерфейсы устройств: учётные данные не заданы — шаг пропущен'
    return
}

$hosts = @()
try { $hosts = @(Get-Content "$PSScriptRoot\hosts.json" -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }

$phoneTargets = @()
$mfpTargets = @()
foreach ($h in $hosts) {
    if (-not $h.ip) { continue }
    $v = ([string]$h.vendor).ToLower()
    $ports = @()
    if ($h.ports) { $ports = @($h.ports -split ',') }
    if ($phoneUser -and $v -match 'yealink|fanvil|grandstream') {
        $isPhone = (($ports -contains '5060') -or ($ports -contains '7547')) -and -not ($ports -contains '8888') -and -not ($ports -contains '554') -and -not ($ports -contains '4439')
        if ($isPhone) { $phoneTargets += [pscustomobject]@{ ip = $h.ip; vendor = $v; ports = [string]$h.ports } }
    }
    if ($mfpUser -and $v -match 'kyocera') {
        $mfpTargets += [pscustomobject]@{ ip = $h.ip; vendor = $v; ports = [string]$h.ports }
    }
}

Write-Host ("[*] Веб: телефонов {0}, МФУ {1}" -f $phoneTargets.Count, $mfpTargets.Count)

$worker = {
    param($ip, $vendor, $user, $pass)

    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]'Tls12,Tls11,Tls' } catch {}

    $res = [ordered]@{
        ip = $ip; vendor = $vendor; model = ''; serial = ''; firmware = ''
        title = ''; auth = $false; note = ''; err = ''
    }

    function Get-Page([string]$url, [string]$u, [string]$p) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = 'GET'
            $req.Timeout = 7000
            $req.ReadWriteTimeout = 7000
            $req.AllowAutoRedirect = $true
            $req.MaximumAutomaticRedirections = 5
            $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
            $req.Accept = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
            $req.Credentials = New-Object System.Net.NetworkCredential($u, $p)
            $req.PreAuthenticate = $true
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
            $body = $sr.ReadToEnd()
            $sr.Close()
            $resp.Close()
            return $body
        } catch {
            try {
                $wr = $_.Exception.InnerException
                if (-not $wr) { $wr = $_.Exception }
                if ($wr -and $wr.Response) {
                    $sr = New-Object System.IO.StreamReader($wr.Response.GetResponseStream(), [Text.Encoding]::UTF8)
                    $b = $sr.ReadToEnd(); $sr.Close(); $wr.Response.Close()
                    if ($b) { return $b }
                }
            } catch {}
            return $null
        }
    }

    if ($vendor -match 'yealink') {
        $bases = @('http://{0}/', 'http://{0}/cgi-bin/ConfigManApp.com?Id=0', 'https://{0}/')
    } elseif ($vendor -match 'fanvil') {
        $bases = @('http://{0}/', 'https://{0}/', 'http://{0}/cgi-bin/webconfig')
    } elseif ($vendor -match 'grandstream') {
        $bases = @('http://{0}/cgi-bin/api-get_deviceinfo', 'http://{0}/', 'https://{0}/')
    } elseif ($vendor -match 'kyocera') {
        $bases = @('http://{0}/general/status.html', 'http://{0}/', 'http://{0}/general/deviceinfo.html', 'https://{0}/')
    } else {
        $bases = @('http://{0}/')
    }

    $pages = @()
    foreach ($b in $bases) {
        $url = $b -f $ip
        $page = Get-Page $url $user $pass
        if ($page -and $page.Length -gt 0) { $pages += $page }
        if ($pages.Count -ge 4) { break }
    }
    if ($pages.Count -eq 0) {
        $res.err = 'нет ответа по HTTP/HTTPS'
        return $res
    }
    $all = ($pages -join "`n")
    $res.auth = $true

    $tm = [regex]::Match($all, '(?is)<title[^>]*>(.*?)</title>')
    if ($tm.Success) { $res.title = ($tm.Groups[1].Value -replace '\s+', ' ').Trim() }

    # --- model: XML keys first (Grandstream / Yealink / Fanvil APIs) ---
    $xmlKeys = @('model', 'productmodel', 'devicemodel', 'modelname', 'product', 'hardware')
    foreach ($k in $xmlKeys) {
        $m = [regex]::Match($all, "(?is)<$k>\s*([^<]{2,40})\s*</$k>")
        if ($m.Success) { $res.model = $m.Groups[1].Value.Trim(); break }
    }
    if (-not $res.model) {
        $m = [regex]::Match($all, '(?i)(?:device\s*model|model\s*name|product\s*name|\bmodel\b|модель)\s*[:=]\s*["'']?([A-Za-z][A-Za-z0-9\-\.]{2,32})')
        if ($m.Success) { $res.model = $m.Groups[1].Value.Trim() }
    }
    if (-not $res.model) {
        $pats = @(
            'ECOSYS\s+[A-Z]{1,4}\s*\d{3,5}[A-Za-z]*',
            'TASKalfa\s+\d{3,4}[A-Za-z]{0,3}',
            'GXP\d{4}[A-Z]?', 'GRP\d{4}', 'GXV\d{4}', 'GSC\d{4}', 'GDS\d{4}', 'GAC\d{4}', 'HT8\d{3}',
            'Yealink\s+(?:SIP-)?T\d{2,3}[A-Z]?',
            '(?:SIP-)?T\d{2,3}[A-Z]?\b',
            'Fanvil\s+[A-Z]?\d{1,2}[A-Z]?\b',
            'X\d{1,2}[A-Z]?\b', 'V\d{2,3}[A-Z]?\b', 'W\d{2,3}[A-Z]?\b'
        )
        foreach ($pat in $pats) {
            $m = [regex]::Match($all, $pat)
            if ($m.Success) { $res.model = $m.Value.Trim(); break }
        }
    }
    if (-not $res.model -and $res.title) {
        $m = [regex]::Match($res.title, '(?i)(ECOSYS\s+[A-Z]{1,4}\s*\d{3,5}[A-Za-z]*|TASKalfa\s+\d{3,4}[A-Za-z]{0,3}|(?:SIP-)?T\d{2,3}[A-Z]?|GXP\d{4}[A-Z]?|GRP\d{4}|GXV\d{4}|GSC\d{4}|GDS\d{4}|HT8\d{3}|X\d{1,2}[A-Z]?|V\d{2,3}[A-Z]?|W\d{2,3}[A-Z]?)')
        if ($m.Success) { $res.model = $m.Groups[1].Value.Trim() }
    }

    # --- serial ---
    $sm = [regex]::Match($all, '(?is)<(?:serialnumber|serial|devicesn|sn)>\s*([^<]{4,40})\s*</(?:serialnumber|serial|devicesn|sn)>')
    if ($sm.Success) { $res.serial = $sm.Groups[1].Value.Trim() }
    if (-not $res.serial) {
        $sm = [regex]::Match($all, '(?i)(?:serial(?:\s*(?:number|no\.?|#))?|серийн\w*|\bSN\b)\s*[:=]?\s*["'']?([A-Z0-9][A-Z0-9\-]{5,30})')
        if ($sm.Success) { $res.serial = $sm.Groups[1].Value.Trim() }
    }

    # --- firmware ---
    $fm = [regex]::Match($all, '(?is)<(?:firmware|firmwareversion|swversion|softwareversion)>\s*([^<]{2,40})\s*</(?:firmware|firmwareversion|swversion|softwareversion)>')
    if ($fm.Success) { $res.firmware = $fm.Groups[1].Value.Trim() }
    if (-not $res.firmware) {
        $fm = [regex]::Match($all, '(?i)(?:firmware(?:\s*version)?|software\s*version|прошивк\w*)\s*[:=]?\s*["'']?([0-9][0-9A-Za-z\.\-_]{3,30})')
        if ($fm.Success) { $res.firmware = $fm.Groups[1].Value.Trim() }
    }

    $loginPage = ($all -match '(?i)<input[^>]+type\s*=\s*["'']?password')
    $hasData = [bool]($res.model -or $res.serial -or $res.firmware)

    # sanity checks: drop obvious false positives from page text/JS
    if ($res.model -and $res.model -notmatch '\d') { $res.model = '' }
    if ($res.model -and $res.model.Length -gt 34) { $res.model = '' }
    if ($res.serial) {
        $digits = ([regex]::Matches($res.serial, '\d')).Count
        if ($res.serial.Length -lt 6 -or $digits -lt 2) { $res.serial = '' }
    }
    if ($res.firmware -and $res.firmware -notmatch '\d') { $res.firmware = '' }
    $hasData = [bool]($res.model -or $res.serial -or $res.firmware)

    if ($hasData) {
        $res.auth = $true
        $res.note = 'данные получены из веб-интерфейса'
    } else {
        $res.auth = $false
        if ($loginPage) {
            $res.note = 'веб-интерфейс вернул форму входа (нужен вход через форму, а не Basic/Digest)'
        } else {
            $res.note = 'страница получена, модель/серийник не распознаны'
        }
    }
    return $res
}

$all = @()
if ($phoneTargets.Count -gt 0) {
    $all += $phoneTargets | ForEach-Object { [pscustomobject]@{ ip = $_.ip; vendor = $_.vendor; user = $phoneUser; pass = $phonePass } }
}
if ($mfpTargets.Count -gt 0) {
    $all += $mfpTargets | ForEach-Object { [pscustomobject]@{ ip = $_.ip; vendor = $_.vendor; user = $mfpUser; pass = $mfpPass } }
}

$pool = [runspacefactory]::CreateRunspacePool(1, 8)
$pool.Open()
$jobs = @()
foreach ($t in $all) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($worker.ToString())
    [void]$ps.AddArgument($t.ip)
    [void]$ps.AddArgument($t.vendor)
    [void]$ps.AddArgument($t.user)
    [void]$ps.AddArgument($t.pass)
    $jobs += [pscustomobject]@{ ip = $t.ip; ps = $ps; handle = $ps.BeginInvoke() }
}

$results = @()
foreach ($j in $jobs) {
    $res = $null
    if ($j.handle.AsyncWaitHandle.WaitOne(90000)) {
        try { $res = $j.ps.EndInvoke($j.handle) } catch { $res = $null }
    } else {
        try { $j.ps.Stop() } catch {}
    }
    try { $j.ps.Dispose() } catch {}
    if ($res) {
        $o = $res | Select-Object -First 1
        if ($o) {
            $results += [pscustomobject]$o
            Write-Host ("[WEB] {0,-15} {1,-11} model=[{2}] serial=[{3}] {4}" -f $o.ip, $o.vendor, $o.model, $o.serial, $o.note)
        }
    }
}
$pool.Close()
$pool.Dispose()

$results | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\webdev.json"
Write-Host ("[*] Веб: получены данные с {0} из {1}" -f @($results | Where-Object { $_.model -or $_.serial }).Count, $all.Count)
