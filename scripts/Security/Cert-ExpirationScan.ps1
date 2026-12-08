# NAME: 📜 Certificate Expiration Scanner
# DESCRIPTION: Find expiring/expired certs in local and remote stores, IIS bindings, DC LDAPS, RDP/SQL/Exchange; export CSV/HTML
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 96) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 96) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }

$WarnDays = Read-Host "Warning window in days (30/60/90) [90]"
if ($WarnDays -notmatch '^\d+$') { $WarnDays = 90 } else { $WarnDays = [int]$WarnDays }
$IncludeRoot = Confirm-YN "Include Root/CA stores? (they contain many long-lived Microsoft roots)"

$Results = New-Object System.Collections.ArrayList

function Get-Status([int]$days) {
    if ($days -lt 0) { 'EXPIRED' } elseif ($days -le 30) { 'CRITICAL' } elseif ($days -le 60) { 'WARNING' } elseif ($days -le $WarnDays) { 'NOTICE' } else { 'OK' }
}
function Get-SANs($cert) {
    $ext = $cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' }
    if ($ext) { return ($ext.Format($false) -replace 'DNS Name=', '' ) } else { return '' }
}
function Add-Cert($server, $store, $cert, $source) {
    $days = [int][math]::Floor(($cert.NotAfter - (Get-Date)).TotalDays)
    [void]$Results.Add([pscustomobject]@{
        Server = $server; Store = $store; Source = $source
        Subject = ($cert.Subject -replace '^CN=', '' -split ',')[0]; Issuer = ($cert.Issuer -replace '^CN=', '' -split ',')[0]
        Expires = $cert.NotAfter.ToString('yyyy-MM-dd'); DaysLeft = $days; Status = Get-Status $days
        Thumbprint = $cert.Thumbprint; SANs = (Get-SANs $cert); HasPrivateKey = $cert.HasPrivateKey
    })
}

# Remote-capable store reader: returns plain objects with the cert raw bytes so we can rebuild X509 locally
$storeReader = {
    param($stores)
    foreach ($s in $stores) {
        Get-ChildItem "Cert:\LocalMachine\$s" -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{ Store = $s; Raw = $_.RawData; HasPK = $_.HasPrivateKey } }
    }
}
function Scan-Stores($server) {
    $stores = @('My', 'WebHosting', 'Remote Desktop'); if ($IncludeRoot) { $stores += 'Root', 'CA' }
    $isLocal = ($server -eq $env:COMPUTERNAME -or $server -eq 'localhost')
    $items = if ($isLocal) { & $storeReader $stores } else { Invoke-Command -ComputerName $server -ScriptBlock $storeReader -ArgumentList (, $stores) -ErrorAction Stop }
    foreach ($i in $items) {
        $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(, [byte[]]$i.Raw)
        Add-Cert $server $i.Store $c 'Store'
        $Results[$Results.Count - 1].HasPrivateKey = $i.HasPK
    }
}

function Get-RemoteTlsCert($hostName, $port) {
    $tcp = New-Object Net.Sockets.TcpClient
    try {
        if (-not $tcp.BeginConnect($hostName, $port, $null, $null).AsyncWaitHandle.WaitOne(3000)) { return $null }
        $ssl = New-Object Net.Security.SslStream($tcp.GetStream(), $false, ({ $true }))
        $ssl.AuthenticateAsClient($hostName)
        $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
        $ssl.Dispose(); return $c
    } catch { return $null } finally { $tcp.Close() }
}

function Step-Local {
    Write-Section "1. LOCAL MACHINE STORES"
    Scan-Stores $env:COMPUTERNAME
    Write-Host "  $(@($Results | Where-Object Server -eq $env:COMPUTERNAME).Count) certificate(s) read." -ForegroundColor DarkGray
}

function Step-IIS {
    Write-Section "2. IIS HTTPS BINDINGS"
    if (-not (Get-Service W3SVC -ErrorAction SilentlyContinue)) { Write-Host "  IIS not installed." -ForegroundColor DarkGray; return }
    try {
        Import-Module WebAdministration -ErrorAction Stop
        $b = Get-ChildItem IIS:\SslBindings -ErrorAction Stop
        foreach ($x in $b) {
            if (-not $x.Thumbprint) { continue }
            $c = Get-ChildItem "Cert:\LocalMachine\$($x.Store)\$($x.Thumbprint)" -ErrorAction SilentlyContinue
            $label = "{0}:{1} {2}" -f $x.IPAddress, $x.Port, $x.Host
            if ($c) { Add-Cert $env:COMPUTERNAME $x.Store $c "IIS $label"; Write-Host "  $label -> $($c.Subject) ($($c.NotAfter.ToString('yyyy-MM-dd')))" }
            else { Write-Host "  $label -> thumbprint $($x.Thumbprint) NOT FOUND in store" -ForegroundColor Red }
        }
    } catch { Write-Host "  Could not read IIS bindings: $($_.Exception.Message)" -ForegroundColor Yellow }
}

