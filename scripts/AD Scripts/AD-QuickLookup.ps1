# NAME: 🔍 AD Quick Lookup
# DESCRIPTION: Look up an AD user or computer - status, lockout, logon, password, groups, BitLocker, quick actions
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

<#
    AD User/Computer Quick Lookup
    - Auto-detects user vs computer (sAMAccountName, UPN, display name, or computer name)
    - Queries every DC for true last logon and lockout source
    - Quick actions: Unlock, Reset password, Enable/Disable
#>

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 70) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 70) -ForegroundColor DarkCyan }
function Write-Field($label, $value, $color = 'White') {
    Write-Host ("  {0,-26}" -f $label) -NoNewline -ForegroundColor Gray
    if ($null -eq $value -or "$value" -eq '') { $value = '(none)'; $color = 'DarkGray' }
    Write-Host $value -ForegroundColor $color
}
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }

try { Import-Module ActiveDirectory -ErrorAction Stop }
catch { Write-Host "ActiveDirectory module not found. Install RSAT: AD DS tools." -ForegroundColor Red; return }

$domain   = Get-ADDomain
$allDCs   = @(Get-ADDomainController -Filter * | Select-Object -ExpandProperty HostName)
$pdc      = $domain.PDCEmulator
$maxPwAge = (Get-ADDefaultDomainPasswordPolicy).MaxPasswordAge

function Get-LastLogonAcrossDCs($identity, [switch]$Computer) {
    $best = $null; $bestDC = $null
    foreach ($dc in $allDCs) {
        try {
            $o = if ($Computer) { Get-ADComputer $identity -Server $dc -Properties lastLogon -ErrorAction Stop }
                 else { Get-ADUser $identity -Server $dc -Properties lastLogon -ErrorAction Stop }
            if ($o.lastLogon -and $o.lastLogon -gt 0) {
                $t = [DateTime]::FromFileTime($o.lastLogon)
                if (-not $best -or $t -gt $best) { $best = $t; $bestDC = $dc }
            }
        } catch { Write-Host "    (could not query $dc)" -ForegroundColor DarkGray }
    }
    return [pscustomobject]@{ Time = $best; DC = $bestDC }
}

function Get-LockoutSource($sam) {
    # Event 4740 is logged on the PDC emulator; caller computer is in Properties[1]
    try {
        $ev = Get-WinEvent -ComputerName $pdc -FilterHashtable @{LogName='Security'; Id=4740} -MaxEvents 200 -ErrorAction Stop |
              Where-Object { $_.Properties[0].Value -eq $sam } | Select-Object -First 1
        if ($ev) { return [pscustomobject]@{ Time = $ev.TimeCreated; Caller = $ev.Properties[1].Value; DC = $pdc } }
    } catch { }
    return $null
}

function Show-Groups($obj) {
    $direct = @(Get-ADPrincipalGroupMembership $obj -ErrorAction SilentlyContinue | Sort-Object Name)
    $nested = @()
    try {
        # LDAP_MATCHING_RULE_IN_CHAIN returns direct + nested
        $nested = @(Get-ADGroup -LDAPFilter "(member:1.2.840.113556.1.4.1941:=$($obj.DistinguishedName))" -ErrorAction Stop | Sort-Object Name)
    } catch { }
    $directNames = $direct | ForEach-Object { $_.Name }
    Write-Section "GROUP MEMBERSHIPS ($($direct.Count) direct, $($nested.Count) total incl. nested)"
    foreach ($g in $direct) { Write-Host "    [Direct] $($g.Name)" -ForegroundColor White }
    foreach ($g in $nested | Where-Object { $directNames -notcontains $_.Name }) { Write-Host "    [Nested] $($g.Name)" -ForegroundColor DarkYellow }
}

