# telcolab — VirtualBox Systems Administration Lab

A fully scripted, single-folder, zero-host-footprint Active Directory + Linux
hybrid lab for practising enterprise systems administration: domain services,
Group Policy, LAPS, DHCP failover, network segmentation, monitoring and DR.
Everything runs inside Oracle VirtualBox on a constrained host: three isolated
`intnet` networks, one NAT uplink, dynamic disks, snapshot gates, one-command
teardown. All users and data are fictitious.

**Main write-up:** [`docs/WRITEUP.md`](docs/WRITEUP.md) — how the lab was
planned, built, tested and what broke along the way.

## Topology

```mermaid
graph TD
    Internet((Internet / Host LAN))
    subgraph Host["Host PC — VirtualBox 7.1 (no host NIC changes)"]
        subgraph EDGE["EDGE01 — Debian 13 · 2 vCPU · 2 GB"]
            FW["nftables firewall + ACL matrix"]
            RELAY["isc-dhcp-relay"]
            DNSF["dnsmasq split-horizon DNS"]
            NTP["chrony NTP server"]
            ZBX["Zabbix server + frontend (nginx/php-fpm)"]
            ADL["SSSD/realmd AD member"]
        end
        subgraph SRVZ["intnet-lab-srv · 10.10.10.0/24 (VLAN 10 doc)"]
            DC01["DC01 — Win Server 2025 Core<br/>AD DS · DNS · DHCP · FSMO · E: backup VDI"]
            DC02["DC02 — Win Server 2025 Core<br/>Replica DC · DNS · DHCP failover"]
        end
        subgraph ITZ["intnet-lab-it · 10.10.20.0/24 (VLAN 20 doc)"]
            CLI1["WIN-CL01 (IT mode)"]
        end
        subgraph OPSZ["intnet-lab-ops · 10.10.30.0/24 (VLAN 30 doc)"]
            CLI2["WIN-CL01 (OPS mode)"]
        end
    end
    Internet -->|"NAT 10.0.2.0/24<br/>pf: 127.0.0.1:2222→22"| EDGE
    EDGE -->|"10.10.10.1"| SRVZ
    EDGE -->|"10.10.20.1 + DHCP relay"| ITZ
    EDGE -->|"10.10.30.1 + DHCP relay"| OPSZ
    DC01 <-.->|"AD replication · DNS · DHCP failover"| DC02
```

### Why 3 intnets instead of VLAN trunking
VirtualBox's internal switch doesn't reliably pass 802.1Q tags through Windows/
FreeBSD virtual NICs. Mapping logical VLANs 10/20/30 to three dedicated
`intnet` networks guarantees zero silent packet loss **and** gives real L3
segmentation, DHCP relay, and ACL enforcement. `intnet` has no built-in DHCP —
no rogue DHCP is possible.

## VMs

| VM | OS | vCPU | RAM | Disk (cap) | NICs |
|----|----|------|-----|-----------|------|
| EDGE01 | Debian 13 netinst | 2 | 2048 MB | 30 GB | NAT + intnet-lab-srv + intnet-lab-it + intnet-lab-ops |
| DC01 | Win Server 2025 Eval (Core) | 2 | 2048 MB | 40 GB + 30 GB backup VDI (E:) | intnet-lab-srv |
| DC02 | Win Server 2025 Eval (Core) | 1 | 2048 MB | 25 GB | intnet-lab-srv |
| WIN-CL01 | Win11 Enterprise LTSC 2024 Eval | 2 | 4096 MB (install; 2560–3072 after) | 64 GB | intnet-lab-it (toggle to intnet-lab-ops) |

> **RAM note:** host has 16 GB. Use `lab_control.ps1` profiles
> (`DCsOnly`, `ClientTest`, `FailoverTest`) to stay under budget.

## Quick start

