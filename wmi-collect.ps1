$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$localUser = $env:INV_LOCAL_USER
$localPass = $env:INV_LOCAL_PASS
$domainUser = $env:INV_DOMAIN_USER
$domainPass = $env:INV_DOMAIN_PASS

if (-not $localUser -and -not $domainUser) {
    '[]' | Out-File -Encoding utf8 "$PSScriptRoot\wmi.json"
    Write-Host '[*] WMI: учётные данные не заданы — шаг пропущен'
    return
}
if ($domainUser) { Write-Host ("[*] WMI: доменная учётка {0}" -f $domainUser) }
if ($localUser) { Write-Host ("[*] WMI: локальная учётка {0}" -f $localUser) }

$hosts = @()
try { $hosts = @(Get-Content "$PSScriptRoot\hosts.json" -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }

$skipVendor = 'kyocera|yealink|fanvil|grandstream|synology|keenetic|zyxel|routerboard|mikrotik|raspberry|hikvision|supermicro ipmi'
$targets = @()
foreach ($h in $hosts) {
    if (-not $h.ip -or -not $h.ports) { continue }
    $ports = @($h.ports -split ',')
    $win = $false
    foreach ($p in @('135', '445', '5985', '3389')) { if ($ports -contains $p) { $win = $true } }
    if (-not $win) { continue }
    if ([string]$h.vendor -match $skipVendor) { continue }
    $targets += [pscustomobject]@{ ip = $h.ip; name = [string]$h.name; ports = [string]$h.ports }
}

if ($targets.Count -eq 0) {
    '[]' | Out-File -Encoding utf8 "$PSScriptRoot\wmi.json"
    Write-Host '[*] WMI: подходящих Windows-хостов не найдено'
    return
}
Write-Host ("[*] WMI: опрос {0} хостов (параллельно)..." -f $targets.Count)

$worker = {
    param($ip, $hostName, $ports, $domainName, $domainUser, $domainPass, $localUser, $localPass)

    $out = [ordered]@{
        ip = $ip; ok = $false; err = ''
        manufacturer = ''; model = ''; hostname = ''; user = ''
        board = ''; cpu = ''; cores = $null; threads = $null
        ram = ''; ramgb = $null; os = ''; osver = ''; build = ''; serial = ''; lastboot = ''
        disks = ''; video = ''; monitor = ''
        method = ''
    }

    function Make-Cred([string]$u, [string]$p) {
        if (-not $u) { return $null }
        if ($null -eq $p) { $p = '' }
        $sec = ConvertTo-SecureString $p -AsPlainText -Force
        return New-Object System.Management.Automation.PSCredential($u, $sec)
    }

    function Qualify-Local([string]$u) {
        if ($u -match '[\\@]') { return $u }
        $short = ($hostName -split '\.')[0]
        if (-not $short) { return ".\$u" }
        return "$short\$u"
    }

    function Read-HostData([string]$mode, $cred) {
        $sess = $null
        try {
            if ($mode -eq 'wsman') {
                $sess = New-CimSession -ComputerName $ip -Credential $cred -ErrorAction Stop
            } else {
                $opt = New-CimSessionOption -Protocol Dcom
                $sess = New-CimSession -ComputerName $ip -Credential $cred -SessionOption $opt -ErrorAction Stop
            }
            $to = 12
            $cs = Get-CimInstance -CimSession $sess -ClassName Win32_ComputerSystem -OperationTimeoutSec $to -ErrorAction Stop
            $bb = Get-CimInstance -CimSession $sess -ClassName Win32_BaseBoard -OperationTimeoutSec $to -ErrorAction Stop
            $cpu = Get-CimInstance -CimSession $sess -ClassName Win32_Processor -OperationTimeoutSec $to -ErrorAction Stop | Select-Object -First 1
            $mem = @(Get-CimInstance -CimSession $sess -ClassName Win32_PhysicalMemory -OperationTimeoutSec $to -ErrorAction Stop)
            $os = Get-CimInstance -CimSession $sess -ClassName Win32_OperatingSystem -OperationTimeoutSec $to -ErrorAction Stop
            $bios = Get-CimInstance -CimSession $sess -ClassName Win32_BIOS -OperationTimeoutSec $to -ErrorAction Stop
            $dd = @(Get-CimInstance -CimSession $sess -ClassName Win32_DiskDrive -OperationTimeoutSec $to -ErrorAction Stop)
            $vc = @(Get-CimInstance -CimSession $sess -ClassName Win32_VideoController -OperationTimeoutSec $to -ErrorAction Stop)
            $mon = @(Get-CimInstance -CimSession $sess -ClassName Win32_DesktopMonitor -OperationTimeoutSec $to -ErrorAction Stop)

            $r = [ordered]@{}
            $r.manufacturer = [string]$cs.Manufacturer
            $r.model = [string]$cs.Model
            $r.hostname = [string]$cs.Name
            $r.user = [string]$cs.UserName
            $r.board = ("{0} {1}" -f $bb.Manufacturer, $bb.Product).Trim()
            $r.cpu = ([string]$cpu.Name).Trim()
            $r.cores = $cpu.NumberOfCores
            $r.threads = $cpu.NumberOfLogicalProcessors
            if ($mem.Count -gt 0) {
                $sum = ($mem | Measure-Object Capacity -Sum).Sum
                $one = [math]::Round($mem[0].Capacity / 1GB)
                $r.ram = ("{0} ГБ ({1} × {2} ГБ {3})" -f [math]::Round($sum / 1GB), $mem.Count, $one, $mem[0].Manufacturer)
                $r.ramgb = [math]::Round($sum / 1GB)
            }
            $r.os = [string]$os.Caption
            $r.osver = [string]$os.Version
            $r.build = [string]$os.BuildNumber
            $r.serial = [string]$bios.SerialNumber
            if ($os.LastBootUpTime) { $r.lastboot = ([datetime]$os.LastBootUpTime).ToString('yyyy-MM-dd HH:mm') }

            $dp = @()
            foreach ($d in $dd) {
                if ($d.Size) { $dp += ("{0} {1} ГБ" -f ([string]$d.Model).Trim(), [math]::Round($d.Size / 1GB)) }
            }
            $r.disks = ($dp -join '; ')

            $vp = @($vc | Where-Object { $_.Name -and $_.Name -notmatch 'Remote|Basic Display' } |
                ForEach-Object { [string]$_.Name } | Select-Object -Unique)
            $r.video = ($vp -join '; ')

            $mp = @($mon | Where-Object { $_.Name -and $_.Name -notmatch 'Default|Неизвест|Generic' } |
                ForEach-Object { [string]$_.Name } | Select-Object -Unique)
            $r.monitor = ($mp -join '; ')

            return $r
        } finally {
            if ($sess) { Remove-CimSession $sess -ErrorAction SilentlyContinue }
        }
    }

    $portsArr = @($ports -split ',')
    $attempts = @()
    if ($domainUser) {
        $du = $domainUser
        if ($du -notmatch '[\\@]') { $du = "$domainName\$du" }
        $dc = Make-Cred $du $domainPass
        if ($portsArr -contains '5985') { $attempts += , @('wsman', $dc) }
        $attempts += , @('dcom', $dc)
    }
    if ($localUser) {
        $lu = Qualify-Local $localUser
        $lc = Make-Cred $lu $localPass
        if ($portsArr -contains '5985') { $attempts += , @('wsman', $lc) }
        $attempts += , @('dcom', $lc)
    }

    foreach ($a in $attempts) {
        try {
            $data = Read-HostData $a[0] $a[1]
            foreach ($k in $data.Keys) { $out[$k] = $data[$k] }
            $out.ok = $true
            $out.method = $a[0]
            $out.err = ''
            break
        } catch {
            $out.err = $_.Exception.Message
        }
    }
    return $out
}

$domainName = 'example'
if ($domainUser -and $domainUser -match '^([^\\@]+)[\\@]') { $domainName = $Matches[1] }

$maxRun = 10
$pool = [runspacefactory]::CreateRunspacePool(1, $maxRun)
$pool.Open()
$jobs = @()
foreach ($t in $targets) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($worker.ToString())
    [void]$ps.AddArgument($t.ip)
    [void]$ps.AddArgument($t.name)
    [void]$ps.AddArgument($t.ports)
    [void]$ps.AddArgument($domainName)
    [void]$ps.AddArgument($domainUser)
    [void]$ps.AddArgument($domainPass)
    [void]$ps.AddArgument($localUser)
    [void]$ps.AddArgument($localPass)
    $jobs += [pscustomobject]@{ ip = $t.ip; ps = $ps; handle = $ps.BeginInvoke() }
}

$results = @()
foreach ($j in $jobs) {
    $res = $null
    if ($j.handle.AsyncWaitHandle.WaitOne(300000)) {
        try { $res = $j.ps.EndInvoke($j.handle) } catch { $res = $null }
    } else {
        try { $j.ps.Stop() } catch {}
    }
    try { $j.ps.Dispose() } catch {}
    if ($res) {
        $obj = $res | Select-Object -First 1
        if ($obj) {
            $results += [pscustomobject]$obj
            if ($obj.ok) {
                Write-Host ("[WMI] {0,-15} {1} | {2} | {3}" -f $obj.ip, $obj.board, $obj.cpu, $obj.os)
            } else {
                Write-Host ("[WMI] {0,-15} ошибка: {1}" -f $obj.ip, $obj.err)
            }
        }
    } else {
        Write-Host ("[WMI] {0,-15} нет ответа" -f $j.ip)
    }
}
$pool.Close()
$pool.Dispose()

$results | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\wmi.json"
Write-Host ("[*] WMI: успешно опрошено {0} из {1}" -f @($results | Where-Object { $_.ok }).Count, $targets.Count)
