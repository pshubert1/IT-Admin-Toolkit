# NAME: 🔍 DFS Health Check
# DESCRIPTION: Quick diagnostic for both DFS Namespaces and Replication — finds issues, explains them, offers fixes
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    One-click DFS health scanner covering both Namespaces and Replication.
    Auto-discovers configuration, checks everything, explains problems in
    plain English, and offers interactive fixes.
#>

$ErrorActionPreference = 'Stop'
$script:Issues = 0
$script:Fixed  = 0

function Write-Banner($t) { Write-Host "`n$('=' * 70)" -FG Cyan; Write-Host "  $t" -FG Cyan; Write-Host "$('=' * 70)" -FG Cyan }
function Write-Issue($m)  { $script:Issues++; Write-Host "`n[ISSUE] $m" -FG Yellow }
function Write-Ok($m)     { Write-Host "[ OK  ] $m" -FG Green }
function Write-Info($m)   { Write-Host "        $m" -FG Gray }
function Ask-Fix([string]$q, [scriptblock]$a) {
    $r = Read-Host "  -> $q (Y/N)"
    if ($r -match '^[Yy]') {
        try { & $a; $script:Fixed++; Write-Host "  Fixed." -FG Green }
        catch { Write-Host "  Fix failed: $($_.Exception.Message)" -FG Red }
    } else { Write-Info "Skipped." }
}

Write-Banner "DFS HEALTH CHECK — Namespaces + Replication"
$domain = (Get-WmiObject Win32_ComputerSystem).Domain
Write-Host "Domain: $domain   Server: $env:COMPUTERNAME" -FG White

# ── Module detection ─────────────────────────────────────────────
$hasDFSR = [bool](Get-Module -ListAvailable DFSR -EA SilentlyContinue)
$hasDFSN = [bool](Get-Module -ListAvailable DFSN -EA SilentlyContinue)
$hasDiag = [bool](Get-Command dfsrdiag.exe -EA SilentlyContinue)
if ($hasDFSR) { Import-Module DFSR }
if ($hasDFSN) { Import-Module DFSN }

if (-not $hasDFSR -and -not $hasDFSN -and -not $hasDiag) {
    Write-Host "No DFS tools found. Install RSAT:" -FG Red
    Write-Host "  Install-WindowsFeature RSAT-DFS-Mgmt-Con" -FG Yellow
    Write-Host "  Add-WindowsCapability -Online -Name Rsat.FileServices.Tools~~~~0.0.1.0" -FG Yellow
    Read-Host "Press Enter to exit"; return
}

# ══════════════════════════════════════════════════════════════════
#  PART 1: DFS REPLICATION (DFSR)
# ══════════════════════════════════════════════════════════════════
Write-Banner "PART 1: DFS REPLICATION"

