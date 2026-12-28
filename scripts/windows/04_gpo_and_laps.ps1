<#
.SYNOPSIS
  04_gpo_and_laps.ps1 - GPO baseline + Windows LAPS + FGPP for TelcoLab.

.DESCRIPTION
  Run elevated on DC01 AFTER 03_bulk_onboarding.ps1.

  GPOs created/linked:
    GPO-Sec-WindowsLAPS       -> OU=Workstations (+IT/CallCenter-WS) + OU=Servers
                                 managed account 'lapsadmin' (param -LocalAdminName)
    GPO-Sec-WindowsLAPS-DCs   -> OU=Domain Controllers (adds ADBackupDSRMPassword)
    GPO-Sec-Firewall-DC       -> OU=Domain Controllers (scoped ICMPv4 echo)
    GPO-Ops-Lockdown          -> OU=CallCenter users + OU=CallCenter-Workstations
    GPO-User-DriveMaps        -> OU=TelcoLab (marker only - real maps via GPP,
                                 see docs/GPO_DriveMaps.md)
    GPO-Drive-<Dept>          -> per-department user OUs (GPP drive maps, manual)
    GPO-Audit-Baseline        -> domain root (process-creation cmdline auditing)

  Password policy note: there is intentionally NO 'GPO-Sec-PasswordPolicy'.
  FGPP (fine-grained) covers privileged groups; the default domain policy
  covers everyone else. See Set-ADDefaultDomainPasswordPolicy below.
#>
[CmdletBinding()]
param(
    [string]$DomainName = 'ad.telcolab.internal',
    [string]$LocalAdminName = 'lapsadmin'
)
$ErrorActionPreference = 'Stop'
Import-Module GroupPolicy, ActiveDirectory

function Write-Step($m){ Write-Host "`n=== $m ===" -ForegroundColor Cyan }

$domainDN = (Get-ADDomain).DistinguishedName
$nb = (Get-ADDomain).NetBIOSName
$t = "OU=TelcoLab,$domainDN"
$dcOU = "OU=Domain Controllers,$domainDN"

function Ensure-GPO($name,$ouPath){
    $g = Get-GPO -Name $name -ErrorAction SilentlyContinue
    if (-not $g) { $g = New-GPO -Name $name -Comment 'TelcoLab baseline' }
    $links = Get-GPInheritance -Target $ouPath | Select-Object -ExpandProperty GpoLinks
    if (-not ($links | Where-Object DisplayName -eq $name)) {
        New-GPLink -Name $name -Target $ouPath -LinkEnabled Yes | Out-Null
        Write-Host "  linked $name -> $ouPath"
    }
    return $g
}

# ==========================================================================
Write-Step 'Password policy: default domain + FGPP for admins'
# Default domain password policy (all users)
Set-ADDefaultDomainPasswordPolicy -Identity $domainDN `
    -MinPasswordLength 12 -PasswordHistoryCount 24 `
    -ComplexityEnabled $true -LockoutThreshold 5 `
    -LockoutDuration (New-TimeSpan -Minutes 15) `
    -LockoutObservationWindow (New-TimeSpan -Minutes 15) -ErrorAction SilentlyContinue

# Fine-grained policy for privileged accounts (stricter)
$fgppName = 'FGPP-Admins'
if (-not (Get-ADFineGrainedPasswordPolicy -Filter "Name -eq '$fgppName'" -ErrorAction SilentlyContinue)) {
    New-ADFineGrainedPasswordPolicy -Name $fgppName -Precedence 10 `
        -MinPasswordLength 16 -PasswordHistoryCount 24 `
        -ComplexityEnabled $true -LockoutThreshold 5 `
        -LockoutDuration (New-TimeSpan -Minutes 15) `
        -LockoutObservationWindow (New-TimeSpan -Minutes 15) | Out-Null
    Write-Host "  created $fgppName"
}
foreach ($sub in 'GG_IT_Admins','Domain Admins') {
    try { Add-ADFineGrainedPasswordPolicySubject -Identity $fgppName -Subjects $sub -ErrorAction Stop }
    catch { Write-Host "  FGPP subject $sub : $($_.Exception.Message)" }
}

