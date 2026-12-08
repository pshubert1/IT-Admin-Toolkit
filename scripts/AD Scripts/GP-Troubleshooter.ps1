# NAME: 🧭 Group Policy Troubleshooter
# DESCRIPTION: Diagnose GP processing - DC reachability, last refresh, applied/denied GPOs, RSoP, slow link, GP event errors, and fixes
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

<#
    Group Policy Troubleshooter
    Steps: DC connectivity, last GP refresh, gpresult /R, failed/filtered GPOs,
           RSoP HTML report, slow link detection, GroupPolicy/Operational event scan.
    Fixes: gpupdate /force, clear Registry.pol cache, re-register CSE DLLs, SYSVOL GPO access test.
#>

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 72) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 72) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }
function Test-IsLocal($c) { return ($c -eq '.' -or $c -eq 'localhost' -or $c -eq $env:COMPUTERNAME -or $c -like "$($env:COMPUTERNAME).*") }

$default = if ($env:ITTOOLKIT_TARGET) { $env:ITTOOLKIT_TARGET } else { 'localhost' }
$Target = Read-Host "Target computer [$default]"
if (-not $Target) { $Target = $default }
$IsLocal = Test-IsLocal $Target
if ($IsLocal) { $Target = $env:COMPUTERNAME }

function Invoke-Target([scriptblock]$sb, $argList = @()) {
    if ($IsLocal) { & $sb @argList } else { Invoke-Command -ComputerName $Target -ScriptBlock $sb -ArgumentList $argList -ErrorAction Stop }
}

if (-not $IsLocal) {
    Write-Host "Testing WinRM on $Target..." -ForegroundColor DarkGray
    try { $null = Test-WSMan -ComputerName $Target -ErrorAction Stop }
    catch { Write-Host "WinRM not reachable on $Target. Remote checks need PowerShell Remoting." -ForegroundColor Red; return }
}

$Domain = $null
$gpresultText = ''
$Findings = New-Object System.Collections.ArrayList

function Step1-DC {
    Write-Section "1. DOMAIN CONTROLLER CONNECTIVITY"
    $r = Invoke-Target {
        $cs = Get-CimInstance Win32_ComputerSystem
        $out = if ($cs.PartOfDomain) { (& nltest /dsgetdc:$($cs.Domain) 2>&1) | Out-String } else { 'NOT_DOMAIN' }
        $sc  = if ($cs.PartOfDomain) { (& nltest /sc_query:$($cs.Domain) 2>&1) | Out-String } else { '' }
        [pscustomobject]@{ Domain = $cs.Domain; PartOfDomain = $cs.PartOfDomain; DsGetDc = $out; SecureChannel = $sc }
    }
    $script:Domain = $r.Domain
    if (-not $r.PartOfDomain) { Write-Host "  $Target is NOT domain-joined. Only local policy applies." -ForegroundColor Yellow; [void]$Findings.Add('Not domain-joined'); return }
    if ($r.DsGetDc -match 'DC:\s*\\\\(\S+)') {
        Write-Host "  Located DC : $($Matches[1])" -ForegroundColor Green
        if ($r.DsGetDc -match 'Dom Name:\s*(\S+)') { Write-Host "  Domain     : $($Matches[1])" }
        if ($r.DsGetDc -match 'Dc Site Name:\s*(\S+)') { Write-Host "  DC Site    : $($Matches[1])" }
        if ($r.DsGetDc -match 'Our Site Name:\s*(\S+)') { Write-Host "  Our Site   : $($Matches[1])" }
    } else {
        Write-Host "  FAILED to locate a DC:" -ForegroundColor Red; Write-Host $r.DsGetDc -ForegroundColor DarkGray
        [void]$Findings.Add('Cannot locate a domain controller')
    }
    if ($r.SecureChannel -match 'NERR_Success') { Write-Host "  Secure channel: OK" -ForegroundColor Green }
    else { Write-Host "  Secure channel: PROBLEM" -ForegroundColor Red; Write-Host $r.SecureChannel -ForegroundColor DarkGray; [void]$Findings.Add('Secure channel broken (Test-ComputerSecureChannel -Repair)') }
}

