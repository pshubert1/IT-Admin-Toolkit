# NAME: 🧹 User Profile Cleanup
# DESCRIPTION: Profile inventory, temp-profile (.bak) fix, stale profile finder, size breakdown, temp/cache cleanup, safe deletion
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 96) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 96) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }
function Format-Size([double]$b) { if ($b -ge 1GB) { '{0:N2} GB' -f ($b / 1GB) } elseif ($b -ge 1MB) { '{0:N1} MB' -f ($b / 1MB) } else { '{0:N0} KB' -f ($b / 1KB) } }
function Get-FolderSize($p) {
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    $sum = (Get-ChildItem -LiteralPath $p -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    if ($sum) { return [double]$sum } else { return 0 }
}

$ProfileListKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$StaleDays = 90
$Profiles = @()

function Get-Profiles([switch]$NoSize) {
    $list = @()
    $cim = Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { -not $_.Special }
    foreach ($p in $cim) {
        $user = try { (New-Object System.Security.Principal.SecurityIdentifier($p.SID)).Translate([System.Security.Principal.NTAccount]).Value } catch { "(orphaned) $($p.SID)" }
        $lastUse = $p.LastUseTime
        # Win32_UserProfile.LastUseTime is often bumped by AV/indexing; NTUSER.DAT write time is a better signal
        $nt = Join-Path $p.LocalPath 'NTUSER.DAT'
        if (Test-Path -LiteralPath $nt) { $w = (Get-Item -LiteralPath $nt -Force).LastWriteTime; if (-not $lastUse -or $w -lt $lastUse) { $lastUse = $w } }
        $reg = Get-ItemProperty -Path (Join-Path $ProfileListKey $p.SID) -ErrorAction SilentlyContinue
        $type = if ($p.RoamingConfigured) { 'Roaming' } elseif ($p.LocalPath -like '*.man' -or ($reg -and $reg.CentralProfile -like '*.man')) { 'Mandatory' } else { 'Local' }
        if ($reg -and ($reg.State -band 0x80)) { $type = 'Temporary' }
        $size = if ($NoSize) { 0 } else { Get-FolderSize $p.LocalPath }
        $age = if ($lastUse) { [int]((Get-Date) - $lastUse).TotalDays } else { 9999 }
        $list += [pscustomobject]@{ User = $user; SID = $p.SID; Path = $p.LocalPath; Type = $type; Loaded = $p.Loaded; LastUse = $lastUse; DaysIdle = $age; SizeBytes = $size; Size = (Format-Size $size); Cim = $p }
    }
    return $list | Sort-Object DaysIdle -Descending
}

function Show-Inventory {
    Write-Section "1. PROFILE INVENTORY ($env:COMPUTERNAME)"
    Write-Host "  Calculating sizes (may take a minute)..." -ForegroundColor DarkGray
    $script:Profiles = @(Get-Profiles)
    Write-Host ("  {0,-3} {1,-32} {2,-10} {3,-7} {4,-17} {5,6} {6,11}  {7}" -f '#','User','Type','Loaded','Last Use','Idle','Size','Path') -ForegroundColor Gray
    for ($i = 0; $i -lt $Profiles.Count; $i++) {
        $p = $Profiles[$i]
        $c = if ($p.Loaded) { 'Cyan' } elseif ($p.DaysIdle -ge $StaleDays) { 'Yellow' } elseif ($p.User -like '(orphaned)*') { 'Magenta' } else { 'White' }
        $lu = if ($p.LastUse) { $p.LastUse.ToString('yyyy-MM-dd HH:mm') } else { 'never' }
        Write-Host ("  {0,-3} {1,-32} {2,-10} {3,-7} {4,-17} {5,6} {6,11}  {7}" -f ($i + 1), $p.User, $p.Type, $p.Loaded, $lu, $p.DaysIdle, $p.Size, $p.Path) -ForegroundColor $c
    }
    $tot = ($Profiles | Measure-Object SizeBytes -Sum).Sum
    Write-Host "  $($Profiles.Count) profile(s), total $(Format-Size $tot).  Cyan = loaded, Yellow = stale (>= $StaleDays d), Magenta = orphaned SID" -ForegroundColor DarkGray
}

function Find-BakKeys {
    $bak = @(Get-ChildItem $ProfileListKey -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like '*.bak' })
    $out = @()
    foreach ($b in $bak) {
        $sid = $b.PSChildName -replace '\.bak$', ''
        $p = Get-ItemProperty $b.PSPath
        $good = Get-ItemProperty (Join-Path $ProfileListKey $sid) -ErrorAction SilentlyContinue
        $user = try { (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value } catch { $sid }
        $out += [pscustomobject]@{ User = $user; SID = $sid; BakPath = $p.ProfileImagePath; BakState = $p.State; NonBakExists = [bool]$good; NonBakPath = $(if ($good) { $good.ProfileImagePath } else { '' }) }
    }
    return $out
}

function Show-Corrupt {
    Write-Section "2. CORRUPT PROFILE DETECTION (.bak keys in ProfileList)"
    $script:BakKeys = @(Find-BakKeys)
    if (-not $BakKeys) { Write-Host "  No .bak keys found - no temporary-profile condition." -ForegroundColor Green; return }
    foreach ($b in $BakKeys) {
        Write-Host "  [!] $($b.User)  SID $($b.SID)" -ForegroundColor Red
        Write-Host "      .bak key -> $($b.BakPath)  (State $($b.BakState))"
        if ($b.NonBakExists) { Write-Host "      non-.bak key -> $($b.NonBakPath)  (likely the TEMP profile)" -ForegroundColor Yellow }
        else { Write-Host "      no non-.bak key (rename .bak back is enough)" -ForegroundColor Yellow }
    }
}

function Fix-TempProfile {
    Write-Section "4. FIX TEMPORARY PROFILE"
    $keys = @(Find-BakKeys)
    if (-not $keys) { Write-Host "  Nothing to fix." -ForegroundColor Green; return }
    $exportDir = Join-Path ([Environment]::GetFolderPath('Desktop')) 'ProfileList_Backup'
    foreach ($k in $keys) {
        if (-not (Confirm-YN "  Fix $($k.User) ($($k.SID))?")) { continue }
        $loaded = Get-CimInstance Win32_UserProfile -Filter "SID='$($k.SID)'" -ErrorAction SilentlyContinue | Where-Object Loaded
        if ($loaded) { Write-Host "  The user is logged on - have them log off first (the temp profile is loaded)." -ForegroundColor Red; continue }
        New-Item -ItemType Directory -Path $exportDir -Force | Out-Null
        $exp = Join-Path $exportDir ("{0}_{1}.reg" -f $k.SID, (Get-Date -Format 'yyyyMMddHHmmss'))
        & reg.exe export "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" $exp /y | Out-Null
        Write-Host "  Exported ProfileList backup: $exp" -ForegroundColor DarkGray
        $base = Join-Path $ProfileListKey $k.SID
        if ($k.NonBakExists) { Remove-Item -Path $base -Recurse -Force -ErrorAction Stop; Write-Host "  Removed temp (non-.bak) key" -ForegroundColor Green }
        Rename-Item -Path "$base.bak" -NewName $k.SID -ErrorAction Stop
        Set-ItemProperty -Path $base -Name State -Value 0 -Type DWord
        Set-ItemProperty -Path $base -Name RefCount -Value 0 -Type DWord -ErrorAction SilentlyContinue
        Write-Host "  Renamed .bak key back, reset State/RefCount. User should now log on to their real profile ($($k.BakPath))." -ForegroundColor Green
    }
}

function Get-CleanTargets($path) {
    @(
        "$path\AppData\Local\Temp",
        "$path\AppData\Local\Microsoft\Windows\INetCache",
        "$path\AppData\Local\Microsoft\Windows\WER",
        "$path\AppData\Local\CrashDumps",
        "$path\AppData\Local\Google\Chrome\User Data\Default\Cache",
        "$path\AppData\Local\Google\Chrome\User Data\Default\Code Cache",
        "$path\AppData\Local\Microsoft\Edge\User Data\Default\Cache",
        "$path\AppData\Local\Microsoft\Edge\User Data\Default\Code Cache",
        "$path\AppData\Local\Mozilla\Firefox\Profiles\*\cache2",
        "$path\AppData\Local\Microsoft\Teams\Cache"
    )
}

function Clear-UserTemp {
    Write-Section "3. TEMP FILE / BROWSER CACHE CLEANUP (profile kept)"
    if (-not $Profiles) { $script:Profiles = @(Get-Profiles -NoSize) }
    $p = Select-Profile "  Profile # to clean"
    if (-not $p) { return }
    $incWin = Confirm-YN "  Also clean C:\Windows\Temp?"
    $targets = @(Get-CleanTargets $p.Path); if ($incWin) { $targets += "$env:windir\Temp" }
    $freed = 0
    foreach ($t in $targets) {
        foreach ($dir in (Resolve-Path -Path $t -ErrorAction SilentlyContinue)) {
            $before = Get-FolderSize $dir.Path
            Get-ChildItem -LiteralPath $dir.Path -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            $after = Get-FolderSize $dir.Path
            $freed += ($before - $after)
            if ($before -gt 0) { Write-Host ("    {0,-80} {1}" -f $dir.Path, (Format-Size ($before - $after))) -ForegroundColor DarkGray }
        }
    }
    Write-Host "  Space recovered: $(Format-Size $freed)  (files in use were skipped)" -ForegroundColor Green
}

function Show-Stale {
    Write-Section "5. STALE PROFILES (not used in $StaleDays+ days)"
    if (-not $Profiles) { $script:Profiles = @(Get-Profiles) }
    $st = @($Profiles | Where-Object { $_.DaysIdle -ge $StaleDays -and -not $_.Loaded })
    if (-not $st) { Write-Host "  None." -ForegroundColor Green; return @() }
    foreach ($p in $st) { Write-Host ("  {0,-35} idle {1,5} d  {2,11}  {3}" -f $p.User, $p.DaysIdle, $p.Size, $p.Path) -ForegroundColor Yellow }
    Write-Host "  Recoverable: $(Format-Size (($st | Measure-Object SizeBytes -Sum).Sum)) across $($st.Count) profile(s)" -ForegroundColor Cyan
    return $st
}

function Show-SizeBreakdown {
    Write-Section "6. PROFILE SIZE ANALYSIS"
    if (-not $Profiles) { $script:Profiles = @(Get-Profiles -NoSize) }
    $p = Select-Profile "  Profile # to analyse"
    if (-not $p) { return }
    $folders = 'Desktop', 'Documents', 'Downloads', 'Pictures', 'Videos', 'Music', 'OneDrive*', 'AppData\Local', 'AppData\Roaming', 'AppData\LocalLow'
    $rows = foreach ($f in $folders) { foreach ($dir in (Resolve-Path (Join-Path $p.Path $f) -ErrorAction SilentlyContinue)) { [pscustomobject]@{ Folder = ($dir.Path -replace [regex]::Escape($p.Path + '\'), ''); Bytes = (Get-FolderSize $dir.Path) } } }
    $total = Get-FolderSize $p.Path
    foreach ($r in $rows | Sort-Object Bytes -Descending) {
        $pct = if ($total) { [int](100 * $r.Bytes / $total) } else { 0 }
        $bar = '#' * [math]::Min(40, [int]($pct * 0.4))
        Write-Host ("  {0,-22} {1,11} {2,4}% {3}" -f $r.Folder, (Format-Size $r.Bytes), $pct, $bar)
    }
    Write-Host "  Total profile: $(Format-Size $total)" -ForegroundColor Cyan
    $big = Get-ChildItem -LiteralPath $p.Path -Recurse -Force -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 10
    Write-Host "  Largest files:" -ForegroundColor Gray
    foreach ($b in $big) { Write-Host ("    {0,11}  {1}" -f (Format-Size $b.Length), $b.FullName) -ForegroundColor DarkGray }
}

function Select-Profile($prompt) {
    for ($i = 0; $i -lt $Profiles.Count; $i++) { Write-Host ("    [{0}] {1}  {2}" -f ($i + 1), $Profiles[$i].User, $Profiles[$i].Path) }
    $s = Read-Host $prompt
    if ($s -match '^\d+$' -and [int]$s -ge 1 -and [int]$s -le $Profiles.Count) { return $Profiles[[int]$s - 1] }
    Write-Host "  Invalid selection." -ForegroundColor DarkGray; return $null
}

function Remove-Profile($p) {
    if ($p.Loaded) { Write-Host "  $($p.User) is loaded (logged on) - skipped." -ForegroundColor Red; return $false }
    if ($p.SID -match '-500$') { Write-Host "  Built-in Administrator profile - skipped." -ForegroundColor Red; return $false }
    try { Remove-CimInstance -InputObject $p.Cim -ErrorAction Stop; Write-Host "  Deleted $($p.User) ($($p.Size))" -ForegroundColor Green; return $true }
    catch { Write-Host "  Failed to delete $($p.User): $($_.Exception.Message)" -ForegroundColor Red; return $false }
}

Write-Host "=== User Profile Cleanup - $env:COMPUTERNAME ===" -ForegroundColor Cyan
$d = Read-Host "Stale threshold in days [90]"; if ($d -match '^\d+$') { $StaleDays = [int]$d }
Show-Inventory
Show-Corrupt

while ($true) {
    Write-Host ""
    Write-Host "Actions:" -ForegroundColor Cyan
    Write-Host "  [1] Delete an individual profile      [2] Bulk delete stale profiles"
    Write-Host "  [3] Fix .bak (temporary profile) keys [4] Clear temp/cache for a user"
    Write-Host "  [5] Profile size breakdown            [6] Show stale profiles"
    Write-Host "  [7] Export inventory to CSV           [8] Refresh inventory"
    Write-Host "  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    try {
        switch ($a) {
            '1' { $p = Select-Profile "  Profile # to DELETE"; if ($p -and (Confirm-YN "  Permanently delete $($p.User) at $($p.Path) ($($p.Size))?")) { if (Remove-Profile $p) { $script:Profiles = @($Profiles | Where-Object SID -ne $p.SID) } } }
            '2' { $st = @(Show-Stale)
                  if ($st -and (Confirm-YN "  Delete ALL $($st.Count) stale profile(s)?")) {
                      $c = Read-Host "  Type DELETE to confirm"
                      if ($c -ceq 'DELETE') { $n = 0; foreach ($p in $st) { if (Remove-Profile $p) { $n++ } }; Write-Host "  Deleted $n of $($st.Count)." -ForegroundColor Green; $script:Profiles = @() }
                      else { Write-Host "  Cancelled." -ForegroundColor Yellow } } }
            '3' { Fix-TempProfile }
            '4' { Clear-UserTemp }
            '5' { Show-SizeBreakdown }
            '6' { $null = Show-Stale }
            '7' { $p = Join-Path ([Environment]::GetFolderPath('Desktop')) ("Profiles_{0}_{1}.csv" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmmss'))
                  if (-not $Profiles) { $script:Profiles = @(Get-Profiles) }
                  $Profiles | Select-Object User, SID, Path, Type, Loaded, LastUse, DaysIdle, SizeBytes, Size | Export-Csv $p -NoTypeInformation -Encoding UTF8
                  Write-Host "  Saved $p" -ForegroundColor Green }
            '8' { Show-Inventory; Show-Corrupt }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
