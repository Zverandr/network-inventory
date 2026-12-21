param([string]$OutDir = (Split-Path $PSScriptRoot -Parent))

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$work = $PSScriptRoot
$OutDir = [IO.Path]::GetFullPath($OutDir)
$ND = 'н/д'

function LoadJsonArr([string]$path) {
    if (-not (Test-Path $path)) { return @() }
    $raw = Get-Content $path -Raw -Encoding UTF8
    if (-not $raw -or $raw.Trim().Length -eq 0) { return @() }
    return @(ConvertFrom-Json $raw)
}

# ---------------- data ----------------
$hosts = @{}
foreach ($h in (LoadJsonArr "$work\hosts2.json")) { if ($h.ip) { $hosts[$h.ip] = $h } }

$ad = @{}
foreach ($c in (LoadJsonArr "$work\ad-computers.json")) {
    if ($c.name) { $ad[$c.name.ToUpper()] = $c }
    if ($c.dns) { $ad[(($c.dns -split '\.')[0]).ToUpper()] = $c }
}

$usr = @{}
foreach ($u in (LoadJsonArr "$work\ad-users.json")) { if ($u.login) { $usr[$u.login.ToLower()] = $u } }

$snmp = @{}
foreach ($s in (LoadJsonArr "$work\snmp.json")) { if ($s.ip) { $snmp[$s.ip] = $s } }

$ssdp = @{}
foreach ($s in (LoadJsonArr "$work\ssdp.json")) {
    if ($s.ip -and -not $ssdp.ContainsKey($s.ip)) { $ssdp[$s.ip] = $s }
}

$wsd = @{}
foreach ($w in (LoadJsonArr "$work\wsd.json")) {
    if (-not $w.ip) { continue }
    $hw = ''
    $m = [regex]::Match([string]$w.scopes, 'hardware/([^\s]+)')
    if ($m.Success) { $hw = $m.Groups[1].Value }
    if (-not $wsd.ContainsKey($w.ip)) {
        $wsd[$w.ip] = [pscustomobject]@{ ip = $w.ip; model = $hw; types = $w.types; xaddrs = $w.xaddrs }
    }
}

$sadp = @{}
foreach ($s in (LoadJsonArr "$work\sadp.json")) {
    if (-not $s.ip -or -not $s.raw) { continue }
    try {
        $x = [xml]$s.raw
        $pm = $x.ProbeMatch
        $sadp[$s.ip] = [pscustomobject]@{
            ip       = $s.ip
            model    = [string]$pm.DeviceDescription
            serial   = [string]$pm.DeviceSN
            fw       = [string]$pm.SoftwareVersion
            mac      = ([string]$pm.MAC) -replace '-', ':'
            channels = [string]$pm.DigitalChannelNum
            analog   = [string]$pm.AnalogChannelNum
        }
    } catch {}
}

$wmi = @{}
foreach ($w in (LoadJsonArr "$work\wmi.json")) { if ($w.ip) { $wmi[$w.ip] = $w } }
$wmiOk = @($wmi.Values | Where-Object { $_.ok }).Count

$web = @{}
foreach ($w in (LoadJsonArr "$work\webdev.json")) { if ($w.ip) { $web[$w.ip] = $w } }

$hasLocal = [bool]$env:INV_LOCAL_USER
$hasDomain = [bool]$env:INV_DOMAIN_USER
$hasPhone = [bool]$env:INV_PHONE_USER
$hasMfp = [bool]$env:INV_MFP_USER

function DisplayUser([string]$raw) {
    if (-not $raw) { return '' }
    $login = $raw
    if ($raw -match '\\') { $login = ($raw -split '\\')[-1] }
    if ($usr.ContainsKey($login.ToLower())) {
        $f = [string]$usr[$login.ToLower()].fio
        if ($f -and $f -match '\s') { return $f }
    }
    return $raw
}

# ---------------- local machine ----------------
$localIPs = @()
try {
    $localIPs = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
        Where-Object { $_.IPAddress -like '192.168.*' } | ForEach-Object { $_.IPAddress })
} catch {}

$local = $null
if ($localIPs.Count -gt 0) {
    $os = Get-CimInstance Win32_OperatingSystem
    $bb = Get-CimInstance Win32_BaseBoard
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $csLocal = Get-CimInstance Win32_ComputerSystem
    $biosLocal = Get-CimInstance Win32_BIOS
    $mods = @(Get-CimInstance Win32_PhysicalMemory)
    $ramGB = 0
    if ($mods.Count -gt 0) { $ramGB = [math]::Round((($mods | Measure-Object Capacity -Sum).Sum) / 1GB) }
    $ram = $ND
    if ($mods.Count -gt 0) {
        $one = [math]::Round($mods[0].Capacity / 1GB)
        $ram = "$ramGB ГБ ($($mods.Count) × $one ГБ $($mods[0].Manufacturer))"
    }
    $local = [pscustomobject]@{
        board = ("{0} {1}" -f $bb.Manufacturer, $bb.Product).Trim()
        cpu   = ("{0} ({1} ядер)" -f $cpu.Name.Trim(), $cpu.NumberOfCores)
        ram   = $ram
        os    = ("{0}, {1}" -f $os.Caption, $os.Version)
        ver   = $os.Version
        user  = ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME)
        mac   = ''
        pcmodel = ("{0} {1}" -f $csLocal.Manufacturer, $csLocal.Model).Trim()
        serial = [string]$biosLocal.SerialNumber
        disks = ''
        video = ''
    }
    try {
        $dd = @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop)
        $parts = @()
        foreach ($d in $dd) {
            if ($d.Size) { $parts += ("{0} {1} ГБ" -f $d.Model.Trim(), [math]::Round($d.Size / 1GB)) }
        }
        $local.disks = ($parts -join '; ')
    } catch {}
    try {
        $vc = @(Get-CimInstance Win32_VideoController -ErrorAction Stop |
            Where-Object { $_.Name -and $_.Name -notmatch 'Remote|Basic Display' } |
            Select-Object -ExpandProperty Name -Unique)
        $local.video = ($vc -join '; ')
    } catch {}
    try {
        $ipIf = Get-NetIPAddress -IPAddress $localIPs[0] -ErrorAction Stop | Select-Object -First 1
        $na = Get-NetAdapter -InterfaceIndex $ipIf.InterfaceIndex -ErrorAction Stop | Select-Object -First 1
        $local.mac = ($na.MacAddress -replace '-', ':').ToLower()
    } catch {}
}

