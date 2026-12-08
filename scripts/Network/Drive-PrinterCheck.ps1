# NAME: 🖨️ Drive & Printer Troubleshooter
# DESCRIPTION: Diagnose mapped drives and printers - UNC/port tests, GP-assigned vs actual, remap, clear creds, clear queue, restart spooler
# STYLE: Special.TButton
# INTERACTIVE: true

<#
    NOTE: mapped drives belong to a user logon session. With UAC, an elevated window has a separate
    session and does not see the non-elevated user's drive letters (unless EnableLinkedConnections=1).
    This script therefore reads the user's persistent mappings from HKCU:\Network as well as live ones,
    and only requires elevation for spooler / queue actions.
#>

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 90) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 90) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }
function Test-Admin { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
function Test-Port($h, $p, $ms = 1500) {
    $c = New-Object Net.Sockets.TcpClient
    try { return ($c.BeginConnect($h, $p, $null, $null).AsyncWaitHandle.WaitOne($ms) -and $c.Connected) } catch { return $false } finally { $c.Close() }
}
function Get-HostFromUnc($unc) { if ($unc -match '^\\\\([^\\]+)') { return $Matches[1] } return $null }

$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$Issues = New-Object System.Collections.ArrayList   # each: @{ Kind; Desc; Fix = scriptblock }

if ((Test-Admin)) {
    $lc = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue).EnableLinkedConnections
    if ($lc -ne 1) { Write-Host "Running elevated without EnableLinkedConnections: live drive letters of the normal session may be hidden; persistent mappings are read from the registry." -ForegroundColor DarkYellow }
}

# ---------------- GP Preferences (applied history for this user) ----------------
function Get-GppItems($kind) {
    # kind = Drives | Printers ; GPP caches applied XML per-user under ProgramData history
    $base = Join-Path $env:ProgramData 'Microsoft\Group Policy\History'
    $files = @(Get-ChildItem -Path $base -Recurse -Filter "$kind.xml" -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match [regex]::Escape($Sid) -or $_.FullName -match '\\Machine\\' })
    if (-not $files) { $files = @(Get-ChildItem -Path $base -Recurse -Filter "$kind.xml" -ErrorAction SilentlyContinue) }
    $out = @()
    foreach ($f in $files) {
        try { [xml]$x = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop } catch { continue }
        if ($kind -eq 'Drives') {
            foreach ($n in $x.SelectNodes('//Drive')) { $p = $n.Properties
                $out += [pscustomobject]@{ Letter = ($p.letter + ':'); Path = $p.path; Action = $p.action; Label = $p.label; Gpo = $f.Directory.Parent.Parent.Name } }
        } else {
            foreach ($n in $x.SelectNodes('//SharedPrinter|//PortPrinter|//LocalPrinter')) { $p = $n.Properties
                $nm = if ($p.path) { $p.path } elseif ($p.name) { $p.name } else { $p.localName }
                $out += [pscustomobject]@{ Name = $nm; Type = $n.Name; Action = $p.action; Default = ($p.default -eq '1'); Ip = $p.ipAddress; Gpo = $f.Directory.Parent.Parent.Name } }
        }
    }
    return $out
}

# ---------------- DRIVES ----------------
function Get-Drives {
    $map = @{}
    foreach ($k in Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty $k.PSPath
        $map["$($k.PSChildName.ToUpper()):"] = [pscustomobject]@{ Letter = "$($k.PSChildName.ToUpper()):"; Unc = $p.RemotePath; Persistent = $true; NetStatus = '' }
    }
    $netuse = & net use 2>$null
    foreach ($l in $netuse) {
        if ($l -match '^(OK|Disconnected|Unavailable|Reconnecting)?\s+([A-Z]:)\s+(\\\\\S+)') {
            $st = if ($Matches[1]) { $Matches[1] } else { 'OK' }
            if ($map.ContainsKey($Matches[2])) { $map[$Matches[2]].NetStatus = $st } else { $map[$Matches[2]] = [pscustomobject]@{ Letter = $Matches[2]; Unc = $Matches[3]; Persistent = $false; NetStatus = $st } }
        }
    }
    foreach ($d in Get-CimInstance Win32_MappedLogicalDisk -ErrorAction SilentlyContinue) {
        if (-not $map.ContainsKey($d.DeviceID)) { $map[$d.DeviceID] = [pscustomobject]@{ Letter = $d.DeviceID; Unc = $d.ProviderName; Persistent = $false; NetStatus = 'OK' } }
    }
    return $map.Values | Sort-Object Letter
}

