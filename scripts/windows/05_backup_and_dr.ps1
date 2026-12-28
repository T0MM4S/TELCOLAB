<#
.SYNOPSIS
  05_backup_and_dr.ps1 - wbadmin backup to the E: data disk + DR drill helpers.

.DESCRIPTION
  Run ON DC01 elevated. Backup target is the local E: volume (30 GB data VDI,
  prepared by 01_dc01_bootstrap.ps1 -PostPromote). No UNC/Samba dependency.

  DR-1 Recycle Bin restore is -DrillRecycleBin: it creates a scoped test OU,
  deletes it, then restores it via the AD Recycle Bin.
#>
[CmdletBinding()]
param(
    [string]$BackupTarget = 'E:',
    [string]$DomainName   = 'ad.telcolab.internal',
    [switch]$DrillRecycleBin,
    [string]$DeletedOUName = 'DRDrill-Test'
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

function Write-Step($m){ Write-Host "`n=== $m ===" -ForegroundColor Cyan }

# ==========================================================================
if ($DrillRecycleBin) {
# ==========================================================================
    Write-Step 'DR-1: AD Recycle Bin restore drill (scoped test OU)'
    $domainDN = (Get-ADDomain).DistinguishedName
    $t = "OU=TelcoLab,$domainDN"
    $testOU = "OU=$DeletedOUName,$t"

    # 1. Create a scoped test OU + child user (idempotent)
    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$testOU'" -ErrorAction SilentlyContinue)) {
        New-ADOrganizationalUnit -Name $DeletedOUName -Path $t -ProtectedFromAccidentalDeletion:$false | Out-Null
    }
    $testUser = "drill.user"
    if (-not (Get-ADUser -Filter "SamAccountName -eq '$testUser'" -ErrorAction SilentlyContinue)) {
        $sec = ConvertTo-SecureString ('Drill!' + [Guid]::NewGuid().ToString('N').Substring(0,8)) -AsPlainText -Force
        New-ADUser -Name 'DR Drill User' -SamAccountName $testUser -UserPrincipalName "$testUser@$DomainName" `
            -AccountPassword $sec -Enabled $true -Path $testOU -PassThru | Out-Null
    }

    # 2. Clear protection, then delete the test OU (simulates the accident)
    Set-ADOrganizationalUnit -Identity $testOU -ProtectedFromAccidentalDeletion $false
    Remove-ADOrganizationalUnit -Identity $testOU -Recursive -Confirm:$false
    Write-Host "Deleted $testOU (with child user) - now restoring via Recycle Bin"

    # 3. Query deleted objects matching ONLY this test OU
    $deleted = Get-ADObject -IncludeDeletedObjects -Filter * -Properties LastKnownParent `
        -SearchBase (Get-ADDomain).DeletedObjectsContainer -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LastKnownParent -like "*OU=$DeletedOUName*" -or
            $_.Name -like "$DeletedOUName*"
        } | Sort-Object { $_.LastKnownParent.Length }
    if (-not $deleted) { Write-Host 'No deleted objects found - is the Recycle Bin enabled?'; return }
    Write-Host "Found $($deleted.Count) deleted object(s)."

    # 4. Restore parents first (shortest LastKnownParent = closest to root),
    #    then RE-QUERY and restore the children.
    $ouObjects = $deleted | Where-Object { $_.ObjectClass -contains 'organizationalUnit' }
    foreach ($obj in $ouObjects) {
        try {
            Restore-ADObject -Identity $obj.ObjectGUID -Confirm:$false -ErrorAction Stop
            Write-Host "  restored OU: $($obj.Name)"
        } catch { Write-Warning "  restore failed for $($obj.Name): $($_.Exception.Message)" }
    }
    # Re-query: children may only become restorable after parents return
    $deleted2 = Get-ADObject -IncludeDeletedObjects -Filter * -Properties LastKnownParent `
        -SearchBase (Get-ADDomain).DeletedObjectsContainer -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LastKnownParent -like "*OU=$DeletedOUName*" -or
            $_.Name -like "$DeletedOUName*"
        }
    foreach ($obj in $deleted2) {
        try {
            Restore-ADObject -Identity $obj.ObjectGUID -Confirm:$false -ErrorAction Stop
            Write-Host "  restored: $($obj.Name)"
        } catch { Write-Warning "  restore failed for $($obj.Name): $($_.Exception.Message)" }
    }

    # 5. Verify
    $check = Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$testOU'" -ErrorAction SilentlyContinue
    $user  = Get-ADUser -Filter "SamAccountName -eq '$testUser'" -SearchBase $testOU -ErrorAction SilentlyContinue
    if ($check -and $user) { Write-Host "DRILL PASS: $testOU + $testUser restored." }
    else { Write-Warning 'DRILL INCOMPLETE - inspect deleted objects container.' }
    return
}

# ==========================================================================
Write-Step 'Backup target check'
$vol = Get-Volume -DriveLetter ($BackupTarget.TrimEnd(':','\')) -ErrorAction SilentlyContinue
if (-not $vol) { throw "Backup target $BackupTarget not found - is the E: VDI attached?" }
if ($vol.FileSystem -ne 'NTFS') { throw "Backup target $BackupTarget is $($vol.FileSystem), expected NTFS" }
$freeGB = [math]::Round($vol.SizeRemaining/1GB,1)
Write-Host "Target: $BackupTarget ($($vol.FileSystemLabel)) - $freeGB GB free"
if ($freeGB -lt 5) { throw "Only $freeGB GB free on $BackupTarget - need headroom for system state" }

# wbadmin needs Windows Server Backup feature
if (-not (Get-WindowsFeature -Name Windows-Server-Backup).Installed) {
    Write-Step 'Installing Windows-Server-Backup feature'
    Install-WindowsFeature -Name Windows-Server-Backup | Out-Null
}

Write-Step 'wbadmin system state backup'
& wbadmin start systemstatebackup -backupTarget:$BackupTarget -quiet
$backupExit = $LASTEXITCODE
Write-Host "wbadmin exit: $backupExit"
if ($backupExit -ne 0) { throw "wbadmin systemstatebackup failed with exit code $backupExit" }
Write-Step 'Verify catalog'
& wbadmin get versions -backupTarget:$BackupTarget | Select-Object -Last 10

Write-Step 'DR drill notes (manual steps - see docs/DR_Runbook.md)'
Write-Host @"
DR-1 OU deletion ....... .\05_backup_and_dr.ps1 -DrillRecycleBin
DR-2 DC01 outage ....... .\scripts\vbox\lab_control.ps1 -Action Stop -VMs DC01 -HardPowerOff (from host)
DR-3 backup verify ..... done above
DR-4 GPO break-fix ...... gpresult /r ; gpupdate /force
"@
