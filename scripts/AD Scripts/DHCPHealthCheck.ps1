# NAME: 🔍 DHCP Health Check
# DESCRIPTION: Checks DHCP database/backup health and guides fixes for Event 1010/1016
# STYLE: Dark.TButton
# INTERACTIVE: true
<#
.SYNOPSIS
    All-in-one DHCP health check + guided repair for Event 1010/1016
    ("error while accessing the DHCP database") and backup problems.

.DESCRIPTION
    Paste into PowerShell ISE (v5.1) and press F5. Runs on the DHCP server
    itself (elevated). Flow:
      PHASE 1 - Evidence: service, DHCP events (1010/1014/1016/...), Jet
                codes, ESENT errors, disk space, dhcp.mdb, backup folder age,
                backup path/interval, Defender + 3rd-party AV, NTFS perms.
      PHASE 2 - Findings summary with a verdict.
      PHASE 3 - Interactive prompts: for each detected issue it asks y/n
                before doing anything (AV exclusion, service restart,
                jetpack, backup-folder rebuild, create folder, fix backup
                path/interval, take a fresh backup, XML export).
    Everything is logged to C:\Temp\DHCPHealth\<timestamp>.log.

    Downtime notes: jetpack and backup-folder rebuild briefly stop the DHCP
    service (seconds). You are prompted before each one.
#>

# ============================== CONFIG =====================================
$LogFolder         = 'C:\Temp\DHCPHealth'
$DhcpFolder        = "$env:SystemRoot\System32\Dhcp"
$DefaultBackupPath = "$DhcpFolder\backup"
$LookbackDays      = 30      # context window for events
$SinceDays         = 7       # "still an issue" recurrence window
$MinFreeGB         = 5       # disk space alert threshold

# ============================== SETUP ======================================
$ErrorActionPreference = 'Continue'
$stamp   = (Get-Date).ToString('yyyyMMdd_HHmmss')
$logFile = Join-Path $LogFolder ("DHCPHealth_{0}.log" -f $stamp)
$script:ExitCode = 0

function Write-Log {
    param([string]$Level, [string]$Message, [ConsoleColor]$Color = 'Gray')
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line -ForegroundColor $Color
    try { Add-Content -Path $logFile -Value $line -Encoding UTF8 } catch {}
}
function Write-Section { param([string]$Title)
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor Cyan
    Write-Host ("  {0}" -f $Title) -ForegroundColor Cyan
    Write-Host ('=' * 70) -ForegroundColor Cyan
    Add-Content -Path $logFile -Value ('=' * 70) -Encoding UTF8
    Add-Content -Path $logFile -Value ("  {0}" -f $Title) -Encoding UTF8
}
function Ask {
    param([string]$Question)
    $answer = Read-Host ("{0} [y/N]" -f $Question)
    return ($answer -match '^[Yy]')
}

New-Item -Path $LogFolder -ItemType Directory -Force | Out-Null
Write-Section 'DHCP ALL-IN-ONE HEALTH CHECK - PHASE 1: EVIDENCE'
Write-Log 'INFO' ("Started on '{0}'. Log: {1}" -f $env:COMPUTERNAME, $logFile) 'White'

# ======================= PHASE 1: EVIDENCE GATHERING =======================

# --- 1. Service -------------------------------------------------------------
$svc = Get-Service -Name DHCPServer -ErrorAction SilentlyContinue
if (-not $svc) {
    Write-Log 'ERROR' 'DHCP Server service (DHCPServer) not found - is this the DHCP server?' 'Red'
    Write-Host 'Script cannot continue meaningfully. Press Enter to exit.' -ForegroundColor Red
    Read-Host | Out-Null
    return
}
Write-Log 'INFO' ("DHCPServer service: {0}, startup: {1}" -f $svc.Status, $svc.StartType) $(if ($svc.Status -eq 'Running') {'Green'} else {'Red'})

# --- 2. DHCP events ----------------------------------------------------------
$eventIds = @(1010, 1009, 1014, 1016, 1017, 1018, 1019, 1004, 1008, 1062)
$since    = (Get-Date).AddDays(-$SinceDays)
$lookback = (Get-Date).AddDays(-$LookbackDays)

$events = Get-WinEvent -FilterHashtable @{
    ProviderName = 'Microsoft-Windows-DHCP-Server'
    Id           = $eventIds
    StartTime    = $lookback
} -ErrorAction SilentlyContinue

