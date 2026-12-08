# NAME: 🌐 DFS Namespace Check
# DESCRIPTION: Deep namespace troubleshooter — finds broken links, offline targets, stale referrals, and config issues
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Deep DFS Namespace troubleshooter. Enumerates every namespace, folder,
    and target. Finds broken links, offline targets, unreachable shares,
    stale referrals, and configuration problems. Offers interactive fixes.
#>

$ErrorActionPreference = 'Stop'
$script:Issues = 0; $script:Fixed = 0
$script:Tested = 0; $script:Failed = 0

function Write-Banner($t) { Write-Host "`n$('=' * 70)" -FG Cyan; Write-Host "  $t" -FG Cyan; Write-Host "$('=' * 70)" -FG Cyan }
function Write-Issue($m)  { $script:Issues++; Write-Host "`n[ISSUE] $m" -FG Yellow }
function Write-Ok($m)     { Write-Host "[ OK  ] $m" -FG Green }
function Write-Info($m)   { Write-Host "        $m" -FG Gray }
function Write-Warn($m)   { Write-Host "[WARN ] $m" -FG DarkYellow }
function Ask-Fix([string]$q, [scriptblock]$a) {
    $r = Read-Host "  -> $q (Y/N)"
    if ($r -match '^[Yy]') {
        try { & $a; $script:Fixed++; Write-Host "  Fixed." -FG Green }
        catch { Write-Host "  Fix failed: $($_.Exception.Message)" -FG Red }
    } else { Write-Info "Skipped." }
}

Write-Banner "DFS NAMESPACE DEEP CHECK"

# ── Prereqs ──────────────────────────────────────────────────────
if (-not (Get-Module -ListAvailable DFSN -EA SilentlyContinue)) {
    Write-Host "DFSN module not found. Install RSAT DFS tools:" -FG Red
    Write-Host "  Install-WindowsFeature RSAT-DFS-Mgmt-Con" -FG Yellow
    Write-Host "  Add-WindowsCapability -Online -Name Rsat.FileServices.Tools~~~~0.0.1.0" -FG Yellow
    Read-Host "Press Enter to exit"; return
}
Import-Module DFSN

# ── 1. Enumerate Namespaces ──────────────────────────────────────
Write-Banner "NAMESPACE DISCOVERY"
$roots = @(Get-DfsnRoot -EA SilentlyContinue)
if ($roots.Count -eq 0) {
    Write-Host "No DFS namespaces found in this domain." -FG Red
    Read-Host "Press Enter to exit"; return
}
Write-Host "Found $($roots.Count) namespace(s):" -FG White
$roots | ForEach-Object { Write-Host "  $($_.Path)  [$($_.Type)]  State=$($_.State)" -FG Gray }

# ── 2. DFS service on namespace servers ──────────────────────────
Write-Banner "DFS SERVICE HEALTH"
$nsServers = @()
foreach ($root in $roots) {
    try {
        $rTargets = @(Get-DfsnRootTarget -Path $root.Path -EA SilentlyContinue)
        foreach ($rt in $rTargets) {
            $server = ($rt.TargetPath -split '\\' | Where-Object { $_ })[0]
            if ($server -and $nsServers -notcontains $server) { $nsServers += $server }
        }
    } catch {}
}
Write-Host "Checking DFS service on $($nsServers.Count) namespace server(s)..." -FG White

foreach ($srv in $nsServers) {
    try {
        $svc = Get-Service -ComputerName $srv -Name 'Dfs' -EA Stop
        if ($svc.Status -ne 'Running') {
            Write-Issue "DFS service is '$($svc.Status)' on $srv"
            Write-Info "Namespaces hosted on this server will be unreachable."
            Ask-Fix "Start DFS service on $srv?" {
                Get-Service -ComputerName $srv -Name 'Dfs' | Start-Service
            }
        } else { Write-Ok "DFS service running on $srv" }
    } catch {
        $ping = Test-Connection $srv -Count 1 -Quiet -EA SilentlyContinue
        if (-not $ping) {
            Write-Issue "$srv is unreachable (ping failed)"
            Write-Info "This server hosts namespace targets but cannot be contacted."
        } else {
            Write-Issue "Cannot query DFS service on $srv (access denied?)"
        }
    }
}

