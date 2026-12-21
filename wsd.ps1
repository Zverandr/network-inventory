$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$msgId = [guid]::NewGuid().ToString()
$probe = @"
<?xml version="1.0" encoding="UTF-8"?>
<e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope" xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
<e:Header><w:MessageID>uuid:$msgId</w:MessageID><w:To e:mustUnderstand="true">urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To><w:Action e:mustUnderstand="true">http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action></e:Header>
<e:Body><d:Probe><d:Types>dn:NetworkVideoTransmitter</d:Types></d:Probe></e:Body></e:Envelope>
"@
$bytes = [Text.Encoding]::UTF8.GetBytes($probe)
$udp = New-Object System.Net.Sockets.UdpClient
$udp.Client.ReceiveTimeout = 500
$udp.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
$ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse('239.255.255.250'), 3702)
[void]$udp.Send($bytes, $bytes.Length, $ep)
$seen = @{}
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 6000) {
    try {
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $data = $udp.Receive([ref]$remote)
        if ($data) { $seen[$remote.Address.ToString()] = [Text.Encoding]::UTF8.GetString($data) }
    } catch {}
}
$udp.Close()
Write-Host ("[*] WS-Discovery devices: {0}" -f $seen.Count)
$out = @()
foreach ($ip in $seen.Keys) {
    $x = $seen[$ip]
    $scopes = [regex]::Matches($x, '<[^>]*Scopes[^>]*>(.*?)</[^>]*Scopes>', 'Singleline') | ForEach-Object { $_.Groups[1].Value }
    $xaddrs = [regex]::Matches($x, '<[^>]*XAddrs[^>]*>(.*?)</[^>]*XAddrs>', 'Singleline') | ForEach-Object { $_.Groups[1].Value }
    $types = [regex]::Matches($x, '<[^>]*Types[^>]*>(.*?)</[^>]*Types>', 'Singleline') | ForEach-Object { $_.Groups[1].Value }
    $out += [pscustomobject]@{ ip = $ip; scopes = ($scopes -join ' '); xaddrs = ($xaddrs -join ' '); types = ($types -join ' ') }
    "=== $ip"
    "  XAddrs: $($xaddrs -join ' ')"
    ($scopes -join ' ') -split ' ' | Where-Object { $_ } | ForEach-Object { "  $_" }
}
$out | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\wsd.json"