function Show-User($u) {
    $u = Get-ADUser $u.DistinguishedName -Properties *
    $locked = (Get-ADUser $u.DistinguishedName -Server $pdc -Properties LockedOut).LockedOut
    Write-Section "USER: $($u.SamAccountName)"
    Write-Field "Display Name" $u.DisplayName
    Write-Field "UPN" $u.UserPrincipalName
    Write-Field "Email" $u.EmailAddress
    Write-Field "Title / Dept" (($u.Title, $u.Department | Where-Object { $_ }) -join ' / ')
    Write-Field "OU Path (DN)" $u.DistinguishedName
    Write-Field "Created" $u.whenCreated

    Write-Section "ACCOUNT STATUS"
    if ($u.Enabled) { Write-Field "Enabled" "ENABLED" 'Green' } else { Write-Field "Enabled" "DISABLED" 'Red' }
    if ($locked) {
        Write-Field "Locked Out" "LOCKED OUT" 'Red'
        Write-Field "Lockout Time" $u.AccountLockoutTime 'Yellow'
        Write-Host "  Searching PDC ($pdc) for lockout source (event 4740)..." -ForegroundColor DarkGray
        $src = Get-LockoutSource $u.SamAccountName
        if ($src) { Write-Field "Lockout Source PC" $src.Caller 'Yellow'; Write-Field "Logged by DC" $src.DC 'Yellow' }
        else { Write-Field "Lockout Source" "Not found (log rolled over or no audit policy)" 'DarkGray' }
    } else { Write-Field "Locked Out" "Not locked" 'Green' }
    Write-Field "Bad Password Count" $u.badPwdCount
    if ($u.AccountExpirationDate) {
        $c = if ($u.AccountExpirationDate -lt (Get-Date)) { 'Red' } else { 'White' }
        Write-Field "Account Expires" $u.AccountExpirationDate $c
    } else { Write-Field "Account Expires" "Never" }

    Write-Section "LOGON"
    Write-Host "  Querying $($allDCs.Count) DC(s) for most recent lastLogon..." -ForegroundColor DarkGray
    $ll = Get-LastLogonAcrossDCs $u.DistinguishedName
    if ($ll.Time) { Write-Field "Last Logon" $ll.Time; Write-Field "Authenticated By" $ll.DC } else { Write-Field "Last Logon" "Never" 'Yellow' }
    Write-Field "LastLogonTimestamp" $u.LastLogonDate 'DarkGray'

    Write-Section "PASSWORD"
    Write-Field "Password Last Set" $u.PasswordLastSet
    if ($u.PasswordNeverExpires) { Write-Field "Expiration" "Password never expires" 'Yellow' }
    elseif (-not $u.PasswordLastSet) { Write-Field "Expiration" "Must change at next logon" 'Yellow' }
    else {
        $fgpp = Get-ADUserResultantPasswordPolicy $u -ErrorAction SilentlyContinue
        $age = if ($fgpp) { $fgpp.MaxPasswordAge } else { $maxPwAge }
        if ($age.TotalDays -eq 0) { Write-Field "Expiration" "No max age in policy" }
        else {
            $exp = $u.PasswordLastSet + $age
            $days = [math]::Floor(($exp - (Get-Date)).TotalDays)
            $c = if ($days -lt 0) { 'Red' } elseif ($days -le 7) { 'Yellow' } else { 'Green' }
            $txt = if ($days -lt 0) { "EXPIRED $([math]::Abs($days)) day(s) ago ($exp)" } else { "$days day(s) ($exp)" }
            Write-Field "Days Until Expiration" $txt $c
        }
    }
    Show-Groups $u
    return $u
}

function Show-Computer($c) {
    $c = Get-ADComputer $c.DistinguishedName -Properties *
    Write-Section "COMPUTER: $($c.Name)"
    Write-Field "DNS Host Name" $c.DNSHostName
    Write-Field "OU Path (DN)" $c.DistinguishedName
    Write-Field "Description" $c.Description
    if ($c.Enabled) { Write-Field "Enabled" "ENABLED" 'Green' } else { Write-Field "Enabled" "DISABLED" 'Red' }
    Write-Field "OS" $c.OperatingSystem
    Write-Field "OS Version" $c.OperatingSystemVersion
    $build = if ($c.OperatingSystemVersion -match '\((\d+)\)') { $Matches[1] } else { $c.OperatingSystemVersion }
    Write-Field "OS Build" $build
    Write-Field "IPv4 (AD)" $c.IPv4Address
    Write-Field "Created" $c.whenCreated
    Write-Field "Password Last Set" $c.PasswordLastSet

    Write-Section "LOGON"
    $ll = Get-LastLogonAcrossDCs $c.DistinguishedName -Computer
    if ($ll.Time) {
        $age = [math]::Floor(((Get-Date) - $ll.Time).TotalDays)
        $col = if ($age -gt 90) { 'Red' } elseif ($age -gt 30) { 'Yellow' } else { 'Green' }
        Write-Field "Last Logon" "$($ll.Time) ($age days ago)" $col
        Write-Field "Authenticated By" $ll.DC
    } else { Write-Field "Last Logon" "Never" 'Yellow' }

    Write-Section "BITLOCKER RECOVERY KEYS (stored in AD)"
    $keys = @(Get-ADObject -SearchBase $c.DistinguishedName -Filter "objectClass -eq 'msFVE-RecoveryInformation'" -Properties 'msFVE-RecoveryPassword', whenCreated -ErrorAction SilentlyContinue | Sort-Object whenCreated -Descending)
    if ($keys.Count -eq 0) { Write-Host "    No BitLocker recovery keys found in AD (or no permission to read them)." -ForegroundColor Yellow }
    foreach ($k in $keys) {
        $id = if ($k.Name -match '\{(.+)\}') { $Matches[1] } else { $k.Name }
        Write-Host "    Created : $($k.whenCreated)" -ForegroundColor Gray
        Write-Host "    Key ID  : $id" -ForegroundColor Gray
        Write-Host "    Recovery: $($k.'msFVE-RecoveryPassword')" -ForegroundColor Green
        Write-Host ""
    }
    Show-Groups $c
    return $c
}

