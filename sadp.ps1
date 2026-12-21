$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$probe = '<?xml version="1.0" encoding="utf-8"?><Probe><Uuid>5A1B2C3D4E5F6071</Uuid><Types>inquiry</Types></Probe>'
$bytes = [Text.Encoding]::UTF8.GetBytes($probe)
$udp = New-Object System.Net.Sockets.UdpClient
$udp.Client.ReceiveTimeout = 800
$udp.EnableBroadcast = $true
$udp.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
$targets = @('239.255.255.250', '255.255.255.255', '192.168.1.255')
foreach ($t in $targets) {
    try { [void]$udp.Send($bytes, $bytes.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($t), 37020))) } catch { Write-Host "send $t failed: $($_.Exception.Message)" }
}
$resp = @{}
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 6000) {
    try {
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $data = $udp.Receive([ref]$remote)
        if ($data) { $resp[$remote.Address.ToString()] = [Text.Encoding]::UTF8.GetString($data) }
    } catch {}
}
$udp.Close()
Write-Host ("[*] SADP responses: {0}" -f $resp.Count)
foreach ($ip in $resp.Keys) {
    "===== $ip"
    $resp[$ip]
}
$resp.GetEnumerator() | ForEach-Object { [pscustomobject]@{ ip = $_.Key; raw = $_.Value } } | ConvertTo-Json -Depth 3 | Out-File -Encoding utf8 "$PSScriptRoot\sadp.json"
