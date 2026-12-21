$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

# ---- OUI database ----
$oui = @{}
foreach ($line in Get-Content "$PSScriptRoot\manuf.txt" -Encoding UTF8) {
    if ($line.StartsWith('#') -or [string]::IsNullOrWhiteSpace($line)) { continue }
    $parts = $line -split "`t"
    if ($parts.Count -lt 2) { continue }
    $prefix = ($parts[0] -replace ':', '').ToUpper()
    $name = if ($parts.Count -ge 3 -and $parts[2]) { $parts[2] } else { $parts[1] }
    if ($prefix.Length -ge 6) {
        $key = $prefix.Substring(0, 6)
        if (-not $oui.ContainsKey($key)) { $oui[$key] = $name }
    }
}

$hosts = Get-Content "$PSScriptRoot\hosts.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$snmp = @{}
if (Test-Path "$PSScriptRoot\snmp.json") {
    foreach ($s in (Get-Content "$PSScriptRoot\snmp.json" -Raw -Encoding UTF8 | ConvertFrom-Json)) { $snmp[$s.ip] = $s }
}
$ad = @{}
foreach ($c in (Get-Content "$PSScriptRoot\ad-computers.json" -Raw -Encoding UTF8 | ConvertFrom-Json)) { $ad[$c.name.ToUpper()] = $c }

foreach ($h in $hosts) {
    $vendor = ''
    if ($h.mac) {
        $key = ($h.mac -replace ':', '').ToUpper().Substring(0, 6)
        $vendor = $oui[$key]
    }
    # PTR
    $ptr = ''
    try {
        $r = Resolve-DnsName -Name ("{0}.in-addr.arpa" -f (($h.ip -split '\.')[-1..0] -join '.')) -Type PTR -DnsOnly -ErrorAction Stop
        $ptr = ($r | Where-Object { $_.Type -eq 'PTR' } | Select-Object -First 1).NameHost
    } catch {}
    $h | Add-Member -NotePropertyName vendor -NotePropertyValue $vendor -Force
    $h | Add-Member -NotePropertyName ptr -NotePropertyValue $ptr -Force
    $short = ($h.name -split '\.')[0]
    $adrec = $ad[$short.ToUpper()]
    $h | Add-Member -NotePropertyName ados -NotePropertyValue ($adrec.os) -Force
    $h | Add-Member -NotePropertyName adlast -NotePropertyValue ($adrec.lastlogon) -Force
    $s = $snmp[$h.ip]
    $h | Add-Member -NotePropertyName prtmodel -NotePropertyValue ($s.hrdescr) -Force
    $h | Add-Member -NotePropertyName prtserial -NotePropertyValue ($s.serial) -Force
}
$hosts | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\hosts2.json"
$hosts | Select-Object ip, name, mac, vendor, ptr, ports, ados | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