# ---------------- user attribution ----------------
$people = @()
foreach ($u in $usr.Values) {
    if (-not $u.login -or -not $u.fio) { continue }
    if ($u.fio -notmatch '\s') { continue }          # только настоящие ФИО (2+ слова)
    $sur = (($u.login -split '[_\d\-]')[0]).ToLower()
    if ($sur.Length -lt 4) { continue }
    $people += [pscustomobject]@{ sur = $sur; fio = $u.fio }
}

function Get-Levenshtein([string]$a, [string]$b) {
    if ($a -eq $b) { return 0 }
    $n = $a.Length; $m = $b.Length
    $d = New-Object 'int[,]' ($n + 1), ($m + 1)
    for ($i = 0; $i -le $n; $i++) { $d[$i, 0] = $i }
    for ($j = 0; $j -le $m; $j++) { $d[0, $j] = $j }
    for ($i = 1; $i -le $n; $i++) {
        for ($j = 1; $j -le $m; $j++) {
            $cost = 0
            if ($a[$i - 1] -ne $b[$j - 1]) { $cost = 1 }
            $v1 = $d[($i - 1), $j] + 1
            $v2 = $d[$i, ($j - 1)] + 1
            $v3 = $d[($i - 1), ($j - 1)] + $cost
            $min = $v1
            if ($v2 -lt $min) { $min = $v2 }
            if ($v3 -lt $min) { $min = $v3 }
            $d[$i, $j] = $min
        }
    }
    return $d[$n, $m]
}

function GuessUser([string]$pcName) {
    if (-not $pcName) { return '' }
    $n = ($pcName -replace '[^A-Za-z]', '').ToLower()
    if ($n.Length -lt 4) { return '' }
    $scored = @()
    foreach ($p in $people) {
        $dist = 99
        if ($n.StartsWith($p.sur) -or $p.sur.StartsWith($n)) {
            $dist = 0
        }
        elseif ($p.sur[0] -eq $n[0] -and [Math]::Abs($p.sur.Length - $n.Length) -le 2) {
            $d = Get-Levenshtein $n $p.sur
            if ($d -le 2) { $dist = $d }
        }
        if ($dist -le 2) {
            $scored += [pscustomobject]@{
                d = $dist; fio = $p.fio
                words = ($p.fio -split '\s+').Count
                len = $p.fio.Length
            }
        }
    }
    if ($scored.Count -gt 0) {
        return ($scored | Sort-Object @{ Expression = 'words'; Descending = $true },
                                       @{ Expression = 'd'; Descending = $false },
                                       @{ Expression = 'len'; Descending = $true } |
                Select-Object -First 1).fio
    }
    return ''
}

function ServerSubtype([string]$nm, $ports, [string]$osText) {
    $n = ([string]$nm).ToLower()
    if ($n -match 'perun') { return 'Контроллер домена' }
    if ($n -match 'sql') { return 'Сервер БД' }
    if ($n -match 'iis') { return 'Веб-сервер' }
    if ($n -match 'term') { return 'Терминальный сервер' }
    if ($n -match 'hyper') { return 'Сервер виртуализации' }
    if (($ports -contains 5060) -and ($ports -contains 554)) { return 'Сервер ВКС' }
    if ($n -match 'hasp') { return 'Сервер (HASP)' }
    return 'Сервер'
}