$recent1010 = @(); $recent1016 = @(); $jetEvents = @(); $recentJet = @()
if ($events) {
    foreach ($g in ($events | Group-Object Id | Sort-Object Name)) {
        $latest = ($g.Group | Measure-Object TimeCreated -Maximum).Maximum
        Write-Log 'INFO' ("Event {0}: {1} occurrence(s) in {2} days. Most recent: {3:yyyy-MM-dd HH:mm:ss}" -f $g.Name, $g.Count, $LookbackDays, $latest) 'Gray'
    }
    $recent1010 = @($events | Where-Object { $_.Id -eq 1010 -and $_.TimeCreated -gt $since })
    $recent1016 = @($events | Where-Object { $_.Id -eq 1016 -and $_.TimeCreated -gt $since })
    $jetEvents  = @($events | Where-Object { $_.Id -eq 1014 })
    $recentJet  = @($jetEvents | Where-Object { $_.TimeCreated -gt $since })

    if ($recent1010.Count) {
        Write-Log 'ALERT' ("Event 1010 (database cleanup error): {0} occurrence(s) since {1:yyyy-MM-dd}. Latest: {2:yyyy-MM-dd HH:mm:ss}" -f $recent1010.Count, $since, ($recent1010 | Sort-Object TimeCreated -Descending | Select-Object -First 1).TimeCreated) 'Red'
        foreach ($e in ($recent1010 | Sort-Object TimeCreated -Descending | Select-Object -First 3)) {
            Write-Log 'ALERT' ("   {0:yyyy-MM-dd HH:mm:ss} | {1}" -f $e.TimeCreated, ($e.Message -replace "`r`n", ' | ')) 'Red'
        }
    } else { Write-Log 'OK' 'No Event 1010 in the recurrence window.' 'Green' }

    if ($recent1016.Count) {
        Write-Log 'ALERT' ("Event 1016 (backup error): {0} occurrence(s) since {1:yyyy-MM-dd}." -f $recent1016.Count, $since) 'Red'
    }
    if ($recentJet.Count) {
        Write-Log 'ALERT' ("Event 1014 (Jet database): {0} occurrence(s) since {1:yyyy-MM-dd} - CORRUPTION LIKELY." -f $recentJet.Count, $since) 'Red'
        foreach ($e in ($recentJet | Sort-Object TimeCreated -Descending | Select-Object -First 3)) {
            Write-Log 'ALERT' ("   {0:yyyy-MM-dd HH:mm:ss} | {1}" -f $e.TimeCreated, ($e.Message -replace "`r`n", ' | ')) 'Red'
        }
    } elseif ($recent1010.Count -or $recent1016.Count) {
        Write-Log 'OK' 'No Event 1014 (Jet) errors - true database corruption is UNLIKELY. Points to file access/lock (AV) or backup-folder problems.' 'Green'
    }
} else {
    Write-Log 'OK' ("No DHCP-Server error events (1010/1014/1016/...) in the last {0} days." -f $LookbackDays) 'Green'
}

# --- 3. ESENT errors mentioning DHCP ----------------------------------------
$esent = Get-WinEvent -FilterHashtable @{ ProviderName='ESENT'; Level=1,2,3; StartTime=$lookback } -ErrorAction SilentlyContinue |
         Where-Object { $_.Message -match 'dhcp' }
if ($esent) {
    Write-Log 'WARN' ("{0} ESENT error(s) mentioning DHCP in the Application log:" -f $esent.Count) 'Yellow'
    foreach ($e in ($esent | Select-Object -First 3)) {
        Write-Log 'WARN' ("   {0:yyyy-MM-dd HH:mm:ss} | {1}" -f $e.TimeCreated, ($e.Message -replace "`r`n", ' | ')) 'Yellow'
    }
} else { Write-Log 'OK' 'No ESENT errors mentioning DHCP.' 'Green' }

# --- 4. Disk space ------------------------------------------------------------
$dbDrive = $DhcpFolder.Substring(0, 2)
$disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$dbDrive'" -ErrorAction SilentlyContinue
$freeGB = 0
if ($disk) {
    $freeGB = [math]::Round($disk.FreeSpace / 1GB, 2)
    Write-Log 'INFO' ("Drive {0} free space: {1} GB of {2} GB." -f $dbDrive, $freeGB, [math]::Round($disk.Size / 1GB, 2)) 'Gray'
    if ($freeGB -lt $MinFreeGB) { Write-Log 'ALERT' ("Low disk space on {0} - common cause of Jet write failures." -f $dbDrive) 'Red' }
}