if ($hasDFSR) {
    $groups = @(Get-DfsReplicationGroup -EA SilentlyContinue)
    if ($groups.Count -eq 0) {
        Write-Info "No DFSR replication groups found on this domain."
    } else {
        Write-Host "Found $($groups.Count) replication group(s)" -FG White

        foreach ($grp in $groups) {
            $gn = $grp.GroupName
            Write-Host "`n--- Group: $gn ---" -FG Cyan

            # Members
            $members = @(Get-DfsrMember -GroupName $gn -EA SilentlyContinue)
            Write-Host "  Members: $($members.Count) ($($members.ComputerName -join ', '))" -FG White

            # Check DFSR service on each member
            foreach ($m in $members) {
                $srv = $m.ComputerName
                try {
                    $svc = Get-Service -ComputerName $srv -Name DFSR -EA Stop
                    if ($svc.Status -ne 'Running') {
                        Write-Issue "DFSR service is '$($svc.Status)' on $srv"
                        Write-Info "Replication is stopped on this server."
                        Ask-Fix "Start DFSR service on $srv?" {
                            Get-Service -ComputerName $srv -Name DFSR | Start-Service
                        }
                    } else {
                        Write-Ok "DFSR running on $srv"
                    }
                } catch {
                    Write-Issue "Cannot reach DFSR service on $srv"
                    $ping = Test-Connection $srv -Count 1 -Quiet -EA SilentlyContinue
                    Write-Info "  Ping: $(if ($ping) {'OK'} else {'FAILED'})"
                }
            }

            # Replication state via WMI
            foreach ($m in $members) {
                $srv = $m.ComputerName
                try {
                    $state = Invoke-Command -ComputerName $srv -ScriptBlock {
                        param($g)
                        Get-WmiObject -Namespace 'root\microsoftdfs' -Class DfsrReplicatedFolderInfo -EA SilentlyContinue |
                            Where-Object { $_.ReplicationGroupName -eq $g } |
                            Select-Object ReplicatedFolderName, State
                    } -ArgumentList $gn -EA Stop
                    foreach ($s in $state) {
                        $stateText = switch ([int]$s.State) {
                            0 {'Uninitialized'} 1 {'Initialized'} 2 {'Initial Sync'}
                            3 {'Auto Recovery'} 4 {'Normal'} 5 {'In Error'} default {"Unknown ($($s.State))"}
                        }
                        if ([int]$s.State -eq 4) {
                            Write-Ok "$srv / $($s.ReplicatedFolderName): $stateText"
                        } else {
                            Write-Issue "$srv / $($s.ReplicatedFolderName): $stateText"
                            if ([int]$s.State -eq 5) {
                                Write-Info "State 5 = Error. Check DFS Replication event log on $srv for details."
                                Write-Info "Common fix: non-authoritative restore with 'Set-DfsrMembership ... -PrimaryMember `$false'"
                            } elseif ([int]$s.State -eq 2) {
                                Write-Info "State 2 = Initial sync still in progress. This is normal after setup or recovery."
                            }
                        }
                    }
                } catch {
                    Write-Info "Could not check replication state on ${srv}: $($_.Exception.Message)"
                }
            }

            # Backlog between pairs
            if ($hasDiag) {
                $folders = @(Get-DfsReplicatedFolder -GroupName $gn -EA SilentlyContinue)
                foreach ($fld in $folders) {
                    $fn = $fld.FolderName
                    foreach ($src in $members) { foreach ($dst in $members) {
                        if ($src.ComputerName -eq $dst.ComputerName) { continue }
                        try {
                            $out = (& dfsrdiag.exe backlog /rgname:$gn /rfname:$fn /smem:$($src.ComputerName) /rmem:$($dst.ComputerName) 2>&1) -join "`n"
                            $cnt = $null
                            if ($out -match 'Backlog File Count:\s*(\d+)') { $cnt = [int]$Matches[1] }
                            elseif ($out -match 'No Backlog') { $cnt = 0 }

                            if ($cnt -eq $null) {
                                Write-Issue "Backlog UNKNOWN: $($src.ComputerName) -> $($dst.ComputerName) ($fn)"
                                Write-Info "Could not query backlog. Connection or permission issue."
                            } elseif ($cnt -gt 500) {
                                Write-Issue "Backlog HIGH: $cnt files from $($src.ComputerName) -> $($dst.ComputerName) ($fn)"
                                Write-Info "Large backlog means replication is behind. Check bandwidth, disk space, and event logs."
                            } elseif ($cnt -gt 0) {
                                Write-Info "Backlog: $cnt files $($src.ComputerName) -> $($dst.ComputerName) ($fn)"
                            } else {
                                Write-Ok "No backlog: $($src.ComputerName) -> $($dst.ComputerName) ($fn)"
                            }
                        } catch {
                            Write-Info "Backlog check failed for $($src.ComputerName)->$($dst.ComputerName)"
                        }
                    } }
                }
            }
        }
    }

    # Recent DFSR events
    Write-Host "`n--- Recent DFSR Events ---" -FG Cyan
    try {
        $dfsrEvents = @(Get-WinEvent -FilterHashtable @{
            LogName = 'DFS Replication'
            Level   = 1,2,3
            StartTime = (Get-Date).AddDays(-3)
        } -MaxEvents 15 -EA SilentlyContinue)

        if ($dfsrEvents.Count -gt 0) {
            Write-Issue "$($dfsrEvents.Count) DFSR warning/error events in last 3 days"
            $dfsrEvents | Group-Object Id | Sort-Object Count -Descending | ForEach-Object {
                Write-Info "  Event $($_.Name): $($_.Count)x"
            }
        } else {
            Write-Ok "No DFSR error events in last 3 days"
        }
    } catch { Write-Info "Could not read DFSR event log" }

} else {
    Write-Info "DFSR PowerShell module not available. Skipping replication checks."
    Write-Info "Install: Install-WindowsFeature RSAT-DFS-Mgmt-Con"
}

# ══════════════════════════════════════════════════════════════════
#  PART 2: DFS NAMESPACES
# ══════════════════════════════════════════════════════════════════
Write-Banner "PART 2: DFS NAMESPACES"