```powershell
# 1. Provision VM shells (idempotent — safe to re-run)
.\scripts\vbox\provision_lab.ps1

# 2. Install OSes manually (attach ISO -> install -> detach)
#    Order: EDGE01 -> DC01 -> DC02 -> WIN-CL01

# 3. Boot infra
.\scripts\vbox\lab_control.ps1 -Action Start -Profile DCsOnly

# 4. EDGE01 stage 1 (firewall, NM addressing, dnsmasq, chrony, relay):
#    ssh -p 2222 labadmin@127.0.0.1   then:  bash 01b_edge01_nm.sh

# 5. DC01 bootstrap - one phase at a time (elevated PowerShell on DC01):
.\01_dc01_bootstrap.ps1 -Phase PrePromote
.\01_dc01_bootstrap.ps1 -Phase Promote      # reboots
.\01_dc01_bootstrap.ps1 -Phase PostPromote

# 6. DC02 replica (on DC02):
.\02_dc02_replica.ps1 -Phase PreJoin
.\02_dc02_replica.ps1 -Phase Promote        # reboots
.\02_dc02_replica.ps1 -Phase Post
#    then DHCP failover (run ON DC01):
.\02_dc02_replica.ps1 -Phase Failover

# 7. AD content + GPO/LAPS on DC01:
.\03_bulk_onboarding.ps1
.\04_gpo_and_laps.ps1

# 8. EDGE01 stage 2 (AD join via SSSD + Zabbix) - needs domain + groups first:
#    ssh -p 2222 labadmin@127.0.0.1   then:  bash 02_edge01_ad_zabbix.sh

# 9. Zabbix agents on DC01/DC02 (MSI must be present, no downloads):
.\06_install_zabbix_agent.ps1 -MsiPath C:\path\zabbix_agent2-7.0.x-x64.msi

# 10. Client test profile (WIN-CL01 on intnet-lab-it):
.\scripts\vbox\lab_control.ps1 -Action Start -Profile ClientTest
#     On WIN-CL01: create local admin 'lapsadmin', then:
#     Add-Computer -DomainName ad.telcolab.internal `
#       -OUPath "OU=Workstations,OU=TelcoLab,DC=ad,DC=telcolab,DC=internal" -Restart
#     gpupdate /force

# 11. Backup + DR drills on DC01:
.\05_backup_and_dr.ps1
.\05_backup_and_dr.ps1 -DrillRecycleBin
```

## Access cheat sheet

| From host | Command |
|---|---|
| EDGE01 SSH | `ssh -p 2222 labadmin@127.0.0.1` |
| Zabbix UI | `ssh -L 8080:127.0.0.1:80 labadmin@127.0.0.1 -p 2222` then `http://localhost:8080` (Admin/zabbix — change it) |
| DC01 console | VirtualBox window or `VBoxManage startvm DC01 --type gui` |

## What the lab covers

| Area | Script / component | Evidence |
|---|---|---|
| AD DS forest + 2-DC replication, FSMO | `01_dc01_bootstrap.ps1`, `02_dc02_replica.ps1` | `netdom query fsmo`, `repadmin /replsummary` |
| GPO baseline + Windows LAPS | `04_gpo_and_laps.ps1` | `Get-GPO -All`, `gpresult /r` |
| DNS (AD-integrated, forwarders, split-horizon) | `01b_edge01_nm.sh` dnsmasq + DC DNS | `dig` outputs, `Get-DnsServerZone` |
| DHCP scopes + Hot Standby failover + relay | DC scripts + `isc-dhcp-relay` on EDGE01 | `Get-DhcpServerv4Failover`, lease logs |
| Virtualization (VirtualBox topology) | `provision_lab.ps1`, `lab_control.ps1` | `VBoxManage list vms` |
| Network segmentation / firewall | `01b_edge01_nm.sh` nftables ACL matrix | `nft list ruleset`, `docs/firewall_matrix.md` |
| Monitoring (Zabbix server + agents) | `02_edge01_ad_zabbix.sh`, `06_install_zabbix_agent.ps1` | Zabbix UI screenshots, `zabbix_agent2 -t` |
| Linux/AD integration (SSSD/realmd) | `02_edge01_ad_zabbix.sh` | `id adm_arber`, `realm list` |
| Backup + DR (wbadmin, Recycle Bin, failover drills) | `05_backup_and_dr.ps1`, `docs/DR_Runbook.md` | `wbadmin get versions`, drill logs |
| Bulk user provisioning (80+ users, AGDLP) | `03_bulk_onboarding.ps1`, `03b_offboard_user.ps1` | `user_onboarding_log.csv`, `Get-ADUser` counts |

