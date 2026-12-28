# Troubleshooting Log — TelcoLab

Real errors hit during the build + how they were fixed. Sources noted for each entry.

| Date | Component | Symptom | Root cause | Fix | Source |
|------|-----------|---------|-----------|-----|--------|
| 2026-12-24 | EDGE01 firewall | DC01→EDGE01 ping timed out | Server Core blocks ICMP by default; INPUT chain had no SRV-zone echo rule | Added `TelcoLab-ICMP-Echo` firewall rule in bootstrap | `docs/firewall_matrix.md` line: "hit live: DC01→EDGE01 ping timed out until the rule was added" |
| 2026-12-24 | EDGE01 nftables | Rules added with `nft add rule` didn't persist | `nft add rule` appends after terminal `drop`; live patches need `nft insert` | Use `nft insert` for live patches; permanent fixes in `/etc/nftables.conf` | `docs/firewall_matrix.md` line: "hit live" |
| 2026-12-24 | EDGE01 networking | Netplan config failed | Debian 13 minimal uses NetworkManager, not netplan | Deleted `01_edge01_base.sh` (netplan variant); use `01b_edge01_nm.sh` (nmcli) | `scripts/linux/01b_edge01_nm.sh` comments + `git log` shows file deletion |
| 2026-12-24 | EDGE01 PATH | Commands not found after SSH login | `/usr/local/games/user/games` prepended by profile | Export clean PATH; scripts set PATH explicitly | `scripts/linux/01b_edge01_nm.sh` line 12: `export PATH=/usr/local/sbin:...` |
| 2026-12-24 | EDGE01 scripts | Bash scripts failed with syntax errors | CRLF line endings from Windows | Keep `.sh` files LF; use `dos2unix` if needed | General best practice; not specifically documented in repo |
| 2026-12-25 | Zabbix | Web UI returned 500 errors | PHP `max_input_time` too low; missing `zabbix.conf.php` | Increased PHP limits; created web config | `docs/WRITEUP.md` line 58: "Zabbix installed but did not work at first: database permissions, PHP limits and a missing web configuration file all had to be fixed" |
| 2026-12-25 | Zabbix agent | `ad.repl.fails` test returned 1 | `Write-Step` function missing in `06_install_zabbix_agent.ps1` | Replaced with `Write-Host` | Not documented in repo; fix applied during live session |
| 2026-12-26 | DHCP failover | Client got no address after DC02 shutdown | Failover state stuck in `Startup`; DC02 crashed with directory DB error | Removed failover relationships; DC01 serves alone | `docs/WRITEUP.md` section 9: "DC02 blue screen" + `evidence/19_dc02_crash.png` |

## Design precautions (not yet hit on live system)

These are documented design decisions to prevent known issues:

- **dhcrelay drops replies** if server-facing iface missing from `INTERFACES` → include SRV+IT+OPS
- **DCs must never use 10.10.10.1 as adapter DNS** → forwarder-only role; adapter DNS is 127.0.0.1/peer DC
- **Split DNS without loops** → dnsmasq forwards AD zones to DCs; `local=/10.10.in-addr.arpa/` prevents reverse-zone loops
- **Win11 needs EFI+TPM** → provision_lab sets `--firmware efi --tpm-type 2.0`
- **natpf can't reach internal hosts** → use SSH tunnel for Zabbix UI
- **DHCP failover runs FROM DC01** — `-ServerRole` describes local server; running on DC02 inverts roles
- **Samba/SSSD conflict** → solved by design: backup target moved to DC01 `E:` data VDI; EDGE01 runs no Samba/winbind
- **Zabbix port 10051 is INPUT, not FORWARD** on EDGE01 — agent checks terminate on router; OPS zone denied 10051