# --- 5. Database + backup folder ----------------------------------------------
$mdb = Get-ChildItem -LiteralPath $DhcpFolder -Filter 'dhcp.mdb' -ErrorAction SilentlyContinue
if ($mdb) {
    Write-Log 'INFO' ("Database: {0} ({1:N1} MB, last write {2:yyyy-MM-dd HH:mm:ss})" -f $mdb.FullName, ($mdb.Length / 1MB), $mdb.LastWriteTime) 'Gray'
} else { Write-Log 'WARN' 'dhcp.mdb not found in the DHCP folder.' 'Yellow' }

$backupPathCfg = ''; $backupInterval = 0
try {
    $db = Get-DhcpServerDatabase -ErrorAction Stop
    $backupPathCfg  = $db.BackupPath
    $backupInterval = [int]$db.BackupInterval
    Write-Log 'INFO' ("Configured backup path: '{0}' | interval: {1} min" -f $backupPathCfg, $backupInterval) 'Gray'
} catch {
    Write-Log 'WARN' ("Could not read Get-DhcpServerDatabase: {0}" -f $_.Exception.Message) 'Yellow'
}

$reg = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\DHCPServer\Parameters' -ErrorAction SilentlyContinue
if ($reg) {
    Write-Log 'INFO' ("Registry DatabasePath='{0}' BackupDatabasePath='{1}'" -f $reg.DatabasePath, $reg.BackupDatabasePath) 'Gray'
    if ($reg.DatabasePath -and -not (Test-Path -LiteralPath $reg.DatabasePath)) { Write-Log 'ALERT' 'Registry database path does not exist!' 'Red' }
}

$backupPathToUse = if ($backupPathCfg) { $backupPathCfg } elseif ($reg -and $reg.BackupDatabasePath) { $reg.BackupDatabasePath } else { $DefaultBackupPath }
$pathRoot = $null; try { $pathRoot = [System.IO.Path]::GetPathRoot($backupPathToUse) } catch {}
$driveOk  = ($pathRoot -and (Test-Path -LiteralPath $pathRoot))
$folderMissing = $false
$newestBak = $null

if (-not (Test-Path -LiteralPath $backupPathToUse)) {
    if ($driveOk) { Write-Log 'ALERT' ("Backup folder '{0}' is MISSING (drive exists)." -f $backupPathToUse) 'Red' }
    else          { Write-Log 'ALERT' ("Backup path '{0}' is on an UNAVAILABLE drive/root." -f $backupPathToUse) 'Red' }
    $folderMissing = $true
} else {
    $newestBak = Get-ChildItem -LiteralPath $backupPathToUse -Recurse -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newestBak) {
        $ageH = ((Get-Date) - $newestBak.LastWriteTime).TotalHours
        Write-Log 'INFO' ("Newest backup file: {0} ({1:N1} hours old)" -f $newestBak.FullName, $ageH) 'Gray'
        if ($ageH -gt 24) { Write-Log 'WARN' ("Backup is stale ({0:N0} h) - automatic backup may be failing." -f $ageH) 'Yellow' }
    } else {
        Write-Log 'ALERT' 'Backup folder exists but contains NO files.' 'Red'
        $folderMissing = $true
    }
}

# --- 6. Defender + third-party AV ---------------------------------------------
$defenderOk = $false; $defenderAvailable = $false
try {
    $prefs = Get-MpPreference -ErrorAction Stop
    $defenderAvailable = $true
    $hit = @($prefs.ExclusionPath) | Where-Object { $_ -and $_ -like '*Dhcp*' }
    if ($hit) { Write-Log 'OK' ("Defender exclusion for DHCP folder present: {0}" -f ($hit -join ', ')) 'Green'; $defenderOk = $true }
    else      { Write-Log 'WARN' 'No Defender exclusion for the DHCP folder (top cause of 1010+1016 pairs).' 'Yellow' }
} catch { Write-Log 'INFO' 'Defender cmdlets not available - check your AV console manually.' 'Gray' }