# ==========================================================================
Write-Step 'GPO-Sec-WindowsLAPS (Workstations + Servers)'
$lapsKey = 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\LAPS'
$lapsTargets = @(
    "OU=Workstations,$t",
    "OU=IT-Workstations,OU=Workstations,$t",
    "OU=CallCenter-Workstations,OU=Workstations,$t",
    "OU=Servers,$t"
)
foreach ($ou in $lapsTargets) {
    $g = Ensure-GPO 'GPO-Sec-WindowsLAPS' $ou
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'BackupDirectory' -Type DWord -Value 2 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordAgeDays' -Type DWord -Value 30 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordLength' -Type DWord -Value 16 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordComplexity' -Type DWord -Value 4 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'ADPasswordEncryptionEnabled' -Type DWord -Value 1 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'ADPasswordEncryptionPrincipal' -Type String -Value "$nb\GG_IT_Admins" | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordExpirationProtectionEnabled' -Type DWord -Value 1 | Out-Null
    Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'AdministratorAccountName' -Type String -Value $LocalAdminName | Out-Null
    Write-Host "  LAPS -> $ou (managed account: $LocalAdminName)"
}

# LAPS on Domain Controllers: base keys + DSRM password backup
$g = Ensure-GPO 'GPO-Sec-WindowsLAPS-DCs' $dcOU
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'BackupDirectory' -Type DWord -Value 2 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordAgeDays' -Type DWord -Value 30 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordLength' -Type DWord -Value 16 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordComplexity' -Type DWord -Value 4 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'ADPasswordEncryptionEnabled' -Type DWord -Value 1 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'ADPasswordEncryptionPrincipal' -Type String -Value "$nb\GG_IT_Admins" | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'PasswordExpirationProtectionEnabled' -Type DWord -Value 1 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $lapsKey -ValueName 'ADBackupDSRMPassword' -Type DWord -Value 1 | Out-Null
Write-Host "  LAPS -> $dcOU (DSRM backup enabled)"

# LAPS AD permissions per OU (cmdlets ship with Windows LAPS)
foreach ($ou in @($lapsTargets + $dcOU)) {
    try {
        Set-LapsADReadPasswordPermission -Identity $ou -AllowedPrincipals "$nb\GG_IT_Admins" -ErrorAction Stop
        Set-LapsADComputerSelfPermission -Identity $ou -ErrorAction Stop
        Write-Host "  LAPS AD perms set on $ou"
    } catch { Write-Host "  LAPS AD perms $ou : $($_.Exception.Message)" }
}

