# NAME: 🔁 AD Replication Monitor
# DESCRIPTION: Full AD replication health - DCs, FSMO, replsummary, showrepl, SYSVOL, DC ports, time sync, USN rollback, lingering objects
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 76) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 76) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }

try { Import-Module ActiveDirectory -ErrorAction Stop } catch { Write-Host "ActiveDirectory module not found (install RSAT AD DS tools)." -ForegroundColor Red; return }
if (-not (Get-Command repadmin.exe -ErrorAction SilentlyContinue)) { Write-Host "repadmin.exe not found - replication summary/status steps will be skipped." -ForegroundColor Yellow }

$Findings = New-Object System.Collections.ArrayList
$DCs = @()

function Step-Inventory {
    Write-Section "1. DOMAIN CONTROLLER INVENTORY"
    $script:DCs = @(Get-ADDomainController -Filter * | Sort-Object Site, Name)
    Write-Host ("  {0,-18} {1,-20} {2,-16} {3,-4} {4,-4} {5}" -f 'Name','Site','IPv4','GC','RODC','OS') -ForegroundColor Gray
    foreach ($d in $DCs) {
        Write-Host ("  {0,-18} {1,-20} {2,-16} {3,-4} {4,-4} {5}" -f $d.Name, $d.Site, $d.IPv4Address, $(if ($d.IsGlobalCatalog) {'Yes'} else {'No'}), $(if ($d.IsReadOnly) {'Yes'} else {'No'}), $d.OperatingSystem)
    }
    Write-Host "  Total: $($DCs.Count) DC(s)" -ForegroundColor DarkGray
}

function Step-FSMO {
    Write-Section "2. FSMO ROLE HOLDERS"
    $f = Get-ADForest; $d = Get-ADDomain
    $roles = [ordered]@{ 'Schema Master' = $f.SchemaMaster; 'Domain Naming Master' = $f.DomainNamingMaster; 'RID Master' = $d.RIDMaster; 'PDC Emulator' = $d.PDCEmulator; 'Infrastructure Master' = $d.InfrastructureMaster }
    foreach ($k in $roles.Keys) {
        $ok = Test-Connection -ComputerName $roles[$k] -Count 1 -Quiet
        $c = if ($ok) { 'Green' } else { 'Red' }
        Write-Host ("  {0,-24} {1,-35} {2}" -f $k, $roles[$k], $(if ($ok) { 'online' } else { 'UNREACHABLE' })) -ForegroundColor $c
        if (-not $ok) { [void]$Findings.Add("FSMO holder $($roles[$k]) ($k) unreachable") }
    }
}

function Step-ReplSummary {
    Write-Section "3. REPLICATION SUMMARY (repadmin /replsummary)"
    if (-not (Get-Command repadmin.exe -ErrorAction SilentlyContinue)) { Write-Host "  skipped" -ForegroundColor DarkGray; return }
    $out = & repadmin /replsummary 2>&1 | Out-String
    $rows = @(); $section = ''
    foreach ($l in $out -split "`r?`n") {
        if ($l -match '^\s*Source DSA') { $section = 'Source'; continue }
        if ($l -match '^\s*Destination DSA') { $section = 'Dest'; continue }
        if ($section -and $l -match '^\s*(\S+)\s+(\S+(?:\s\S+)*?)\s+(\d+)\s*/\s*(\d+)\s+(\d+)') {
            $rows += [pscustomobject]@{ Role = $section; DC = $Matches[1]; LargestDelta = $Matches[2]; Fails = [int]$Matches[3]; Total = [int]$Matches[4]; Pct = [int]$Matches[5] }
        }
    }
    if (-not $rows) { Write-Host $out; return }
    Write-Host ("  {0,-7} {1,-18} {2,-16} {3,-12} {4}" -f 'Role','DC','Largest Delta','Fails/Total','Fail %') -ForegroundColor Gray
    foreach ($r in $rows) {
        $c = if ($r.Fails -gt 0) { 'Red' } else { 'Green' }
        Write-Host ("  {0,-7} {1,-18} {2,-16} {3,-12} {4}" -f $r.Role, $r.DC, $r.LargestDelta, "$($r.Fails)/$($r.Total)", $r.Pct) -ForegroundColor $c
        if ($r.Fails -gt 0) { [void]$Findings.Add("$($r.Role) DC $($r.DC): $($r.Fails)/$($r.Total) replication failures") }
    }
    $errs = ($out -split "`r?`n") | Where-Object { $_ -match '^\s*\(\d+\)|error' }
    foreach ($e in $errs) { Write-Host "  $e" -ForegroundColor Red }
}