## Current state — pending work

Verified during the build: DC01 forest, DC02 promotion and replication,
DHCP failover (later removed), 82 users + `adm_arber`, AGDLP shares, GPOs,
Windows LAPS, EDGE01 domain join, Zabbix alerting, and WIN-CL01 join with
client-side GPO/LAPS checks. See `docs/WRITEUP.md` and `evidence/` for details.

Still open:

- **DC02 is offline** (blue screen on boot, `0xc00002e2`-class directory
  database error; root cause not established). Not rebuilt. DC01 is the only
  working DC; DC02's stale records remain in AD.
- **DHCP failover not currently configured** — relationships were removed on
  DC01 so it can serve scopes alone while DC02 is down.
- **DR drills not done:** AD Recycle Bin restore, DC01 failover, `wbadmin`
  backup (backup disk attachment unconfirmed).
- **Drive maps not configured** (GPP steps in `docs/GPO_DriveMaps.md`).
- **Not tested:** screen-lock policy, IT/OPS firewall block tests.
- **PowerShell is not restricted** for locked-down users (AppLocker would be
  the next step).
- **Zabbix `ad.repl.fails` item/trigger not created**; Zabbix shows DC02 as
  unavailable while it is down.
- **Not confirmed:** `sudo` with `adm_arber`, DHCP security groups after the
  Post-phase fix.
- **Clock accuracy:** some Zabbix events showed negative durations; EDGE01's
  displayed time differed. Verify time zones and sync on all VMs.

## Repo layout

```
telcolab/
├── isos/                     # install media (gitignored; delete after install)
├── vms/                      # VirtualBox machine folder (gitignored)
├── scripts/
│   ├── vbox/                 # provision_lab / lab_control / teardown
│   ├── windows/              # DC bootstrap, replica, onboarding, offboard,
│   │                         # GPO/LAPS, backup/DR, zabbix agent
│   ├── linux/                # EDGE01 stage 1 (NM) + stage 2 (AD/Zabbix)
│   ├── data/users_seed.csv   # 82 mock employees
│   └── debian.sources        # trixie apt sources (deb822) — under linux/
├── docs/                     # WRITEUP, firewall matrix, DR runbook, GPO notes,
│                             # troubleshooting log
├── artifacts/                # exported reports/logs (gitignored)
└── evidence/                 # screenshots + sanitized command output
```

## Teardown (one command)

```powershell
.\scripts\vbox\teardown_lab.ps1            # removes only the 4 lab VMs
.\scripts\vbox\teardown_lab.ps1 -DeleteFolder   # nuclear option (requires folder named telcolab)
```

Other VMs on this host are never touched — the scripts operate on an explicit
allowlist of VM names.

## Docs

- `docs/WRITEUP.md` — **main write-up**: build narrative, what broke, what was learned
- `docs/firewall_matrix.md` — full port-by-port ACL documentation
- `docs/DR_Runbook.md` — DR drills with RTO targets
- `docs/GPO_DriveMaps.md` — GPP drive-map steps (GUI-only item)
- `docs/Troubleshooting_Log.md` — real errors hit + fixes
- `docs/DC02_Recovery.md` — procedure for recovering a crashed domain controller
- `docs/Zabbix_Security.md` — Zabbix web UI password, TLS, and PSK configuration
- `evidence/` — screenshots backing the write-up