function Step-LDAPS {
    Write-Section "3. DOMAIN CONTROLLER LDAPS (636)"
    $dcs = @()
    try { $dcs = @((Get-ADDomainController -Filter * -ErrorAction Stop).HostName) } catch {
        $dom = (Get-CimInstance Win32_ComputerSystem).Domain
        $dcs = @(Resolve-DnsName "_ldap._tcp.dc._msdcs.$dom" -Type SRV -ErrorAction SilentlyContinue | Where-Object Type -eq 'SRV' | ForEach-Object NameTarget) }
    if (-not $dcs) { Write-Host "  No DCs found (not domain-joined?)." -ForegroundColor DarkGray; return }
    foreach ($dc in $dcs) {
        $c = Get-RemoteTlsCert $dc 636
        if ($c) { Add-Cert ($dc -split '\.')[0] 'LDAPS' $c 'LDAPS:636'; Write-Host "  $dc : $($c.Subject) expires $($c.NotAfter.ToString('yyyy-MM-dd'))" }
        else { Write-Host "  $dc : no LDAPS certificate / port 636 closed" -ForegroundColor Yellow }
    }
}

function Step-Remote {
    Write-Section "4. REMOTE SERVER SCAN"
    $inp = Read-Host "  Servers (comma-separated), 'AD' = all enabled Windows Servers in AD, blank = skip"
    if (-not $inp) { return }
    $servers = if ($inp -eq 'AD') {
        try { @(Get-ADComputer -Filter "OperatingSystem -like '*Server*' -and Enabled -eq 'True'" -ErrorAction Stop | ForEach-Object DNSHostName) } catch { Write-Host "  AD query failed: $($_.Exception.Message)" -ForegroundColor Red; @() }
    } else { @($inp -split '\s*,\s*' | Where-Object { $_ }) }
    Write-Host "  Scanning $($servers.Count) server(s)..." -ForegroundColor DarkGray
    foreach ($s in $servers) {
        if (-not (Test-Connection -ComputerName $s -Count 1 -Quiet)) { Write-Host "  $s : unreachable" -ForegroundColor Red; continue }
        try { $before = $Results.Count; Scan-Stores $s; Write-Host "  $s : $($Results.Count - $before) cert(s)" -ForegroundColor Green }
        catch { Write-Host "  $s : $($_.Exception.Message)" -ForegroundColor Red }
    }
}

function Step-Services {
    Write-Section "5. SERVICE CERTIFICATES (RDP / SQL Server / Exchange)"
    # RDP
    try {
        $rdp = Get-CimInstance -Namespace root\cimv2\TerminalServices -ClassName Win32_TSGeneralSetting -Filter "TerminalName='RDP-tcp'" -ErrorAction Stop
        $c = Get-ChildItem "Cert:\LocalMachine\Remote Desktop\$($rdp.SSLCertificateSHA1Hash)", "Cert:\LocalMachine\My\$($rdp.SSLCertificateSHA1Hash)" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { Add-Cert $env:COMPUTERNAME 'Service' $c 'RDP'; Write-Host "  RDP  : $($c.Subject) expires $($c.NotAfter.ToString('yyyy-MM-dd'))" } else { Write-Host "  RDP  : thumbprint $($rdp.SSLCertificateSHA1Hash) not in store" -ForegroundColor Yellow }
    } catch { Write-Host "  RDP  : not available" -ForegroundColor DarkGray }
    # SQL Server instances
    $inst = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction SilentlyContinue
    if ($inst) {
        foreach ($p in $inst.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) {
            $tp = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$($p.Value)\MSSQLServer\SuperSocketNetLib" -ErrorAction SilentlyContinue).Certificate
            if ($tp) { $c = Get-ChildItem "Cert:\LocalMachine\My\$tp" -ErrorAction SilentlyContinue
                if ($c) { Add-Cert $env:COMPUTERNAME 'Service' $c "SQL $($p.Name)"; Write-Host "  SQL $($p.Name) : $($c.Subject) expires $($c.NotAfter.ToString('yyyy-MM-dd'))" } }
            else { Write-Host "  SQL $($p.Name) : no explicit certificate (self-signed at startup)" -ForegroundColor DarkGray }
        }
    } else { Write-Host "  SQL  : not installed" -ForegroundColor DarkGray }
    # Exchange
    if (Get-Service MSExchangeServiceHost -ErrorAction SilentlyContinue) {
        try {
            if (-not (Get-Command Get-ExchangeCertificate -ErrorAction SilentlyContinue)) { Add-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction Stop }
            foreach ($x in Get-ExchangeCertificate) { $c = Get-ChildItem "Cert:\LocalMachine\My\$($x.Thumbprint)" -ErrorAction SilentlyContinue
                if ($c) { Add-Cert $env:COMPUTERNAME 'Service' $c "Exchange ($($x.Services))"; Write-Host "  Exchange [$($x.Services)] : $($c.Subject)" } }
        } catch { Write-Host "  Exchange: present but cmdlets unavailable ($($_.Exception.Message))" -ForegroundColor Yellow }
    } else { Write-Host "  Exchange: not installed" -ForegroundColor DarkGray }
}

