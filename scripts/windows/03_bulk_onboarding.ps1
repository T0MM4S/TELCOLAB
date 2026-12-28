<#
.SYNOPSIS
  03_bulk_onboarding.ps1 - idempotent AD bulk provisioning for TelcoLab.

.DESCRIPTION
  Reads users_seed.csv (same folder or -CsvPath). Safe to re-run:
  every object creation checks existence first.

  Does:
    1. OU tree (if missing)
    2. adm_arber service-ish admin in OU=AdminAccounts (GG_IT_Admins +
       GG_Linux_Admins) - password prompted, never stored
    3. GG_* global groups + DL_* domain-local resource groups, GG nested in DL
    4. Users: sam=first.last (diacritics stripped, <=20 chars, collision
       suffix), UPN, Title/Department/Office from CSV, RNG password with all
       four character classes, must-change-at-logon
    5. Shares C:\Shares\<Dept>: NTFS DL-only ACLs + SMB ABE + Authenticated
       Users Change / Domain Admins Full
    6. Exports C:\TelcoLab-Logs\user_onboarding_log.csv (NO passwords)

  Run elevated ON DC01:
    powershell -File 03_bulk_onboarding.ps1
#>
[CmdletBinding()]
param(
    [string]$CsvPath = "$PSScriptRoot\..\data\users_seed.csv",
    [string]$DomainName = 'ad.telcolab.internal',
    [string]$ArtifactDir = 'C:\TelcoLab-Logs'
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

function Write-Step($m){ Write-Host "`n=== $m ===" -ForegroundColor Cyan }

New-Item -ItemType Directory -Force -Path $ArtifactDir | Out-Null
Start-Transcript -Path "$ArtifactDir\onboarding-$(Get-Date -f yyyyMMdd-HHmmss).log" | Out-Null

try {

$domainDN = (Get-ADDomain).DistinguishedName
$nb = (Get-ADDomain).NetBIOSName
$t = "OU=TelcoLab,$domainDN"

function Ensure-OU($name,$parent){
    $dn = "OU=$name,$parent"
    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'" -ErrorAction SilentlyContinue)) {
        New-ADOrganizationalUnit -Name $name -Path $parent | Out-Null
    }
}
function Get-OrCreate-ADGroup($name,$ou,$scope){
    $g = Get-ADGroup -Filter "Name -eq '$name'" -ErrorAction SilentlyContinue
    if (-not $g) {
        $g = New-ADGroup -Name $name -SamAccountName $name -GroupScope $scope `
             -GroupCategory Security -Path $ou -Description "TelcoLab $scope group" -PassThru
    }
    $g
}
function New-LabPassword {
    # RandomNumberGenerator, all four character classes, 16 chars
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 32
    $rng.GetBytes($buf)
    $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'; $lower = 'abcdefghijkmnopqrstuvwxyz'
    $digit = '23456789';               $sym  = '!@#%'
    $all   = $upper + $lower + $digit + $sym
    $chars = @()
    $chars += $upper[$buf[0] % $upper.Length]
    $chars += $lower[$buf[1] % $lower.Length]
    $chars += $digit[$buf[2] % $digit.Length]
    $chars += $sym[$buf[3] % $sym.Length]
    for ($i = 4; $i -lt 16; $i++) { $chars += $all[$buf[$i] % $all.Length] }
    # Fisher-Yates shuffle
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = $buf[$i+16] % ($i + 1)
        $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
    }
    -join $chars
}
function Strip-Diacritics([string]$s){
    $norm = $s.Normalize([Text.NormalizationForm]::FormD)
    $sb = New-Object Text.StringBuilder
    foreach ($c in $norm.ToCharArray()) {
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($c) -ne
            [Globalization.UnicodeCategory]::NonSpacingMark) { [void]$sb.Append($c) }
    }
    $sb.ToString()
}

# --- 1. OUs ---
Write-Step 'OU tree'
Ensure-OU 'TelcoLab' $domainDN;            $t  = "OU=TelcoLab,$domainDN"
Ensure-OU 'Users' $t;                      $u  = "OU=Users,$t"
foreach ($d in 'IT','CallCenter','Finance','NetworkOps') { Ensure-OU $d $u }
Ensure-OU 'Workstations' $t
Ensure-OU 'IT-Workstations' "OU=Workstations,$t"
Ensure-OU 'CallCenter-Workstations' "OU=Workstations,$t"
Ensure-OU 'Servers' $t
Ensure-OU 'Linux' "OU=Servers,$t";         Ensure-OU 'Infrastructure' "OU=Servers,$t"
Ensure-OU 'Groups' $t;                     $g  = "OU=Groups,$t"
Ensure-OU 'Global_Role_Groups' $g;         $gg = "OU=Global_Role_Groups,$g"
Ensure-OU 'DomainLocal_Resources' $g;      $dl = "OU=DomainLocal_Resources,$g"
Ensure-OU 'ServiceAccounts' $t;            $admOU = "OU=AdminAccounts,$t"
Ensure-OU 'AdminAccounts' $t
Ensure-OU 'Disabled_Quarantine' $t

# --- 2. AGDLP groups ---
Write-Step 'AGDLP groups (GG_* global -> DL_* domain-local)'
$deptMap = @{ IT='IT_RW'; CallCenter='CallCenter_RO'; Finance='Finance_RW'; NetworkOps='NetworkOps_RW' }
foreach ($dept in $deptMap.Keys) {
    $ggname = "GG_$dept"
    $dlname = "DL_Share_$($deptMap[$dept])"
    $ggroup = Get-OrCreate-ADGroup $ggname $gg 'Global'
    $dlgroup = Get-OrCreate-ADGroup $dlname $dl 'DomainLocal'
    $member = Get-ADGroupMember $dlgroup -ErrorAction SilentlyContinue |
              Where-Object { $_.SamAccountName -eq $ggname }
    if (-not $member) { Add-ADGroupMember -Identity $dlgroup -Members $ggroup }
}
Get-OrCreate-ADGroup 'GG_Linux_Admins' $gg 'Global' | Out-Null
Get-OrCreate-ADGroup 'GG_IT_Admins'    $gg 'Global' | Out-Null

# --- 3. adm_arber: the lab's named admin (OU=AdminAccounts) ---
Write-Step 'adm_arber admin account'
$admOU = "OU=AdminAccounts,$t"
$adm = Get-ADUser -Filter "SamAccountName -eq 'adm_arber'" -ErrorAction SilentlyContinue
if (-not $adm) {
    $pw = Read-Host 'adm_arber password' -AsSecureString
    $adm = New-ADUser -Name 'adm_arber' -SamAccountName 'adm_arber' `
        -UserPrincipalName "adm_arber@$DomainName" -AccountPassword $pw `
        -Enabled $true -Path $admOU -GivenName 'Arber' -Surname 'Admin' `
        -DisplayName 'adm_arber (lab admin)' -Description 'TelcoLab admin - GG_IT_Admins + GG_Linux_Admins' `
        -ChangePasswordAtLogon $false -PasswordNeverExpires $true -PassThru
    if (-not $adm -or -not $adm.Enabled) { throw 'adm_arber creation failed or account disabled - fix before re-running.' }
    Write-Host 'adm_arber created'
} else {
    Write-Host 'adm_arber exists'
    if (-not $adm.Enabled) { Enable-ADAccount -Identity $adm | Out-Null; $adm = Get-ADUser -Identity $adm }
}
foreach ($gname in 'GG_IT_Admins','GG_Linux_Admins') {
    $grp = Get-ADGroup -Filter "Name -eq '$gname'" -ErrorAction SilentlyContinue
    if ($grp) {
        $mem = Get-ADGroupMember $grp | Where-Object { $_.SamAccountName -eq 'adm_arber' }
        if (-not $mem) { Add-ADGroupMember -Identity $grp -Members $adm }
    }
}

# --- 4. Users from CSV ---
Write-Step 'Users from users_seed.csv'
$rows = Import-Csv $CsvPath -Encoding UTF8
$log = @()
$samUsed = @{}
$deptOU = @{ IT="OU=IT,$u"; CallCenter="OU=CallCenter,$u"; Finance="OU=Finance,$u"; NetworkOps="OU=NetworkOps,$u" }

foreach ($r in $rows) {
    $first = Strip-Diacritics $r.FirstName.Trim().ToLower()
    $last  = Strip-Diacritics $r.LastName.Trim().ToLower()
    $base  = ($first + '.' + $last) -replace '[^a-z.]',''
    if ($base.Length -gt 20) { $base = $base.Substring(0,20).TrimEnd('.') }
    $sam = $base; $i = 1
    # Reuse an existing account with the base sam - do NOT suffix duplicates
    # of the same person on re-runs. Suffix only for collisions within this CSV.
    $pre = Get-ADUser -Filter "SamAccountName -eq '$base'" -ErrorAction SilentlyContinue
    if ($pre -and -not $samUsed.ContainsKey($base)) {
        $sam = $base
    } else {
        while ($samUsed.ContainsKey($sam) -or
               (Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue)) {
            $suffix = $i.ToString(); $trim = [Math]::Min([Math]::Max(1,20-$suffix.Length), $base.Length)
            $sam = $base.Substring(0,$trim).TrimEnd('.') + $suffix; $i++
        }
    }
    $samUsed[$sam] = $true
    $upn  = "$sam@$DomainName"
    $dept = $r.Department.Trim()
    $ou   = $deptOU[$dept]; if (-not $ou) { $ou = $u }
    $enabled   = [bool]::Parse($r.Enabled)
    $linuxAdmin = ($r.IsLinuxAdmin.Trim() -ieq 'true')

    $user = Get-ADUser -Filter "SamAccountName -eq '$sam'" -ErrorAction SilentlyContinue
    if (-not $user) {
        $pw  = New-LabPassword
        $sec = ConvertTo-SecureString $pw -AsPlainText -Force
        $user = New-ADUser -Name "$($r.FirstName) $($r.LastName)" `
            -SamAccountName $sam -UserPrincipalName $upn `
            -AccountPassword $sec -Enabled $enabled `
            -Path $ou -GivenName $r.FirstName -Surname $r.LastName `
            -DisplayName "$($r.FirstName) $($r.LastName)" `
            -Title $r.JobTitle -Department $dept -Office $r.Office `
            -Description "TelcoLab onboarding $(Get-Date -f yyyy-MM-dd)" `
            -ChangePasswordAtLogon $true -PasswordNeverExpires $false -PassThru
        $created = $true
    } else { $created = $false }

    # group membership (GG_<Dept>)
    $ggroup = Get-ADGroup -Filter "Name -eq 'GG_$dept'" -ErrorAction SilentlyContinue
    if ($ggroup) {
        $mem = Get-ADGroupMember $ggroup | Where-Object { $_.SamAccountName -eq $sam }
        if (-not $mem) { Add-ADGroupMember -Identity $ggroup -Members $user }
    }
    if ($linuxAdmin) {
        $lg = Get-ADGroup -Filter "Name -eq 'GG_Linux_Admins'" -ErrorAction SilentlyContinue
        if ($lg) {
            $mem = Get-ADGroupMember $lg | Where-Object { $_.SamAccountName -eq $sam }
            if (-not $mem) { Add-ADGroupMember -Identity $lg -Members $user }
        }
    }
    $log += [pscustomobject]@{
        SamAccountName=$sam; UPN=$upn; Name="$($r.FirstName) $($r.LastName)";
        Department=$dept; OU=$ou; Created=$created; Date=(Get-Date -f 'yyyy-MM-dd HH:mm')
    }
    Write-Host ("{0,-22} {1,-12} {2}" -f $sam,$dept,$(if($created){'CREATED'}else{'exists'}))
}
$log | Export-Csv "$ArtifactDir\user_onboarding_log.csv" -NoTypeInformation
Write-Host "`n$($rows.Count) rows processed -> $ArtifactDir\user_onboarding_log.csv"

# --- 5. Shares + NTFS + SMB ABE ---
Write-Step 'File shares (C:\Shares\<Dept>)'
$shareMap = @(
    @{ Dir='IT';         Share='IT';         DL='DL_Share_IT_RW';         Right='M'  },
    @{ Dir='CallCenter'; Share='CallCenter'; DL='DL_Share_CallCenter_RO'; Right='RX' },
    @{ Dir='Finance';    Share='Finance';    DL='DL_Share_Finance_RW';    Right='M'  },
    @{ Dir='NetworkOps'; Share='NetworkOps'; DL='DL_Share_NetworkOps_RW'; Right='M'  },
    @{ Dir='Public';     Share='Public';     DL=$null;                    Right='RX' }
)
foreach ($cfg in $shareMap) {
    $dir = "C:\Shares\$($cfg.Dir)"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    # NTFS: strip inheritance, then ONLY these principals.
    # Department folders get DL-only access - no 'Domain Users' grant.
    $principals = @(
        'SYSTEM:(OI)(CI)F',
        "${nb}\Administrators:(OI)(CI)F",
        "${nb}\Domain Admins:(OI)(CI)F"
    )
    if ($cfg.DL) { $principals += "${nb}\$($cfg.DL):(OI)(CI)$($cfg.Right)" }
    if ($cfg.Dir -eq 'Public') { $principals += "NT AUTHORITY\Authenticated Users:(OI)(CI)RX" }
    $aclArgs = @($dir, '/inheritance:r')
    foreach ($p in $principals) { $aclArgs += '/grant'; $aclArgs += $p }
    icacls @aclArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed for $dir with exit code $LASTEXITCODE" }

    $shareName = $cfg.Share
    if (-not (Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue)) {
        New-SmbShare -Name $shareName -Path $dir `
            -FullAccess 'Domain Admins' `
            -ChangeAccess 'Authenticated Users' `
            -FolderEnumerationMode AccessBased | Out-Null
    } else {
        Set-SmbShare -Name $shareName -FolderEnumerationMode AccessBased -Force | Out-Null
    }
    Write-Host "Share \\$env:COMPUTERNAME\$shareName -> $dir (ABE on)"
}

} finally {
    Stop-Transcript | Out-Null
}

Write-Host "`nOnboarding complete. Shares: \\DC01\IT \\DC01\CallCenter \\DC01\Finance \\DC01\NetworkOps \\DC01\Public"
