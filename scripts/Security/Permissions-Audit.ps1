# NAME: 🔐 Share & NTFS Permissions Auditor
# DESCRIPTION: Audit SMB share + NTFS permissions, flag risky ACEs and orphaned SIDs, effective access, folder compare, CSV/HTML export
# STYLE: Special.TButton
# INTERACTIVE: true
#Requires -RunAsAdministrator

function Write-Section($t) { Write-Host ""; Write-Host ("=" * 90) -ForegroundColor DarkCyan; Write-Host "  $t" -ForegroundColor Cyan; Write-Host ("=" * 90) -ForegroundColor DarkCyan }
function Confirm-YN($q) { $a = Read-Host "$q (Y/N)"; return ($a -match '^(y|yes)$') }

$default = if ($env:ITTOOLKIT_TARGET) { $env:ITTOOLKIT_TARGET } else { $env:COMPUTERNAME }
$Server = Read-Host "File server to audit [$default]"
if (-not $Server) { $Server = $default }
$IsLocal = ($Server -eq 'localhost' -or $Server -eq '.' -or $Server -eq $env:COMPUTERNAME)
if ($IsLocal) { $Server = $env:COMPUTERNAME }
$IncludeAdmin = Confirm-YN "Include default admin shares (C$, ADMIN$, IPC$, ...)?"

$Rows = New-Object System.Collections.ArrayList     # all ACE rows
$ShareRisk = @{}                                    # share -> list of risks

# Runs on target: returns shares, share ACEs, NTFS ACEs (with raw SID so orphans can be detected)
$collector = {
    param($includeAdmin)
    $shares = Get-SmbShare -ErrorAction Stop | Where-Object { $_.ShareType -eq 'FileSystemDirectory' -or $_.Path }
    if (-not $includeAdmin) { $shares = $shares | Where-Object { -not $_.Special -and $_.Name -notmatch '^[A-Z]\$$|^ADMIN\$$|^IPC\$$|^print\$$' } }
    foreach ($s in $shares) {
        $sa = Get-SmbShareAccess -Name $s.Name -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{ Kind = 'Share'; Identity = $_.AccountName; Sid = ''; Rights = "$($_.AccessRight)"; Type = "$($_.AccessControlType)"; Inherited = $false } }
        $ntfs = @(); $protected = $false; $explicit = 0; $err = ''
        if ($s.Path -and (Test-Path -LiteralPath $s.Path)) {
            try {
                $acl = Get-Acl -LiteralPath $s.Path -ErrorAction Stop
                $protected = $acl.AreAccessRulesProtected
                $sidRules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
                foreach ($r in $sidRules) {
                    $sid = $r.IdentityReference.Value
                    $name = try { $r.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } catch { $null }
                    if (-not $r.IsInherited) { $explicit++ }
                    $ntfs += [pscustomobject]@{ Kind = 'NTFS'; Identity = $(if ($name) { $name } else { $sid }); Sid = $sid; Orphan = (-not $name)
                                                Rights = "$($r.FileSystemRights)"; Type = "$($r.AccessControlType)"; Inherited = $r.IsInherited }
                }
            } catch { $err = $_.Exception.Message }
        }
        [pscustomobject]@{ Name = $s.Name; Path = $s.Path; Description = $s.Description; ShareAcl = @($sa); Ntfs = @($ntfs); Protected = $protected; Explicit = $explicit; Error = $err }
    }
}

function Get-Risks($share) {
    $risks = @()
    foreach ($a in $share.ShareAcl + $share.Ntfs) {
        if ($a.Type -ne 'Allow') { continue }
        $id = $a.Identity; $r = $a.Rights
        $full = ($r -match 'Full')
        $modify = $full -or ($r -match 'Modify|Change|Write')
        if ($id -match '(^|\\)Everyone$' -and $full) { $risks += "Everyone has Full Control ($($a.Kind))" }
        elseif ($id -match 'Authenticated Users$' -and $modify) { $risks += "Authenticated Users have $r ($($a.Kind))" }
        elseif ($id -match '(^|\\)(Users|Domain Users)$' -and $full) { $risks += "$id has Full Control ($($a.Kind))" }
        if ($a.Orphan) { $risks += "Orphaned SID $($a.Sid) ($r)" }
    }
    if ($share.Protected -and $share.Explicit -eq 0) { $risks += 'Inheritance broken with NO explicit ACEs (folder may be inaccessible)' }
    return ($risks | Select-Object -Unique)
}

