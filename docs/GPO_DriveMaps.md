# Drive Map GPO — manual GPP steps

`04_gpo_and_laps.ps1` (correct filename — the old `04_gpo_and_labs.ps1` never
existed) links per-department GPOs (`GPO-Drive-IT`, `GPO-Drive-CallCenter`,
`GPO-Drive-Finance`, `GPO-Drive-NetworkOps`) plus a marker `GPO-User-DriveMaps`.
Item-Level Targeting drive maps are GUI-only, so the actual maps are applied
once in GPMC:

1. `gpmc.msc` → Forest → Domains → ad.telcolab.internal → TelcoLab → Users → <Dept>
2. Edit `GPO-Drive-<Dept>` → User Configuration → Preferences → Windows Settings → Drive Maps → New → Mapped Drive
   - Action: Update · Drive letter: dept letter (I/C/F/N) · Path: `\\DC01.ad.telcolab.internal\<Share>`
   - Reconnect: Yes · Label: dept name
3. Common tab → Item-level targeting → New → Security Group → `GG_<Dept>` (GG nested in DL per AGDLP)
4. `S:` → `\\DC01.ad.telcolab.internal\Public` for all TelcoLab users — apply
   the same GPP steps inside `GPO-User-DriveMaps` (linked at OU=TelcoLab),
   targeting `Authenticated Users` or the department `GG_*` groups.

> The script deliberately does **not** write `HKCU\Network` registry values —
> that key does not create a real mapped drive. GPP Drive Maps is the correct
> mechanism.

## Why the maps actually work (SMB + NTFS layers)

- **SMB share** (`New-SmbShare` in `03_bulk_onboarding.ps1`):
  `-FullAccess 'Domain Admins'`, `-ChangeAccess 'Authenticated Users'`,
  `-FolderEnumerationMode AccessBased` → users can connect and only *see*
  folders their tokens grant.
- **NTFS** (`icacls /inheritance:r`): `SYSTEM`, `Administrators`,
  `Domain Admins` Full; `DL_Share_<Dept>_RW` Modify (IT/Finance/NetworkOps),
  `DL_Share_CallCenter_RO` Read; `Authenticated Users` RX on `Public` only.
  No `Domain Users` grant on department folders.
- **AGDLP**: user → `GG_<Dept>` (global) → nested into `DL_Share_*` (domain
  local) → NTFS/SMB rights flow through the DL group.

## Real GPO count

After `04_gpo_and_laps.ps1` runs, `Get-GPO -All | ? DisplayName -like 'GPO-*'`
shows the true total — it includes the four `GPO-Drive-*` links plus:
`GPO-Sec-WindowsLAPS`, `GPO-Sec-WindowsLAPS-DCs`, `GPO-Sec-Firewall-DC`,
`GPO-Ops-Lockdown`, `GPO-User-DriveMaps`, `GPO-Audit-Baseline`,
`GPO-Time-Sync`. There is intentionally **no** `GPO-Sec-PasswordPolicy` —
password policy is the default domain policy + `FGPP-Admins` fine-grained
policy (documented in the script).