# --- 6b. AV product attribution - identify WHO is likely locking the DB ------
$avCatalog = @(
    @{ Pattern = 'SentinelAgent|SentinelServiceHost|SentinelStaticEngine|SentinelHelperService|SentinelMonitor'
       Product = 'SentinelOne'
       Where   = 'SentinelOne Management Console > Policies > the policy for this server > Exclusions > Add Exclusion'
       What    = 'Type: Path (Windows). Value: C:\Windows\System32\Dhcp\* (recursive). If your S1 version supports it, use a combined Process+Path exclusion scoped to C:\Windows\System32\svchost.exe' },
    @{ Pattern = 'CSFalcon|csagent'
       Product = 'CrowdStrike Falcon'
       Where   = 'Falcon console > Configuration > Prevention policy > Exclusions'
       What    = 'Path exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'Mcshield|VsTskMgr|mfeavsvc|mfevtp'
       Product = 'McAfee / Trellix'
       Where   = 'ePO > System Tree > policy assigned to this server > On-Access Scan > Exclusions'
       What    = 'Path exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'ccSvcHst|rtvscan|smc.exe'
       Product = 'Symantec / Broadcom SEP'
       Where   = 'SEPM > Clients > policy > Virus and Spyware Protection > Exceptions'
       What    = 'Folder exception: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'ntrtscan|TmListen|PccNTMon|TmPfw'
       Product = 'Trend Micro'
       Where   = 'Worry-Free Business Security / Apex Central > scan exclusions'
       What    = 'Folder exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'ekrn|egui'
       Product = 'ESET'
       Where   = 'ESET PROTECT > Detection engine > Exclusions > Performance exclusions'
       What    = 'Path exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = '^avp$|kavfs'
       Product = 'Kaspersky'
       Where   = 'Kaspersky Security Center > Policies > Exclusions / Trusted zone'
       What    = 'Trusted zone path: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'vsserv|bdagent|bdservicehost'
       Product = 'Bitdefender'
       Where   = 'GravityZone > Policies > Antimalware > Exclusions'
       What    = 'Path exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'SAVService|SophosFS|SophosHealth|sophos'
       Product = 'Sophos'
       Where   = 'Sophos Central > Global settings > Global scanning exclusions'
       What    = 'Path exclusion: C:\Windows\System32\Dhcp' },
    @{ Pattern = 'Cylancesvc|CylanceOptics'
       Product = 'Cylance / BlackBerry'
       Where   = 'Cylance console > Zones > policy > File Exclusions'
       What    = 'File/folder exclusion: C:\Windows\System32\Dhcp' }
)

$procNames = @(Get-Process | Select-Object -ExpandProperty Name -Unique)
$svcNames  = @(Get-Service | ForEach-Object { $_.Name; $_.DisplayName })
$avSuspect = $null
$avSuspectWhere = ''
$avSuspectWhat = ''
foreach ($av in $avCatalog) {
    $hitProc = @($procNames | Where-Object { $_ -match $av.Pattern })
    $hitSvc  = @($svcNames  | Where-Object { $_ -match $av.Pattern })
    if ($hitProc.Count -or $hitSvc.Count) {
        $avSuspect = $av.Product
        $avSuspectWhere = $av.Where
        $avSuspectWhat  = $av.What
        $evidence = (@($hitProc) + @($hitSvc) | Select-Object -Unique -First 5) -join ', '
        Write-Log 'ALERT' ("AV PRODUCT IDENTIFIED: {0}" -f $av.Product) 'Red'
        Write-Log 'ALERT' ("   Evidence (processes/services): {0}" -f $evidence) 'Red'
        Write-Log 'ALERT' ("   WHERE to whitelist: {0}" -f $av.Where) 'Red'
        Write-Log 'ALERT' ("   WHAT to whitelist:  {0}" -f $av.What) 'Red'
        break
    }
}

# Registered AV via SecurityCenter2 (often absent on servers - non-fatal)
try {
    $avWmi = Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop
    foreach ($a in $avWmi) {
        Write-Log 'INFO' ("SecurityCenter2 registered AV product: {0}" -f $a.displayName) 'Gray'
        if (-not $avSuspect -and $a.displayName -notmatch 'Windows Defender|Microsoft Defender') {
            $avSuspect = $a.displayName
            $avSuspectWhere = 'the product vendor management console'
            $avSuspectWhat  = "Path exclusion: $DhcpFolder (recursive)"
        }
    }
} catch { }

