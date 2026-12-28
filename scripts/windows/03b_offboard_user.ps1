<#
.SYNOPSIS
  03b_offboard_user.ps1 - companion to 03_bulk_onboarding.ps1

.DESCRIPTION
  Offboarding automation: refuse protected accounts, disable account,
  strip ALL group memberships (not just GG_*), randomize password with all
  four character classes, stamp termination info in Description,
  move object to OU=Disabled_Quarantine.

  Run on DC01:  .\03b_offboard_user.ps1 -SamAccountName "j.doe"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SamAccountName,
    [string]$DomainName = 'ad.telcolab.internal'
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

# Never offboard protected accounts
if ($SamAccountName -in @('Administrator','Guest','krbtgt','adm_arber')) {
    throw "Refusing to offboard protected account '$SamAccountName'"
}

$domainDN = (Get-ADDomain).DistinguishedName
$quarantine = "OU=Disabled_Quarantine,OU=TelcoLab,$domainDN"

$user = Get-ADUser -Identity $SamAccountName -Properties MemberOf,Description
if (-not $user) { throw "User $SamAccountName not found" }

Write-Host "Offboarding $SamAccountName ($($user.DistinguishedName))"

# 1. Disable
Disable-ADAccount -Identity $user

# 2. Strip ALL group memberships (MemberOf excludes the primary group anyway)
foreach ($memberOf in @($user.MemberOf)) {
    $g = Get-ADGroup -Identity $memberOf
    Remove-ADGroupMember -Identity $g -Members $user -Confirm:$false
    Write-Host "  removed from $($g.Name)"
}

# 3. Random unusable password (all four classes) + must-change
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$buf = New-Object byte[] 40; $rng.GetBytes($buf)
$sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ','abcdefghijkmnopqrstuvwxyz','23456789','!@#%')
$all  = $sets -join ''
$pw = -join (0..19 | ForEach-Object {
    $set = $sets[$buf[$_] % 4]; $set[$buf[$_+20] % $set.Length]
}) + $all[$buf[30] % $all.Length]
Set-ADAccountPassword -Identity $user -NewPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Reset
Set-ADUser -Identity $user -ChangePasswordAtLogon $true -PasswordNeverExpires $false

# 4. Stamp termination
$stamp = "OFFBOARDED $(Get-Date -f 'yyyy-MM-dd HH:mm') by automation"
Set-ADUser -Identity $user -Description "$stamp | was: $($user.Description)"

# 5. Move to quarantine
Move-ADObject -Identity $user.DistinguishedName -TargetPath $quarantine | Out-Null

Write-Host "Done. $SamAccountName disabled, stripped, quarantined."
Get-ADUser -Identity $SamAccountName -Properties Enabled,Description,DistinguishedName |
    Format-List Name,Enabled,DistinguishedName,Description