if ($hasDFSN) {
    $roots = @(Get-DfsnRoot -EA SilentlyContinue)
    if ($roots.Count -eq 0) {
        Write-Info "No DFS namespaces found."
    } else {
        Write-Host "Found $($roots.Count) namespace(s)" -FG White

        foreach ($root in $roots) {
            $ns = $root.Path
            Write-Host "`n--- Namespace: $ns ---" -FG Cyan

            # Root accessibility
            $rootOk = Test-Path $ns -EA SilentlyContinue
            if ($rootOk) { Write-Ok "Root accessible" }
            else { Write-Issue "Root NOT accessible: $ns"; continue }

            # Root targets
            try {
                $rTargets = @(Get-DfsnRootTarget -Path $ns -EA Stop)
                $rOffline = @($rTargets | Where-Object { $_.State -ne 'Online' })
                if ($rOffline.Count -gt 0) {
                    Write-Issue "$($rOffline.Count) root target(s) offline"
                    foreach ($ro in $rOffline) {
                        Write-Info "  $($ro.TargetPath) = $($ro.State)"
                        Ask-Fix "Set $($ro.TargetPath) Online?" {
                            Set-DfsnRootTarget -Path $ns -TargetPath $ro.TargetPath -State Online
                        }
                    }
                } else {
                    Write-Ok "$($rTargets.Count) root target(s) online"
                }
            } catch {}

            # Referral config
            Write-Info "Ordering: $($root.ReferralOrdering)  TTL: $($root.TimeToLiveSec)s  Type: $($root.Type)"

            # Sample folders (first 50)
            try {
                $folders = @(Get-DfsnFolder -Path "$ns\*" -EA Stop | Select-Object -First 50)
                $badCount = 0
                foreach ($fld in $folders) {
                    $targets = @(Get-DfsnFolderTarget -Path $fld.Path -EA SilentlyContinue)
                    $offline = @($targets | Where-Object { $_.State -ne 'Online' })
                    $noTarget = ($targets.Count -eq 0)

                    if ($noTarget) {
                        Write-Issue "No targets: $($fld.Path.Split('\')[-1])"
                        $badCount++
                    } elseif ($offline.Count -gt 0) {
                        Write-Issue "$($offline.Count) offline target(s): $($fld.Path.Split('\')[-1])"
                        foreach ($o in $offline) { Write-Info "  $($o.TargetPath)" }
                        $badCount++
                    }
                }
                if ($badCount -eq 0) {
                    Write-Ok "All $($folders.Count) folder(s) checked — targets healthy"
                }
            } catch {
                Write-Info "Could not enumerate folders: $($_.Exception.Message)"
            }
        }
    }

    # Namespace events
    Write-Host "`n--- Recent Namespace Events ---" -FG Cyan
    try {
        $nsEv = @(Get-WinEvent -FilterHashtable @{
            LogName = 'Microsoft-Windows-DFSN-Server/Operational'
            Level = 1,2,3; StartTime = (Get-Date).AddDays(-3)
        } -MaxEvents 10 -EA SilentlyContinue)
        if ($nsEv.Count -gt 0) {
            Write-Issue "$($nsEv.Count) namespace warning/error events in last 3 days"
        } else { Write-Ok "No namespace errors in last 3 days" }
    } catch { Write-Info "Could not read namespace event log" }

} else {
    Write-Info "DFSN PowerShell module not available. Skipping namespace checks."
    Write-Info "Install: Install-WindowsFeature RSAT-DFS-Mgmt-Con"
}

# ══════════════════════════════════════════════════════════════════
#  SUMMARY
# ══════════════════════════════════════════════════════════════════
Write-Banner "SUMMARY"
Write-Host "Issues found:  $($script:Issues)" -FG $(if ($script:Issues -gt 0) {'Yellow'} else {'Green'})
Write-Host "Fixes applied: $($script:Fixed)" -FG $(if ($script:Fixed -gt 0) {'Green'} else {'White'})

if ($script:Issues -eq 0) {
    Write-Host "`nDFS looks healthy!" -FG Green
} else {
    Write-Host "`nNext steps:" -FG Yellow
    Write-Host "  - For detailed DFSR maintenance: run 'DFSR Maintenance' script with -Apply" -FG Gray
    Write-Host "  - For namespace deep-dive: run 'DFS Namespace Check' script" -FG Gray
    Write-Host "  - Check event logs on problem servers: eventvwr > DFS Replication" -FG Gray
}

Write-Host ""
Read-Host "Press Enter to exit"