function Check-Drives {
    Write-Section "DRIVES 1-2. MAPPED DRIVES + UNC ACCESSIBILITY"
    $script:Drives = @(Get-Drives)
    if (-not $Drives) { Write-Host "  No mapped drives found for $env:USERNAME." -ForegroundColor DarkGray }
    Write-Host ("  {0,-6} {1,-45} {2,-14} {3,-10} {4}" -f 'Drive','UNC Path','net use','Reachable','Result') -ForegroundColor Gray
    foreach ($d in $Drives) {
        $h = Get-HostFromUnc $d.Unc
        $smb = if ($h) { Test-Port $h 445 } else { $false }
        $acc = $smb -and (Test-Path -LiteralPath $d.Unc -ErrorAction SilentlyContinue)
        $res = if ($acc -and ($d.NetStatus -in 'OK', '')) { 'OK' } elseif ($acc) { 'Disconnected (path OK)' } elseif ($smb) { 'Access denied / share missing' } else { 'Server unreachable' }
        $c = if ($res -eq 'OK') { 'Green' } elseif ($res -like 'Disconnected*') { 'Yellow' } else { 'Red' }
        Write-Host ("  {0,-6} {1,-45} {2,-14} {3,-10} {4}" -f $d.Letter, $d.Unc, $(if ($d.NetStatus) { $d.NetStatus } else { 'not live' }), $smb, $res) -ForegroundColor $c
        if ($res -ne 'OK' -and $res -ne 'Server unreachable') {
            $L = $d.Letter; $U = $d.Unc
            [void]$Issues.Add(@{ Kind = 'Drive'; Desc = "Remap $L -> $U ($res)"; Fix = { param($L, $U) & net use $L /delete /y 2>$null | Out-Null; & net use $L $U /persistent:yes | Out-Host }; Args = @($L, $U) })
        }
    }
    Write-Section "DRIVES 4. GP-ASSIGNED DRIVE MAPS vs ACTUAL"
    $gp = @(Get-GppItems 'Drives' | Where-Object { $_.Action -ne 'D' })
    if (-not $gp) { Write-Host "  No Group Policy Preference drive maps applied to this user." -ForegroundColor DarkGray }
    foreach ($g in $gp) {
        $act = $Drives | Where-Object { $_.Letter -eq $g.Letter }
        if (-not $act) { $st = 'MISSING'; $c = 'Red' }
        elseif ($act.Unc -ne $g.Path) { $st = "DIFFERENT (actual $($act.Unc))"; $c = 'Yellow' }
        else { $st = 'Match'; $c = 'Green' }
        Write-Host ("  {0,-6} {1,-45} {2}" -f $g.Letter, $g.Path, $st) -ForegroundColor $c
        if ($st -ne 'Match' -and $g.Path -notmatch '%') {
            $L = $g.Letter; $U = $g.Path
            [void]$Issues.Add(@{ Kind = 'Drive'; Desc = "Map GP drive $L -> $U ($st)"; Fix = { param($L, $U) & net use $L /delete /y 2>$null | Out-Null; & net use $L $U /persistent:yes | Out-Host }; Args = @($L, $U) })
        } elseif ($st -ne 'Match') { Write-Host "         (path uses variables - run 'gpupdate /force' and log off/on)" -ForegroundColor DarkGray }
    }
}

function Clear-ShareCreds {
    Write-Section "DRIVES 5. CLEAR CACHED CREDENTIALS + REMAP"
    $srv = Read-Host "  File server name (as used in the UNC, e.g. FS01)"
    if (-not $srv) { return }
    $targets = (& cmdkey /list) | Where-Object { $_ -match 'Target:\s*(.+)$' } | ForEach-Object { ($_ -replace '^\s*Target:\s*', '').Trim() } | Where-Object { $_ -match [regex]::Escape($srv) }
    foreach ($t in $targets) { $name = $t -replace '^(LegacyGeneric|Domain):target=', ''; & cmdkey /delete:$name | Out-Null; Write-Host "  Removed stored credential: $name" -ForegroundColor Green }
    if (-not $targets) { Write-Host "  No stored credentials matched '$srv'." -ForegroundColor DarkGray }
    $affected = @($Drives | Where-Object { $_.Unc -match "^\\\\$([regex]::Escape($srv))(\.|\\)" })
    foreach ($d in $affected) { & net use $d.Letter /delete /y 2>$null | Out-Null }
    & net use "\\$srv\IPC$" /delete /y 2>$null | Out-Null
    if ($affected -and (Confirm-YN "  Remap $($affected.Count) drive(s) now (you will be prompted for credentials if needed)?")) {
        $alt = Confirm-YN "  Use different credentials?"
        $cred = if ($alt) { Get-Credential -Message "Credentials for \\$srv" } else { $null }
        foreach ($d in $affected) {
            if ($cred) { & net use $d.Letter $d.Unc /user:$($cred.UserName) $($cred.GetNetworkCredential().Password) /persistent:yes | Out-Host }
            else { & net use $d.Letter $d.Unc /persistent:yes | Out-Host }
        }
    }
}

