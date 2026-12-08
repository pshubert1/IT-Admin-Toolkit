# NAME: 🔧 DFSR Maintenance
# DESCRIPTION: DFSR health check + safe space cleanup — auto-discovers servers, checks backlog, cleans Conflict/PreExisting/Staging
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  DFSR health check + safe space cleanup for all members, run from ONE server.
  Default = REPORT ONLY. Add -Apply to make changes (each one asks for YES).
  All logs are written centrally to C:\DfsrMaint\<timestamp> on THIS server.

.DESCRIPTION
  Auto-discovers DFSR replication group members from AD (no hardcoded servers).
  If DFSR PowerShell module is not available, falls back to manual server entry.

.EXAMPLE
  .\Invoke-DfsrMaintenance.ps1                                   # report only
  .\Invoke-DfsrMaintenance.ps1 -Apply -CleanConflict             # purge Conflict&Deleted
  .\Invoke-DfsrMaintenance.ps1 -Apply -CleanPreExisting           # delete PreExisting
  .\Invoke-DfsrMaintenance.ps1 -Apply -SetStagingQuotaGB 40      # lower staging quota
#>
[CmdletBinding()]
param(
    [string[]]$Servers,                 # auto-discovered if blank
    [string]$GroupName,                 # auto-discovered if blank
    [string]$FolderName,                # auto-discovered if blank
    [string]$LogRoot    = 'C:\DfsrMaint',
    [switch]$Apply,
    [switch]$CleanConflict,
    [switch]$CleanPreExisting,
    [switch]$ForcePreExisting,
    [int]$SetStagingQuotaGB = 0,
    [int]$MaxBacklogForQuota = 50,
    [switch]$IncludeLargestFiles,
    [int]$EventHours = 168
)

$ErrorActionPreference = 'Stop'
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogDir = Join-Path $LogRoot $stamp
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path (Join-Path $LogDir 'Transcript.log') | Out-Null

$script:Actions = New-Object System.Collections.ArrayList
function Write-Action($Server, $Action, $Status, $Detail) {
    $row = New-Object PSObject -Property ([ordered]@{
        Time = (Get-Date -Format 's'); Server = $Server; Action = $Action; Status = $Status; Detail = $Detail })
    [void]$script:Actions.Add($row)
    $c = switch ($Status) { 'Applied' {'Green'} 'Failed' {'Red'} 'Skipped' {'Yellow'} default {'Gray'} }
    Write-Host ("[{0}] {1,-10} {2,-22} {3}" -f $Status, $Server, $Action, $Detail) -ForegroundColor $c
}
function Confirm-Change($Text) {
    if (-not $Apply) { return $false }
    $a = Read-Host "$Text`n  Type YES to proceed"
    return ($a -ceq 'YES')
}

Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  DFSR Maintenance - $(if ($Apply) {'APPLY MODE'} else {'REPORT ONLY'})" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host "Logs: $LogDir" -ForegroundColor Gray

# ── Prerequisites ────────────────────────────────────────────────
if (-not (Get-Command dfsrdiag.exe -ErrorAction SilentlyContinue)) {
    Stop-Transcript | Out-Null
    throw "dfsrdiag not found. Install: Install-WindowsFeature RSAT-DFS-Mgmt-Con"
}
$haveDfsrModule = [bool](Get-Module -ListAvailable -Name DFSR)
if ($haveDfsrModule) { Import-Module DFSR }