# SentinelOne install directory check (extra confirmation)
$s1dir = Get-ChildItem 'C:\Program Files\SentinelOne' -Directory -ErrorAction SilentlyContinue
if ($s1dir) {
    Write-Log 'INFO' ("SentinelOne agent installation found: {0}" -f ($s1dir.Name -join ', ')) 'Gray'
    Write-Log 'INFO' 'Note: local S1 exclusions (sentinelctl) require a passphrase and are overridden by console policy - apply exclusions from the management console.' 'Gray'
}

# --- 7. NTFS permissions --------------------------------------------------------
if (Test-Path -LiteralPath $DhcpFolder) {
    $svcAcct = (Get-CimInstance Win32_Service -Filter "Name='DHCPServer'" -ErrorAction SilentlyContinue).StartName
    Write-Log 'INFO' ("DHCP service runs as: {0}" -f $svcAcct) 'Gray'
    $acl = Get-Acl -LiteralPath $DhcpFolder
    if ($svcAcct -match 'LocalSystem') {
        # LocalSystem uses the machine SYSTEM account - NETWORK SERVICE ACE is irrelevant
        $sysOk = $false
        foreach ($rule in $acl.Access) {
            if ($rule.IdentityReference -like '*SYSTEM*' -and $rule.FileSystemRights -match 'FullControl|Modify|Write') { $sysOk = $true }
        }
        if ($sysOk) { Write-Log 'OK' 'SYSTEM has write access to the DHCP folder (service runs as LocalSystem).' 'Green' }
        else        { Write-Log 'ALERT' 'SYSTEM lacks write access to the DHCP folder.' 'Red' }
    }
    else {
        $nsOk = $false
        foreach ($rule in $acl.Access) {
            if ($rule.IdentityReference -like '*NETWORK SERVICE*' -and $rule.FileSystemRights -match 'FullControl|Modify|Write') { $nsOk = $true }
        }
        if ($nsOk) { Write-Log 'OK' 'NETWORK SERVICE has write access to the DHCP folder.' 'Green' }
        else       { Write-Log 'ALERT' 'NETWORK SERVICE lacks write access to the DHCP folder (service runs as NETWORK SERVICE).' 'Red' }
    }
}

# ======================= PHASE 2: FINDINGS SUMMARY ==========================
Write-Section 'PHASE 2: FINDINGS'
$issueActive = ($recent1010.Count -gt 0) -or ($recent1016.Count -gt 0) -or ($recentJet.Count -gt 0)
$backupStale = ($newestBak -eq $null) -or (((Get-Date) - $newestBak.LastWriteTime).TotalHours -gt 24)

if (-not $issueActive -and -not $backupStale -and -not $folderMissing -and $svc.Status -eq 'Running') {
    Write-Log 'OK' 'RESULT: No active issues detected. DHCP database and backups look healthy.' 'Green'
    Write-Host ''
    Write-Host ("Full log: {0}" -f $logFile) -ForegroundColor White
    return
}
if ($issueActive) {
    $script:ExitCode = 1
    if ($recentJet.Count) {
        Write-Log 'ALERT' 'VERDICT: Jet database errors present - treat as possible corruption. Jetpack and/or restore from backup recommended.' 'Red'
    } else {
        Write-Log 'WARN' 'VERDICT: 1010/1016 without Jet errors - most likely AV/file-lock or backup-folder issue, NOT corruption.' 'Yellow'
    }
    if ($avSuspect) {
        Write-Log 'ALERT' ("AV ATTRIBUTION: {0} is active on this server. Combined with no Jet errors and the hourly 1010/1016 pattern, AV interference is the MOST LIKELY cause." -f $avSuspect) 'Red'
        Write-Log 'ALERT' ("ACTION: whitelist the DHCP folder for {0}." -f $avSuspect) 'Red'
        Write-Log 'ALERT' ("   WHERE: {0}" -f $avSuspectWhere) 'Red'
        Write-Log 'ALERT' ("   WHAT:  {0}" -f $avSuspectWhat) 'Red'
    } else {
        Write-Log 'INFO' 'No known third-party AV product identified. If 1010/1016 persist, check any endpoint security product not in the known list.' 'Gray'
    }
}

# ======================= PHASE 3: GUIDED REMEDIATION ========================
Write-Section 'PHASE 3: GUIDED REMEDIATION (nothing changes without your approval)'
Write-Host 'You will be prompted for each fix. Answer y to apply, Enter/N to skip.' -ForegroundColor White
Write-Host ''