# ---------------- PRINTERS ----------------
function Check-Printers {
    Write-Section "PRINTERS 1-2. INSTALLED PRINTERS + CONNECTIVITY"
    $script:Printers = @(Get-Printer -ErrorAction SilentlyContinue)
    $ports = @{}; Get-PrinterPort -ErrorAction SilentlyContinue | ForEach-Object { $ports[$_.Name] = $_ }
    $def = (Get-CimInstance Win32_Printer -Filter 'Default=TRUE' -ErrorAction SilentlyContinue).Name
    Write-Host ("  {0,-40} {1,-26} {2,-12} {3,-4} {4,-5} {5}" -f 'Printer','Port / Server','Status','Def','Jobs','Connectivity') -ForegroundColor Gray
    foreach ($p in $Printers) {
        if ($p.Name -match 'Microsoft (Print to PDF|XPS)|OneNote|Fax') { continue }
        $hostName = $null; $port = 9100; $portLabel = $p.PortName
        if ($p.Type -eq 'Connection' -or $p.Name -like '\\*') { $hostName = if ($p.ComputerName) { $p.ComputerName } else { Get-HostFromUnc $p.Name }; $port = 445; $portLabel = "\\$hostName" }
        elseif ($ports[$p.PortName] -and $ports[$p.PortName].PrinterHostAddress) { $hostName = $ports[$p.PortName].PrinterHostAddress; $portLabel = "$hostName ($($p.PortName))" }
        $jobs = @(Get-PrintJob -PrinterName $p.Name -ErrorAction SilentlyContinue)
        $conn = 'n/a'
        if ($hostName) {
            $ping = Test-Connection -ComputerName $hostName -Count 1 -Quiet -ErrorAction SilentlyContinue
            $tcp = Test-Port $hostName $port
            $conn = "ping:$(if ($ping) {'OK'} else {'FAIL'}) tcp$($port):$(if ($tcp) {'OK'} else {'FAIL'})"
        }
        $status = "$($p.PrinterStatus)"
        $bad = ($conn -match 'tcp\d+:FAIL') -or ($status -notmatch 'Normal|Idle|Printing|^0$') -or ($jobs | Where-Object { $_.JobStatus -match 'Error|Deleting|Blocked' })
        $c = if ($bad) { 'Red' } elseif ($jobs.Count -gt 5) { 'Yellow' } else { 'Green' }
        Write-Host ("  {0,-40} {1,-26} {2,-12} {3,-4} {4,-5} {5}" -f $p.Name, $portLabel, $status, $(if ($p.Name -eq $def) {'*'} else {''}), $jobs.Count, $conn) -ForegroundColor $c
        if ($jobs | Where-Object { $_.JobStatus -match 'Error|Deleting|Blocked|Paused' }) {
            $N = $p.Name
            [void]$Issues.Add(@{ Kind = 'Printer'; Desc = "Clear stuck jobs on $N"; Fix = { param($N) Get-PrintJob -PrinterName $N | Remove-PrintJob -ErrorAction SilentlyContinue }; Args = @($N) })
        }
    }
    Write-Section "PRINTERS 3. GP-ASSIGNED PRINTERS vs INSTALLED"
    $gp = @(Get-GppItems 'Printers' | Where-Object { $_.Action -ne 'D' })
    if (-not $gp) { Write-Host "  No Group Policy Preference printers applied." -ForegroundColor DarkGray }
    foreach ($g in $gp) {
        $have = $Printers | Where-Object { $_.Name -eq $g.Name -or $_.ShareName -and $g.Name -like "*\$($_.ShareName)" }
        $c = if ($have) { 'Green' } else { 'Red' }
        Write-Host ("  {0,-50} {1,-14} {2}" -f $g.Name, $g.Type, $(if ($have) { 'Installed' } else { 'MISSING' })) -ForegroundColor $c
        if (-not $have -and $g.Type -eq 'SharedPrinter') {
            $N = $g.Name; $D = $g.Default
            [void]$Issues.Add(@{ Kind = 'Printer'; Desc = "Add GP printer $N"; Fix = { param($N, $D) Add-Printer -ConnectionName $N -ErrorAction Stop; if ($D) { (New-Object -ComObject WScript.Network).SetDefaultPrinter($N) } }; Args = @($N, $D) })
        }
    }
}

