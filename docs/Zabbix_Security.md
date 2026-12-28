# Zabbix Security Configuration

This document covers Zabbix security hardening for the TelcoLab environment.

## Web UI Password

The default Zabbix web UI credentials are `Admin`/`zabbix`. **Change this
immediately after first login**:

1. Log in to Zabbix frontend at `http://10.10.10.1/zabbix`
2. Navigate to **Administration → Users → Admin → Change password**
3. Set a strong password and save

For production deployments, use a dedicated service account with MFA if
available.

## TLS for Web UI

To enable HTTPS for the Zabbix web interface:

1. Obtain or generate a TLS certificate (self-signed for lab, CA-signed for production)
2. Configure Apache/Nginx on EDGE01 to serve HTTPS on port 443
3. Update `zabbix.conf.php` to use HTTPS URLs
4. Redirect HTTP to HTTPS

Example Apache configuration:

```apache
<VirtualHost *:443>
    ServerName zabbix.telcolab.internal
    SSLEngine on
    SSLCertificateFile /etc/ssl/certs/zabbix.crt
    SSLCertificateKeyFile /etc/ssl/private/zabbix.key
    DocumentRoot /usr/share/zabbix
</VirtualHost>
```

## PSK for Zabbix Agents

Zabbix agents support pre-shared key (PSK) encryption for secure communication.
Configure PSK on both server and agent:

**On Zabbix server (Administration → Hosts → Agent interface):**
- Set `PSK identity` and `PSK` values

**On agent (`zabbix_agent2.conf`):**
```
TLSConnect=psk
TLSAccept=psk
TLSPSKIdentity=agent01
TLSPSKFile=/etc/zabbix_agent2/psk.key
```

Generate PSK:
```bash
openssl rand -hex 32 > /etc/zabbix_agent2/psk.key
chmod 600 /etc/zabbix_agent2/psk.key
```

## Current Lab Configuration

The lab currently uses:
- Plain HTTP for Zabbix web UI (acceptable for isolated lab network)
- Active-only agent checks (agents connect to server, no inbound 10050)
- No PSK encryption (agents use unencrypted active checks)

For production, implement TLS and PSK as described above.