# ---------------- classification ----------------
$devices = @()
foreach ($h in ($hosts.Values | Sort-Object { [int](($_.ip -split '\.')[3]) })) {
    $ip = [string]$h.ip
    $ports = @()
    if ($h.ports) {
        foreach ($p in ($h.ports -split ',')) {
            $t = $p.Trim()
            if ($t -match '^\d+$') { $ports += [int]$t }
        }
    }
    $nm = ([string]$h.name -split '\.')[0]
    $adr = $null
    if ($nm -and $ad.ContainsKey($nm.ToUpper())) { $adr = $ad[$nm.ToUpper()] }
    $vend = [string]$h.vendor
    $vl = $vend.ToLower()
    $mac = [string]$h.mac
    $localAdmin = $false
    if ($mac -match '^[0-9a-fA-F]{2}') {
        if (([Convert]::ToInt32($mac.Substring(0, 2), 16)) -band 2) { $localAdmin = $true }
    }

    $type = ''; $model = ''; $serial = ''; $os = ''; $user = ''; $note = ''; $shelf = 'other'
    $pcmodel = ''; $disks = ''; $video = ''
    $board = $ND; $cpu = $ND; $ram = $ND; $lastlog = ''

    if ($snmp.ContainsKey($ip)) {
        $s = $snmp[$ip]
        $type = 'Принтер / МФУ'; $shelf = 'printer'
        $model = [string]$s.hrdescr
        if (-not $model) { $model = [string]$s.sysdescr }
        $serial = [string]$s.serial
        $note = 'Kyocera ECOSYS; SNMP v2c'
    }
    elseif ($sadp.ContainsKey($ip)) {
        $s = $sadp[$ip]
        $type = 'Видеорегистратор (NVR)'; $shelf = 'video'
        $model = $s.model; $serial = $s.serial
        $note = ("{0} IP-каналов, прошивка {1}; камеры во внутренней PoE-сети" -f $s.channels, $s.fw)
    }
    elseif ($wsd.ContainsKey($ip) -and $wsd[$ip].model -match '^GDS') {
        $type = 'Видеодомофон'; $shelf = 'video'
        $model = 'Grandstream ' + $wsd[$ip].model
        $serial = 'н/д (нужна авторизация)'
        $note = 'ONVIF, RTSP; модель по WS-Discovery'
    }
    elseif (($wsd.ContainsKey($ip) -and $wsd[$ip].model) -or
            ($ssdp.ContainsKey($ip) -and [string]$ssdp[$ip].deviceType -match 'Camera')) {
        $type = 'IP-камера'; $shelf = 'video'
        if ($ssdp.ContainsKey($ip) -and $ssdp[$ip].model) {
            $model = 'Grandstream ' + $ssdp[$ip].model
            $serial = [string]$ssdp[$ip].serial
            $note = '1920×1080, RTSP/ONVIF, PoE'
        } else {
            $model = 'Grandstream ' + $wsd[$ip].model
            $serial = 'н/д (нужна авторизация)'
            $note = 'ONVIF, RTSP'
        }
    }
    elseif (($ports -contains 5060) -and ($ports -contains 8888)) {
        $type = 'IP-АТС'; $shelf = 'other'
        $model = 'Grandstream UCM'
        $note = 'SIP 5060, TR-069, веб 8888'
    }
    elseif (($ports -contains 5060) -and ($ports -contains 554)) {
        $shelf = 'infra'
        $type = 'Сервер ВКС'; $model = 'TrueConf Server'
        $note = 'Веб-портал ВКС, SIP/RTSP'
    }
    elseif ($ports -contains 62078) {
        $type = 'Мобильный телефон'; $shelf = 'mobile'
        $model = 'Не определена (iOS)'
        $serial = 'н/д (недоступен без сопряжения)'
        $note = 'Открыт порт 62078 (iOS lockdown); MAC рандомизирован'
    }
    elseif ($adr -and $adr.os -and $adr.os -match 'Server') {
        $shelf = 'infra'
        $type = ServerSubtype $nm $ports ([string]$adr.os)
        $os = [string]$adr.os
        $model = $os
        $lastlog = [string]$adr.lastlogon
        $note = ''
    }
    elseif ($adr -and $adr.os) {
        $shelf = 'pc'
        $type = 'Компьютер'
        $os = ("{0} {1}" -f $adr.os, $adr.osver).Trim()
        $lastlog = [string]$adr.lastlogon
        $user = GuessUser $nm
    }
    elseif ($nm -match '(?i)SRV|HYPER|SERVER|SQL|IIS|1C-|TERM|PERUN' -and (($ports -contains 3389) -or ($ports -contains 5985))) {
        $shelf = 'infra'
        $type = ServerSubtype $nm $ports ''
        $os = 'Windows Server (версия н/д)'
        $model = $os
        $note = 'Имя хоста указывает на сервер'
    }
    elseif ($ports -contains 902) {
        $shelf = 'infra'
        $type = 'Гипервизор'; $model = 'VMware ESXi'
        $note = 'Порт 902 (vSphere)'
    }
    elseif ($ssdp.ContainsKey($ip) -and [string]$ssdp[$ip].manufacturer -match 'SMC') {
        $shelf = 'infra'
        $type = 'IPMI (BMC)'; $model = 'Supermicro IPMI'
        $note = 'Внеполосное управление сервером'
    }
    elseif ($vl -match 'synology' -or ($ssdp.ContainsKey($ip) -and [string]$ssdp[$ip].manufacturer -match 'Synology')) {
        $shelf = 'infra'
        $type = 'NAS'
        if ($ssdp.ContainsKey($ip)) {
            $model = 'Synology ' + $ssdp[$ip].model
            $serial = [string]$ssdp[$ip].serial
            $note = [string]$ssdp[$ip].modelNumber
        } else { $model = 'Synology' }
    }
    elseif ($vl -match 'keenetic|routerboard|mikrotik') {
        $shelf = 'infra'
        $type = 'Маршрутизатор / точка доступа'
        if ($vl -match 'mikrotik|routerboard') { $model = 'MikroTik RouterOS' } else { $model = 'Keenetic (KeeneticOS)' }
        $note = ''
    }
    elseif ($vl -match 'zyxel') {
        $shelf = 'infra'
        $type = 'Коммутатор'; $model = 'Zyxel'
        $note = 'Управляемый коммутатор'
    }
    elseif ($vl -match 'yealink|fanvil') {
        $shelf = 'phone'
        $type = 'IP-телефон'
        if ($vl -match 'yealink') { $model = 'Yealink (модель н/д)' } else { $model = 'Fanvil (модель н/д)' }
        $serial = 'н/д'
        $note = 'SIP/5060, TR-069; модель за авторизацией'
    }
    elseif ($vl -match 'grandstream' -and (($ports -contains 5060) -or ($ports -contains 7547))) {
        $shelf = 'phone'
        $type = 'IP-телефон'; $model = 'Grandstream (модель н/д)'; $serial = 'н/д'
        $note = 'SIP/5060, TR-069; модель за авторизацией'
    }
    elseif ($ports -contains 5060) {
        $shelf = 'phone'
        $type = 'IP-телефон'; $model = 'SIP-телефон (модель н/д)'; $serial = 'н/д'
        $note = 'SIP/5060'
    }
    elseif ($vl -match 'raspberry') {
        $shelf = 'other'
        $type = 'Одноплатный ПК'; $model = 'Raspberry Pi'; $note = 'SSH'
    }
    elseif ($vl -match 'supermicro|super micro') {
        $shelf = 'infra'
        $type = 'Сервер'; $model = 'Linux / Supermicro'
        $note = 'SSH, веб, VNC'
    }
    elseif (($ports -contains 22) -and (($ports -contains 139) -or ($ports -contains 445)) -and -not ($ports -contains 3389)) {
        $shelf = 'infra'
        $type = 'Сервер'; $model = 'Linux (Samba)'
        $note = 'Файловый сервер'
    }
    elseif (($ports -contains 3389) -or ($ports -contains 445) -or ($ports -contains 5985) -or ($ports -contains 135)) {
        $shelf = 'pc'
        $type = 'Компьютер'
        $os = 'Windows (версия н/д)'
        $user = GuessUser $nm
        if ($adr) { }
        elseif ($nm) { $note = 'Не найдено в AD (возможно, личный ПК)' }
        else { $note = 'Имя не определено (закрыт NetBIOS/SMB)' }
    }
    elseif ($nm -match '(?i)distkontrol') {
        $shelf = 'other'
        $type = 'Специализированное устройство'; $model = 'Linux (distkontrolusb32)'
        $note = 'SSH, HTTP; рандомизированный MAC'
    }
    elseif ($ports.Count -eq 0 -and $localAdmin) {
        $shelf = 'mobile'
        $type = 'Мобильное устройство'; $model = 'Не определено'
        $serial = 'н/д (недоступен без сопряжения)'
        $note = 'Приватный (рандомизированный) MAC, порты закрыты'
    }
    elseif ($ports.Count -eq 0 -and $vl -match 'microsoft') {
        $shelf = 'other'
        $type = 'Виртуальный адаптер'; $model = 'Microsoft (Hyper-V)'
        $note = 'Порты закрыты'
    }
    else {
        $shelf = 'other'
        $type = 'Неизвестное устройство'
        $model = if ($vend) { $vend } else { '' }
        $note = ''
    }

    # WMI enrichment (administrator credentials)
    if ($wmi.ContainsKey($ip) -and $wmi[$ip].ok) {
        $w = $wmi[$ip]
        $pcmodel = ("{0} {1}" -f $w.manufacturer, $w.model).Trim()
        if ($shelf -eq 'pc') {
            if ($w.board) { $board = $w.board }
            if ($w.cpu) { $cpu = ("{0} ({1} ядер / {2} потоков)" -f $w.cpu, $w.cores, $w.threads) }
            if ($w.ram) { $ram = $w.ram }
            if ($w.os) { $os = ("{0} {1}" -f $w.os, $w.osver).Trim() }
            if ($w.user) { $user = DisplayUser $w.user }
            if ($w.serial) { $serial = $w.serial }
            if ($w.disks) { $disks = [string]$w.disks }
            if ($w.video) { $video = [string]$w.video }
            $note = 'Данные получены с правами администратора (WMI)'
        }
        elseif ($shelf -eq 'infra' -and $type -match 'Сервер|Контроллер|Терминальный') {
            if ($w.os) { $os = ("{0} {1}" -f $w.os, $w.osver).Trim(); $model = $os }
            if ($w.serial) { $serial = $w.serial }
            $note = ('WMI: ' + $pcmodel).Trim()
        }
    }

    # local machine enrichment
    if ($local -and ($localIPs -contains $ip)) {
        $shelf = 'pc'; $type = 'Компьютер'
        $os = $local.os; $board = $local.board; $cpu = $local.cpu; $ram = $local.ram
        $user = $local.user
        $pcmodel = $local.pcmodel; $serial = $local.serial
        $disks = $local.disks; $video = $local.video
        if ($local.mac) { $mac = $local.mac }
        $note = 'Сканирующий ПК — данные получены локально'
    }

    if (-not $mac) { $mac = '' }

    $devices += [pscustomobject]@{
        ip = $ip; name = $nm; mac = $mac; vendor = $vend; ports = (@($ports | Sort-Object) -join ',')
        type = $type; model = $model; serial = $serial; os = $os; user = $user; note = $note
        shelf = $shelf; board = $board; cpu = $cpu; ram = $ram; lastlog = $lastlog; pcmodel = $pcmodel
        prtname = $(if ($snmp.ContainsKey($ip)) { [string]$snmp[$ip].prtname } else { '' })
        pages = $(if ($snmp.ContainsKey($ip)) { $snmp[$ip].pages } else { $null })
    }
}

