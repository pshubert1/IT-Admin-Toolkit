# NAME: 🔍 DHCP Lease Check
# DESCRIPTION: Finds and fixes DHCP lease exhaustion, BAD_ADDRESS entries, expired leases, and scope issues
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator
# ===================== DHCP Lease Exhaustion - Interactive Check & Fix =====================
# Paste into PowerShell ISE (run as Administrator) and press F5.
# Finds issues, explains each one, and asks before fixing anything.

# ---------- Settings (edit if needed) ----------
$DhcpServer        = $env:COMPUTERNAME   # or a remote DHCP server name
$UsageThreshold    = 85                  # % used before a scope is flagged
$NewLeaseHours     = 8                   # suggested lease duration for busy scopes
$ConflictAttempts  = 2                   # conflict detection attempts to set
$BackupPath        = "C:\DhcpBackup\$(Get-Date -Format 'yyyyMMdd_HHmmss')"
# -----------------------------------------------

$ErrorActionPreference = 'Stop'
$script:BackedUp = $false
$script:Issues   = 0
$script:Fixed    = 0

function Write-Issue($msg) { $script:Issues++; Write-Host "`n[ISSUE] $msg" -ForegroundColor Yellow }
function Write-Ok($msg)    { Write-Host "[ OK  ] $msg" -ForegroundColor Green }
function Write-Info($msg)  { Write-Host "        $msg" -ForegroundColor Gray }

function Ensure-Backup {
    if ($script:BackedUp) { return }
    Write-Host "  Backing up DHCP to $BackupPath ..." -ForegroundColor Cyan
    New-Item -Path $BackupPath -ItemType Directory -Force | Out-Null
    Backup-DhcpServer -ComputerName $DhcpServer -Path $BackupPath
    Export-DhcpServer -ComputerName $DhcpServer -File "$BackupPath\DhcpExport.xml" -Leases -Force
    $script:BackedUp = $true
    Write-Host "  Backup complete." -ForegroundColor Cyan
}

function Ask-Fix([string]$question, [scriptblock]$action) {
    $answer = Read-Host "  -> $question (Y/N)"
    if ($answer -match '^[Yy]') {
        try {
            Ensure-Backup
            & $action
            $script:Fixed++
            Write-Host "  Fixed." -ForegroundColor Green
        } catch {
            Write-Host "  Fix failed: $($_.Exception.Message)" -ForegroundColor Red
        }
    } else {
        Write-Info "Skipped."
    }
}

Write-Host "=== DHCP health check on $DhcpServer ===" -ForegroundColor Cyan

# 1. Module
if (-not (Get-Module -ListAvailable DhcpServer)) {
    Write-Host "DhcpServer PowerShell module not found. Install RSAT DHCP tools or run on the DHCP server." -ForegroundColor Red
    return
}
Import-Module DhcpServer

# 2. Service
$svc = Get-Service -ComputerName $DhcpServer -Name DHCPServer -ErrorAction SilentlyContinue
if (-not $svc) { Write-Host "DHCP Server service not found on $DhcpServer." -ForegroundColor Red; return }
if ($svc.Status -ne 'Running') {
    Write-Issue "DHCP Server service is $($svc.Status)."
    Ask-Fix "Start the DHCP Server service?" { $svc | Start-Service }
} else { Write-Ok "DHCP service is running." }

# 3. AD authorization
try {
    $auth = Get-DhcpServerInDC | Where-Object { $_.DnsName -like "$DhcpServer*" -or $_.DnsName -like "*$DhcpServer*" }
    if (-not $auth) {
        Write-Issue "Server does not appear to be authorized in Active Directory (it won't hand out leases)."
        Ask-Fix "Authorize $DhcpServer in AD?" {
            $fqdn = [System.Net.Dns]::GetHostEntry($DhcpServer).HostName
            $ip   = ([System.Net.Dns]::GetHostAddresses($DhcpServer) | Where-Object AddressFamily -eq 'InterNetwork')[0].IPAddressToString
            Add-DhcpServerInDC -DnsName $fqdn -IPAddress $ip
        }
    } else { Write-Ok "Server is authorized in AD." }
} catch { Write-Info "Could not check AD authorization (non-domain or no rights): $($_.Exception.Message)" }

# 4. Conflict detection
$settings = Get-DhcpServerSetting -ComputerName $DhcpServer
if ($settings.ConflictDetectionAttempts -eq 0) {
    Write-Issue "Conflict detection is OFF. Static IPs inside scopes can cause BAD_ADDRESS leases."
    Ask-Fix "Set conflict detection attempts to $ConflictAttempts?" {
        Set-DhcpServerSetting -ComputerName $DhcpServer -ConflictDetectionAttempts $ConflictAttempts
    }
} else { Write-Ok "Conflict detection attempts: $($settings.ConflictDetectionAttempts)" }