# ==========================================================================
Write-Step 'GPO-Sec-Firewall-DC (Domain Controllers)'
$g = Ensure-GPO 'GPO-Sec-Firewall-DC' $dcOU
# Scoped ICMPv4 echo only - Server Core DCs block ping by default otherwise.
# Zabbix agents are active-only: no inbound 10050 rule needed.
$gpoSession = Open-NetGPO -PolicyStore "$DomainName\$($g.DisplayName)"
try {
    New-NetFirewallRule -GPOSession $gpoSession `
        -DisplayName 'TelcoLab-ICMP-Echo-DC' -Direction Inbound `
        -Protocol ICMPv4 -IcmpType 8 -RemoteAddress '10.10.0.0/16' `
        -Action Allow -ErrorAction Stop | Out-Null
    Save-NetGPO -GPOSession $gpoSession -ErrorAction Stop | Out-Null
    Write-Host '  ICMPv4 echo rule (10.10.0.0/16) written into GPO'
} finally {
    if ($gpoSession -is [System.IDisposable]) { $gpoSession.Dispose() }
}

# ==========================================================================
Write-Step 'GPO-Ops-Lockdown (CallCenter users + workstations)'
$ccUser = "OU=CallCenter,OU=Users,$t"
$ccWs   = "OU=CallCenter-Workstations,OU=Workstations,$t"
$g = Ensure-GPO 'GPO-Ops-Lockdown' $ccUser
Set-GPRegistryValue -Name $g.DisplayName -Key 'HKCU\Software\Policies\Microsoft\Windows\System' `
    -ValueName 'DisableCMD' -Type DWord -Value 2 | Out-Null   # 2 = prompt blocked, scripts still run
Set-GPRegistryValue -Name $g.DisplayName -Key 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\System' `
    -ValueName 'DisableRegistryTools' -Type DWord -Value 1 | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' `
    -ValueName 'NoControlPanel' -Type DWord -Value 1 | Out-Null
# Secure screen lock after 300 s idle
$desk = 'HKCU\Software\Policies\Microsoft\Windows\Control Panel\Desktop'
Set-GPRegistryValue -Name $g.DisplayName -Key $desk -ValueName 'ScreenSaveActive' -Type String -Value '1' | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $desk -ValueName 'ScreenSaverIsSecure' -Type String -Value '1' | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $desk -ValueName 'ScreenSaveTimeOut' -Type String -Value '300' | Out-Null
Set-GPRegistryValue -Name $g.DisplayName -Key $desk -ValueName 'SCRNSAVE.EXE' -Type String -Value 'scrnsave.scr' | Out-Null
# Deny removable storage (HKLM -> applies via the workstation OU link too)
Set-GPRegistryValue -Name $g.DisplayName -Key 'HKLM\Software\Policies\Microsoft\Windows\RemovableStorageDevices' `
    -ValueName 'Deny_All' -Type DWord -Value 1 | Out-Null
Ensure-GPO 'GPO-Ops-Lockdown' $ccWs | Out-Null

# ==========================================================================
Write-Step 'GPO-User-DriveMaps (marker) + GPO-Drive-<Dept> links'
$g = Ensure-GPO 'GPO-User-DriveMaps' $t
# NOTE: the old HKCU\Network 'S' registry hack was removed - it does not
# create a real mapped drive. Real maps are GPP Drive Maps with ILT,
# applied manually per docs/GPO_DriveMaps.md.
foreach ($d in @('IT','CallCenter','Finance','NetworkOps')) {
    $gname = "GPO-Drive-$d"
    $ou = "OU=$d,OU=Users,$t"
    Ensure-GPO $gname $ou | Out-Null
    Write-Host "  $gname linked to $ou - configure drive map GPP per docs/GPO_DriveMaps.md"
}

# ==========================================================================
Write-Step 'GPO-Audit-Baseline (domain root)'
$g = Ensure-GPO 'GPO-Audit-Baseline' $domainDN
Set-GPRegistryValue -Name $g.DisplayName -Key 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit' `
    -ValueName 'ProcessCreationIncludeCmdLine_Enabled' -Type DWord -Value 1 | Out-Null
# The registry value above makes event 4688 include the command line.
# Full advanced-audit categories are set per-machine with auditpol - apply
# on DCs here and on WIN-CL01 at join time (documented in DR_Runbook).
auditpol /set /subcategory:"Process Creation" /success:enable /failure:disable 2>$null | Out-Null
auditpol /set /subcategory:"Logon" /success:enable /failure:enable 2>$null | Out-Null

# NOTE: no GPO-Time-Sync. DC01 syncs from EDGE01 (10.10.10.1) via the w32tm
# config set by 01_dc01_bootstrap.ps1; the WMI-filter approach was dropped
# (Get-GPWmiFilter does not exist on this module set).

Write-Step 'Done'
Get-GPO -All | Where-Object DisplayName -like 'GPO-*' | Format-Table DisplayName,Id -Auto
Write-Host 'Real GPO count above includes GPO-Drive-* entries (drive maps are GPP, see docs/GPO_DriveMaps.md).'