# web-interface enrichment (phones / MFPs)
foreach ($d in $devices) {
    if (-not $web.ContainsKey($d.ip)) { continue }
    $wv = $web[$d.ip]
    if ($d.shelf -eq 'phone') {
        if ($wv.model) { $d.model = [string]$wv.model }
        if ($wv.serial) { $d.serial = [string]$wv.serial }
        if ($wv.model -or $wv.serial) {
            $d.note = 'Данные получены из веб-интерфейса (авторизация)'
        } elseif ($hasPhone -and $wv.note) {
            $d.note = 'SIP/5060; ' + [string]$wv.note
        }
    }
    elseif ($d.shelf -eq 'printer') {
        if ($wv.serial -and ($d.serial -eq '' -or $d.serial -eq $ND)) { $d.serial = [string]$wv.serial }
        if ($wv.model -and ($d.model -eq '' -or $d.model -eq $ND)) { $d.model = [string]$wv.model }
        if ($wv.model -or $wv.serial) { $d.note = 'Kyocera ECOSYS; SNMP + веб-интерфейс' }
    }
}

$pcs = @($devices | Where-Object { $_.shelf -eq 'pc' })
$mobs = @($devices | Where-Object { $_.shelf -eq 'mobile' })
$phones = @($devices | Where-Object { $_.shelf -eq 'phone' })
$prns = @($devices | Where-Object { $_.shelf -eq 'printer' })
$vids = @($devices | Where-Object { $_.shelf -eq 'video' })
$infra = @($devices | Where-Object { $_.shelf -eq 'infra' })
$oths = @($devices | Where-Object { $_.shelf -eq 'other' })

# ---------------- sheet rows ----------------
$rowsPc = @(); $i = 0
foreach ($d in $pcs) {
    $i++
    $rowsPc += , @($i, $d.ip, $d.name, $d.user, $d.os, $d.lastlog, $d.pcmodel, $d.board, $d.cpu, $d.ram, $d.disks, $d.video, $d.serial, $d.mac, $d.vendor, $d.note)
}

$rowsMob = @(); $i = 0
foreach ($d in $mobs) {
    $i++
    $rowsMob += , @($i, $d.ip, $d.mac, $d.type, $d.model, $d.serial, $d.note)
}

