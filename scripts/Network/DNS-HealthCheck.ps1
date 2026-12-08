# NAME: 🌐 DNS Health Check
# DESCRIPTION: DNS server health - service, zones, delegation, stale records, scavenging, transfers, split-brain, forwarders, events
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

<#
    DNS Health Check (requires DnsServer module - RSAT DNS tools or run on a DNS server)
#>

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 72) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 72) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }

try { Import-Module DnsServer -ErrorAction Stop }
catch { Write-Host "DnsServer module not found. Install RSAT: DNS Server Tools, or run this on a DNS server." -ForegroundColor Red; return }

$default = if ($env:ITTOOLKIT_TARGET) { $env:ITTOOLKIT_TARGET } else { $env:COMPUTERNAME }
$Server = Read-Host "DNS server to check [$default]"
if (-not $Server) { $Server = $default }
$StaleDays = Read-Host "Stale record age in days [90]"
if ($StaleDays -notmatch '^\d+$') { $StaleDays = 90 } else { $StaleDays = [int]$StaleDays }

$Findings = New-Object System.Collections.ArrayList
$StaleRecords = @()
$Zones = @()

function Step-Service {
    Write-Section "1. DNS SERVICE STATUS"
    try {
        $svc = Get-CimInstance Win32_Service -ComputerName $Server -Filter "Name='DNS'" -ErrorAction Stop
        if (-not $svc) { Write-Host "  DNS Server service not installed on $Server." -ForegroundColor Red; [void]$Findings.Add('DNS service not installed'); return }
        $c = if ($svc.State -eq 'Running') { 'Green' } else { 'Red' }
        Write-Host "  State      : $($svc.State)" -ForegroundColor $c
        Write-Host "  Start type : $($svc.StartMode)"
        if ($svc.State -ne 'Running') { [void]$Findings.Add('DNS service not running') }
    } catch { Write-Host "  Cannot query service: $($_.Exception.Message)" -ForegroundColor Red }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $dom = (Get-CimInstance Win32_ComputerSystem -ComputerName $Server -ErrorAction Stop).Domain
        $null = Resolve-DnsName -Name $dom -Server $Server -DnsOnly -QuickTimeout -ErrorAction Stop
        Write-Host ("  Query test : answered '{0}' in {1} ms" -f $dom, $sw.ElapsedMilliseconds) -ForegroundColor Green
    } catch { Write-Host "  Query test : NO RESPONSE ($($_.Exception.Message))" -ForegroundColor Red; [void]$Findings.Add('DNS server not answering queries') }
}

function Step-Zones {
    Write-Section "2. ZONE INVENTORY"
    $script:Zones = @(Get-DnsServerZone -ComputerName $Server -ErrorAction Stop | Where-Object { $_.ZoneName -ne 'TrustAnchors' })
    Write-Host ("  {0,-40} {1,-9} {2,-10} {3,-8} {4,-6} {5}" -f 'Zone','Direction','Type','AD-Int','Status','Dynamic') -ForegroundColor Gray
    foreach ($z in $Zones | Sort-Object IsReverseLookupZone, ZoneName) {
        $dir = if ($z.IsReverseLookupZone) { 'Reverse' } else { 'Forward' }
        $st  = if ($z.IsPaused) { 'Paused' } elseif ($z.IsShutdown) { 'Down' } else { 'Active' }
        $c   = if ($st -ne 'Active') { 'Red' } elseif ($z.IsAutoCreated) { 'DarkGray' } else { 'White' }
        Write-Host ("  {0,-40} {1,-9} {2,-10} {3,-8} {4,-6} {5}" -f $z.ZoneName, $dir, $z.ZoneType, $z.IsDsIntegrated, $st, $z.DynamicUpdate) -ForegroundColor $c
        if ($st -ne 'Active') { [void]$Findings.Add("Zone $($z.ZoneName) is $st") }
    }
}