function Step2-LastRefresh {
    Write-Section "2. LAST GROUP POLICY REFRESH"
    $r = Invoke-Target {
        $base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine\Extension-List\{00000000-0000-0000-0000-000000000000}'
        $out = @{}
        try {
            $p = Get-ItemProperty -Path $base -ErrorAction Stop
            $ft = ([int64]$p.EndTimeHi -shl 32) -bor ([uint32]$p.EndTimeLo)
            $out.Machine = [DateTime]::FromFileTime($ft)
        } catch { $out.Machine = $null }
        $hist = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'S-1-5-21-*' }
        $users = @()
        foreach ($h in $hist) {
            try {
                $p = Get-ItemProperty -Path "$($h.PSPath)\Extension-List\{00000000-0000-0000-0000-000000000000}" -ErrorAction Stop
                $ft = ([int64]$p.EndTimeHi -shl 32) -bor ([uint32]$p.EndTimeLo)
                $name = try { (New-Object System.Security.Principal.SecurityIdentifier($h.PSChildName)).Translate([System.Security.Principal.NTAccount]).Value } catch { $h.PSChildName }
                $users += [pscustomobject]@{ User = $name; Time = [DateTime]::FromFileTime($ft) }
            } catch { }
        }
        $out.Users = $users
        [pscustomobject]$out
    }
    if ($r.Machine) {
        $age = (Get-Date) - $r.Machine
        $c = if ($age.TotalHours -gt 24) { 'Red' } elseif ($age.TotalHours -gt 2) { 'Yellow' } else { 'Green' }
        Write-Host ("  Computer policy : {0}  ({1:N1} hours ago)" -f $r.Machine, $age.TotalHours) -ForegroundColor $c
        if ($age.TotalHours -gt 24) { [void]$Findings.Add('Computer policy not applied in over 24 hours') }
    } else { Write-Host "  Computer policy : no refresh timestamp found" -ForegroundColor Yellow }
    foreach ($u in $r.Users | Sort-Object Time -Descending) { Write-Host ("  User policy     : {0,-30} {1}" -f $u.User, $u.Time) }
}

function Step3-GPResult {
    Write-Section "3. GPRESULT /R (computer + user)"
    $script:gpresultText = Invoke-Target { (& gpresult /R 2>&1) | Out-String }
    if ($gpresultText -match 'does not have RSoP data|ERROR') {
        Write-Host "  gpresult reported a problem (often: no interactive user logged on - user section unavailable):" -ForegroundColor Yellow
    }
    foreach ($line in ($gpresultText -split "`r?`n")) {
        if ($line -match 'Applied Group Policy Objects|COMPUTER SETTINGS|USER SETTINGS') { Write-Host $line -ForegroundColor Cyan }
        elseif ($line -match 'filtered out|Denied|Not Applied|Inaccessible|Empty|Disabled') { Write-Host $line -ForegroundColor Yellow }
        elseif ($line -match 'ERROR') { Write-Host $line -ForegroundColor Red }
        else { Write-Host $line }
    }
}

function Step4-Failed {
    Write-Section "4. FILTERED / FAILED POLICIES"
    $lines = $gpresultText -split "`r?`n"
    $inDenied = $false; $last = $null; $found = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -match 'following GPOs were not applied') { $inDenied = $true; continue }
        if ($inDenied -and $l -match '^\s*(The computer|The user) is a part of|Applied Group Policy Objects|^\s*USER SETTINGS|^\s*COMPUTER SETTINGS') { $inDenied = $false }
        if ($inDenied) {
            if ($l -match 'Filtering:\s*(.+)$') { $found += [pscustomobject]@{ GPO = $last; Reason = $Matches[1].Trim() } }
            elseif ($l.Trim() -and $l -notmatch '^\s*-+\s*$') { $last = $l.Trim() }
        }
    }
    if (-not $found) { Write-Host "  No filtered/denied GPOs found in gpresult output." -ForegroundColor Green }
    foreach ($f in $found) {
        $c = if ($f.Reason -match 'Denied|Inaccessible|WMI') { 'Red' } else { 'Yellow' }
        Write-Host ("  {0,-45} {1}" -f $f.GPO, $f.Reason) -ForegroundColor $c
        if ($f.Reason -match 'Denied \(Security\)|Inaccessible|WMI Filter') { [void]$Findings.Add("GPO '$($f.GPO)' not applied: $($f.Reason)") }
    }
    Write-Host "  Note: 'Empty' and 'Disabled (GPO)' are normally harmless." -ForegroundColor DarkGray
}

