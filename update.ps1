param([string]$OutDir = $PSScriptRoot)

$ErrorActionPreference = 'Continue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$ProgressPreference = 'SilentlyContinue'

$work = $PSScriptRoot
$OutDir = [IO.Path]::GetFullPath($OutDir)
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

$logPath = Join-Path $OutDir 'обновление-инвентаризации.log'
try { Start-Transcript -Path $logPath -Force | Out-Null } catch {}

function Step([string]$title, [string]$script) {
    Write-Host ''
    Write-Host ('=' * 70)
    Write-Host ("  " + $title)
    Write-Host ('=' * 70)
    $path = Join-Path $work $script
    if (-not (Test-Path $path)) {
        Write-Host ("[!] Пропуск: не найден {0}" -f $path) -ForegroundColor Yellow
        return $false
    }
    try {
        & $path
        return $true
    } catch {
        Write-Host ("[!] Ошибка в {0}: {1}" -f $script, $_.Exception.Message) -ForegroundColor Yellow
        return $false
    }
}

function Mode([string]$u) {
    if ($u) { return "задано ($u)" }
    return 'не задано'
}

# Normalize bare domain login to DOMAIN\user
if ($env:INV_DOMAIN_USER -and $env:INV_DOMAIN_USER -notmatch '[\\@]') {
    $dom = 'example'
    try {
        $adFile = Join-Path $work 'ad-computers.json'
        if (Test-Path $adFile) {
            $arr = @(Get-Content $adFile -Raw -Encoding UTF8 | ConvertFrom-Json)
            $suffixes = @($arr | Where-Object { $_.dns -match '\.' } | ForEach-Object { ($_.dns -split '\.', 2)[1] } |
                Group-Object | Sort-Object Count -Descending | Select-Object -First 1)
            if ($suffixes.Count -gt 0) { $dom = ($suffixes[0].Name -split '\.')[0] }
        }
    } catch {}
    $env:INV_DOMAIN_USER = "$dom\$($env:INV_DOMAIN_USER)"
}

Write-Host ''
Write-Host '  ОБНОВЛЕНИЕ ИНВЕНТАРИЗАЦИИ ЛОКАЛЬНОЙ СЕТИ 192.168.1.0/24' -ForegroundColor Cyan
Write-Host ("  Старт: {0}" -f (Get-Date -Format 'dd.MM.yyyy HH:mm:ss'))
Write-Host ("  Рабочая папка: {0}" -f $work)
Write-Host ("  Результат:     {0}" -f $OutDir)
Write-Host ''
Write-Host '  Учётные данные:'
Write-Host ("    локальный админ : {0}" -f (Mode $env:INV_LOCAL_USER))
Write-Host ("    доменный админ  : {0}" -f (Mode $env:INV_DOMAIN_USER))
Write-Host ("    IP-телефоны     : {0}" -f (Mode $env:INV_PHONE_USER))
Write-Host ("    МФУ / принтеры  : {0}" -f (Mode $env:INV_MFP_USER))

Step 'ШАГ 1/8. Сканирование сети (ICMP/TCP, имена, MAC)' 'scan2.ps1' | Out-Null
Step 'ШАГ 2/8. Чтение Active Directory' 'ad-dump.ps1' | Out-Null
Step 'ШАГ 3/8. Опрос принтеров и МФУ (SNMP)' 'collect-snmp.ps1' | Out-Null
Step 'ШАГ 4/8. Сбор данных с ПК (WMI/DCOM)' 'wmi-collect.ps1' | Out-Null
Step 'ШАГ 5/8. Обогащение данных (OUI, DNS, AD)' 'annotate.ps1' | Out-Null

Step 'ШАГ 6/8. Видеонаблюдение и NAS (SSDP/WS-Discovery/SADP)' 'ssdp.ps1' | Out-Null
Step '' 'wsd.ps1' | Out-Null
Step '' 'sadp.ps1' | Out-Null

Step 'ШАГ 7/8. Веб-интерфейсы телефонов и МФУ' 'web-collect.ps1' | Out-Null

Write-Host ''
Write-Host ('=' * 70)
Write-Host '  ШАГ 8/8. Формирование файла Excel'
Write-Host ('=' * 70)
$ok = $false
try {
    & (Join-Path $work 'build-report-dynamic.ps1') -OutDir $OutDir
    $ok = $true
} catch {
    Write-Host ("[!] Не удалось сформировать отчёт: {0}" -f $_.Exception.Message) -ForegroundColor Red
}

$file = $null
if ($ok) {
    $file = Get-ChildItem $OutDir -Filter 'Инвентаризация*.xlsx' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
}
Write-Host ''
if ($ok -and $file) {
    Write-Host ("ГОТОВО: {0}" -f $file.FullName) -ForegroundColor Green
    Write-Host ("Размер: {0:N0} байт" -f $file.Length)
} else {
    Write-Host 'Отчёт не сформирован. Подробности выше и в логе.' -ForegroundColor Red
}
try { Stop-Transcript | Out-Null } catch {}