function Step-Delegation {
    Write-Section "3. NS RECORDS / DELEGATION"
    foreach ($z in $Zones | Where-Object { -not $_.IsAutoCreated -and $_.ZoneType -ne 'Forwarder' }) {
        $ns = @(Get-DnsServerResourceRecord -ComputerName $Server -ZoneName $z.ZoneName -RRType NS -ErrorAction SilentlyContinue)
        $targets = $ns | ForEach-Object { $_.RecordData.NameServer.TrimEnd('.') } | Select-Object -Unique
        foreach ($t in $targets) {
            $ok = $false
            try { $null = Resolve-DnsName -Name $z.ZoneName -Type SOA -Server $t -DnsOnly -QuickTimeout -ErrorAction Stop; $ok = $true } catch { }
            $c = if ($ok) { 'Green' } else { 'Red' }
            Write-Host ("  {0,-38} NS {1,-35} {2}" -f $z.ZoneName, $t, $(if ($ok) { 'answers SOA' } else { 'NOT RESPONDING' })) -ForegroundColor $c
            if (-not $ok) { [void]$Findings.Add("NS $t for $($z.ZoneName) not responding") }
        }
    }
    $dels = Get-DnsServerZoneDelegation -ComputerName $Server -ErrorAction SilentlyContinue
    foreach ($d in $dels) { Write-Host "  Delegation: $($d.ChildZoneName) -> $(($d.NameServer.RecordData.NameServer) -join ', ')" -ForegroundColor White }
}

function Step-Stale {
    Write-Section "4. STALE RECORDS (dynamic, older than $StaleDays days)"
    $cut = (Get-Date).AddDays(-$StaleDays)
    $script:StaleRecords = @()
    foreach ($z in $Zones | Where-Object { -not $_.IsAutoCreated -and $_.ZoneType -eq 'Primary' }) {
        $recs = Get-DnsServerResourceRecord -ComputerName $Server -ZoneName $z.ZoneName -ErrorAction SilentlyContinue |
                Where-Object { $_.Timestamp -and $_.Timestamp -lt $cut -and $_.RecordType -in 'A','AAAA','PTR','CNAME' }
        foreach ($r in $recs) { $script:StaleRecords += [pscustomobject]@{ Zone = $z.ZoneName; Name = $r.HostName; Type = $r.RecordType; Timestamp = $r.Timestamp; Record = $r } }
    }
    if (-not $StaleRecords) { Write-Host "  No stale dynamic records found." -ForegroundColor Green; return }
    foreach ($g in $StaleRecords | Group-Object Zone) {
        Write-Host "  $($g.Name): $($g.Count) stale record(s)" -ForegroundColor Yellow
        $g.Group | Sort-Object Timestamp | Select-Object -First 10 | ForEach-Object { Write-Host ("     {0,-35} {1,-5} {2:yyyy-MM-dd}" -f $_.Name, $_.Type, $_.Timestamp) -ForegroundColor DarkYellow }
        if ($g.Count -gt 10) { Write-Host "     ... and $($g.Count - 10) more" -ForegroundColor DarkGray }
    }
    [void]$Findings.Add("$($StaleRecords.Count) stale record(s) older than $StaleDays days")
}

function Step-Scavenging {
    Write-Section "5. SCAVENGING SETTINGS"
    $s = Get-DnsServerScavenging -ComputerName $Server -ErrorAction Stop
    $c = if ($s.ScavengingState) { 'Green' } else { 'Red' }
    Write-Host "  Server scavenging enabled : $($s.ScavengingState)" -ForegroundColor $c
    Write-Host "  No-refresh interval       : $($s.NoRefreshInterval)"
    Write-Host "  Refresh interval          : $($s.RefreshInterval)"
    Write-Host "  Scavenging period         : $($s.ScavengingInterval)"
    Write-Host "  Last scavenge             : $($s.LastScavengeTime)"
    if (-not $s.ScavengingState) { [void]$Findings.Add('Server scavenging is DISABLED') }
    foreach ($z in $Zones | Where-Object { -not $_.IsAutoCreated -and $_.ZoneType -eq 'Primary' }) {
        $a = Get-DnsServerZoneAging -ComputerName $Server -Name $z.ZoneName -ErrorAction SilentlyContinue
        if ($a) { $c = if ($a.AgingEnabled) { 'Green' } else { 'Yellow' }; Write-Host ("    Zone aging {0,-38} {1}" -f $z.ZoneName, $(if ($a.AgingEnabled) { 'Enabled' } else { 'Disabled' })) -ForegroundColor $c }
    }
}