# Fix 1: service stopped
if ($svc.Status -ne 'Running') {
    if (Ask 'DHCP Server service is NOT running. Start it now?') {
        try { Start-Service DHCPServer; Write-Log 'FIX' ("Service started: {0}" -f (Get-Service DHCPServer).Status) 'Green' }
        catch { Write-Log 'ERROR' ("Could not start service: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 2: Defender exclusion
if ($defenderAvailable -and -not $defenderOk) {
    if (Ask 'Add Defender exclusion for the DHCP folder (stops AV locking dhcp.mdb)?') {
        try {
            Add-MpPreference -ExclusionPath $DhcpFolder -ErrorAction Stop
            Add-MpPreference -ExclusionPath "$DhcpFolder\*.mdb" -ErrorAction Stop
            Write-Log 'FIX' ("Defender exclusions added: '{0}' and '{1}\*.mdb'" -f $DhcpFolder, $DhcpFolder) 'Green'
        } catch { Write-Log 'ERROR' ("Could not add Defender exclusion: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 3: restart service to clear stuck handles (only if 1010/1016 active)
if ($issueActive -and (Get-Service DHCPServer).Status -eq 'Running') {
    if (Ask 'Restart the DHCP Server service to clear stuck file handles? (brief interruption)') {
        try { Restart-Service DHCPServer -Force; Start-Sleep 3; Write-Log 'FIX' ("Service restarted: {0}" -f (Get-Service DHCPServer).Status) 'Green' }
        catch { Write-Log 'ERROR' ("Restart failed: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 4: jetpack
if ($issueActive -or $recentJet.Count) {
    Write-Host ''
    Write-Host 'Jetpack compacts/repairs dhcp.mdb. Stops the DHCP service for a few seconds.' -ForegroundColor Yellow
    if (Ask 'Run jetpack on the DHCP database now?') {
        try {
            Stop-Service DHCPServer -Force; Start-Sleep 3
            $jetTmp = Join-Path $env:TEMP 'jet.tmp'
            $jetpackExe = Join-Path $DhcpFolder 'jetpack.exe'
            if (-not (Test-Path -LiteralPath $jetpackExe)) { $jetpackExe = "$env:SystemRoot\System32\jetpack.exe" }
            Write-Log 'INFO' ("Using jetpack: {0}" -f $jetpackExe) 'Gray'
            $out = & $jetpackExe "$DhcpFolder\dhcp.mdb" $jetTmp 2>&1
            $out | ForEach-Object { Write-Log 'INFO' ("  jetpack: {0}" -f $_) 'Gray' }
            if ($LASTEXITCODE -eq 0) { Write-Log 'FIX' 'Jetpack completed successfully.' 'Green' }
            else                     { Write-Log 'ERROR' ("Jetpack exited with code {0}." -f $LASTEXITCODE) 'Red' }
            Start-Service DHCPServer; Start-Sleep 3
            Write-Log 'INFO' ("Service is now: {0}" -f (Get-Service DHCPServer).Status) 'Gray'
        } catch { Write-Log 'ERROR' ("Jetpack failed: {0}" -f $_.Exception.Message) 'Red'; try { Start-Service DHCPServer } catch {} }
    }
}

# Fix 5: rebuild backup folder tree
if ($issueActive) {
    Write-Host ''
    Write-Host 'Rebuilding renames the backup folder tree so the service recreates it clean' -ForegroundColor Yellow
    Write-Host '(fixes corrupted backup\jet\new / old structure). Old tree is kept for rollback.' -ForegroundColor Yellow
    if (Ask 'Rebuild the DHCP backup folder structure?') {
        try {
            $bakDir = Join-Path $DhcpFolder 'backup'
            if (Test-Path -LiteralPath $bakDir) {
                Stop-Service DHCPServer -Force; Start-Sleep 3
                $oldName = Join-Path $DhcpFolder ("backup_old_{0}" -f $stamp)
                Move-Item -LiteralPath $bakDir -Destination $oldName
                Write-Log 'FIX' ("Old backup tree moved to '{0}'." -f $oldName) 'Green'
                Start-Service DHCPServer; Start-Sleep 5
                Write-Log 'INFO' ("Service is now: {0}. Backup structure will be recreated on the next cycle." -f (Get-Service DHCPServer).Status) 'Gray'
            } else { Write-Log 'WARN' 'Backup folder not found - nothing to rebuild.' 'Yellow' }
        } catch { Write-Log 'ERROR' ("Rebuild failed: {0}" -f $_.Exception.Message) 'Red'; try { Start-Service DHCPServer } catch {} }
    }
}

# Fix 6: backup path on unavailable drive
if ($folderMissing -and -not $driveOk) {
    Write-Host ''
    Write-Host ("Configured backup path '{0}' is on an unavailable drive." -f $backupPathToUse) -ForegroundColor Yellow
    if (Ask 'Change the DHCP backup location now?') {
        $newPath = Read-Host ("New backup path (Enter for default '{0}')" -f $DefaultBackupPath)
        if ([string]::IsNullOrWhiteSpace($newPath)) { $newPath = $DefaultBackupPath }
        try {
            Set-DhcpServerDatabase -BackupPath $newPath -ErrorAction Stop
            New-Item -Path $newPath -ItemType Directory -Force | Out-Null
            $backupPathToUse = $newPath
            Write-Log 'FIX' ("Backup path changed to '{0}' and folder created." -f $newPath) 'Green'
        } catch { Write-Log 'ERROR' ("Could not change backup path: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 7: create missing backup folder (drive OK)
if ($folderMissing -and $driveOk) {
    if (Ask ("Create the missing backup folder '{0}'?" -f $backupPathToUse)) {
        try { New-Item -Path $backupPathToUse -ItemType Directory -Force | Out-Null; Write-Log 'FIX' ("Created backup folder '{0}'." -f $backupPathToUse) 'Green' }
        catch { Write-Log 'ERROR' ("Could not create folder: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 8: backup interval not configured
if ($backupInterval -le 0) {
    if (Ask 'BackupInterval is not configured (0). Set it to 60 minutes?') {
        try { Set-DhcpServerDatabase -BackupInterval 60 -ErrorAction Stop; $backupInterval = 60; Write-Log 'FIX' 'BackupInterval set to 60 minutes.' 'Green' }
        catch { Write-Log 'ERROR' ("Could not set BackupInterval: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 9: stale/missing backup -> take one now
if ($backupStale -and (Test-Path -LiteralPath $backupPathToUse)) {
    Write-Host ''
    if (Ask ("Take a fresh DHCP database backup to '{0}' now?" -f $backupPathToUse)) {
        try {
            Backup-DhcpServer -Path $backupPathToUse -ErrorAction Stop
            Start-Sleep 2
            $check = Get-ChildItem -LiteralPath $backupPathToUse -Recurse -File -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($check -and (((Get-Date) - $check.LastWriteTime).TotalMinutes -le 10)) {
                Write-Log 'FIX' ("Backup completed. Newest file: '{0}' ({1:yyyy-MM-dd HH:mm:ss})." -f $check.FullName, $check.LastWriteTime) 'Green'
            } else {
                Write-Log 'ERROR' 'Backup ran but no fresh files appeared - investigate manually.' 'Red'
            }
        } catch { Write-Log 'ERROR' ("Backup-DhcpServer failed: {0}" -f $_.Exception.Message) 'Red' }
    }
}

# Fix 10: optional full XML export
if (Ask 'Also create a full XML export (config + leases) as an extra safety copy?') {
    try {
        $xmlDir = Join-Path $LogFolder 'XmlExports'
        New-Item -Path $xmlDir -ItemType Directory -Force | Out-Null
        $xmlFile = Join-Path $xmlDir ("DHCPconfig_{0}.xml" -f $stamp)
        Export-DhcpServer -File $xmlFile -Leases -Force -ErrorAction Stop
        Write-Log 'FIX' ("Full XML export written to '{0}'." -f $xmlFile) 'Green'
    } catch { Write-Log 'ERROR' ("XML export failed: {0}" -f $_.Exception.Message) 'Red' }
}

# ======================= FINAL SUMMARY ======================================
Write-Section 'SUMMARY'
Write-Log 'INFO' ("Exit code: {0}  (0 = healthy, 1 = issue was active, fixes attempted)" -f $script:ExitCode) 'White'
if ($issueActive) {
    Write-Log 'INFO' 'Re-run this script in 24-48 hours. If Event 1010/1016 has not recurred since today, the issue is resolved.' 'White'
    Write-Log 'INFO' 'If it DOES recur after the AV exclusion + jetpack, paste the new log here for deeper analysis.' 'White'
}
Write-Host ''
Write-Host ("Full log: {0}" -f $logFile) -ForegroundColor White
Write-Host 'Done.' -ForegroundColor Green