function Step-ShowRepl {
    Write-Section "4. REPLICATION STATUS (repadmin /showrepl * /csv)"
    if (-not (Get-Command repadmin.exe -ErrorAction SilentlyContinue)) { Write-Host "  skipped" -ForegroundColor DarkGray; return }
    $csv = & repadmin /showrepl * /csv 2>&1 | Where-Object { $_ -match ',' }
    $data = @($csv | ConvertFrom-Csv)
    if (-not $data) { Write-Host "  No data returned." -ForegroundColor Yellow; return }
    $bad = @($data | Where-Object { $_.'Number of Failures' -and [int]$_.'Number of Failures' -gt 0 })
    Write-Host "  $($data.Count) inbound partition links checked." -ForegroundColor DarkGray
    if (-not $bad) { Write-Host "  All partitions report the last attempt as successful." -ForegroundColor Green; return }
    foreach ($b in $bad) {
        Write-Host ("  [X] {0} <- {1}  {2}" -f $b.'Destination DSA', $b.'Source DSA', $b.'Naming Context') -ForegroundColor Red
        Write-Host ("      failures:{0}  last success:{1}  last failure:{2}  status:{3}" -f $b.'Number of Failures', $b.'Last Success Time', $b.'Last Failure Time', $b.'Last Failure Status') -ForegroundColor DarkYellow
        [void]$Findings.Add("Replication failing: $($b.'Source DSA') -> $($b.'Destination DSA') ($($b.'Naming Context'))")
    }
}

function Step-Sysvol {
    Write-Section "5. SYSVOL / NETLOGON SHARES + REPLICATION ENGINE"
    $mig = (& dfsrmig /getglobalstate 2>&1 | Out-String)
    $engine = if ($mig -match 'Eliminated') { 'DFSR' } elseif ($mig -match "Start|Prepared|Redirected") { 'FRS->DFSR migration in progress' } else { 'FRS (legacy!) or unknown' }
    $c = if ($engine -eq 'DFSR') { 'Green' } else { 'Yellow' }
    Write-Host "  SYSVOL replication engine: $engine" -ForegroundColor $c
    if ($engine -ne 'DFSR') { [void]$Findings.Add("SYSVOL replication engine: $engine") }
    foreach ($d in $DCs) {
        $sys = Test-Path "\\$($d.HostName)\SYSVOL"; $net = Test-Path "\\$($d.HostName)\NETLOGON"
        $c = if ($sys -and $net) { 'Green' } else { 'Red' }
        Write-Host ("  {0,-30} SYSVOL:{1,-6} NETLOGON:{2}" -f $d.HostName, $sys, $net) -ForegroundColor $c
        if (-not ($sys -and $net)) { [void]$Findings.Add("SYSVOL/NETLOGON not accessible on $($d.HostName)") }
    }
}

