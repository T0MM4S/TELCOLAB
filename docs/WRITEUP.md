# telcolab: how I built a small company network

A home lab built from 24 to 27 December 2026 to practise the work of a systems administrator. All users and data are fictitious.

## How it was built

I built and tested the lab on my own virtual machines.

## The design

| VM | System | Job |
|---|---|---|
| EDGE01 | Debian 13 | Router, firewall, DNS forwarder, DHCP relay, time server, Zabbix |
| DC01 | Windows Server 2025 | Active Directory, DNS, DHCP, file shares |
| DC02 | Windows Server 2025 | Second domain controller and standby DHCP |
| WIN-CL01 | Windows 11 Enterprise LTSC | Test workstation |

Three internal networks: servers `10.10.10.0/24`, IT `10.10.20.0/24`, operations `10.10.30.0/24`. Domain `ad.telcolab.internal`.

## 1. Planning

The first idea was five VMs. It was cut to fit one PC and a short deadline. The third and fourth machines became a second domain controller and a Windows client, so that Group Policy and failover could be tested and not only configured.

## 2. Two domain controllers

DC01 created the domain. Adding DC02 was the hardest early step: it came up without an address, the two servers had swapped IP addresses, EDGE01 stopped answering until it was fully powered off, and promotion failed several times. Reinstalling the directory role on DC02 was followed by a successful promotion.

![Replication with no failures](../evidence/02_ad_replication.png)

DHCP was then set up in hot standby, with DC01 active.

![DHCP failover in Normal state](../evidence/01_dhcp_failover_normal.png)

## 3. Users and permissions

A PowerShell script created 82 users, the organisational units and role groups. It had several bugs: group and user objects not returned after creation, a text-trimming error and a wrong account name in the file permissions. Permissions were repaired by hand, including a mistake of my own where the IT group ended up on other departments' folders.


## 4. Group Policy and LAPS

The policy script needed the management tools installed and three command errors fixed. One time-sync policy was dropped because it relied on a command that does not exist.

![Policies](../evidence/04_gpo_list.png)

Windows LAPS stores DC01's recovery password encrypted. An account outside the permitted group cannot read it; the admin account can.

![Not authorised](../evidence/05_laps_unauthorized.png)
![Authorised](../evidence/06_laps_authorized.png)

## 5. Linux in the domain

EDGE01 joined the domain, with logins limited to two admin groups.

![SSH login with a domain account](../evidence/07_linux_ad_ssh_login.png)

## 6. Monitoring

Zabbix installed but did not work at first: database permissions, PHP limits and a missing web configuration file all had to be fixed. On Windows, the agent installer needed a `SERVER` value, and the config file had an encoding marker and a duplicated line.

![Dashboard](../evidence/08_zabbix_dashboard.png)
![Monitored hosts](../evidence/09_zabbix_hosts.png)

I stopped DHCP on DC02 on purpose. Zabbix raised the problem and recorded the recovery.

![Alert and recovery](../evidence/10_zabbix_alert_recovery.png)

## 7. The client

The client got an address from a DHCP server on another network, through the relay.

![Lease through the relay](../evidence/11_dhcp_relay_client.png)

Before joining the domain, a clock difference of about nine hours had to be fixed. The client then joined, and policy and LAPS checks passed.

## 8. Testing as a normal employee

Signed in as a call-centre user:

![Command prompt blocked](../evidence/13_cmd_blocked.png)
![Registry editor blocked](../evidence/14_regedit_blocked.png)
![Other department denied](../evidence/15_other_share_denied.png)
![Own share is read-only](../evidence/16_own_share_read_only.png)
![Applied policy](../evidence/17_gpresult_user.png)
![Group membership](../evidence/18_gpresult_groups.png)

The account lockout message also appeared during testing.

![Lockout](../evidence/12_account_lockout.png)

## 9. What broke at the end

With DC02 shut down, restarting DHCP on DC01 left failover in `Startup`, and the client got no address. When DC02 was started again it crashed with a blue screen, apparently because its directory database could not start. The cause was not established. I removed the failover relationships so DC01 could serve alone.

![DC02 crash](../evidence/19_dc02_crash.png)

## Documentation

- [Zabbix Security](Zabbix_Security.md) - Web UI password, TLS, and PSK configuration
- [DC02 Recovery](DC02_Recovery.md) - Procedure for recovering a crashed domain controller
- [Firewall Matrix](firewall_matrix.md) - EDGE01 nftables rules and proposed DC host firewall rules

## What I learned

- A script that passes a syntax check can still fail on a live system.
- Check clocks early. Domain logins and failover depend on them.
- A failover pair needs a plan for when one side is gone.
- Verify permissions after changing them by hand.
- Test as an ordinary user, not only as an administrator.

## Not finished

- DC02 is offline, DHCP failover is not currently configured, and DC02's records are still in Active Directory.
- Backup, AD Recycle Bin restore and domain controller failover drills.
- Drive maps, screen lock and firewall tests from the IT and operations networks.
- PowerShell is still available to restricted users; AppLocker would be the next step.