function Run-Audit {
    $Rows.Clear(); $ShareRisk.Clear()
    Write-Section "1-3. SHARE INVENTORY, SHARE PERMISSIONS, NTFS ROOT ACLs - $Server"
    $data = if ($IsLocal) { & $collector $IncludeAdmin } else { Invoke-Command -ComputerName $Server -ScriptBlock $collector -ArgumentList $IncludeAdmin -ErrorAction Stop }
    $script:Shares = @($data)
    foreach ($s in $Shares) {
        $risks = @(Get-Risks $s); $ShareRisk[$s.Name] = $risks
        $level = if ($risks | Where-Object { $_ -match 'Everyone|Full Control|NO explicit' }) { 'HIGH' } elseif ($risks) { 'MEDIUM' } else { 'LOW' }
        $c = @{ HIGH = 'Red'; MEDIUM = 'Yellow'; LOW = 'Green' }[$level]
        Write-Host ""
        Write-Host ("  [{0}] \\{1}\{2}  ->  {3}" -f $level, $Server, $s.Name, $s.Path) -ForegroundColor $c
        if ($s.Error) { Write-Host "     NTFS read error: $($s.Error)" -ForegroundColor Red }
        Write-Host "     Share permissions:" -ForegroundColor Gray
        foreach ($a in $s.ShareAcl) { Write-Host ("       {0,-40} {1,-8} {2}" -f $a.Identity, $a.Type, $a.Rights) }
        Write-Host ("     NTFS (inheritance {0}):" -f $(if ($s.Protected) { 'DISABLED' } else { 'enabled' })) -ForegroundColor Gray
        foreach ($a in $s.Ntfs) {
            $ac = if ($a.Orphan) { 'Magenta' } elseif ($a.Inherited) { 'DarkGray' } else { 'White' }
            Write-Host ("       {0,-40} {1,-6} {2,-45} {3}" -f $a.Identity, $a.Type, $a.Rights, $(if ($a.Inherited) { 'inherited' } else { 'explicit' })) -ForegroundColor $ac
        }
        foreach ($r in $risks) { Write-Host "     [!] $r" -ForegroundColor $c }
        foreach ($a in $s.ShareAcl + $s.Ntfs) {
            [void]$Rows.Add([pscustomobject]@{ Server = $Server; Share = $s.Name; Path = $s.Path; Kind = $a.Kind; Identity = $a.Identity; Sid = $a.Sid; Type = $a.Type; Rights = $a.Rights
                                               Inherited = $a.Inherited; Orphan = [bool]$a.Orphan; RiskLevel = $level; Risks = ($risks -join ' | ') })
        }
    }
    Write-Section "5/7. RISK SUMMARY"
    if (-not $Shares) { Write-Host "  No shares found." -ForegroundColor Yellow }
    foreach ($s in $Shares) { $r = $ShareRisk[$s.Name]; $c = if ($r) { 'Yellow' } else { 'Green' }; Write-Host ("  {0,-25} {1} risk(s)" -f $s.Name, @($r).Count) -ForegroundColor $c }
    $orph = @($Rows | Where-Object Orphan)
    Write-Host "  Orphaned SID entries: $($orph.Count)" -ForegroundColor $(if ($orph) { 'Magenta' } else { 'Green' })
}

function Get-EffectiveAccess {
    Write-Section "4. EFFECTIVE PERMISSIONS"
    $user = Read-Host "  Username (DOMAIN\user or user)"
    $path = Read-Host "  Path (local path on $Server or UNC)"
    if (-not $user -or -not $path) { return }
    try {
        $sam = ($user -split '\\')[-1]
        $adUser = Get-ADUser $sam -ErrorAction Stop
        $groups = @((Get-ADUser $sam -Properties tokenGroups).tokenGroups | ForEach-Object { $_.Value }) + $adUser.SID.Value + 'S-1-1-0' + 'S-1-5-11' + 'S-1-5-32-545'
    } catch { Write-Host "  AD lookup failed ($($_.Exception.Message)). Need the ActiveDirectory module." -ForegroundColor Red; return }
    $sb = { param($p) $acl = Get-Acl -LiteralPath $p -ErrorAction Stop
            foreach ($r in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
                [pscustomobject]@{ Sid = $r.IdentityReference.Value; Rights = [int]$r.FileSystemRights; Type = "$($r.AccessControlType)"; Name = "$($r.FileSystemRights)" } } }
    $rules = if ($IsLocal -or $path -like '\\*') { & $sb $path } else { Invoke-Command -ComputerName $Server -ScriptBlock $sb -ArgumentList $path -ErrorAction Stop }
    $allow = 0; $deny = 0
    foreach ($r in $rules | Where-Object { $groups -contains $_.Sid }) {
        $n = try { (New-Object System.Security.Principal.SecurityIdentifier($r.Sid)).Translate([System.Security.Principal.NTAccount]).Value } catch { $r.Sid }
        Write-Host ("    via {0,-40} {1,-6} {2}" -f $n, $r.Type, $r.Name) -ForegroundColor $(if ($r.Type -eq 'Deny') { 'Red' } else { 'White' })
        if ($r.Type -eq 'Deny') { $deny = $deny -bor $r.Rights } else { $allow = $allow -bor $r.Rights }
    }
    $eff = $allow -band (-bnot $deny)
    $effName = [System.Security.AccessControl.FileSystemRights]$eff
    Write-Host "  Effective NTFS access for $user : $effName" -ForegroundColor Cyan
    Write-Host "  (Approximation from group SIDs; share permissions also apply when accessed over SMB - the more restrictive wins.)" -ForegroundColor DarkGray
}

