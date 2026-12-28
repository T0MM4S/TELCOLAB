# DC02 Recovery Procedure

This procedure documents how to recover DC02 after a crash (e.g., blue screen
`0xc00002e2` with directory database failure). Do not execute automatically;
follow steps manually and verify each stage.
## Pre-requisites

- DC01 is operational and is the sole domain controller
- You have administrative access to DC01 and the VirtualBox host
- DHCP failover relationship with DC02 has been removed (see below)
- You have console access to DC02 (VirtualBox console or RDP if still reachable)

## Step 1: DC01 DNS and DHCP cleanup

On DC01, remove DC02's DNS records and DHCP failover configuration:

```powershell
# Remove DC02 DNS A record
Remove-DnsServerResourceRecord -ZoneName 'ad.telcolab.internal' `
    -Name 'DC02' -RRType A -Force -ErrorAction SilentlyContinue

# Remove DC02 SRV records (if any remain)
Get-DnsServerResourceRecord -ZoneName 'ad.telcolab.internal' -RRType SRV |
    Where-Object { $_.RecordData.DomainName -like '*DC02*' } |
    Remove-DnsServerResourceRecord -Force

# Fix DC01 adapter DNS (remove 10.10.10.12, use only 127.0.0.1)
$adapter = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notlike '*Virtual*' } | Select-Object -First 1
Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses ('127.0.0.1')

# Remove DHCP failover relationship (if still present)
Get-DhcpServerv4Failover -ErrorAction SilentlyContinue |
    Where-Object { $_.PartnerServer.IPAddress -eq '10.10.10.12' } |
    Remove-DhcpServerv4Failover -Force -ErrorAction SilentlyContinue
```

## Step 2: AD metadata cleanup (on DC01)

Remove DC02's stale AD objects using `ntdsutil`:

```cmd
ntdsutil
metadata cleanup
connections
connect to server DC01.ad.telcolab.internal
set dns to DC01.ad.telcolab.internal
quit
select operation target
list sites
select site 0
list domains in site
select domain 0
list servers in domain
select server <number>  # identify DC02 by name from the list
quit
remove selected server
quit
quit
```

Verify DC02 is gone:

```cmd
ntdsutil
metadata cleanup
connections
connect to server DC01.ad.telcolab.internal
set dns to DC01.ad.telcolab.internal
quit
select operation target
list sites
select site 0
list domains in site
select domain 0
list servers in domain
quit
quit
```

## Step 3: DHCP scope and relay cleanup

On DC01, ensure DHCP scopes no longer reference DC02:

```powershell
# Check failover relationships
Get-DhcpServerv4Failover

# If DC02 still appears, remove it
Get-DhcpServerv4Failover | Where-Object { $_.PartnerServer.IPAddress -eq '10.10.10.12' } |
    Remove-DhcpServerv4Failover -Force
```

## Step 4: EDGE01 dnsmasq and relay cleanup

On EDGE01, remove references to DC02 (10.10.10.12) in dnsmasq and DHCP relay:

```bash
# Check dnsmasq config for DC02 references
sudo grep -r "10.10.10.12" /etc/dnsmasq* /etc/NetworkManager/system-connections/ 2>/dev/null

# If found, edit and remove DC02 entries
sudo nano /etc/dnsmasq.d/telcolab.conf

# Check DHCP relay config
sudo cat /etc/default/isc-dhcp-relay
# If INTERFACES or SERVER_IPS includes 10.10.10.12, remove it
sudo nano /etc/default/isc-dhcp-relay

# Restart services
sudo systemctl restart dnsmasq
sudo systemctl restart isc-dhcp-relay
```

## Step 5: DC02 reinstallation (manual)

If DC02's NTDS is unrecoverable:

1. In VirtualBox, delete or reset DC02 VM to a clean Windows Server state
2. Reinstall Windows Server with the same hostname `DC02`
3. Join to domain `ad.telcolab.internal` using DC01 credentials
4. Run pre-join: `02_dc02_replica.ps1 -Phase PreJoin`
5. Promote to domain controller: `02_dc02_replica.ps1 -Phase Promote`
6. Run post-promotion steps: `02_dc02_replica.ps1 -Phase Post`
7. Re-establish DHCP failover if desired (optional for lab)
8. Update EDGE01 dnsmasq/relay configs to include DC02 again
9. Update DC01 DNS to re-add DC02 records (automatic after promotion)

## Step 6: Verification

After recovery, verify on DC01:

```powershell
# Check DCs
Get-ADDomainController -Filter * | Select-Object Name, IPv4Address, Site

# Check replication
repadmin /replsummary

# Check DNS
Resolve-DnsName DC02.ad.telcolab.internal

# Check DHCP failover (if re-enabled)
Get-DhcpServerv4Failover
```

On EDGE01:

```bash
# Test DNS resolution
nslookup DC02.ad.telcolab.internal 10.10.10.11

# Test DHCP relay (if re-enabled)
sudo systemctl status isc-dhcp-relay
```

## Notes

- The lab handoff indicates DC02 crashed with a directory database error
  (`0xc00002e2`-like) and was not rebuilt during initial documentation
- This procedure is documented for completeness but has not been executed
  in the current lab state
- If DC02 is permanently offline, update all documentation to reflect
  single-DC operation and remove failover/relay references