$rowsPhone = @(); $i = 0
foreach ($d in $phones) {
    $i++
    $rowsPhone += , @($i, $d.ip, $d.mac, $(if ($d.vendor) { $d.vendor } else { '—' }), $d.model, $d.serial, $(if ($d.note) { $d.note } else { 'SIP/5060, TR-069/7547' }))
}

$rowsPrn = @(); $i = 0
foreach ($d in $prns) {
    $i++
    $nm = $d.name
    if (-not $nm) { $nm = '—' }
    $pg = [int64]0
    $hasPg = $false
    if ($null -ne $d.pages -and "$($d.pages)" -ne '') {
        $hasPg = [int64]::TryParse([string]$d.pages, [ref]$pg)
    }
    $rowsPrn += , @($i, $d.ip, $nm, $d.model, $d.serial, $(if ($hasPg) { $pg } else { '' }), $d.mac, 'Kyocera ECOSYS; SNMP v2c')
}

$rowsVid = @(); $i = 0
foreach ($d in $vids) {
    $i++
    $rowsVid += , @($i, $d.type, $d.model, $d.serial, $d.ip, $d.mac, $d.note)
}

$rowsInfra = @(); $i = 0
foreach ($d in $infra) {
    $i++
    $rowsInfra += , @($i, $d.ip, $d.name, $d.type, $d.model, $d.mac, $d.note)
}

$rowsOth = @(); $i = 0
foreach ($d in $oths) {
    $i++
    $rowsOth += , @($i, $d.ip, $d.name, $d.type, $d.model, $d.mac, $d.note)
}

$rowsAll = @(); $i = 0
foreach ($d in $devices) {
    $i++
    $rowsAll += , @($i, $d.ip, $d.name, $d.type, $d.model, $d.serial, $d.os, $d.user, $d.mac, $d.vendor, $d.ports)
}

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

# ---------------- Excel ----------------
function RGBv([int]$r, [int]$g, [int]$b) { return $r + ($g * 256) + ($b * 65536) }
$clrDark = RGBv 31 56 100
$clrAccent = RGBv 47 85 151
$clrLight = RGBv 217 226 243
$clrZebra = RGBv 242 246 252
$clrWhite = RGBv 255 255 255
$clrGrayText = RGBv 89 89 89
$clrBorder = RGBv 191 191 191
$clrRed = RGBv 192 0 0

$xl = New-Object -ComObject Excel.Application
$xl.Visible = $false
$xl.DisplayAlerts = $false
$xl.ScreenUpdating = $false
$wb = $null
trap {
    try { if ($wb) { $wb.Close($false) } } catch {}
    try { if ($xl) { $xl.Quit() } } catch {}
    throw
}
function Set-Val($rng, $v) {
    $a = New-Object object[] 1
    $a[0] = $v
    [void]$rng.GetType().InvokeMember('Value2', [Reflection.BindingFlags]::SetProperty, $null, $rng, $a)
}
$wb = $xl.Workbooks.Add()
while ($wb.Sheets.Count -gt 1) { $wb.Sheets.Item($wb.Sheets.Count).Delete() }

function New-Sheet([string]$name) {
    $sh = $wb.Sheets.Add([System.Reflection.Missing]::Value, $wb.Sheets.Item($wb.Sheets.Count))
    $sh.Name = $name
    return $sh
}

function Add-Table {
    param($ws, [string]$title, [string]$subtitle, [string[]]$headers, [object[]]$rows, [int[]]$widths, [int[]]$textCols = @(), [int[]]$numCols = @(), [int[]]$centerCols = @())
    $cols = $headers.Count
    $lastCol = [char](64 + $cols)

    $ws.Range("A1:$($lastCol)1").Merge()
    $c = $ws.Cells.Item(1, 1)
    Set-Val ($c) ($title)
    $c.Font.Size = 16; $c.Font.Bold = $true; $c.Font.Color = $clrWhite; $c.Font.Name = 'Calibri'
    $ws.Range("A1:$($lastCol)1").Interior.Color = $clrDark
    $ws.Range("A1:$($lastCol)1").VerticalAlignment = -4108
    $ws.Rows.Item(1).RowHeight = 34

    $ws.Range("A2:$($lastCol)2").Merge()
    $c = $ws.Cells.Item(2, 1)
    Set-Val ($c) ($subtitle)
    $c.Font.Size = 10; $c.Font.Italic = $true; $c.Font.Color = $clrGrayText
    $ws.Rows.Item(2).RowHeight = 18
    $ws.Rows.Item(3).RowHeight = 6

    for ($k = 1; $k -le $cols; $k++) {
        $cell = $ws.Cells.Item(4, $k)
        Set-Val ($cell) ($headers[$k - 1])
        $cell.Font.Bold = $true; $cell.Font.Size = 10; $cell.Font.Color = $clrWhite
        $cell.Interior.Color = $clrAccent
        $cell.HorizontalAlignment = -4108
        $cell.VerticalAlignment = -4108
        $cell.WrapText = $true
    }
    $ws.Rows.Item(4).RowHeight = 38
    $hdr = $ws.Range("A4:$($lastCol)4")
    $hdr.Borders.LineStyle = 1; $hdr.Borders.Weight = 2; $hdr.Borders.Color = $clrWhite

    $n = $rows.Count
    $lastRow = 4 + $n
    foreach ($tc in $textCols) { $ws.Range("$([char](64+$tc))5:$([char](64+$tc))$lastRow").NumberFormat = '@' }
    for ($ri = 0; $ri -lt $n; $ri++) {
        $row = $rows[$ri]
        for ($k = 1; $k -le $cols; $k++) {
            $v = if ($k -le $row.Count) { $row[$k - 1] } else { '' }
            if ($null -eq $v) { $v = '' }
            Set-Val ($ws.Cells.Item(5 + $ri, $k)) $v
        }
    }
    $ws.Range("A5:$($lastCol)$lastRow").Font.Size = 10
    $ws.Range("A5:$($lastCol)$lastRow").VerticalAlignment = -4108
    $ws.Range("A5:$($lastCol)$lastRow").WrapText = $false
    if ($centerCols.Count -gt 0) {
        foreach ($cc in $centerCols) { $ws.Range("$([char](64+$cc))5:$([char](64+$cc))$lastRow").HorizontalAlignment = -4108 }
    }
    if ($lastRow -ge 5) {
        for ($rr = 5; $rr -le $lastRow; $rr++) {
            if (($rr % 2) -eq 0) { $ws.Range("A$rr`:$($lastCol)$rr").Interior.Color = $clrZebra }
        }
    }
    if ($lastRow -ge 5) {
        $data = $ws.Range("A5:$($lastCol)$lastRow")
        $data.Borders.LineStyle = 1; $data.Borders.Weight = 2; $data.Borders.Color = $clrBorder
        $data.Font.Name = 'Calibri'
        foreach ($tc in $textCols) { $ws.Range("$([char](64+$tc))5:$([char](64+$tc))$lastRow").NumberFormat = '@' }
        foreach ($nc in $numCols) { $ws.Range("$([char](64+$nc))5:$([char](64+$nc))$lastRow").NumberFormat = '# ##0' }
        $ws.Range("A4:$([char](64+$cols))$lastRow").AutoFilter() | Out-Null
    }

    for ($k = 1; $k -le $cols; $k++) { $ws.Columns.Item($k).ColumnWidth = $widths[$k - 1] }

    $ws.Activate()
    $xl.ActiveWindow.SplitRow = 4
    $xl.ActiveWindow.SplitColumn = 0
    $xl.ActiveWindow.FreezePanes = $true
    $ws.PageSetup.Orientation = 2
    $ws.PageSetup.Zoom = $false
    $ws.PageSetup.FitToPagesWide = 1
    $ws.PageSetup.FitToPagesTall = $false
    $ws.PageSetup.PrintTitleRows = '$4:$4'
    return $lastRow
}