function Compare-Folders {
    Write-Section "6. COMPARE PERMISSIONS BETWEEN TWO FOLDERS"
    $a = Read-Host "  Folder A (UNC or local)"; $b = Read-Host "  Folder B (UNC or local)"
    try {
        $fa = (Get-Acl -LiteralPath $a -ErrorAction Stop).Access | ForEach-Object { "{0}|{1}|{2}|{3}" -f $_.IdentityReference, $_.AccessControlType, $_.FileSystemRights, $_.IsInherited }
        $fb = (Get-Acl -LiteralPath $b -ErrorAction Stop).Access | ForEach-Object { "{0}|{1}|{2}|{3}" -f $_.IdentityReference, $_.AccessControlType, $_.FileSystemRights, $_.IsInherited }
    } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Red; return }
    $diff = Compare-Object $fa $fb
    if (-not $diff) { Write-Host "  Permissions are IDENTICAL." -ForegroundColor Green; return }
    foreach ($d in $diff) { $p = $d.InputObject -split '\|'
        $side = if ($d.SideIndicator -eq '<=') { 'Only in A' } else { 'Only in B' }
        Write-Host ("  {0,-10} {1,-40} {2,-6} {3}  inherited={4}" -f $side, $p[0], $p[1], $p[2], $p[3]) -ForegroundColor Yellow }
}

function Export-Html($path) {
    $body = foreach ($s in $Shares) {
        $risks = $ShareRisk[$s.Name]
        $color = if ($risks | Where-Object { $_ -match 'Everyone|Full Control|NO explicit' }) { '#f8d7da' } elseif ($risks) { '#fff3cd' } else { '#e8f5e9' }
        $rr = ($Rows | Where-Object Share -eq $s.Name | ForEach-Object { "<tr><td>$($_.Kind)</td><td>$([Net.WebUtility]::HtmlEncode($_.Identity))</td><td>$($_.Type)</td><td>$($_.Rights)</td><td>$($_.Inherited)</td></tr>" }) -join ''
        $rl = ($risks | ForEach-Object { "<li>$([Net.WebUtility]::HtmlEncode($_))</li>" }) -join ''
        "<div style='background:$color;padding:6px;margin:8px 0'><h3>\\$Server\$($s.Name) - $([Net.WebUtility]::HtmlEncode($s.Path))</h3><ul>$rl</ul><table><tr><th>Kind</th><th>Identity</th><th>Type</th><th>Rights</th><th>Inherited</th></tr>$rr</table></div>"
    }
    $html = "<html><head><meta charset='utf-8'><title>Permissions Audit</title><style>body{font-family:Segoe UI,Arial;font-size:13px}table{border-collapse:collapse;background:#fff}td,th{border:1px solid #ccc;padding:3px 6px}th{background:#1f3b57;color:#fff}</style></head><body><h2>Share &amp; NTFS Permissions Audit - $Server</h2><p>Generated $(Get-Date)</p>$($body -join "`n")</body></html>"
    Set-Content -Path $path -Value $html -Encoding UTF8
}

Write-Host "=== Share & NTFS Permissions Auditor ===" -ForegroundColor Cyan
try { Run-Audit } catch { Write-Host "Audit failed: $($_.Exception.Message)" -ForegroundColor Red }

while ($true) {
    Write-Host ""
    Write-Host "Actions: [1] Effective permissions  [2] Compare two folders  [3] Export CSV  [4] Export HTML  [5] Re-audit  [Q] Quit" -ForegroundColor Cyan
    $a = (Read-Host "Choice").Trim().ToUpper()
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'; $desk = [Environment]::GetFolderPath('Desktop')
    try {
        switch ($a) {
            '1' { Get-EffectiveAccess }
            '2' { Compare-Folders }
            '3' { $p = Join-Path $desk "PermAudit_${Server}_$stamp.csv"; $Rows | Export-Csv $p -NoTypeInformation -Encoding UTF8; Write-Host "  Saved $p" -ForegroundColor Green }
            '4' { $p = Join-Path $desk "PermAudit_${Server}_$stamp.html"; Export-Html $p; Write-Host "  Saved $p" -ForegroundColor Green; if (Confirm-YN "  Open it?") { Start-Process $p } }
            '5' { Run-Audit }
            'Q' { return }
            default { Write-Host "  Invalid choice." -ForegroundColor DarkGray }
        }
    } catch { Write-Host "  Failed: $($_.Exception.Message)" -ForegroundColor Red }
}