# ── Auto-Discovery ───────────────────────────────────────────────
if ($haveDfsrModule) {
    # Discover replication groups
    if (-not $GroupName) {
        $allGroups = @(Get-DfsReplicationGroup -ErrorAction SilentlyContinue)
        if ($allGroups.Count -eq 0) {
            Write-Host "No DFSR replication groups found." -ForegroundColor Red
            Stop-Transcript | Out-Null; return
        } elseif ($allGroups.Count -eq 1) {
            $GroupName = $allGroups[0].GroupName
            Write-Host "Auto-selected group: $GroupName" -ForegroundColor Green
        } else {
            Write-Host "`nAvailable replication groups:" -ForegroundColor Yellow
            for ($i = 0; $i -lt $allGroups.Count; $i++) {
                Write-Host "  [$i] $($allGroups[$i].GroupName)" -ForegroundColor White
            }
            $pick = Read-Host "Select group number (0-$($allGroups.Count - 1))"
            $GroupName = $allGroups[[int]$pick].GroupName
        }
    }
    # Discover folder
    if (-not $FolderName) {
        $allFolders = @(Get-DfsReplicatedFolder -GroupName $GroupName -ErrorAction SilentlyContinue)
        if ($allFolders.Count -eq 1) {
            $FolderName = $allFolders[0].FolderName
            Write-Host "Auto-selected folder: $FolderName" -ForegroundColor Green
        } elseif ($allFolders.Count -gt 1) {
            Write-Host "`nFolders in '$GroupName':" -ForegroundColor Yellow
            for ($i = 0; $i -lt $allFolders.Count; $i++) {
                Write-Host "  [$i] $($allFolders[$i].FolderName)" -ForegroundColor White
            }
            $pick = Read-Host "Select folder number"
            $FolderName = $allFolders[[int]$pick].FolderName
        }
    }
    # Discover members
    if (-not $Servers -or $Servers.Count -eq 0) {
        $members = @(Get-DfsrMember -GroupName $GroupName -ErrorAction SilentlyContinue)
        $Servers = @($members.ComputerName)
        Write-Host "Auto-discovered $($Servers.Count) member(s): $($Servers -join ', ')" -ForegroundColor Green
    }
} else {
    Write-Host "DFSR module not available — using manual entry." -ForegroundColor Yellow
    if (-not $GroupName)  { $GroupName  = Read-Host "Replication Group name" }
    if (-not $FolderName) { $FolderName = Read-Host "Replicated Folder name" }
    if (-not $Servers -or $Servers.Count -eq 0) {
        $input = Read-Host "Server names (comma-separated)"
        $Servers = $input -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    }
}

Write-Host "`nGroup: $GroupName | Folder: $FolderName | Servers: $($Servers -join ', ')" -ForegroundColor Cyan

# ── Remote collector (read-only) ─────────────────────────────────
$collect = {
    param($GroupName, $FolderName, $EventHours, $IncludeLargest)
    $ErrorActionPreference = 'SilentlyContinue'
    function GB($b) { [math]::Round(([double]$b) / 1GB, 2) }
    function SizeOf($p) {
        if (-not (Test-Path -LiteralPath $p)) { return 0 }
        $s = 0L; Get-ChildItem -LiteralPath $p -Recurse -Force | Where-Object { -not $_.PSIsContainer } | ForEach-Object { $s += $_.Length }; $s
    }
    $o = @{ Computer = $env:COMPUTERNAME; Time = (Get-Date) }
    $o.Service = [string](Get-Service DFSR).Status
    $rf = Get-WmiObject -Namespace 'root\microsoftdfs' -Class DfsrReplicatedFolderInfo |
          Where-Object { $_.ReplicationGroupName -eq $GroupName -and $_.ReplicatedFolderName -eq $FolderName } | Select-Object -First 1
    $o.State = $(if ($rf) { [int]$rf.State } else { -1 })
    $cfg = Get-WmiObject -Namespace 'root\microsoftdfs' -Class DfsrReplicatedFolderConfig |
           Where-Object { $_.ReplicatedFolderName -eq $FolderName } | Select-Object -First 1
    $cp = $(if ($cfg) { $cfg.RootPath } else { $null })
    $o.ContentPath = $cp
    $o.StagingPath = $(if ($cfg) { $cfg.StagingPath } else { $null })
    $o.StagingQuotaGB = $(if ($cfg) { [math]::Round($cfg.StagingSizeInMb / 1024, 1) } else { $null })
    $o.ConflictQuotaGB = $(if ($cfg) { [math]::Round($cfg.ConflictSizeInMb / 1024, 1) } else { $null })
    if ($cp) {
        $priv = Join-Path $cp 'DfsrPrivate'
        $o.StagingUsedGB  = GB (SizeOf $o.StagingPath)
        $o.ConflictUsedGB = GB (SizeOf (Join-Path $priv 'ConflictAndDeleted'))
        $pre = Join-Path $priv 'PreExisting'
        $o.PreExistingGB  = GB (SizeOf $pre)
        $man = Join-Path $priv 'PreExistingManifest.xml'
        $o.ManifestFound = Test-Path -LiteralPath $man
        $o.PreChecked = 0; $o.PreMissing = 0; $o.PreMissingSample = @()
        if ($o.ManifestFound -and $o.PreExistingGB -gt 0) {
            $txt = [IO.File]::ReadAllText($man)
            foreach ($mt in [regex]::Matches($txt, '<Path>(.*?)</Path>')) {
                $p = $mt.Groups[1].Value -replace '^\\\\\.\\', ''
                $o.PreChecked++
                if (-not (Test-Path -LiteralPath $p)) {
                    $o.PreMissing++
                    if ($o.PreMissingSample.Count -lt 20) { $o.PreMissingSample += $p }
                }
            }
        }
        $drv = $cp.Substring(0, 2)
        $v = Get-WmiObject Win32_Volume | Where-Object { $_.DriveLetter -eq $drv }
        $o.Drive = $drv; $o.SizeGB = GB $v.Capacity; $o.FreeGB = GB $v.FreeSpace
        $o.FreePct = [math]::Round(100 * $v.FreeSpace / $v.Capacity, 1)
        $o.Top32GB = $null
        if ($IncludeLargest) {
            $o.Top32GB = GB ((Get-ChildItem -LiteralPath $cp -Recurse -Force | Where-Object { -not $_.PSIsContainer -and $_.FullName -notlike "$priv*" } |
                Sort-Object Length -Descending | Select-Object -First 32 | Measure-Object Length -Sum).Sum)
        }
    }
    $o.Events = @(Get-WinEvent -FilterHashtable @{ LogName = 'DFS Replication'; Id = 2104,2212,2213,4012,4202,4204,4206,4208,5002,5008,5014; StartTime = (Get-Date).AddHours(-$EventHours) } |
        Select-Object @{n='Server';e={$env:COMPUTERNAME}}, TimeCreated, Id,
                      @{n='Message';e={ $m = [string]$_.Message; if ($m.Length -gt 400) { $m.Substring(0,400) } else { $m } }})
    New-Object PSObject -Property $o
}