# 5. Scopes
$scopes = Get-DhcpServerv4Scope -ComputerName $DhcpServer
if (-not $scopes) { Write-Host "No IPv4 scopes found." -ForegroundColor Red; return }

foreach ($scope in $scopes) {
    $id    = $scope.ScopeId
    $stats = Get-DhcpServerv4ScopeStatistics -ComputerName $DhcpServer -ScopeId $id
    $pct   = [math]::Round($stats.PercentageInUse, 1)
    Write-Host "`n--- Scope $id ($($scope.Name)) : $pct% used, $($stats.Free) free, lease $($scope.LeaseDuration) ---" -ForegroundColor Cyan

    # Inactive scope
    if ($scope.State -ne 'Active') {
        Write-Issue "Scope $id is $($scope.State)."
        Ask-Fix "Activate scope $id?" { Set-DhcpServerv4Scope -ComputerName $DhcpServer -ScopeId $id -State Active }
    }

    $leases = Get-DhcpServerv4Lease -ComputerName $DhcpServer -ScopeId $id -ErrorAction SilentlyContinue
    $now    = Get-Date

    # BAD_ADDRESS / declined
    $bad = @($leases | Where-Object { $_.HostName -eq 'BAD_ADDRESS' -or $_.AddressState -like '*Declined*' })
    if ($bad.Count -gt 0) {
        Write-Issue "$($bad.Count) BAD_ADDRESS/declined leases in $id (usually static IPs in the scope or IP conflicts)."
        $bad | Select-Object -First 10 IPAddress, ClientId, AddressState | Format-Table -AutoSize | Out-String | Write-Host
        Ask-Fix "Remove these $($bad.Count) BAD_ADDRESS leases?" {
            $bad | ForEach-Object { Remove-DhcpServerv4Lease -ComputerName $DhcpServer -ScopeId $id -IPAddress $_.IPAddress }
        }
        Write-Info "Tip: add exclusions for any devices that use static IPs inside this range."
    }

    # Expired leases still held (not reservations)
    $expired = @($leases | Where-Object {
        $_.AddressState -notlike '*Reservation*' -and $_.LeaseExpiryTime -and $_.LeaseExpiryTime -lt $now })
    if ($expired.Count -gt 0) {
        Write-Issue "$($expired.Count) expired leases still held in $id."
        Ask-Fix "Remove these $($expired.Count) expired leases?" {
            $expired | ForEach-Object { Remove-DhcpServerv4Lease -ComputerName $DhcpServer -ScopeId $id -IPAddress $_.IPAddress }
        }
    }

    # Duplicate hostnames (often MAC randomization)
    $dupes = $leases | Where-Object { $_.HostName -and $_.HostName -ne 'BAD_ADDRESS' } |
             Group-Object HostName | Where-Object Count -gt 1
    if ($dupes) {
        Write-Issue "$(@($dupes).Count) hostnames hold multiple leases in $id (likely phone/laptop MAC randomization)."
        $dupes | Sort-Object Count -Descending | Select-Object -First 10 Name, Count | Format-Table -AutoSize | Out-String | Write-Host
        Write-Info "Fix on the client/Wi-Fi side (disable private MAC for the SSID) or shorten lease time."
    }

    # High usage → lease duration
    if ($pct -ge $UsageThreshold) {
        Write-Issue "Scope $id is $pct% full (threshold $UsageThreshold%)."
        if ($scope.LeaseDuration -gt [TimeSpan]::FromHours($NewLeaseHours)) {
            Ask-Fix "Shorten lease duration on $id from $($scope.LeaseDuration) to $NewLeaseHours hours?" {
                Set-DhcpServerv4Scope -ComputerName $DhcpServer -ScopeId $id -LeaseDuration ([TimeSpan]::FromHours($NewLeaseHours))
            }
        }
        Write-Info "If still full after cleanup: widen the subnet (e.g. /24 -> /23), add a superscope, or split devices onto another VLAN."
    } else { Write-Ok "Usage is under threshold." }
}

# 6. Recent DHCP events
try {
    $events = Get-WinEvent -ComputerName $DhcpServer -FilterHashtable @{
        LogName='System'; ProviderName='Microsoft-Windows-DHCP-Server'; Id=1020,1063; StartTime=(Get-Date).AddDays(-1)
    } -ErrorAction SilentlyContinue
    if ($events) {
        Write-Issue "$($events.Count) 'scope full / no addresses' events (1020/1063) in the last 24h."
        $events | Select-Object -First 5 TimeCreated, Id, Message | Format-List | Out-String | Write-Host
    } else { Write-Ok "No scope-exhaustion events in the last 24h." }
} catch { Write-Info "Could not read event log: $($_.Exception.Message)" }

# Summary
Write-Host "`n=== Done: $script:Issues issue(s) found, $script:Fixed fix(es) applied ===" -ForegroundColor Cyan
if ($script:BackedUp) { Write-Host "Backup saved to $BackupPath (restore with Restore-DhcpServer -Path '$BackupPath')." -ForegroundColor Cyan }