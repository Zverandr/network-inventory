$ErrorActionPreference = 'SilentlyContinue'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$dc = if ($env:INV_DC) { $env:INV_DC } else { '192.168.1.10' }
$bindUser = $env:INV_DOMAIN_USER
$bindPass = $env:INV_DOMAIN_PASS
$root = $null
$authMode = 'анонимный'

if ($bindUser) {
    try {
        $root = New-Object System.DirectoryServices.DirectoryEntry("LDAP://$dc", $bindUser, $bindPass, [System.DirectoryServices.AuthenticationTypes]::Secure)
        $null = $root.NativeObject
        $authMode = "аутентифицированный ($bindUser)"
    } catch {
        $root = $null
        Write-Host ("[!] AD: не удалось войти как {0}: {1}" -f $bindUser, $_.Exception.Message)
    }
}
if (-not $root) {
    $root = New-Object System.DirectoryServices.DirectoryEntry("LDAP://$dc")
}
Write-Host ("[*] AD: режим — {0}" -f $authMode)

# ---------- computers ----------
$searcher = New-Object System.DirectoryServices.DirectorySearcher($root)
$searcher.Filter = '(objectClass=computer)'
$searcher.PageSize = 1000
$props = @('name','dNSHostName','operatingSystem','operatingSystemVersion','description','lastLogonTimestamp','whenCreated','userAccountControl','operatingSystemServicePack','location')
foreach ($p in $props) { [void]$searcher.PropertiesToLoad.Add($p) }
$res = $searcher.FindAll()
$comps = @()
foreach ($r in $res) {
    $p = $r.Properties
    $comps += [pscustomobject]@{
        name = $p['name'][0]
        dns  = $p['dnshostname'][0]
        os   = $p['operatingsystem'][0]
        osver = $p['operatingsystemversion'][0]
        desc = $p['description'][0]
        lastlogon = if ($p['lastlogontimestamp'][0]) { [DateTime]::FromFileTime($p['lastlogontimestamp'][0]).ToString('yyyy-MM-dd HH:mm') } else { '' }
        created = if ($p['whencreated'][0]) { $p['whencreated'][0].ToString('yyyy-MM-dd') } else { '' }
        enabled = -not (([int]$p['useraccountcontrol'][0]) -band 2)
    }
}
$comps | ConvertTo-Json -Depth 3 | Out-File -Encoding utf8 "$PSScriptRoot\ad-computers.json"
Write-Host ("[*] AD computers: {0}" -f $comps.Count)

# ---------- users ----------
$s2 = New-Object System.DirectoryServices.DirectorySearcher($root)
$s2.Filter = '(&(objectCategory=person)(objectClass=user)(samaccountname=*))'
$s2.PageSize = 2000
$uprops = @('samaccountname','displayname','department','title','mail','telephonenumber','mobile','description',
            'physicaldeliveryofficename','company','useraccountcontrol','lastlogontimestamp','distinguishedname','manager')
foreach ($p in $uprops) { [void]$s2.PropertiesToLoad.Add($p) }
$res2 = $s2.FindAll()

$raw = @()
$dnMap = @{}
foreach ($r in $res2) {
    $p = $r.Properties
    $dn = [string]$p['distinguishedname'][0]
    $fio = [string]$p['displayname'][0]
    if ($dn) { $dnMap[$dn.ToLower()] = $fio }
    $raw += [pscustomobject]@{
        login = $p['samaccountname'][0]
        fio   = $fio
        dept  = $p['department'][0]
        title = $p['title'][0]
        mail  = $p['mail'][0]
        phone = $p['telephonenumber'][0]
        mobile = $p['mobile'][0]
        desc  = $p['description'][0]
        office = $p['physicaldeliveryofficename'][0]
        company = $p['company'][0]
        managerDn = [string]$p['manager'][0]
        enabled = -not (([int]$p['useraccountcontrol'][0]) -band 2)
        lastlogon = if ($p['lastlogontimestamp'][0]) { [DateTime]::FromFileTime($p['lastlogontimestamp'][0]).ToString('yyyy-MM-dd HH:mm') } else { '' }
    }
}
$users = @()
foreach ($u in $raw) {
    $mgr = ''
    if ($u.managerDn) { $mgr = $dnMap[$u.managerDn.ToLower()] }
    $users += [pscustomobject]@{
        login = $u.login; fio = $u.fio; dept = $u.dept; title = $u.title
        mail = $u.mail; phone = $u.phone; mobile = $u.mobile; desc = $u.desc
        office = $u.office; company = $u.company; manager = $mgr
        enabled = $u.enabled; lastlogon = $u.lastlogon
    }
}
$users | ConvertTo-Json -Depth 3 | Out-File -Encoding utf8 "$PSScriptRoot\ad-users.json"
Write-Host ("[*] AD users: {0} (включённых: {1})" -f $users.Count, @($users | Where-Object { $_.enabled }).Count)
$comps | Format-Table name,os,lastlogon,desc -AutoSize | Out-String -Width 250 | Write-Host
