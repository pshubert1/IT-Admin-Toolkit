# NAME: 🩺 Service Health Scanner
# DESCRIPTION: Compare critical Windows services against a baseline on one or more computers and fix mismatches
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

<#
    Service Health Scanner
    - Checks a baseline of critical services on one or many machines
    - Flags Stopped-but-should-be-Running and wrong startup types
    - Offers per-service start, start-all, set Automatic, CSV export
#>

# Baseline: service name -> expected status / startup type
$ExpectedServices = [ordered]@{
    'Spooler'           = @{ Display = 'Print Spooler';            Status = 'Running'; StartType = 'Automatic' }
    'Dhcp'              = @{ Display = 'DHCP Client';              Status = 'Running'; StartType = 'Automatic' }
    'Dnscache'          = @{ Display = 'DNS Client';               Status = 'Running'; StartType = 'Automatic' }
    'wuauserv'          = @{ Display = 'Windows Update';           Status = 'Any';     StartType = 'Manual'    }
    'WinRM'             = @{ Display = 'WinRM';                    Status = 'Running'; StartType = 'Automatic' }
    'TermService'       = @{ Display = 'Remote Desktop Services';  Status = 'Running'; StartType = 'Manual'    }
    'WinDefend'         = @{ Display = 'Windows Defender';         Status = 'Running'; StartType = 'Automatic' }
    'Netlogon'          = @{ Display = 'Netlogon';                 Status = 'Running'; StartType = 'Automatic'; DomainOnly = $true }
    'LanmanServer'      = @{ Display = 'Server (LanmanServer)';    Status = 'Running'; StartType = 'Automatic' }
    'LanmanWorkstation' = @{ Display = 'Workstation';              Status = 'Running'; StartType = 'Automatic' }
    'W32Time'           = @{ Display = 'Windows Time';             Status = 'Running'; StartType = 'Any'       }
    'EventLog'          = @{ Display = 'Windows Event Log';        Status = 'Running'; StartType = 'Automatic' }
}
# Services that should be forced to Automatic when "Set critical to Automatic" is chosen
$CriticalAuto = @('Dhcp','Dnscache','LanmanServer','LanmanWorkstation','EventLog','WinRM','Netlogon')

function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }
function Test-IsLocal($c) { return ($c -eq '.' -or $c -eq 'localhost' -or $c -eq $env:COMPUTERNAME -or $c -like "$($env:COMPUTERNAME).*") }

function Get-ServiceHealth($computer) {
    $rows = @()
    $isLocal = Test-IsLocal $computer
    $cimArgs = @{ ClassName = 'Win32_Service'; ErrorAction = 'Stop' }
    if (-not $isLocal) { $cimArgs.ComputerName = $computer }
    $partOfDomain = $true
    try {
        $csArgs = @{ ClassName = 'Win32_ComputerSystem'; ErrorAction = 'Stop' }
        if (-not $isLocal) { $csArgs.ComputerName = $computer }
        $partOfDomain = (Get-CimInstance @csArgs).PartOfDomain
    } catch { }
    $all = Get-CimInstance @cimArgs
    foreach ($name in $ExpectedServices.Keys) {
        $exp = $ExpectedServices[$name]
        $svc = $all | Where-Object { $_.Name -eq $name }
        if (-not $svc) {
            $rows += [pscustomobject]@{ Computer=$computer; Service=$name; DisplayName=$exp.Display; Status='Not Installed'; StartupType='-'; ExpectedStatus=$exp.Status; ExpectedStartup=$exp.StartType; Result='MISSING'; Issue='Service not installed' }
            continue
        }
        $start = switch ($svc.StartMode) { 'Auto' { 'Automatic' } default { "$($svc.StartMode)" } }
        if ($start -eq 'Automatic' -and $svc.DelayedAutoStart) { $start = 'Automatic' }   # delayed counts as automatic
        $issues = @()
        $expStatus = $exp.Status
        if ($exp.DomainOnly -and -not $partOfDomain) { $expStatus = 'Any' }
        if ($expStatus -eq 'Running' -and $svc.State -ne 'Running') { $issues += "Should be Running" }
        if ($exp.StartType -ne 'Any' -and $start -eq 'Disabled') { $issues += "Startup Disabled" }
        elseif ($exp.StartType -eq 'Automatic' -and $start -ne 'Automatic') { $issues += "Startup should be Automatic" }
        $rows += [pscustomobject]@{
            Computer=$computer; Service=$name; DisplayName=$exp.Display; Status=$svc.State; StartupType=$start
            ExpectedStatus=$expStatus; ExpectedStartup=$exp.StartType
            Result = if ($issues) { 'MISMATCH' } else { 'Match' }; Issue = ($issues -join '; ')
        }
    }
    return $rows
}

