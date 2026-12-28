# TelcoLab Firewall Matrix — EDGE01 (nftables)

Zones map 1:1 to interfaces. `intnet` = isolated L2 per subnet.
Source of truth: `scripts/linux/01b_edge01_nm.sh` section 4.

| Logical zone | intnet | Subnet | EDGE01 IP | DHCP |
|---|---|---|---|---|
| WAN | NAT | 10.0.2.0/24 | 10.0.2.15 (DHCP) | VirtualBox NAT |
| SRV | intnet-lab-srv | 10.10.10.0/24 | 10.10.10.1 | DC01/DC02 scopes |
| IT | intnet-lab-it | 10.10.20.0/24 | 10.10.20.1 | relay → DCs (.100–.150) |
| OPS | intnet-lab-ops | 10.10.30.0/24 | 10.10.30.1 | relay → DCs (.100–.180) |

Default policy: **drop** on input (non-established) and forward. Everything
interesting is logged with `fw-*` prefixes (`nft list ruleset`, `dmesg`, or
`journalctl -k | grep fw-`).

## INPUT chain (traffic destined to EDGE01 itself)

| # | In-iface | Source | Proto/Port | Action | Log |
|---|----------|--------|-----------|--------|-----|
| 1 | lo | any | any | accept | — |
| 2 | established/related | any | any | accept | — |
| 3 | WAN | any | TCP 22 | accept | — (only reachable via NAT pf) |
| 4 | IT + OPS | any (incl. 0.0.0.0) | UDP 67 | accept | — DHCPDISCOVER has no saddr |
| 5 | SRV | 10.10.10.11/.12 | UDP 67 | accept | — relay replies from DCs |
| 6 | SRV | 10.10.10.0/24 | UDP 53,123 + TCP 53 | accept | — DNS/NTP to router |
| 7 | IT | 10.10.20.0/24 | UDP 53,123 + TCP 53,80 | accept | — DNS/NTP/HTTP |
| 8 | OPS | 10.10.30.0/24 | UDP 53,123 + TCP 53 | accept | — DNS/NTP only (no HTTP) |
| 9 | SRV | 10.10.10.0/24 | TCP 10051 | accept | — Zabbix server (active agents) |
| 10 | IT | 10.10.20.0/24 | TCP 10051 | accept | — Zabbix server |
| 11 | IT | 10.10.20.0/24 | TCP 22 | accept | `fw-it-ssh` |
| 12 | SRV/IT/OPS | zone /24 | ICMP echo-request | accept | `fw-ops-ping` on OPS |
| 13 | any | any | any | **drop** | `fw-input-drop` |

OPS is **blocked** to TCP 10051 (and everything except DNS/NTP/ping). Zabbix
agents are active-only, so no inbound 10050 is needed anywhere.

## FORWARD chain (routed traffic)

| # | From → To | Proto/Ports | Action | Log | Purpose |
|---|-----------|------------|--------|-----|---------|
| 1 | IT → SRV 10.10.10.0/24 | any | accept | — | full AD/admin path |
| 2 | OPS → SRV | UDP 53,67,123,88,464 + TCP 53,88,135,389,445,636,3268,3269 + UDP 389 + TCP+UDP RPC | accept | — | domain join/auth/GPO only |
| 3 | IT/OPS → SRV .11/.12 | UDP 67 | accept | — | unicast DHCP lease renewals |
| 4 | OPS → SRV | TCP 22,80,443,3389,5985,5986,10050,10051 | **deny** | `fw-ops-srv-mgmt` | call-center can't RDP/SSH/WinRM/Zabbix DCs (WMI/RPC allowed per row 2) |
| 5 | OPS → WAN | any | **deny** | `fw-ops-wan` | locked-down segment, no internet |
| 6 | OPS → IT | any | **deny** | `fw-ops-it` | lateral isolation |
| 7 | SRV → WAN | TCP 80,443; UDP 53,123; to 1.1.1.1/8.8.8.8 | accept | — | updates/repos/NTP |
| 8 | IT → WAN | TCP 80,443; UDP 53,123 | accept | — | admin web access |
| 9 | any → any | any | **deny** | `fw-forward-drop` | catch-all |

Note: Zabbix server traffic (agents → 10.10.10.1:10051) is **INPUT**, not
forward — it terminates on EDGE01 itself, which is why the forward chain has
no 10051 rules.

## NAT (postrouting)

`oif WAN ip saddr 10.10.0.0/16 masquerade` — covers SRV+IT+OPS. OPS traffic
never reaches postrouting because forward chain drops it first.

## DHCP Relay path

```
WIN-CL01 (OPS) --DHCPDISCOVER broadcast (saddr 0.0.0.0)--> intnet-ops
EDGE01 isc-dhcp-relay (OPTIONS="-4", INTERFACES=SRV+IT+OPS)
   --> unicast to 10.10.10.11 + 10.10.10.12 (Windows DHCP, Hot Standby)
   <-- DHCPOFFER --> relay --> broadcast back to client
```

Requires `INTERFACES` to include the server-facing iface (replies are dropped
otherwise) and the INPUT rules above: UDP 67 with **no** saddr filter on
IT/OPS (discover is 0.0.0.0), UDP 67 from .11/.12 on SRV.

## Windows Firewall additions (on DCs, via 01/02/04 scripts)

- `TelcoLab-ICMP-Echo`: ICMPv4 echo from 10.10.0.0/16 (Server Core blocks ping by default)
- `GPO-Sec-Firewall-DC`: ICMPv4 echo from 10.10.0.0/16 via GPO (domain-managed)
- Zabbix agent2 on DCs runs **active checks only** (`ServerActive=10.10.10.1`,
  no `Server=` line, no `StartAgents`) → no inbound 10050 needed.

## Proposed DC host firewall rules (OPS WMI/RPC restriction)

The forward chain allows OPS → SRV TCP 135, 445, 49152-65535 (RPC) for domain
join and GPO processing. To restrict WMI specifically while preserving AD
functionality, add these Windows Firewall rules on DC01/DC02:

```powershell
# Block WMI (TCP 135) from OPS subnet, allow from IT and SRV
New-NetFirewallRule -DisplayName 'TelcoLab-Block-WMI-OPS' `
    -Direction Inbound -Action Block -Protocol TCP -LocalPort 135 `
    -RemoteAddress 10.10.30.0/24 `
    -Profile Domain

# Allow WMI from IT subnet (admin access)
New-NetFirewallRule -DisplayName 'TelcoLab-Allow-WMI-IT' `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 135 `
    -RemoteAddress 10.10.20.0/24 `
    -Profile Domain

# Block RPC dynamic ports from OPS (49152-65535), allow AD-required RPC
New-NetFirewallRule -DisplayName 'TelcoLab-Block-RPC-OPS' `
    -Direction Inbound -Action Block -Protocol TCP -LocalPort 49152-65535 `
    -RemoteAddress 10.10.30.0/24 `
    -Profile Domain

# Allow RPC from IT subnet
New-NetFirewallRule -DisplayName 'TelcoLab-Allow-RPC-IT' `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 49152-65535 `
    -RemoteAddress 10.10.20.0/24 `
    -Profile Domain
```

These rules preserve domain join, GPO processing, and DNS/DHCP while
preventing OPS clients from using WMI/RPC for lateral movement. Deploy via
GPO or the DC bootstrap scripts.