function Step-Ports {
    Write-Section "6. DC-TO-DC PORT CONNECTIVITY (389, 636, 3268, 88, 445)"
    $ports = 389, 636, 3268, 88, 445
    $test = {
        param($targets, $ports)
        foreach ($t in $targets) { foreach ($p in $ports) {
            $c = New-Object Net.Sockets.TcpClient
            try { $ok = $c.BeginConnect($t, $p, $null, $null).AsyncWaitHandle.WaitOne(1500) -and $c.Connected } catch { $ok = $false } finally { $c.Close() }
            [pscustomobject]@{ From = $env:COMPUTERNAME; To = $t; Port = $p; Open = $ok } } }
    }
    $results = @()
    foreach ($src in $DCs) {
        $targets = @($DCs | Where-Object { $_.HostName -ne $src.HostName } | ForEach-Object HostName)
        if (-not $targets) { continue }
        try { $results += Invoke-Command -ComputerName $src.HostName -ScriptBlock $test -ArgumentList (, $targets), $ports -ErrorAction Stop }
        catch { Write-Host "  Cannot remote to $($src.HostName) ($($_.Exception.Message)) - testing from this machine instead" -ForegroundColor Yellow
                $results += & $test @($src.HostName) $ports }
    }
    if (-not $results) { Write-Host "  Only one DC - testing from this machine."; $results = & $test @($DCs.HostName) $ports }
    foreach ($g in $results | Group-Object From, To) {
        $line = ($g.Group | ForEach-Object { "{0}:{1}" -f $_.Port, $(if ($_.Open) { 'OK' } else { 'FAIL' }) }) -join '  '
        $c = if ($g.Group.Open -contains $false) { 'Red' } else { 'Green' }
        Write-Host ("  {0,-22} {1}" -f ($g.Name -replace ', ', ' -> '), $line) -ForegroundColor $c
        foreach ($f in $g.Group | Where-Object { -not $_.Open }) { [void]$Findings.Add("Port $($f.Port) closed $($f.From) -> $($f.To)") }
    }
    Write-Host "  (636 fails if no LDAPS certificate is installed - expected in some domains.)" -ForegroundColor DarkGray
}

function Step-Time {
    Write-Section "7. TIME SYNC (w32tm /monitor) - flag > 2 min drift"
    $out = & w32tm /monitor /nowarn 2>&1 | Out-String
    $cur = $null
    foreach ($l in $out -split "`r?`n") {
        if ($l -match '^(\S+)\[') { $cur = $Matches[1] }
        elseif ($cur -and $l -match 'NTP:\s*([+-]?\d+\.\d+)s') {
            $off = [double]$Matches[1]
            $c = if ([math]::Abs($off) -gt 120) { 'Red' } elseif ([math]::Abs($off) -gt 5) { 'Yellow' } else { 'Green' }
            Write-Host ("  {0,-35} offset {1,10:N3}s" -f $cur, $off) -ForegroundColor $c
            if ([math]::Abs($off) -gt 120) { [void]$Findings.Add("DC $cur time offset $off s (> 2 min; Kerberos limit 5 min)") }
            $cur = $null
        } elseif ($cur -and $l -match 'NTP:\s*error') { Write-Host "  $cur NTP error: $($l.Trim())" -ForegroundColor Red; [void]$Findings.Add("Time query failed for $cur"); $cur = $null }
    }
    $pdc = (Get-ADDomain).PDCEmulator
    $src = Invoke-Command -ComputerName $pdc -ScriptBlock { w32tm /query /source } -ErrorAction SilentlyContinue
    if ($src) { $c = if ($src -match 'Local CMOS|Free-running') { 'Red' } else { 'Green' }; Write-Host "  PDC ($pdc) time source: $src" -ForegroundColor $c }
}

function Step-Events($id, $title, $hint) {
    foreach ($d in $DCs) {
        $ev = Get-WinEvent -ComputerName $d.HostName -FilterHashtable @{ LogName = 'Directory Service'; Id = $id } -MaxEvents 5 -ErrorAction SilentlyContinue
        if ($ev) {
            foreach ($e in $ev) { Write-Host ("  {0,-20} {1:yyyy-MM-dd HH:mm} ID {2}" -f $d.Name, $e.TimeCreated, $e.Id) -ForegroundColor Red }
            [void]$Findings.Add("$title event(s) on $($d.Name)")
        } else { Write-Host ("  {0,-20} none" -f $d.Name) -ForegroundColor Green }
    }
    Write-Host "  $hint" -ForegroundColor DarkGray
}