# ── Collect from all servers ─────────────────────────────────────
$data = @{}
foreach ($s in $Servers) {
    try {
        Write-Host "Collecting from $s ..." -ForegroundColor Yellow
        $data[$s] = Invoke-Command -ComputerName $s -ScriptBlock $collect -ArgumentList $GroupName, $FolderName, $EventHours, $IncludeLargestFiles.IsPresent
        Write-Action $s 'Collect' 'OK' "Service=$($data[$s].Service) State=$($data[$s].State)"
    } catch { Write-Action $s 'Collect' 'Failed' $_.Exception.Message }
}

# ── Connectivity + time skew ─────────────────────────────────────
$conn = @()
foreach ($s in $Servers) {
    $ping = Test-Connection $s -Count 2 -Quiet
    $rpc  = $false
    try { $t = New-Object Net.Sockets.TcpClient; $iar = $t.BeginConnect($s, 135, $null, $null); $rpc = $iar.AsyncWaitHandle.WaitOne(3000) -and $t.Connected; $t.Close() } catch {}
    $skew = $null
    if ($data[$s]) { $skew = [math]::Round(((Get-Date) - $data[$s].Time).TotalSeconds, 0) }
    $conn += New-Object PSObject -Property ([ordered]@{ Server = $s; Ping = $ping; RPC135 = $rpc; ApproxTimeSkewSec = $skew })
    if (-not $ping -or -not $rpc) { Write-Action $s 'Connectivity' 'Warning' "Ping=$ping RPC135=$rpc" }
}

# ── Backlog ──────────────────────────────────────────────────────
$backlog = @()
foreach ($src in $Servers) { foreach ($dst in $Servers) { if ($src -ne $dst) {
    $out = (& dfsrdiag.exe backlog /rgname:$GroupName /rfname:$FolderName /smem:$src /rmem:$dst 2>&1) -join "`n"
    $cnt = $null
    if ($out -match 'Backlog File Count:\s*(\d+)') { $cnt = [int]$Matches[1] }
    elseif ($out -match 'No Backlog') { $cnt = 0 }
    $backlog += New-Object PSObject -Property ([ordered]@{ Source = $src; Destination = $dst; Backlog = $cnt; Raw = $(if ($cnt -eq $null) { $out.Substring(0, [math]::Min(300, $out.Length)) } else { '' }) })
} } }