function Show-Table($computer, $rows) {
    Write-Host ""
    Write-Host ("=" * 92) -ForegroundColor DarkCyan
    Write-Host "  $computer" -ForegroundColor Cyan
    Write-Host ("=" * 92) -ForegroundColor DarkCyan
    Write-Host ("  {0,-26} {1,-14} {2,-14} {3,-10} {4}" -f 'Service Name','Status','Startup Type','Expected','Result') -ForegroundColor Gray
    Write-Host ("  {0,-26} {1,-14} {2,-14} {3,-10} {4}" -f ('-'*24),('-'*12),('-'*12),('-'*8),('-'*20)) -ForegroundColor DarkGray
    foreach ($r in $rows) {
        $color = switch ($r.Result) { 'Match' { 'Green' } 'MISSING' { 'DarkYellow' } default { 'Red' } }
        $mark  = switch ($r.Result) { 'Match' { '[OK] Match' } 'MISSING' { '[--] Not installed' } default { "[X] MISMATCH - $($r.Issue)" } }
        Write-Host ("  {0,-26} {1,-14} {2,-14} {3,-10} {4}" -f $r.DisplayName, $r.Status, $r.StartupType, $r.ExpectedStatus, $mark) -ForegroundColor $color
    }
    $bad = @($rows | Where-Object Result -eq 'MISMATCH').Count
    $c = if ($bad) { 'Yellow' } else { 'Green' }
    Write-Host "  $bad mismatch(es)" -ForegroundColor $c
}

function Invoke-OnTarget($computer, [scriptblock]$sb, $argList) {
    if (Test-IsLocal $computer) { & $sb @argList } else { Invoke-Command -ComputerName $computer -ScriptBlock $sb -ArgumentList $argList -ErrorAction Stop }
}
$startSb = { param($n) Start-Service -Name $n -ErrorAction Stop; (Get-Service $n).Status.ToString() }
$autoSb  = { param($n) Set-Service -Name $n -StartupType Automatic -ErrorAction Stop; 'Automatic' }

# ---- Main ----
Write-Host "=== Service Health Scanner ===" -ForegroundColor Cyan
$default = if ($env:ITTOOLKIT_TARGET) { $env:ITTOOLKIT_TARGET } else { 'localhost' }
$inp = Read-Host "Computer name(s), comma-separated [$default]"
if (-not $inp) { $inp = $default }
$computers = @($inp -split '[,;\s]+' | Where-Object { $_ } | Select-Object -Unique)

$results = @()
foreach ($c in $computers) {
    Write-Host "Scanning $c ..." -ForegroundColor DarkGray
    if (-not (Test-IsLocal $c) -and -not (Test-Connection -ComputerName $c -Count 1 -Quiet)) {
        Write-Host "  $c is unreachable (ping failed) - skipping." -ForegroundColor Red; continue
    }
    try { $rows = @(Get-ServiceHealth $c); $results += $rows; Show-Table $c $rows }
    catch { Write-Host "  Failed to query ${c}: $($_.Exception.Message)" -ForegroundColor Red }
}
if (-not $results) { Write-Host "No results." -ForegroundColor Yellow; return }

while ($true) {
    $stopped = @($results | Where-Object { $_.Issue -like '*Should be Running*' })
    $badStart = @($results | Where-Object { $_.Issue -like '*Startup*' -and $CriticalAuto -contains $_.Service })
    Write-Host ""
    Write-Host "Actions:" -ForegroundColor Cyan
    Write-Host "  [1] Start stopped services one by one ($($stopped.Count))"
    Write-Host "  [2] Start ALL stopped services"
    Write-Host "  [3] Set startup type to Automatic for critical services ($($badStart.Count))"
    Write-Host "  [4] Export results to CSV"
    Write-Host "  [5] Re-scan"
    Write-Host "  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    switch ($a) {
        { $_ -in '1','2' } {
            if (-not $stopped) { Write-Host "  Nothing to start." -ForegroundColor Green; break }
            foreach ($r in $stopped) {
                if ($a -eq '1' -and -not (Confirm-YN "  Start $($r.DisplayName) on $($r.Computer)?")) { continue }
                try {
                    if ($r.StartupType -eq 'Disabled') {
                        if (-not (Confirm-YN "  $($r.DisplayName) is Disabled. Set to Automatic first?")) { continue }
                        $null = Invoke-OnTarget $r.Computer $autoSb @($r.Service); $r.StartupType = 'Automatic'
                    }
                    $st = Invoke-OnTarget $r.Computer $startSb @($r.Service)
                    $r.Status = $st; $r.Result = 'Fixed'; $r.Issue = ''
                    Write-Host "  Started $($r.DisplayName) on $($r.Computer): $st" -ForegroundColor Green
                } catch { Write-Host "  Failed to start $($r.DisplayName) on $($r.Computer): $($_.Exception.Message)" -ForegroundColor Red }
            }
        }
        '3' {
            if (-not $badStart) { Write-Host "  All critical services already Automatic." -ForegroundColor Green; break }
            foreach ($r in $badStart) {
                try { $null = Invoke-OnTarget $r.Computer $autoSb @($r.Service); $r.StartupType = 'Automatic'
                      $r.Issue = ($r.Issue -split '; ' | Where-Object { $_ -notlike '*Startup*' }) -join '; '
                      if (-not $r.Issue) { $r.Result = 'Fixed' }
                      Write-Host "  $($r.DisplayName) on $($r.Computer) -> Automatic" -ForegroundColor Green }
                catch { Write-Host "  Failed on $($r.Computer)/$($r.Service): $($_.Exception.Message)" -ForegroundColor Red }
            }
        }
        '4' {
            $path = Join-Path ([Environment]::GetFolderPath('Desktop')) ("ServiceHealth_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
            $results | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
            Write-Host "  Exported to $path" -ForegroundColor Green
        }
        '5' {
            $results = @()
            foreach ($c in $computers) { try { $rows = @(Get-ServiceHealth $c); $results += $rows; Show-Table $c $rows } catch { Write-Host "  ${c}: $($_.Exception.Message)" -ForegroundColor Red } }
        }
        'Q' { return }
        default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
    }
}