function Run-All {
    $Findings.Clear()
    foreach ($s in 'Step-Inventory','Step-FSMO','Step-ReplSummary','Step-ShowRepl','Step-Sysvol','Step-Ports','Step-Time') { try { & $s } catch { Write-Host "  Step failed: $($_.Exception.Message)" -ForegroundColor Red } }
    Write-Section "8. USN ROLLBACK (Event 2095)"; Step-Events @(2095) 'USN rollback' 'If found: the DC was restored improperly - demote/rebuild it. Do NOT just restart.'
    Write-Section "9. LINGERING OBJECTS (Events 1988, 1388)"; Step-Events @(1988, 1388) 'Lingering object' 'Use: repadmin /removelingeringobjects <DC> <SourceDSA-GUID> <NC> /advisory_mode'
    Write-Section "SUMMARY"
    if ($Findings.Count -eq 0) { Write-Host "  AD replication looks healthy." -ForegroundColor Green }
    foreach ($f in $Findings) { Write-Host "  [!] $f" -ForegroundColor Yellow }
}

function Select-DC($prompt) {
    for ($i = 0; $i -lt $DCs.Count; $i++) { Write-Host ("    [{0}] {1}" -f ($i + 1), $DCs[$i].HostName) }
    $s = Read-Host $prompt
    if ($s -match '^\d+$' -and [int]$s -ge 1 -and [int]$s -le $DCs.Count) { return $DCs[[int]$s - 1] }
    return $null
}

Write-Host "=== AD Replication Monitor - $((Get-ADDomain).DNSRoot) ===" -ForegroundColor Cyan
Run-All

while ($true) {
    Write-Host ""
    Write-Host "Fixes:" -ForegroundColor Cyan
    Write-Host "  [1] Force replication between two DCs (repadmin /replicate)"
    Write-Host "  [2] Force full sync on a DC (repadmin /syncall /AdeP)"
    Write-Host "  [3] Fix time sync on a DC (w32tm /resync /force)"
    Write-Host "  [4] Restart NTDS service on a DC  (!! disruptive !!)"
    Write-Host "  [5] Re-run all checks"
    Write-Host "  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    try {
        switch ($a) {
            '1' { $dst = Select-DC "  Destination DC"; $src = Select-DC "  Source DC"
                  if (-not $dst -or -not $src) { break }
                  $nc = Read-Host "  Naming context [$((Get-ADDomain).DistinguishedName)]"; if (-not $nc) { $nc = (Get-ADDomain).DistinguishedName }
                  & repadmin /replicate $dst.HostName $src.HostName $nc 2>&1 | ForEach-Object { Write-Host "    $_" } }
            '2' { $dc = Select-DC "  DC to sync"; if ($dc) { & repadmin /syncall $dc.HostName /AdeP 2>&1 | ForEach-Object { Write-Host "    $_" } } }
            '3' { $dc = Select-DC "  DC to resync"; if ($dc) {
                    Invoke-Command -ComputerName $dc.HostName -ScriptBlock { w32tm /config /syncfromflags:domhier /update | Out-Null; w32tm /resync /force } -ErrorAction Stop | ForEach-Object { Write-Host "    $_" } } }
            '4' { $dc = Select-DC "  DC to restart NTDS on"
                  if ($dc) {
                      Write-Host "  !!! WARNING !!! Restarting NTDS stops AD DS, DNS (if AD-integrated), KDC, DFSR and Netlogon on $($dc.Name)." -ForegroundColor Red
                      Write-Host "  Clients authenticating against this DC will fail over or fail until it returns." -ForegroundColor Red
                      $c = Read-Host "  Type the DC name ($($dc.Name)) to confirm"
                      if ($c -eq $dc.Name) { Invoke-Command -ComputerName $dc.HostName -ScriptBlock { Restart-Service NTDS -Force } -ErrorAction Stop; Write-Host "  NTDS restarted on $($dc.Name)." -ForegroundColor Green }
                      else { Write-Host "  Cancelled." -ForegroundColor Yellow } } }
            '5' { Run-All }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