# ── Health summary ───────────────────────────────────────────────
$health = foreach ($s in $Servers) {
    $d = $data[$s]; if (-not $d) { continue }
    New-Object PSObject -Property ([ordered]@{
        Server = $s; Service = $d.Service; State = $d.State; Drive = $d.Drive; FreeGB = $d.FreeGB; FreePct = $d.FreePct
        StagingUsedGB = $d.StagingUsedGB; StagingQuotaGB = $d.StagingQuotaGB
        ConflictUsedGB = $d.ConflictUsedGB; ConflictQuotaGB = $d.ConflictQuotaGB
        PreExistingGB = $d.PreExistingGB; ManifestFound = $d.ManifestFound; PreChecked = $d.PreChecked; PreMissing = $d.PreMissing
        Top32GB = $d.Top32GB; Events5002 = @($d.Events | Where-Object { $_.Id -eq 5002 }).Count })
}
$events = @(); foreach ($s in $Servers) { if ($data[$s]) { $events += $data[$s].Events } }

Write-Host "`n===== HEALTH (State 4=Normal, 2=InitSync, 5=Error) =====" -ForegroundColor Cyan
$health | Format-Table -AutoSize
Write-Host "===== BACKLOG =====" -ForegroundColor Cyan
$backlog | Format-Table Source, Destination, Backlog -AutoSize
Write-Host "===== CONNECTIVITY =====" -ForegroundColor Cyan
$conn | Format-Table -AutoSize

# ── Safety gate ──────────────────────────────────────────────────
function Test-Safe($s) {
    $d = $data[$s]
    if (-not $d)                  { return "no data collected" }
    if ($d.Service -ne 'Running') { return "DFSR service is $($d.Service)" }
    if ($d.State -ne 4)           { return "replicated folder state is $($d.State), not 4 (Normal)" }
    return $null
}

# ── 1. Conflict & Deleted cleanup ────────────────────────────────
if ($CleanConflict) { foreach ($s in $Servers) {
    $why = Test-Safe $s
    if ($why) { Write-Action $s 'CleanConflict' 'Skipped' $why; continue }
    $d = $data[$s]
    if ($d.ConflictUsedGB -lt 1) { Write-Action $s 'CleanConflict' 'Skipped' "only $($d.ConflictUsedGB) GB"; continue }
    if (-not $Apply) { Write-Action $s 'CleanConflict' 'Planned' "would purge $($d.ConflictUsedGB) GB"; continue }
    if (-not (Confirm-Change "Purge Conflict&Deleted on $s ($($d.ConflictUsedGB) GB)?")) { Write-Action $s 'CleanConflict' 'Skipped' 'not confirmed'; continue }
    try {
        $rv = Invoke-Command -ComputerName $s -ArgumentList $GroupName, $FolderName -ScriptBlock {
            param($g, $f)
            $rf = Get-WmiObject -Namespace 'root\microsoftdfs' -Class DfsrReplicatedFolderInfo |
                  Where-Object { $_.ReplicationGroupName -eq $g -and $_.ReplicatedFolderName -eq $f }
            ($rf.CleanupConflictDirectory()).ReturnValue }
        if ($rv -eq 0) { Write-Action $s 'CleanConflict' 'Applied' 'ReturnValue 0' }
        else           { Write-Action $s 'CleanConflict' 'Failed' "ReturnValue $rv" }
    } catch { Write-Action $s 'CleanConflict' 'Failed' $_.Exception.Message }
} }

# ── 2. PreExisting cleanup ───────────────────────────────────────
$preRows = @()
foreach ($s in $Servers) { if ($data[$s]) {
    foreach ($p in @($data[$s].PreMissingSample)) { $preRows += New-Object PSObject -Property @{ Server = $s; MissingFromShare = $p } } } }