function Step5-RSoP {
    Write-Section "5. RESULTANT SET OF POLICY (HTML report)"
    $path = Join-Path ([Environment]::GetFolderPath('Desktop')) ("RSoP_{0}_{1}.html" -f $Target, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    if (Get-Command Get-GPResultantSetOfPolicy -ErrorAction SilentlyContinue) {
        try {
            $user = Invoke-Target { (Get-CimInstance Win32_ComputerSystem).UserName }
            $gpArgs = @{ ReportType = 'Html'; Path = $path; Computer = $Target; ErrorAction = 'Stop' }
            if ($user) { $gpArgs.User = $user; Write-Host "  Including logged-on user: $user" }
            else { Write-Host "  No interactive user logged on - computer RSoP only." -ForegroundColor Yellow }
            $null = Get-GPResultantSetOfPolicy @gpArgs
            Write-Host "  RSoP report saved: $path" -ForegroundColor Green
            if (Confirm-YN "  Open the report now?") { Start-Process $path }
        } catch { Write-Host "  Get-GPResultantSetOfPolicy failed: $($_.Exception.Message)" -ForegroundColor Red }
    } else {
        Write-Host "  GroupPolicy module (GPMC/RSAT) not installed. Falling back to gpresult /H." -ForegroundColor Yellow
        $sarg = if ($IsLocal) { @() } else { @('/S', $Target) }
        & gpresult @sarg /H $path /F 2>&1 | Out-Null
        if (Test-Path $path) { Write-Host "  Report saved: $path" -ForegroundColor Green }
    }
}

function Step6-SlowLink {
    Write-Section "6. SLOW LINK DETECTION"
    $r = Invoke-Target {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; Id = 5314, 5326, 5327 } -MaxEvents 6 -ErrorAction SilentlyContinue |
            Select-Object TimeCreated, Id, Message
    }
    $slowGp = $gpresultText -match 'Connected over a slow link\?:\s*Yes'
    $bw = $r | Where-Object Id -eq 5314 | Select-Object -First 1
    if ($bw) { Write-Host "  Last bandwidth estimate: $(($bw.Message -split "`n")[0])" }
    if ($slowGp -or ($bw -and $bw.Message -match 'slow link')) {
        Write-Host "  SLOW LINK detected - Software Installation, Folder Redirection, scripts may be skipped." -ForegroundColor Red
        [void]$Findings.Add('Slow link detected')
    } else { Write-Host "  No slow link detected (fast link)." -ForegroundColor Green }
    $cfg = Invoke-Target { Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -Name GroupPolicyMinTransferRate -ErrorAction SilentlyContinue }
    if ($cfg) { Write-Host "  Configured slow-link threshold: $($cfg.GroupPolicyMinTransferRate) Kbps" } else { Write-Host "  Slow-link threshold: default (500 Kbps)" -ForegroundColor DarkGray }
}

function Step7-Events {
    Write-Section "7. GROUP POLICY EVENTS (errors / warnings, last 7 days)"
    $ev = Invoke-Target {
        Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-GroupPolicy/Operational'; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 40 -ErrorAction SilentlyContinue |
            Select-Object TimeCreated, Id, LevelDisplayName, Message
    }
    $sys = Invoke-Target {
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-GroupPolicy'; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 20 -ErrorAction SilentlyContinue |
            Select-Object TimeCreated, Id, LevelDisplayName, Message
    }
    $all = @($ev) + @($sys) | Where-Object { $_ } | Sort-Object TimeCreated -Descending
    if (-not $all) { Write-Host "  No GP errors or warnings in the last 7 days." -ForegroundColor Green; return }
    foreach ($e in $all) {
        $c = if ($e.LevelDisplayName -match 'Error|Critical') { 'Red' } else { 'Yellow' }
        $msg = (($e.Message -replace '\s+', ' ')); if ($msg.Length -gt 140) { $msg = $msg.Substring(0, 140) + '...' }
        Write-Host ("  {0:yyyy-MM-dd HH:mm} [{1,5}] {2}" -f $e.TimeCreated, $e.Id, $msg) -ForegroundColor $c
    }
    $errs = @($all | Where-Object { $_.LevelDisplayName -match 'Error|Critical' }).Count
    if ($errs) { [void]$Findings.Add("$errs Group Policy error event(s) in last 7 days") }
    Write-Host "  Common IDs: 1058/1030 = SYSVOL/DC access, 1129 = no network, 1054 = DC lookup, 7016/7017 = CSE failure" -ForegroundColor DarkGray
}

function Fix-GPUpdate {
    Write-Host "  Running gpupdate /force for computer and user..." -ForegroundColor Cyan
    $out = Invoke-Target {
        (& gpupdate /force /target:computer /wait:120 2>&1) | Out-String
        (& gpupdate /force /target:user /wait:120 2>&1) | Out-String
    }
    Write-Host ($out -join "`n")
    if (-not $IsLocal) { Write-Host "  Note: remotely, the user target applies to the remoting session, not the interactive user. Use Invoke-GPUpdate (GPMC) for a true remote user refresh." -ForegroundColor DarkGray
        if ((Get-Command Invoke-GPUpdate -ErrorAction SilentlyContinue) -and (Confirm-YN "  Run Invoke-GPUpdate -Force on $Target now?")) { Invoke-GPUpdate -Computer $Target -Force -RandomDelayInMinutes 0 } }
}

function Fix-ClearCache {
    Write-Host "  This deletes Machine\Registry.pol (local registry-policy cache) and re-applies policy." -ForegroundColor Yellow
    if (-not (Confirm-YN "  Continue?")) { return }
    $r = Invoke-Target {
        $p = Join-Path $env:windir 'System32\GroupPolicy\Machine\Registry.pol'
        $res = if (Test-Path $p) { Rename-Item -Path $p -NewName ("Registry.pol.old_{0}" -f (Get-Date -Format 'yyyyMMddHHmmss')) -Force -ErrorAction Stop; "Renamed $p" } else { "$p not present" }
        $res
        (& gpupdate /force /target:computer /wait:120 2>&1) | Out-String
    }
    Write-Host ($r -join "`n") -ForegroundColor Green
    Write-Host "  The old file was renamed (not destroyed) so it can be restored if needed." -ForegroundColor DarkGray
}

function Fix-ReRegisterCSE {
    Write-Host "  Re-registering Group Policy client-side extension DLLs..." -ForegroundColor Cyan
    $r = Invoke-Target {
        $dlls = 'gpprefcl.dll','gptext.dll','fdeploy.dll','scecli.dll','dskquota.dll','wlgpclnt.dll','iedkcs32.dll','appmgmts.dll','gpscript.dll','auditcse.dll','dot3gpclnt.dll','tsworkspace.dll'
        foreach ($d in $dlls) {
            $p = Join-Path $env:windir "System32\$d"
            if (Test-Path $p) { $proc = Start-Process regsvr32.exe -ArgumentList "/s `"$p`"" -Wait -PassThru -WindowStyle Hidden
                "{0,-18} exit {1}" -f $d, $proc.ExitCode } else { "{0,-18} not present" -f $d }
        }
    }
    $r | ForEach-Object { $c = if ($_ -match 'exit 0') { 'Green' } elseif ($_ -match 'not present') { 'DarkGray' } else { 'Yellow' }; Write-Host "    $_" -ForegroundColor $c }
    Write-Host "  (Some DLLs do not export DllRegisterServer; a non-zero exit for those is expected.)" -ForegroundColor DarkGray
}

function Fix-TestSysvol {
    $dom = if ($Domain) { $Domain } else { $env:USERDNSDOMAIN }
    if (-not $dom) { Write-Host "  Unknown domain." -ForegroundColor Red; return }
    Write-Host "  SYSVOL root: \\$dom\SYSVOL\$dom\Policies" -ForegroundColor Cyan
    $guid = Read-Host "  GPO GUID or name to test (blank = test all GPOs from gpresult)"
    $guids = @()
    if ($guid -match '[0-9a-fA-F-]{36}') { $guids += $Matches[0] }
    elseif ($guid -and (Get-Command Get-GPO -ErrorAction SilentlyContinue)) {
        try { $guids += (Get-GPO -Name $guid -Domain $dom -ErrorAction Stop).Id.ToString() } catch { Write-Host "  GPO '$guid' not found." -ForegroundColor Red; return }
    } elseif (Get-Command Get-GPO -ErrorAction SilentlyContinue) {
        $guids = @(Get-GPO -All -Domain $dom | ForEach-Object { $_.Id.ToString() })
    } else { Write-Host "  Enter a GUID (GroupPolicy module not installed for name lookup)." -ForegroundColor Yellow; return }
    foreach ($g in $guids) {
        $path = "\\$dom\SYSVOL\$dom\Policies\{$g}"
        $test = Invoke-Target { param($p) [pscustomobject]@{ Exists = (Test-Path $p); Gpt = (Test-Path (Join-Path $p 'GPT.INI')) } } @($path)
        $name = if (Get-Command Get-GPO -ErrorAction SilentlyContinue) { try { (Get-GPO -Guid $g -Domain $dom).DisplayName } catch { '' } } else { '' }
        if ($test.Exists -and $test.Gpt) { Write-Host ("  [OK]   {0} {1}" -f $g, $name) -ForegroundColor Green }
        else { Write-Host ("  [FAIL] {0} {1}  (folder:{2} GPT.INI:{3})" -f $g, $name, $test.Exists, $test.Gpt) -ForegroundColor Red }
    }
    if (-not $IsLocal) { Write-Host "  Note: remote tests run via WinRM and may hit the Kerberos double-hop; a FAIL there may be access-related, not missing." -ForegroundColor DarkGray }
}

# ---- Run diagnostics ----
Write-Host "=== Group Policy Troubleshooter - $Target ===" -ForegroundColor Cyan
foreach ($step in 'Step1-DC','Step2-LastRefresh','Step3-GPResult','Step4-Failed','Step6-SlowLink','Step7-Events') {
    try { & $step } catch { Write-Host "  Step failed: $($_.Exception.Message)" -ForegroundColor Red }
}
if (Confirm-YN "`nGenerate RSoP HTML report (step 5)?") { try { Step5-RSoP } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red } }

Write-Section "SUMMARY"
if ($Findings.Count -eq 0) { Write-Host "  No problems detected." -ForegroundColor Green }
foreach ($f in $Findings) { Write-Host "  [!] $f" -ForegroundColor Yellow }

while ($true) {
    Write-Host ""
    Write-Host "Fixes:" -ForegroundColor Cyan
    Write-Host "  [1] Force GP update (computer + user)"
    Write-Host "  [2] Clear GP cache (Registry.pol) and re-apply"
    Write-Host "  [3] Re-register GP client-side extensions"
    Write-Host "  [4] Test GPO accessibility on SYSVOL"
    Write-Host "  [5] Re-run diagnostics"
    Write-Host "  [Q] Quit"
    $a = (Read-Host "Choice").Trim().ToUpper()
    try {
        switch ($a) {
            '1' { Fix-GPUpdate }
            '2' { Fix-ClearCache }
            '3' { Fix-ReRegisterCSE }
            '4' { Fix-TestSysvol }
            '5' { $Findings.Clear(); foreach ($step in 'Step1-DC','Step2-LastRefresh','Step3-GPResult','Step4-Failed','Step6-SlowLink','Step7-Events') { try { & $step } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red } } }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