function Clear-Queue {
    Write-Section "PRINTERS 4. CLEAR STUCK PRINT QUEUE"
    if (-not (Test-Admin)) { Write-Host "  Needs an elevated window." -ForegroundColor Red; return }
    if (-not (Confirm-YN "  Stop spooler, delete ALL spooled jobs for ALL printers, start spooler?")) { return }
    Stop-Service Spooler -Force -ErrorAction Stop
    $n = @(Get-ChildItem "$env:windir\System32\spool\PRINTERS" -File -ErrorAction SilentlyContinue).Count
    Remove-Item "$env:windir\System32\spool\PRINTERS\*" -Force -ErrorAction SilentlyContinue
    Start-Service Spooler -ErrorAction Stop
    Write-Host "  Removed $n spool file(s); spooler running." -ForegroundColor Green
}

function Restart-SpoolerRemap {
    Write-Section "PRINTERS 5. RESTART SPOOLER + REMAP"
    if (-not (Test-Admin)) { Write-Host "  Needs an elevated window." -ForegroundColor Red; return }
    $conns = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'Connection' } | ForEach-Object Name)
    $def = (Get-CimInstance Win32_Printer -Filter 'Default=TRUE' -ErrorAction SilentlyContinue).Name
    Restart-Service Spooler -Force -ErrorAction Stop
    Write-Host "  Spooler restarted." -ForegroundColor Green
    if ($conns -and (Confirm-YN "  Remove and re-add $($conns.Count) network printer connection(s)?")) {
        foreach ($c in $conns) {
            try { Remove-Printer -Name $c -ErrorAction SilentlyContinue; Add-Printer -ConnectionName $c -ErrorAction Stop; Write-Host "    re-added $c" -ForegroundColor Green }
            catch { Write-Host "    $c : $($_.Exception.Message)" -ForegroundColor Red }
        }
        if ($def) { try { (New-Object -ComObject WScript.Network).SetDefaultPrinter($def); Write-Host "  Default restored: $def" } catch { } }
    }
    Write-Host "  Note: per-user printer connections must be re-added from the user's own (non-elevated) session if you are elevated as a different account." -ForegroundColor DarkGray
}

function Run-All { $Issues.Clear(); Check-Drives; Check-Printers
    Write-Section "ISSUES FOUND: $($Issues.Count)"
    for ($i = 0; $i -lt $Issues.Count; $i++) { Write-Host ("  [{0}] {1,-8} {2}" -f ($i + 1), $Issues[$i].Kind, $Issues[$i].Desc) -ForegroundColor Yellow }
}
function Invoke-Fix($it) { try { $fa = @($it.Args); & $it.Fix @fa; Write-Host "  Done: $($it.Desc)" -ForegroundColor Green } catch { Write-Host "  Failed: $($it.Desc) - $($_.Exception.Message)" -ForegroundColor Red } }

Write-Host "=== Drive & Printer Troubleshooter - $env:USERNAME on $env:COMPUTERNAME ===" -ForegroundColor Cyan
Run-All

while ($true) {
    Write-Host ""
    Write-Host "Actions:" -ForegroundColor Cyan
    Write-Host "  [1] Fix issues one by one   [2] FIX ALL issues"
    Write-Host "  [3] Clear cached credentials for a share + remap"
    Write-Host "  [4] Clear stuck print queue  [5] Restart spooler + remap printers"
    Write-Host "  [6] Re-scan                  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    try {
        switch ($a) {
            '1' { foreach ($it in @($Issues)) { if (Confirm-YN "  $($it.Desc)?") { Invoke-Fix $it } } }
            '2' { if ($Issues.Count -and (Confirm-YN "  Apply all $($Issues.Count) fix(es)?")) { foreach ($it in @($Issues)) { Invoke-Fix $it } } }
            '3' { Clear-ShareCreds }
            '4' { Clear-Queue }
            '5' { Restart-SpoolerRemap }
            '6' { Run-All }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