# ── 3. Deep folder/target scan ───────────────────────────────────
foreach ($root in $roots) {
    $ns = $root.Path
    Write-Banner "NAMESPACE: $ns"

    # Root state
    if ($root.State -ne 'Online') {
        Write-Issue "Namespace root is $($root.State)"
    }

    # Root accessibility
    if (Test-Path $ns -EA SilentlyContinue) {
        Write-Ok "Root path accessible"
    } else {
        Write-Issue "Root path NOT accessible: $ns"
        Write-Info "Clients cannot browse this namespace at all."
    }

    # Root targets
    try {
        $rTargets = @(Get-DfsnRootTarget -Path $ns -EA Stop)
        Write-Host "  Root targets: $($rTargets.Count)" -FG White
        foreach ($rt in $rTargets) {
            if ($rt.State -ne 'Online') {
                Write-Issue "Root target OFFLINE: $($rt.TargetPath)"
                Ask-Fix "Set root target $($rt.TargetPath) to Online?" {
                    Set-DfsnRootTarget -Path $ns -TargetPath $rt.TargetPath -State Online
                }
            } else {
                # Test if the share behind the target actually responds
                $reachable = Test-Path $rt.TargetPath -EA SilentlyContinue
                if (-not $reachable) {
                    Write-Issue "Root target Online but UNREACHABLE: $($rt.TargetPath)"
                    Write-Info "DFS says it's online, but the share can't be accessed. Check the server and share."
                } else {
                    Write-Ok "Root target OK: $($rt.TargetPath)"
                }
            }
        }
        # Check for single point of failure
        $onlineRoots = @($rTargets | Where-Object { $_.State -eq 'Online' })
        if ($rTargets.Count -gt 1 -and $onlineRoots.Count -eq 1) {
            Write-Warn "Only 1 of $($rTargets.Count) root targets is online — single point of failure"
        }
    } catch {
        Write-Info "Could not enumerate root targets: $($_.Exception.Message)"
    }

    # Configuration
    Write-Host "`n  Configuration:" -FG Cyan
    Write-Info "Type: $($root.Type)"
    Write-Info "Referral ordering: $(if ($root.ReferralOrdering) {$root.ReferralOrdering} else {'Default'})"
    $ttl = $root.TimeToLiveSec
    Write-Info "Referral TTL: ${ttl}s ($(if ($ttl -lt 300) {'low — frequent referral lookups'} elseif ($ttl -gt 1800) {'high — slow failover'} else {'normal'}))"

    if ($ttl -lt 60) {
        Write-Warn "TTL under 60s causes heavy AD/namespace load"
    } elseif ($ttl -gt 3600) {
        Write-Warn "TTL over 1 hour means clients cache stale referrals a long time"
    }

    # Folder scan
    Write-Host "`n  Scanning folders..." -FG Cyan
    try {
        $folders = @(Get-DfsnFolder -Path "$ns\*" -EA Stop)
        Write-Host "  Found $($folders.Count) folder(s)" -FG White

        $offlineTargets = @()
        $unreachableTargets = @()
        $noTargetFolders = @()
        $okCount = 0

        foreach ($fld in $folders) {
            $script:Tested++
            $fName = $fld.Path.Split('\')[-1]

            if ($fld.State -ne 'Online') {
                Write-Issue "Folder OFFLINE: $fName"
                continue
            }

            $targets = @(Get-DfsnFolderTarget -Path $fld.Path -EA SilentlyContinue)

            if ($targets.Count -eq 0) {
                $noTargetFolders += $fld
                Write-Issue "No targets: $fName (folder exists but points nowhere)"
                Ask-Fix "Remove orphaned folder '$fName'?" {
                    Remove-DfsnFolder -Path $fld.Path -Force
                }
                continue
            }

            $folderOk = $true
            foreach ($tgt in $targets) {
                if ($tgt.State -ne 'Online') {
                    $offlineTargets += [PSCustomObject]@{Folder=$fName; Target=$tgt.TargetPath; State=$tgt.State}
                    $folderOk = $false
                } else {
                    $reachable = Test-Path $tgt.TargetPath -EA SilentlyContinue
                    if (-not $reachable) {
                        $unreachableTargets += [PSCustomObject]@{Folder=$fName; Target=$tgt.TargetPath}
                        $folderOk = $false
                    }
                }
            }
            if ($folderOk) { $okCount++ }
        }

        # Report offline targets
        if ($offlineTargets.Count -gt 0) {
            Write-Issue "$($offlineTargets.Count) OFFLINE target(s) found:"
            $offlineTargets | ForEach-Object {
                Write-Info "  $($_.Folder) -> $($_.Target) [$($_.State)]"
            }
            Ask-Fix "Set all $($offlineTargets.Count) offline targets to Online?" {
                foreach ($ot in $offlineTargets) {
                    $fPath = "$ns\$($ot.Folder)"
                    Set-DfsnFolderTarget -Path $fPath -TargetPath $ot.Target -State Online -EA SilentlyContinue
                }
            }
        }

        # Report unreachable
        if ($unreachableTargets.Count -gt 0) {
            Write-Issue "$($unreachableTargets.Count) target(s) marked Online but UNREACHABLE:"
            $unreachableTargets | ForEach-Object {
                Write-Info "  $($_.Folder) -> $($_.Target)"
            }
            Write-Info "These shares don't respond. The server may be down, the share removed, or permissions deny access."
            Ask-Fix "Set unreachable targets to Offline (prevents client timeouts)?" {
                foreach ($ut in $unreachableTargets) {
                    $fPath = "$ns\$($ut.Folder)"
                    Set-DfsnFolderTarget -Path $fPath -TargetPath $ut.Target -State Offline -EA SilentlyContinue
                }
            }
        }

        # Report no-target folders
        if ($noTargetFolders.Count -gt 0) {
            Write-Issue "$($noTargetFolders.Count) folder(s) with NO targets (orphaned)"
            Write-Info "These namespace entries exist but point to nothing."
        }

        Write-Ok "$okCount of $($folders.Count) folders fully healthy"

    } catch {
        Write-Issue "Could not enumerate folders: $($_.Exception.Message)"
    }
}

# ── 4. Event log scan ────────────────────────────────────────────
Write-Banner "NAMESPACE EVENT LOG"
try {
    $logs = @('Microsoft-Windows-DFSN-Server/Operational', 'Microsoft-Windows-DFSN-Server/Admin')
    $nsEvents = @()
    foreach ($log in $logs) {
        $nsEvents += @(Get-WinEvent -FilterHashtable @{
            LogName = $log; Level = 1,2,3; StartTime = (Get-Date).AddDays(-7)
        } -MaxEvents 15 -EA SilentlyContinue)
    }
    if ($nsEvents.Count -gt 0) {
        Write-Issue "$($nsEvents.Count) namespace warning/error events in last 7 days:"
        $nsEvents | Group-Object Id | Sort-Object Count -Descending | ForEach-Object {
            Write-Info "  Event $($_.Name): $($_.Count)x"
        }
        $nsEvents | Select-Object -First 5 | ForEach-Object {
            $msg = $_.Message; if ($msg.Length -gt 150) { $msg = $msg.Substring(0,150) + '...' }
            Write-Info "  [$($_.TimeCreated.ToString('MM/dd HH:mm'))] ID $($_.Id): $msg"
        }
    } else {
        Write-Ok "No namespace errors in last 7 days"
    }
} catch { Write-Info "Could not read namespace event log." }

# ── Summary ──────────────────────────────────────────────────────
Write-Banner "SUMMARY"
Write-Host "Folders scanned: $($script:Tested)" -FG White
Write-Host "Issues found:    $($script:Issues)" -FG $(if ($script:Issues) {'Yellow'} else {'Green'})
Write-Host "Fixes applied:   $($script:Fixed)" -FG $(if ($script:Fixed) {'Green'} else {'White'})

if ($script:Issues -eq 0) {
    Write-Host "`nAll DFS namespaces look healthy!" -FG Green
} else {
    Write-Host "`nCommon root causes:" -FG Yellow
    Write-Host "  - Server decommissioned but share not removed from namespace" -FG Gray
    Write-Host "  - Share renamed/moved without updating DFS" -FG Gray
    Write-Host "  - Server offline or firewall blocking SMB (TCP 445)" -FG Gray
    Write-Host "  - AD replication delay for domain-based namespaces" -FG Gray
    Write-Host "  - DFS service stopped on namespace server" -FG Gray
}

Write-Host ""
Read-Host "Press Enter to exit"
