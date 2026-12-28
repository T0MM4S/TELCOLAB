# DR Runbook — TelcoLab

Four drills covering backup/recovery and disaster recovery.
Run each, capture output + timestamps into `evidence/`.

---

## DR-1: Accidental OU Deletion (AD Recycle Bin)

**Simulate + recover in one shot** (scoped test OU, self-cleaning):

```powershell
# On DC01:
.\05_backup_and_dr.ps1 -DrillRecycleBin
# creates OU=DRDrill-Test + a child user, deletes it, restores via Recycle Bin
```

Manual variant for a real OU (e.g. `OU=CallCenter` with 25 users):

```powershell
Enable-ADOptionalFeature 'Recycle Bin Feature' -Scope ForestOrConfigurationSet `
  -Target (Get-ADForest).Name -Confirm:$false
Set-ADOrganizationalUnit -Identity 'OU=CallCenter,OU=Users,OU=TelcoLab,DC=ad,DC=telcolab,DC=internal' -ProtectedFromAccidentalDeletion $false

Remove-ADOrganizationalUnit -Identity 'OU=CallCenter,OU=Users,OU=TelcoLab,DC=ad,DC=telcolab,DC=internal' -Recursive

Get-ADObject -IncludeDeletedObjects -Filter * -Properties LastKnownParent `
  -SearchBase (Get-ADDomain).DeletedObjectsContainer |
  Where-Object {$_.LastKnownParent -like '*OU=CallCenter*' -or $_.Name -like 'CallCenter*'} |
  Sort-Object { $_.LastKnownParent.Length } | Format-List Name,LastKnownParent

# Restore parents (OUs) first, then re-query and restore children:
Restore-ADObject -Identity <deleted-OU-GUID> -Confirm:$false
```

**Verify:** users + `GG_CallCenter` memberships intact.
**Target RTO:** < 5 min (recycle bin = minutes, not backups).

---

## DR-2: Primary DC Outage (DC01 down)

```powershell
# From host:
.\scripts\vbox\lab_control.ps1 -Action Start -Profile FailoverTest
# ... let the lab settle, record healthy state (lease + DNS + auth) ...
.\scripts\vbox\lab_control.ps1 -Action Stop -VMs DC01 -HardPowerOff
```

**Expected seamless failover:**
- DHCP: DC02 Hot Standby takes over all three scopes
- DNS: clients' secondary DNS (10.10.10.12) answers
- Auth: DC02 issues tickets

```powershell
# On WIN-CL01:
ipconfig /renew
nltest /dsgetdc:ad.telcolab.internal

# On DC02:
Get-DhcpServerv4ScopeStatistics
Get-DhcpServerv4Failover | Format-Table Name,State,PartnerServer
repadmin /replsummary   # shows DC01 unreachable - expected

# On EDGE01 (proves Linux side still healthy):
dig +short ad.telcolab.internal @10.10.10.12
sssctl domain-status ad.telcolab.internal
id adm_arber
```

**Verify:** client gets a lease from `.12`, `nltest` returns DC02.
**Target RTO:** DHCP/DNS/auth failover is near-instant with hot standby. The default 5% reserve limits how many new clients the standby can serve before full takeover; it does not delay renewals or change takeover speed. For larger standby capacity, increase the reserve percentage or configure load balancing. FSMO roles stay
offline with DC01 — seizure is a documented manual procedure, not exercised
in the drill. **Snapshots:** roll DC01 and DC02 back together, never one alone.

---

## DR-3: System State Backup & Verify

```powershell
# On DC01 - backup to the local E: data disk (30 GB VDI):
.\scripts\windows\05_backup_and_dr.ps1
# or manually:
wbadmin start systemstatebackup -backupTarget:E: -quiet
wbadmin get versions -backupTarget:E:
```

**Verify:** catalog lists a clean backup (exit 0); `Get-Volume E` shows the
`Backup` NTFS volume filling up.
**Restore path (documented, not executed):** boot DC01 into Directory
Services Restore Mode → `wbadmin start systemstaterecovery`.

Evidence: `netdom query fsmo` output + `wbadmin get versions` output.

---

## DR-4: GPO Break-Fix

**Simulate:** break drive mapping or block DNS in a GPO/firewall rule.

```powershell
# Diagnose:
gpresult /r
gpresult /h C:\gpo-report.html
Get-WinEvent -LogName 'Microsoft-Windows-GroupPolicy/Operational' -MaxEvents 20
# Fix + force:
gpupdate /force
```

**Verify:** `gpresult /r` shows the corrected GPO applied; drive map returns.
Document root cause + fix in `docs/Troubleshooting_Log.md`.