function Show-Report {
    Write-Section "RESULTS (expiring within $WarnDays days, or expired)"
    $show = @($Results | Where-Object { $_.Status -ne 'OK' } | Sort-Object DaysLeft)
    Write-Host ("  {0,-14} {1,-9} {2,-38} {3,-11} {4,9}  {5}" -f 'Server','Store','Subject','Expires','Days Left','Status') -ForegroundColor Gray
    foreach ($r in $show) {
        $c = switch ($r.Status) { 'EXPIRED' { 'Red' } 'CRITICAL' { 'Red' } 'WARNING' { 'Yellow' } default { 'DarkYellow' } }
        $tag = switch ($r.Status) { 'EXPIRED' { '[X] EXPIRED' } 'CRITICAL' { '[!] CRITICAL' } 'WARNING' { '[!] WARNING' } default { '[i] NOTICE' } }
        $subj = if ($r.Subject.Length -gt 37) { $r.Subject.Substring(0, 34) + '...' } else { $r.Subject }
        Write-Host ("  {0,-14} {1,-9} {2,-38} {3,-11} {4,9}  {5}" -f $r.Server, $r.Store, $subj, $r.Expires, $r.DaysLeft, $tag) -ForegroundColor $c
    }
    $g = $Results | Group-Object Status | ForEach-Object { "$($_.Name)=$($_.Count)" }
    Write-Host ""; Write-Host "  Totals: $($Results.Count) certs  ($($g -join ', '))" -ForegroundColor Cyan
}

function Export-Html($path) {
    $rows = foreach ($r in $Results | Sort-Object DaysLeft) {
        $bg = switch ($r.Status) { 'EXPIRED' { '#f8d7da' } 'CRITICAL' { '#f8d7da' } 'WARNING' { '#fff3cd' } 'NOTICE' { '#fff8e1' } default { '#e8f5e9' } }
        $cells = foreach ($v in $r.Server, $r.Store, $r.Source, $r.Subject, $r.Issuer, $r.Expires, $r.DaysLeft, $r.Status, $r.Thumbprint) { "<td>$([System.Net.WebUtility]::HtmlEncode([string]$v))</td>" }
        "<tr style='background:$bg'>$($cells -join '')</tr>"
    }
    $html = @"
<html><head><meta charset='utf-8'><title>Certificate Expiration Report</title>
<style>body{font-family:Segoe UI,Arial;font-size:13px} table{border-collapse:collapse} td,th{border:1px solid #ccc;padding:4px 8px} th{background:#1f3b57;color:#fff}</style></head>
<body><h2>Certificate Expiration Report</h2><p>Generated $(Get-Date) on $env:COMPUTERNAME - warning window $WarnDays days</p>
<table><tr><th>Server</th><th>Store</th><th>Source</th><th>Subject</th><th>Issuer</th><th>Expires</th><th>Days Left</th><th>Status</th><th>Thumbprint</th></tr>
$($rows -join "`n")
</table></body></html>
"@
    Set-Content -Path $path -Value $html -Encoding UTF8
}

Write-Host "=== Certificate Expiration Scanner ===" -ForegroundColor Cyan
foreach ($s in 'Step-Local','Step-IIS','Step-LDAPS','Step-Services','Step-Remote') { try { & $s } catch { Write-Host "  Step failed: $($_.Exception.Message)" -ForegroundColor Red } }
Show-Report

while ($true) {
    Write-Host ""
    Write-Host "Actions: [1] Export CSV  [2] Export HTML  [3] Certificate details  [4] Show all (incl. OK)  [Q] Quit" -ForegroundColor Cyan
    $a = (Read-Host "Choice").Trim().ToUpper()
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'; $desk = [Environment]::GetFolderPath('Desktop')
    switch ($a) {
        '1' { $p = Join-Path $desk "CertReport_$stamp.csv"; $Results | Export-Csv $p -NoTypeInformation -Encoding UTF8; Write-Host "  Saved $p" -ForegroundColor Green }
        '2' { $p = Join-Path $desk "CertReport_$stamp.html"; Export-Html $p; Write-Host "  Saved $p" -ForegroundColor Green; if (Confirm-YN "  Open it?") { Start-Process $p } }
        '3' { $q = Read-Host "  Thumbprint (or part of subject)"
              $m = @($Results | Where-Object { $_.Thumbprint -eq $q -or $_.Subject -like "*$q*" })
              foreach ($r in $m) { Write-Host ""; $r | Format-List Server, Store, Source, Subject, Issuer, Expires, DaysLeft, Status, Thumbprint, SANs, HasPrivateKey | Out-String | Write-Host }
              if (-not $m) { Write-Host "  No match." -ForegroundColor Yellow } }
        '4' { $Results | Sort-Object Server, DaysLeft | Format-Table Server, Store, Subject, Expires, DaysLeft, Status -AutoSize | Out-String -Width 200 | Write-Host }
        'Q' { return }
        default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
    }
}