if ($CleanPreExisting) { foreach ($s in $Servers) {
    $why = Test-Safe $s
    if ($why) { Write-Action $s 'CleanPreExisting' 'Skipped' $why; continue }
    $d = $data[$s]
    if ($d.PreExistingGB -lt 0.01) { Write-Action $s 'CleanPreExisting' 'Skipped' 'empty'; continue }
    if (-not $ForcePreExisting) {
        if (-not $d.ManifestFound) { Write-Action $s 'CleanPreExisting' 'Skipped' 'no manifest (use -ForcePreExisting)'; continue }
        if ($d.PreMissing -gt 0)   { Write-Action $s 'CleanPreExisting' 'Skipped' "$($d.PreMissing)/$($d.PreChecked) missing from share"; continue }
    }
    if (-not $Apply) { Write-Action $s 'CleanPreExisting' 'Planned' "would delete $($d.PreExistingGB) GB"; continue }
    if (-not (Confirm-Change "Delete $($d.PreExistingGB) GB PreExisting on $s?")) { Write-Action $s 'CleanPreExisting' 'Skipped' 'not confirmed'; continue }
    try {
        $rc = Invoke-Command -ComputerName $s -ArgumentList $d.ContentPath -ScriptBlock {
            param($cp)
            $pre = Join-Path $cp 'DfsrPrivate\PreExisting'
            $empty = Join-Path $env:TEMP ('empty_' + [guid]::NewGuid())
            New-Item -ItemType Directory $empty | Out-Null
            & robocopy.exe $empty $pre /MIR /R:0 /W:0 /NFL /NDL /NJH /NJS | Out-Null
            $code = $LASTEXITCODE
            Remove-Item $empty -Force
            $code }
        if ($rc -lt 8) { Write-Action $s 'CleanPreExisting' 'Applied' "robocopy=$rc" }
        else           { Write-Action $s 'CleanPreExisting' 'Failed' "robocopy=$rc" }
    } catch { Write-Action $s 'CleanPreExisting' 'Failed' $_.Exception.Message }
} }

# ── 3. Staging quota ─────────────────────────────────────────────
if ($SetStagingQuotaGB -gt 0) { foreach ($s in $Servers) {
    $why = Test-Safe $s
    if ($why) { Write-Action $s 'StagingQuota' 'Skipped' $why; continue }
    $d = $data[$s]
    $bl = @($backlog | Where-Object { $_.Source -eq $s -or $_.Destination -eq $s })
    $bad = @($bl | Where-Object { $_.Backlog -eq $null -or $_.Backlog -gt $MaxBacklogForQuota })
    if ($bad.Count) { Write-Action $s 'StagingQuota' 'Skipped' "backlog too high"; continue }
    if ($SetStagingQuotaGB -ge $d.StagingQuotaGB) { Write-Action $s 'StagingQuota' 'Skipped' "current <= target"; continue }
    if (-not $Apply) { Write-Action $s 'StagingQuota' 'Planned' "$($d.StagingQuotaGB) -> $SetStagingQuotaGB GB"; continue }
    if (-not $haveDfsrModule) { Write-Action $s 'StagingQuota' 'Skipped' 'DFSR module missing'; continue }
    if (-not (Confirm-Change "Set staging on $s from $($d.StagingQuotaGB) to $SetStagingQuotaGB GB?")) { Write-Action $s 'StagingQuota' 'Skipped' 'not confirmed'; continue }
    try {
        Set-DfsrMembership -GroupName $GroupName -FolderName $FolderName -ComputerName $s -StagingPathQuotaInMB ($SetStagingQuotaGB * 1024) -Force | Out-Null
        & dfsrdiag.exe pollad /member:$s | Out-Null
        Write-Action $s 'StagingQuota' 'Applied' "$($d.StagingQuotaGB) -> $SetStagingQuotaGB GB"
    } catch { Write-Action $s 'StagingQuota' 'Failed' $_.Exception.Message }
} }

# ── Central logs ─────────────────────────────────────────────────
$health  | Export-Csv (Join-Path $LogDir 'Health.csv')       -NoTypeInformation
$backlog | Export-Csv (Join-Path $LogDir 'Backlog.csv')      -NoTypeInformation
$events  | Export-Csv (Join-Path $LogDir 'Events.csv')       -NoTypeInformation
$conn    | Export-Csv (Join-Path $LogDir 'Connectivity.csv') -NoTypeInformation
$preRows | Export-Csv (Join-Path $LogDir 'PreExisting.csv')  -NoTypeInformation
$script:Actions | Export-Csv (Join-Path $LogDir 'Actions.csv') -NoTypeInformation

Write-Host "`n===== ACTIONS =====" -ForegroundColor Cyan
$script:Actions | Format-Table Time, Server, Action, Status, Detail -AutoSize -Wrap
Write-Host "All logs: $LogDir" -ForegroundColor Green
Stop-Transcript | Out-Null