$stamp = Get-Date -Format 'dd.MM.yyyy HH:mm'

# ===== Summary sheet =====
$sw = $wb.Sheets.Item(1)
$sw.Name = 'Сводка'
$sw.Cells.Font.Name = 'Calibri'
$sw.Range("A1:J1").Merge()
Set-Val ($sw.Cells.Item(1, 1)) ('ИНВЕНТАРИЗАЦИЯ ЛОКАЛЬНОЙ СЕТИ')
$sw.Cells.Item(1, 1).Font.Size = 22; $sw.Cells.Item(1, 1).Font.Bold = $true
$sw.Cells.Item(1, 1).Font.Color = $clrWhite
$sw.Cells.Item(1, 1).HorizontalAlignment = -4108
$sw.Range("A1:J1").Interior.Color = $clrDark
$sw.Rows.Item(1).RowHeight = 46

$sw.Range("A2:J2").Merge()
Set-Val ($sw.Cells.Item(2, 1)) ("Подсеть 192.168.1.0/24  •  домен example.local  •  обновлено $stamp с ПК $($env:COMPUTERNAME)")
$sw.Cells.Item(2, 1).Font.Size = 10; $sw.Cells.Item(2, 1).Font.Italic = $true
$sw.Cells.Item(2, 1).Font.Color = $clrGrayText
$sw.Cells.Item(2, 1).HorizontalAlignment = -4108
$sw.Rows.Item(2).RowHeight = 22

Set-Val ($sw.Cells.Item(4, 1)) ('ИТОГО НАЙДЕНО УСТРОЙСТВ')
$sw.Range("A4:C4").Merge()
$sw.Cells.Item(4, 1).Font.Size = 12; $sw.Cells.Item(4, 1).Font.Bold = $true
$sw.Cells.Item(4, 1).Font.Color = $clrDark
Set-Val ($sw.Cells.Item(5, 1)) ($devices.Count)
$sw.Cells.Item(5, 1).Font.Size = 40; $sw.Cells.Item(5, 1).Font.Bold = $true
$sw.Cells.Item(5, 1).Font.Color = $clrAccent
$sw.Range("A5:A5").RowHeight = 56
Set-Val ($sw.Cells.Item(5, 2)) ('активных узлов (ICMP/TCP)')
$sw.Cells.Item(5, 2).Font.Size = 11; $sw.Cells.Item(5, 2).Font.Color = $clrGrayText
$sw.Range("B5:C5").Merge()

$kpis = @(
    @('Компьютеры и ноутбуки', $pcs.Count, 'Компьютеры'),
    @('Серверы, гипервизоры, сеть', $infra.Count, 'Серверы и сеть'),
    @('Принтеры и МФУ', $prns.Count, 'Принтеры и МФУ'),
    @('IP-телефоны', $phones.Count, 'IP-телефоны'),
    @('Мобильные телефоны', $mobs.Count, 'Телефоны'),
    @('Видеонаблюдение', $vids.Count, 'Видеонаблюдение'),
    @('Прочие устройства', $oths.Count, 'Прочие устройства')
)
$row = 7
Set-Val ($sw.Cells.Item($row, 1)) ('СОСТАВ СЕТИ')
$sw.Range("A$row`:D$row").Merge()
$sw.Cells.Item($row, 1).Font.Bold = $true; $sw.Cells.Item($row, 1).Font.Size = 12; $sw.Cells.Item($row, 1).Font.Color = $clrDark
$row++
Set-Val ($sw.Cells.Item($row, 1)) ('Категория')
Set-Val ($sw.Cells.Item($row, 2)) ('Кол-во')
Set-Val ($sw.Cells.Item($row, 3)) ('Лист')
$sw.Range("A$row`:C$row").Interior.Color = $clrAccent
$sw.Range("A$row`:C$row").Font.Bold = $true
$sw.Range("A$row`:C$row").Font.Color = $clrWhite
$sw.Range("A$row`:C$row").HorizontalAlignment = -4108
$row++
foreach ($k in $kpis) {
    Set-Val ($sw.Cells.Item($row, 1)) ($k[0])
    Set-Val ($sw.Cells.Item($row, 2)) ([int]$k[1])
    Set-Val ($sw.Cells.Item($row, 3)) ($k[2])
    $sw.Range("A$row`:C$row").Borders.LineStyle = 1
    $sw.Range("A$row`:C$row").Borders.Color = $clrBorder
    if (($row % 2) -eq 0) { $sw.Range("A$row`:C$row").Interior.Color = $clrZebra }
    $sw.Cells.Item($row, 2).HorizontalAlignment = -4108
    $row++
}