function Step-Transfers {
    Write-Section "6. ZONE TRANSFER STATUS"
    foreach ($z in $Zones | Where-Object { -not $_.IsAutoCreated -and $_.ZoneType -in 'Primary','Secondary' }) {
        $soa = Get-DnsServerResourceRecord -ComputerName $Server -ZoneName $z.ZoneName -RRType SOA -ErrorAction SilentlyContinue | Select-Object -First 1
        $serial = $soa.RecordData.SerialNumber
        $line = "  {0,-38} {1,-9} Secure:{2,-22} Serial:{3}" -f $z.ZoneName, $z.ZoneType, $z.SecureSecondaries, $serial
        Write-Host $line
        if ($z.ZoneType -eq 'Secondary') {
            $m = @($z.MasterServers) | Select-Object -First 1
            if ($m) {
                try { $ms = (Resolve-DnsName -Name $z.ZoneName -Type SOA -Server $m.IPAddressToString -DnsOnly -ErrorAction Stop | Where-Object Type -eq 'SOA').SerialNumber
                      $c = if ($ms -eq $serial) { 'Green' } else { 'Red' }
                      Write-Host "     Master $m serial $ms (local $serial)" -ForegroundColor $c
                      if ($ms -ne $serial) { [void]$Findings.Add("Secondary zone $($z.ZoneName) out of sync with master") } } catch { Write-Host "     Cannot query master $m" -ForegroundColor Red }
            }
        } elseif (-not $z.IsDsIntegrated) {
            $ns = Get-DnsServerResourceRecord -ComputerName $Server -ZoneName $z.ZoneName -RRType NS -ErrorAction SilentlyContinue | ForEach-Object { $_.RecordData.NameServer.TrimEnd('.') }
            foreach ($n in $ns) { try { $rs = (Resolve-DnsName -Name $z.ZoneName -Type SOA -Server $n -DnsOnly -ErrorAction Stop | Where-Object Type -eq 'SOA').SerialNumber
                $c = if ($rs -eq $serial) { 'Green' } else { 'Yellow' }; Write-Host "     NS $n serial $rs" -ForegroundColor $c } catch { } }
        } else { Write-Host "     AD-integrated: replicated by AD (see AD Replication Monitor)" -ForegroundColor DarkGray }
    }
}

