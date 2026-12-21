function Get-BerLen([int]$n) {
    if ($n -lt 128) { return ,([byte[]]@([byte]$n)) }
    $b = [BitConverter]::GetBytes([int]$n); [array]::Reverse($b)
    $i = 0; while ($i -lt $b.Length -and $b[$i] -eq 0) { $i++ }
    $b = $b[$i..($b.Length - 1)]
    return ,([byte[]](@([byte](0x80 -bor $b.Length)) + $b))
}
function New-Tlv([byte]$tag, [byte[]]$val) {
    $out = New-Object System.Collections.Generic.List[byte]
    $out.Add($tag)
    $out.AddRange([byte[]](Get-BerLen $val.Length))
    $out.AddRange([byte[]]$val)
    return ,([byte[]]$out.ToArray())
}
function Join-Bytes([object[]]$arrays) {
    $out = New-Object System.Collections.Generic.List[byte]
    foreach ($a in $arrays) { $out.AddRange([byte[]]$a) }
    return ,([byte[]]$out.ToArray())
}
function ConvertTo-OidBytes([string]$oid) {
    $p = $oid.Split('.') | ForEach-Object { [int]$_ }
    $out = New-Object System.Collections.Generic.List[byte]
    $out.Add([byte]($p[0] * 40 + $p[1]))
    for ($i = 2; $i -lt $p.Count; $i++) {
        $v = $p[$i]
        if ($v -lt 128) { $out.Add([byte]$v) }
        else {
            $tmp = New-Object System.Collections.Generic.List[byte]
            while ($v -gt 0) { $tmp.Insert(0, [byte]($v -band 0x7f)); $v = $v -shr 7 }
            for ($j = 0; $j -lt $tmp.Count - 1; $j++) { $tmp[$j] = $tmp[$j] -bor 0x80 }
            $out.AddRange($tmp)
        }
    }
    return ,([byte[]]$out.ToArray())
}
function Read-Tlv {
    param([byte[]]$Data, [ref]$Pos)
    $tag = $Data[$Pos.Value]; $Pos.Value++
    $l = [int]$Data[$Pos.Value]; $Pos.Value++
    if ($l -band 0x80) {
        $n = $l -band 0x7f; $l = 0
        for ($i = 0; $i -lt $n; $i++) { $l = ($l -shl 8) -bor $Data[$Pos.Value]; $Pos.Value++ }
    }
    $start = $Pos.Value
    $val = New-Object byte[] $l
    if ($l -gt 0) { [Array]::Copy($Data, $start, $val, 0, $l) }
    $Pos.Value += $l
    return [pscustomobject]@{ tag = $tag; value = $val; start = $start }
}
function ConvertFrom-Counter([byte[]]$v) {
    $shift = 0; $acc = [uint64]0
    foreach ($b in $v) { $acc = $acc -bor ([uint64]$b -shl $shift); $shift += 8 }
    return $acc
}
function Invoke-SnmpGet {
    param([string]$IP, [string[]]$Oids, [string]$Community = 'public', [int]$TimeoutMs = 900)
    $vb = New-Object System.Collections.Generic.List[byte]
    foreach ($oid in $Oids) {
        $inner = Join-Bytes @((New-Tlv 0x06 (ConvertTo-OidBytes $oid)), (New-Tlv 0x05 ([byte[]]@())))
        $vb.AddRange((New-Tlv 0x30 $inner))
    }
    $reqId = Get-Random -Minimum 1000 -Maximum 999999
    $pduVal = Join-Bytes @(
        (New-Tlv 0x02 ([BitConverter]::GetBytes([int]$reqId))),
        (New-Tlv 0x02 ([byte[]]@(0))),
        (New-Tlv 0x02 ([byte[]]@(0))),
        (New-Tlv 0x30 $vb.ToArray())
    )
    $msg = New-Tlv 0x30 (Join-Bytes @(
        (New-Tlv 0x02 ([byte[]]@(1))),
        (New-Tlv 0x04 ([Text.Encoding]::ASCII.GetBytes($Community))),
        (New-Tlv 0xA0 $pduVal)
    ))
    $udp = New-Object System.Net.Sockets.UdpClient
    $result = @{}
    try {
        $udp.Client.ReceiveTimeout = $TimeoutMs
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($IP), 161)
        [void]$udp.Send($msg, $msg.Length, $ep)
        $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$remote)
        if (-not $resp) { return $null }
        $pos = 0
        $top = Read-Tlv $resp ([ref]$pos)
        $outer = @(); $q = 0
        while ($q -lt $top.value.Length) { $outer += (Read-Tlv $top.value ([ref]$q)) }
        $pdu = $outer[2]
        $pq = 0; $children = @()
        while ($pq -lt $pdu.value.Length) { $children += (Read-Tlv $pdu.value ([ref]$pq)) }
        $errStatus = ConvertFrom-Counter $children[1].value
        if ($errStatus -ne 0) { return [pscustomobject]@{ __error = $errStatus } }
        $vbl = $children[3]
        $vq = 0; $idx = 0
        while ($vq -lt $vbl.value.Length) {
            $bind = Read-Tlv $vbl.value ([ref]$vq)
            $bq = 0; $bt = @()
            while ($bq -lt $bind.value.Length) { $bt += (Read-Tlv $bind.value ([ref]$bq)) }
            $val = $bt[1]
            $text = $null
            switch ($val.tag) {
                0x04 { $text = [Text.Encoding]::UTF8.GetString($val.value).Trim([char]0) }
                0x02 { $u = ConvertFrom-Counter $val.value; $text = $u.ToString() }
                0x06 { $text = ($val.value | ForEach-Object { $_.ToString() }) -join '.' }
                0x41 { $text = (ConvertFrom-Counter $val.value).ToString() }
                0x42 { $text = (ConvertFrom-Counter $val.value).ToString() }
                0x43 { $text = [TimeSpan]::FromMilliseconds([double](ConvertFrom-Counter $val.value) / 100).ToString() }
                0x44 { $text = [BitConverter]::ToString($val.value) }
                default { $text = [Text.Encoding]::UTF8.GetString($val.value) }
            }
            $result[$Oids[$idx]] = $text
            $idx++
        }
    } catch { $script:snmpErr = $_.Exception.Message; return $null } finally { $udp.Close() }
    return [pscustomobject]$result
}