$row += 1
Set-Val ($sw.Cells.Item($row, 1)) ('КАКИЕ ДАННЫЕ СОБРАНЫ')
$sw.Range("A$row`:F$row").Merge()
$sw.Cells.Item($row, 1).Font.Bold = $true; $sw.Cells.Item($row, 1).Font.Size = 12; $sw.Cells.Item($row, 1).Font.Color = $clrDark
$row++
$methods = @(
    '• ICMP + TCP-сканирование всех 254 адресов, определение открытых портов и баннеров служб (HTTP/RTSP).',
    '• MAC-адреса из ARP-таблицы, производитель — по базе IEEE OUI.',
    '• Windows-ПК: имена, операционная система и дата последнего входа — из Active Directory (анонимный LDAP).',
    '• Принтеры/МФУ: модель, серийный номер и счётчик страниц — по SNMP v2c (community «public»).',
    '• Камеры, домофоны и NAS: модель/серийный номер — по SSDP/UPnP и WS-Discovery (ONVIF).',
    '• Видеорегистратор: модель, серийный номер, прошивка и число каналов — по протоколу Hikvision SADP.',
    '• IP-телефоны и мобильные устройства: IP, MAC, производитель, признаки ОС (порт 62078 — iOS).'
)
if ($hasLocal -or $hasDomain) {
    $methods += ("• С учётными данными администратора: модель ПК, материнская плата, процессор, ОЗУ, накопители, видеоадаптер и текущий пользователь — напрямую с ПК по WMI. Успешно опрошено ПК: {0}." -f $wmiOk)
}
if ($hasPhone) {
    $methods += '• С учётными данными IP-телефонов: модель, серийный номер и прошивка из веб-интерфейса устройства.'
}
if ($hasMfp) {
    $methods += '• С учётными данными МФУ: серийный номер, модель и состояние из веб-интерфейса Kyocera Command Center.'
}
foreach ($m in $methods) {
    Set-Val ($sw.Cells.Item($row, 1)) ($m)
    $sw.Range("A$row`:J$row").Merge()
    $sw.Cells.Item($row, 1).Font.Size = 10
    $sw.Cells.Item($row, 1).Font.Color = $clrGrayText
    $row++
}

$row += 1
$limTitle = 'ОГРАНИЧЕНИЯ (сбор выполнялся без учётных данных)'
if ($wmiOk -gt 0 -or $hasPhone -or $hasMfp) { $limTitle = 'ОГРАНИЧЕНИЯ' }
Set-Val ($sw.Cells.Item($row, 1)) ($limTitle)
$sw.Range("A$row`:J$row").Merge()
$sw.Cells.Item($row, 1).Font.Bold = $true; $sw.Cells.Item($row, 1).Font.Size = 12; $sw.Cells.Item($row, 1).Font.Color = $clrRed
$row++
$limits = @()
if ($wmiOk -eq 0) {
    $limits += '• Модель материнской платы, процессор и объём ОЗУ удалённых ПК недоступны без прав администратора (WMI/DCOM).'
    $limits += '• Текущий (активный) пользователь ПК недоступен без прав администратора; указан пользователь по учётной записи AD/имени ПК (предположительно).'
} else {
    $limits += ("• Данные о железе и текущем пользователе получены с правами администратора для {0} ПК; для остальных ПК эти поля помечены «н/д» (нет доступа/учётной записи)." -f $wmiOk)
}
if (-not $hasPhone) {
    $limits += '• Модель и серийный номер IP-телефонов скрыты за авторизацией веб-интерфейса (учётные данные не заданы).'
}
if (-not $hasMfp) {
    $limits += '• Расширенные данные МФУ из веб-интерфейса недоступны без учётных данных (использован SNMP).'
}
$limits += '• Модель и серийный номер мобильных телефонов недоступны без сопряжения (pairing).'
$limits += '• Список IP-камер регистратора находится во внутренней PoE-сети и не виден из LAN.'
foreach ($m in $limits) {
    Set-Val ($sw.Cells.Item($row, 1)) ($m)
    $sw.Range("A$row`:J$row").Merge()
    $sw.Cells.Item($row, 1).Font.Size = 10
    $sw.Cells.Item($row, 1).Font.Color = $clrRed
    $row++
}
$sw.Columns.Item(1).ColumnWidth = 34
$sw.Columns.Item(2).ColumnWidth = 10
$sw.Columns.Item(3).ColumnWidth = 22
$sw.Columns.Item(4).ColumnWidth = 14
$sw.Columns.Item(5).ColumnWidth = 14
$sw.Columns.Item(6).ColumnWidth = 14

# ===== data sheets =====
$wsPc = New-Sheet 'Компьютеры'
Add-Table -ws $wsPc `
    -title 'КОМПЬЮТЕРЫ И НОУТБУКИ' `
    -subtitle 'С учётными данными администратора данные о железе и текущем пользователе считываются напрямую с ПК (WMI). Без них пользователь определяется по имени ПК/AD, а поля помечаются «н/д».' `
    -headers @('№','IP-адрес','Имя ПК','Пользователь','Операционная система','Последний вход в AD','Модель ПК','Модель материнской платы','Процессор','ОЗУ','Накопители','Видеоадаптер','Серийный номер','MAC-адрес','Производитель (по MAC)','Примечание') `
    -rows $rowsPc `
    -widths @(4,14,20,28,32,17,30,30,34,30,34,28,22,19,24,42) `
    -textCols @(2,14) -centerCols @(1,6) | Out-Null