function Step-SplitBrain {
    Write-Section "7. MULTI-DC RESOLUTION TEST (split-brain)"
    $dcs = @()
    try { $dcs = @((Get-ADDomainController -Filter * -ErrorAction Stop).HostName) } catch {
        $dom = (Get-CimInstance Win32_ComputerSystem).Domain
        $dcs = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$dom" -Type SRV -ErrorAction SilentlyContinue | Where-Object Type -eq 'SRV' | ForEach-Object NameTarget) }
    if (-not $dcs) { Write-Host "  No DCs discovered." -ForegroundColor Yellow; return }
    $dom = (Get-CimInstance Win32_ComputerSystem).Domain
    $inp = Read-Host "  Test hostnames, comma-separated [blank = 5 defaults]"
    $names = if ($inp) { @($inp -split '\s*,\s*' | Where-Object { $_ }) } else { @($dom, "_ldap._tcp.$dom", $dcs[0], 'www.microsoft.com', 'www.google.com') }
    foreach ($n in $names) {
        $answers = @{}
        foreach ($dc in $dcs) {
            try { $type = if ($n -like '_*') { 'SRV' } else { 'A' }
                  $r = Resolve-DnsName -Name $n -Type $type -Server $dc -DnsOnly -QuickTimeout -ErrorAction Stop
                  $val = if ($type -eq 'SRV') { ($r | Where-Object Type -eq 'SRV' | ForEach-Object NameTarget | Sort-Object) -join ',' } else { ($r | Where-Object Type -eq 'A' | ForEach-Object IPAddress | Sort-Object) -join ',' } }
            catch { $val = 'FAIL' }
            $answers[$dc] = $val
        }
        $distinct = @($answers.Values | Select-Object -Unique)
        $external = $n -match 'microsoft|google'
        $c = if ($distinct.Count -eq 1 -and $distinct[0] -ne 'FAIL') { 'Green' } elseif ($external) { 'Yellow' } else { 'Red' }
        Write-Host "  $n" -ForegroundColor $c
        foreach ($k in $answers.Keys) { Write-Host ("     {0,-35} {1}" -f $k, $answers[$k]) -ForegroundColor DarkGray }
        if ($distinct.Count -gt 1 -and -not $external) { [void]$Findings.Add("Inconsistent answers for $n across DCs (possible split-brain)") }
    }
    Write-Host "  (CDN names like www.microsoft.com can legitimately vary by DC/forwarder.)" -ForegroundColor DarkGray
}

function Step-Forwarders {
    Write-Section "8. FORWARDERS"
    $f = Get-DnsServerForwarder -ComputerName $Server -ErrorAction SilentlyContinue
    if (-not $f -or -not $f.IPAddress) { Write-Host "  No forwarders configured (root hints used)." -ForegroundColor Yellow }
    else {
        Write-Host "  Use root hints if unavailable: $($f.UseRootHint)   Timeout: $($f.Timeout)s"
        foreach ($ip in $f.IPAddress) {
            $ok = $false; try { $null = Resolve-DnsName -Name 'www.microsoft.com' -Server $ip.IPAddressToString -DnsOnly -QuickTimeout -ErrorAction Stop; $ok = $true } catch { }
            $c = if ($ok) { 'Green' } else { 'Red' }
            Write-Host ("  Forwarder {0,-16} {1}" -f $ip, $(if ($ok) { 'resolves external names' } else { 'FAILED' })) -ForegroundColor $c
            if (-not $ok) { [void]$Findings.Add("Forwarder $ip not resolving") }
        }
    }
    $cf = Get-DnsServerZone -ComputerName $Server | Where-Object ZoneType -eq 'Forwarder'
    foreach ($z in $cf) { Write-Host "  Conditional forwarder: $($z.ZoneName) -> $(($z.MasterServers) -join ', ')" }
    try { $null = Resolve-DnsName -Name 'www.microsoft.com' -Server $Server -DnsOnly -QuickTimeout -ErrorAction Stop; Write-Host "  $Server resolves external names: OK" -ForegroundColor Green }
    catch { Write-Host "  $Server CANNOT resolve external names" -ForegroundColor Red; [void]$Findings.Add('Server cannot resolve external names') }
}

function Step-Events {
    Write-Section "9. DNS SERVER EVENTS (errors/warnings, last 48 hours)"
    $ev = Get-WinEvent -ComputerName $Server -FilterHashtable @{ LogName = 'DNS Server'; Level = 1, 2, 3; StartTime = (Get-Date).AddHours(-48) } -MaxEvents 200 -ErrorAction SilentlyContinue |
          Where-Object { ($_.Id -ge 4000 -and $_.Id -le 4999) -or ($_.Id -ge 7000 -and $_.Id -le 7999) }
    if (-not $ev) { Write-Host "  No DNS errors (IDs 4000-4999, 7000-7999) in the last 48 hours." -ForegroundColor Green; return }
    foreach ($g in $ev | Group-Object Id | Sort-Object Count -Descending) {
        $e = $g.Group[0]; $msg = ($e.Message -replace '\s+', ' '); if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 110) + '...' }
        $c = if ($e.Level -le 2) { 'Red' } else { 'Yellow' }
        Write-Host ("  ID {0,-5} x{1,-4} last {2:MM-dd HH:mm}  {3}" -f $g.Name, $g.Count, $e.TimeCreated, $msg) -ForegroundColor $c
    }
    [void]$Findings.Add("$(@($ev).Count) DNS error/warning events in last 48h")
}

