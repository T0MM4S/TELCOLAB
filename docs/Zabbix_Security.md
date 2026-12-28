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

To enable HTTPS for the Zabbix web interface on EDGE01 (nginx):

1. Obtain or generate a TLS certificate (self-signed for lab, CA-signed for production)
2. Configure nginx on EDGE01 to serve HTTPS on port 443
3. Update `zabbix.conf.php` to use HTTPS URLs
4. Redirect HTTP to HTTPS

Example nginx configuration:

```nginx
server {
    listen 443 ssl;
    server_name zabbix.telcolab.internal;
    ssl_certificate /etc/ssl/certs/zabbix.crt;
    ssl_certificate_key /etc/ssl/private/zabbix.key;
    root /usr/share/zabbix;
    index index.php;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_pass unix:/run/php/php-fpm.sock;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        include fastcgi_params;
    }
}

server {
    listen 80;
    server_name zabbix.telcolab.internal;
    return 301 https://$server_name$request_uri;
}
```

## PSK for Zabbix Agents

Zabbix agents support pre-shared key (PSK) encryption for secure communication.
Configure PSK on both server and agent:

**On Zabbix server (Data collection → Hosts → Agent interface → Encryption tab):**
- Set `PSK identity` and `PSK` values in the Encryption tab

**On Windows agents (DC01, DC02):**
- PSK is configured via the Zabbix agent configuration file or registry
- For Windows agent2, set in `C:\Program Files\Zabbix Agent 2\zabbix_agent2.conf`:
```
TLSConnect=psk
TLSAccept=psk
TLSPSKIdentity=dc01
TLSPSKFile=C:\Program Files\Zabbix Agent 2\psk.key
```

Generate PSK on Windows:
```powershell
$bytes = New-Object byte[] 32
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$hex = [System.BitConverter]::ToString($bytes) -replace '-',''
[System.IO.File]::WriteAllText('C:\Program Files\Zabbix Agent 2\psk.key', $hex)
```

## Current Lab Configuration

The lab currently uses:
- Plain HTTP for Zabbix web UI (acceptable for isolated lab network)
- Active-only agent checks on Windows DCs (agents connect to server, no inbound 10050)
- No PSK encryption (agents use unencrypted active checks)

For production, implement TLS and PSK as described above.
