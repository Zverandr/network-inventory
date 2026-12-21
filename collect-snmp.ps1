$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
. "$PSScriptRoot\snmp.ps1"

$hosts = Get-Content "$PSScriptRoot\hosts.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$oids = @(
    '1.3.6.1.2.1.1.1.0',        # sysDescr
    '1.3.6.1.2.1.1.5.0',        # sysName
    '1.3.6.1.2.1.1.6.0',        # sysLocation
    '1.3.6.1.2.1.1.4.0',        # sysContact
    '1.3.6.1.2.1.1.2.0',        # sysObjectID
    '1.3.6.1.2.1.1.3.0',        # uptime
    '1.3.6.1.2.1.25.3.2.1.3.1', # hrDeviceDescr
    '1.3.6.1.2.1.43.5.1.1.16.1',# prtGeneralPrinterName
    '1.3.6.1.2.1.43.5.1.1.17.1',# prtGeneralSerialNumber
    '1.3.6.1.2.1.43.10.2.1.4.1.1', # prtMarkerLifeCount
    '1.3.6.1.2.1.25.3.2.1.5.1', # hrDeviceStatus
    '1.3.6.1.2.1.43.11.1.1.6.1.1', # supplies desc 1
    '1.3.6.1.2.1.43.11.1.1.9.1.1', # supplies level 1
    '1.3.6.1.2.1.43.11.1.1.6.1.2',
    '1.3.6.1.2.1.43.11.1.1.9.1.2',
    '1.3.6.1.2.1.43.11.1.1.6.1.3',
    '1.3.6.1.2.1.43.11.1.1.9.1.3',
    '1.3.6.1.2.1.43.11.1.1.6.1.4',
    '1.3.6.1.2.1.43.11.1.1.9.1.4',
    '1.3.6.1.2.1.43.11.1.1.6.1.5',
    '1.3.6.1.2.1.43.11.1.1.9.1.5'
)
$out = @()
$i = 0
foreach ($h in $hosts) {
    $i++
    Write-Progress -Activity 'SNMP' -Status $h.ip -PercentComplete ($i * 100 / $hosts.Count)
    $probe = Invoke-SnmpGet -IP $h.ip -Oids @('1.3.6.1.2.1.1.1.0') -TimeoutMs 700
    if ($probe -and -not $probe.__error) {
        $full = Invoke-SnmpGet -IP $h.ip -Oids $oids -TimeoutMs 1200
        $obj = [ordered]@{ ip = $h.ip; mac = $h.mac; sysdescr = $full.'1.3.6.1.2.1.1.1.0'; sysname = $full.'1.3.6.1.2.1.1.5.0'; syslocation = $full.'1.3.6.1.2.1.1.6.0'; syscontact = $full.'1.3.6.1.2.1.1.4.0'; sysObjectID = $full.'1.3.6.1.2.1.1.2.0'; uptime = $full.'1.3.6.1.2.1.1.3.0'; hrdescr = $full.'1.3.6.1.2.1.25.3.2.1.3.1'; prtname = $full.'1.3.6.1.2.1.43.5.1.1.16.1'; serial = $full.'1.3.6.1.2.1.43.5.1.1.17.1'; pages = $full.'1.3.6.1.2.1.43.10.2.1.4.1.1'; status = $full.'1.3.6.1.2.1.25.3.2.1.5.1'; supplies = @() }
        for ($k = 1; $k -le 5; $k++) {
            $d = $full["1.3.6.1.2.1.43.11.1.1.6.1.$k"]
            $l = $full["1.3.6.1.2.1.43.11.1.1.9.1.$k"]
            if ($d) { $obj.supplies += "$d=$l" }
        }
        $out += [pscustomobject]$obj
        Write-Host ("[SNMP] {0} {1} {2}" -f $h.ip, $obj.sysdescr, $obj.serial)
    }
}
$out | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\snmp.json"
Write-Host ("[*] SNMP devices: {0}" -f $out.Count)