function Find-Target($q) {
    $q = $q.Trim().TrimEnd('$')
    $esc = $q -replace "'", "''"
    $users = @(Get-ADUser -Filter "SamAccountName -eq '$esc' -or UserPrincipalName -eq '$esc' -or mail -eq '$esc'" -ErrorAction SilentlyContinue)
    $comps = @(Get-ADComputer -Filter "Name -eq '$esc' -or DNSHostName -eq '$esc'" -ErrorAction SilentlyContinue)
    if ($users.Count + $comps.Count -eq 0) {
        # fuzzy fallback on display name / name
        $users = @(Get-ADUser -Filter "DisplayName -like '*$esc*' -or SamAccountName -like '*$esc*'" -ErrorAction SilentlyContinue | Select-Object -First 15)
        $comps = @(Get-ADComputer -Filter "Name -like '*$esc*'" -ErrorAction SilentlyContinue | Select-Object -First 15)
    }
    $all = @()
    $all += $users | ForEach-Object { [pscustomobject]@{ Type='User'; Name=$_.SamAccountName; Obj=$_ } }
    $all += $comps | ForEach-Object { [pscustomobject]@{ Type='Computer'; Name=$_.Name; Obj=$_ } }
    if ($all.Count -le 1) { return $all }
    Write-Host "Multiple matches:" -ForegroundColor Yellow
    for ($i = 0; $i -lt $all.Count; $i++) { Write-Host ("  [{0}] {1,-9} {2}" -f ($i + 1), $all[$i].Type, $all[$i].Name) }
    $sel = Read-Host "Pick a number (blank to cancel)"
    if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $all.Count) { return $all[[int]$sel - 1] }
    return @()
}

function Invoke-Actions($t) {
    while ($true) {
        Write-Section "QUICK ACTIONS"
        if ($t.Type -eq 'User') { Write-Host "  [1] Unlock account"; Write-Host "  [2] Reset password" }
        Write-Host "  [3] Enable account"; Write-Host "  [4] Disable account"
        Write-Host "  [R] Refresh   [N] New lookup   [Q] Quit"
        $a = (Read-Host "Choice").Trim().ToUpper()
        try {
            switch ($a) {
                '1' { if ($t.Type -eq 'User') { Unlock-ADAccount $t.Obj.DistinguishedName -Server $pdc; Write-Host "  Unlocked (on PDC $pdc)." -ForegroundColor Green } }
                '2' { if ($t.Type -eq 'User') {
                        $p1 = Read-Host "  New password" -AsSecureString
                        $p2 = Read-Host "  Confirm password" -AsSecureString
                        $b1 = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1))
                        $b2 = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2))
                        if ($b1 -ne $b2 -or -not $b1) { Write-Host "  Passwords do not match / empty." -ForegroundColor Red; break }
                        Set-ADAccountPassword $t.Obj.DistinguishedName -Reset -NewPassword $p1 -Server $pdc
                        if (Confirm-YN "  Require change at next logon?") { Set-ADUser $t.Obj.DistinguishedName -ChangePasswordAtLogon $true -Server $pdc }
                        if (Confirm-YN "  Also unlock the account?") { Unlock-ADAccount $t.Obj.DistinguishedName -Server $pdc }
                        Write-Host "  Password reset." -ForegroundColor Green } }
                '3' { if (Confirm-YN "  Enable $($t.Name)?") { Enable-ADAccount $t.Obj.DistinguishedName -Server $pdc; Write-Host "  Enabled." -ForegroundColor Green } }
                '4' { if (Confirm-YN "  DISABLE $($t.Name)?") { Disable-ADAccount $t.Obj.DistinguishedName -Server $pdc; Write-Host "  Disabled." -ForegroundColor Yellow } }
                'R' { if ($t.Type -eq 'User') { $null = Show-User $t.Obj } else { $null = Show-Computer $t.Obj } }
                'N' { return $true }
                'Q' { return $false }
                default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
            }
        } catch { Write-Host "  Action failed: $($_.Exception.Message)" -ForegroundColor Red }
    }
}

Write-Host "=== AD User / Computer Quick Lookup ===" -ForegroundColor Cyan
Write-Host "Domain: $($domain.DNSRoot)   PDC: $pdc   DCs: $($allDCs.Count)" -ForegroundColor DarkGray
$default = $env:ITTOOLKIT_TARGET
$keepGoing = $true
while ($keepGoing) {
    Write-Host ""
    $prompt = if ($default) { "Enter username or computer name [$default]" } else { "Enter username or computer name (blank = quit)" }
    $q = Read-Host $prompt
    if (-not $q) { if ($default) { $q = $default; $default = $null } else { break } }
    $t = @(Find-Target $q)
    if ($t.Count -eq 0) { Write-Host "No user or computer found matching '$q'." -ForegroundColor Red; continue }
    $t = $t[0]
    if ($t.Type -eq 'User') { $null = Show-User $t.Obj } else { $null = Show-Computer $t.Obj }
    $keepGoing = Invoke-Actions $t
}
