$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
[System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
[System.Net.ServicePointManager]::SecurityProtocol = 'Tls12,Tls11,Tls'

# ---------- SSDP M-SEARCH ----------
$results = @{}
$udp = New-Object System.Net.Sockets.UdpClient
$udp.Client.ReceiveTimeout = 500
$udp.Client.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket, [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
$msg = "M-SEARCH * HTTP/1.1`r`nHOST: 239.255.255.250:1900`r`nMAN: `"ssdp:discover`"`r`nMX: 2`r`nST: ssdp:all`r`nUSER-AGENT: Windows/10 UPnP/1.1`r`n`r`n"
$bytes = [Text.Encoding]::ASCII.GetBytes($msg)
foreach ($n in 1..3) {
    [void]$udp.Send($bytes, $bytes.Length, (New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse('239.255.255.250'), 1900)))
}
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 6000) {
    try {
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $data = $udp.Receive([ref]$ep)
        if ($data) {
            $txt = [Text.Encoding]::UTF8.GetString($data)
            $hdr = @{}
            foreach ($line in ($txt -split "`r`n")) {
                if ($line -match '^([A-Za-z\-]+):\s*(.+)$') { $hdr[$matches[1].ToUpper()] = $matches[2].Trim() }
            }
            $key = "$($ep.Address)|$($hdr['USN'])|$($hdr['ST'])"
            if (-not $results.ContainsKey($key)) {
                $results[$key] = [pscustomobject]@{ ip = $ep.Address.ToString(); usn = $hdr['USN']; st = $hdr['ST']; server = $hdr['SERVER']; location = $hdr['LOCATION'] }
            }
        }
    } catch {}
}
$udp.Close()
Write-Host ("[*] SSDP responses: {0}" -f $results.Count)

# ---------- UPnP description ----------
function Get-UpnpDesc {
    param([string]$Url)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Timeout = 5000
        $resp = $req.GetResponse()
        $sr = New-Object IO.StreamReader($resp.GetResponseStream())
        $xml = $sr.ReadToEnd(); $sr.Close()
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($xml)
        $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
        $ns.AddNamespace('d', 'urn:schemas-upnp-org:device-1-0')
        $dev = $doc.SelectSingleNode('//d:device', $ns)
        if (-not $dev) { $dev = $doc.SelectSingleNode('//device') }
        return [pscustomobject]@{
            friendly = $dev.friendlyName
            manufacturer = $dev.manufacturer
            model = $dev.modelName
            modelNumber = $dev.modelNumber
            serial = $dev.serialNumber
            deviceType = $dev.deviceType
            url = $Url
        }
    } catch { return [pscustomobject]@{ friendly = ''; manufacturer = ''; model = ''; modelNumber = ''; serial = ''; deviceType = ''; url = $Url; error = $_.Exception.Message } }
}

$descCache = @{}
$devices = @()
foreach ($r in $results.Values) {
    if (-not $r.location) { continue }
    $loc = $r.location
    if (-not $descCache.ContainsKey($loc)) { $descCache[$loc] = Get-UpnpDesc -Url $loc }
    $d = $descCache[$loc]
    $devices += [pscustomobject]@{ ip = $r.ip; st = $r.st; server = $r.server; location = $loc; friendly = $d.friendly; manufacturer = $d.manufacturer; model = $d.model; modelNumber = $d.modelNumber; serial = $d.serial; deviceType = $d.deviceType }
}
$devices | Sort-Object ip | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 "$PSScriptRoot\ssdp.json"
$devices | Sort-Object ip | Select-Object ip, server, manufacturer, model, modelNumber, serial, friendly | Format-Table -AutoSize | Out-String -Width 300 | Write-Host
