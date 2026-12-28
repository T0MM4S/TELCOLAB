# Troubleshooting Log — TelcoLab

Real errors hit during the build + how they were fixed. Fill in as we go —
this file is interview evidence ("here's a problem I actually solved").

| Date | Component | Symptom | Root cause | Fix |
|------|-----------|---------|-----------|-----|
| | | | | |

## Known traps (pre-loaded from design review — items not yet hit on the live
system are *design precautions*, not solved incidents)

- **dhcrelay drops replies** if the server-facing iface is missing from
  `INTERFACES` → include SRV+IT+OPS (design precaution).
- **Server Core blocks ICMP** → `TelcoLab-ICMP-Echo` firewall rule in bootstrap
  (hit live: DC01→EDGE01 ping timed out until the rule was added — the INPUT
  chain had no SRV-zone echo rule).
- **`nft add rule` appends after the terminal `drop`** → use `nft insert` for
  live patches; permanent fixes belong in `/etc/nftables.conf` (hit live).
- **DCs must never use 10.10.10.1 as adapter DNS** → forwarder-only role;
  adapter DNS is 127.0.0.1/peer DC (design precaution).
- **Split DNS without loops** → dnsmasq forwards `ad.telcolab.internal` and
  the three `x.10.10.in-addr.arpa` zones to the DCs; everything else to
  1.1.1.1/8.8.8.8; `local=/10.10.in-addr.arpa/` prevents reverse-zone loops
  for zones the DCs don't hold (design precaution).
- **Win11 needs EFI+TPM** → provision_lab sets `--firmware efi --tpm-type 2.0`;
  `VBoxManage modifynvram` Secure Boot enrolment may be needed if setup
  rejects the VM (design precaution).
- **natpf can't reach internal hosts** → use `ssh -L 8080:127.0.0.1:80` tunnel
  for the Zabbix UI (design precaution).
- **DHCP failover runs FROM DC01** — `-ServerRole`/`ServerMode` describes the
  LOCAL server (`-ComputerName` target), so DC01 gets `Active`; running it on
  DC02 with `Standby` would invert the roles (design precaution).
- **No netplan on Debian 13 minimal** → NetworkManager (`nmcli`) everywhere;
  `01_edge01_base.sh` (netplan variant) deleted (hit live).
- **Samba/SSSD conflict** → solved by design change: backup target moved to
  the DC01 `E:` data VDI; EDGE01 runs no Samba/winbind (design decision).
- **Zabbix port 10051 is INPUT, not FORWARD** on EDGE01 — agent checks
  terminate on the router itself; OPS zone is denied 10051 entirely
  (design precaution).
- **`PATH` breaks on EDGE01** (`/usr/local/games/user/games` prepended by
  profile) → scripts export a clean PATH; interactive shells need
  `export PATH=/usr/local/sbin:...` after login (hit live, recurring).
- **CRLF line endings break bash scripts** → keep `.sh` files LF (hit live).