function Run-All {
    $Findings.Clear()
    foreach ($s in 'Step-Service','Step-Zones','Step-Delegation','Step-Stale','Step-Scavenging','Step-Transfers','Step-SplitBrain','Step-Forwarders','Step-Events') {
        try { & $s } catch { Write-Host "  Step failed: $($_.Exception.Message)" -ForegroundColor Red }
    }
    Write-Section "SUMMARY"
    if ($Findings.Count -eq 0) { Write-Host "  DNS looks healthy." -ForegroundColor Green }
    foreach ($f in $Findings) { Write-Host "  [!] $f" -ForegroundColor Yellow }
}

Write-Host "=== DNS Health Check - $Server ===" -ForegroundColor Cyan
Run-All

while ($true) {
    Write-Host ""
    Write-Host "Fixes:" -ForegroundColor Cyan
    Write-Host "  [1] Enable scavenging (7d no-refresh / 7d refresh / 7d period) + zone aging"
    Write-Host "  [2] Delete stale records (confirm per zone batch) - $($StaleRecords.Count) found"
    Write-Host "  [3] Restart DNS Server service"
    Write-Host "  [4] Clear DNS server cache"
    Write-Host "  [5] Re-register DNS (ipconfig /registerdns) on remote machines"
    Write-Host "  [6] Re-run all checks"
    Write-Host "  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    try {
        switch ($a) {
            '1' { if (Confirm-YN "  Enable scavenging on $Server and aging on all primary AD zones?") {
                    Set-DnsServerScavenging -ComputerName $Server -ScavengingState $true -NoRefreshInterval 7.00:00:00 -RefreshInterval 7.00:00:00 -ScavengingInterval 7.00:00:00 -ApplyOnAllZones -ErrorAction Stop
                    Write-Host "  Scavenging enabled. Records become eligible after no-refresh + refresh (14 days)." -ForegroundColor Green } }
            '2' { if (-not $StaleRecords) { Write-Host "  Nothing to delete." -ForegroundColor Green; break }
                  Write-Host "  WARNING: static servers with dynamic records may be removed. Review the list first." -ForegroundColor Yellow
                  foreach ($g in $StaleRecords | Group-Object Zone) {
                      if (-not (Confirm-YN "  Delete $($g.Count) stale record(s) from $($g.Name)?")) { continue }
                      $n = 0
                      foreach ($r in $g.Group) { try { Remove-DnsServerResourceRecord -ComputerName $Server -ZoneName $r.Zone -InputObject $r.Record -Force -ErrorAction Stop; $n++ } catch { Write-Host "    Failed $($r.Name): $($_.Exception.Message)" -ForegroundColor Red } }
                      Write-Host "    Deleted $n record(s) from $($g.Name)." -ForegroundColor Green
                  }
                  $script:StaleRecords = @() }
            '3' { if (Confirm-YN "  Restart DNS service on $Server? (brief resolution outage)") { Invoke-Command -ComputerName $Server -ScriptBlock { Restart-Service DNS -Force } -ErrorAction Stop; Write-Host "  DNS restarted." -ForegroundColor Green } }
            '4' { Clear-DnsServerCache -ComputerName $Server -Force -ErrorAction Stop; Write-Host "  Server cache cleared." -ForegroundColor Green }
            '5' { $list = Read-Host "  Computers (comma-separated)"
                  foreach ($c in ($list -split '\s*,\s*' | Where-Object { $_ })) {
                      try { Invoke-Command -ComputerName $c -ScriptBlock { ipconfig /flushdns | Out-Null; ipconfig /registerdns | Out-Null } -ErrorAction Stop; Write-Host "    $c : registered" -ForegroundColor Green }
                      catch { Write-Host "    $c : $($_.Exception.Message)" -ForegroundColor Red } } }
            '6' { Run-All }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