$wsMob = New-Sheet 'Телефоны'
Add-Table -ws $wsMob `
    -title 'МОБИЛЬНЫЕ ТЕЛЕФОНЫ' `
    -subtitle 'Модель и серийный номер мобильных устройств не передаются по сети без сопряжения — отмечены как «н/д».' `
    -headers @('№','IP-адрес','MAC-адрес','Тип устройства','Модель','Серийный номер','Примечание') `
    -rows $rowsMob `
    -widths @(4,14,20,30,30,34,58) -textCols @(2,3) -centerCols @(1) | Out-Null

$wsTel = New-Sheet 'IP-телефоны'
Add-Table -ws $wsTel `
    -title 'IP-ТЕЛЕФОНЫ' `
    -subtitle 'С учётными данными веб-интерфейса считываются модель и серийный номер; без них производитель определяется по MAC (OUI).' `
    -headers @('№','IP-адрес','MAC-адрес','Производитель','Модель','Серийный номер','Службы / порты') `
    -rows $rowsPhone `
    -widths @(4,14,20,34,34,30,30) -textCols @(2,3) -centerCols @(1) | Out-Null

$wsPrn = New-Sheet 'Принтеры и МФУ'
Add-Table -ws $wsPrn `
    -title 'ПРИНТЕРЫ И МФУ' `
    -subtitle 'Модель, серийный номер и счётчик страниц получены по SNMP v2c без авторизации.' `
    -headers @('№','IP-адрес','Имя устройства','Модель','Серийный номер','Всего страниц','MAC-адрес','Примечание') `
    -rows $rowsPrn `
    -widths @(4,14,24,26,22,14,20,34) -textCols @(2,7) -numCols @(6) -centerCols @(1) | Out-Null

$wsVid = New-Sheet 'Видеонаблюдение'
Add-Table -ws $wsVid `
    -title 'ВИДЕОНАБЛЮДЕНИЕ' `
    -subtitle 'Регистратор опрошен по протоколу SADP (без пароля). Камеры определены по WS-Discovery/UPnP.' `
    -headers @('№','Тип','Модель','Серийный номер','IP-адрес','MAC-адрес','Примечание') `
    -rows $rowsVid `
    -widths @(4,24,36,52,14,20,62) -textCols @(5,6) -centerCols @(1) | Out-Null

$wsSrv = New-Sheet 'Серверы и сеть'
Add-Table -ws $wsSrv `
    -title 'СЕРВЕРЫ, СЕТЕВОЕ ОБОРУДОВАНИЕ И СХД' `
    -subtitle 'Роли и версии ОС — из Active Directory и баннеров служб; модели NAS — по UPnP.' `
    -headers @('№','IP-адрес','Имя','Тип','Модель / ОС','MAC-адрес','Примечание') `
    -rows $rowsInfra `
    -widths @(4,14,22,28,34,20,48) -textCols @(2,6) -centerCols @(1) | Out-Null

$wsOth = New-Sheet 'Прочие устройства'
Add-Table -ws $wsOth `
    -title 'ПРОЧИЕ УСТРОЙСТВА' `
    -subtitle 'Устройства, не отнесённые к основным категориям.' `
    -headers @('№','IP-адрес','Имя','Тип','Модель','MAC-адрес','Примечание') `
    -rows $rowsOth `
    -widths @(4,14,22,34,38,20,48) -textCols @(2,6) -centerCols @(1) | Out-Null

$wsAll = New-Sheet 'Все устройства'
Add-Table -ws $wsAll `
    -title 'ВСЕ НАЙДЕННЫЕ УСТРОЙСТВА' `
    -subtitle 'Полный список активных узлов сети 192.168.1.0/24, отсортированный по IP.' `
    -headers @('№','IP-адрес','Имя','Тип','Модель','Серийный номер','ОС','Пользователь','MAC-адрес','Производитель','Открытые порты') `
    -rows $rowsAll `
    -widths @(4,14,22,28,34,42,26,28,19,24,34) -textCols @(2,6,9,11) -centerCols @(1) | Out-Null

# tab colors
$wsPc.Tab.Color = RGBv 68 114 196
$wsMob.Tab.Color = RGBv 112 173 71
$wsTel.Tab.Color = RGBv 112 173 71
$wsPrn.Tab.Color = RGBv 237 125 49
$wsVid.Tab.Color = RGBv 192 0 0
$wsSrv.Tab.Color = RGBv 91 155 213
$wsOth.Tab.Color = RGBv 127 127 127
$wsAll.Tab.Color = RGBv 31 56 100
$sw.Tab.Color = RGBv 31 56 100

$sw.Activate()

$outPath = Join-Path $OutDir 'Инвентаризация_сети_192.168.1.0.xlsx'
try {
    if (Test-Path $outPath) { Remove-Item $outPath -Force -ErrorAction Stop }
    $wb.SaveAs($outPath, 51)
} catch {
    $outPath = Join-Path $OutDir ("Инвентаризация_сети_{0}.xlsx" -f (Get-Date -Format 'yyyy-MM-dd_HH-mm'))
    $wb.SaveAs($outPath, 51)
}
$wb.Close($false)
$xl.Quit()
[System.Runtime.InteropServices.Marshal]::ReleaseComObject($xl) | Out-Null
[GC]::Collect()

Write-Host ''
Write-Host ("ИТОГО: {0} устройств  |  ПК: {1}  |  серверы/сеть: {2}  |  МФУ: {3}  |  телефоны: {4}  |  мобильные: {5}  |  видео: {6}  |  прочее: {7}" -f `
    $devices.Count, $pcs.Count, $infra.Count, $prns.Count, $phones.Count, $mobs.Count, $vids.Count, $oths.Count)
Write-Host "OK: $outPath"
