#!/usr/bin/env bash
# ============================================================================
# 02_edge01_ad_zabbix.sh - EDGE01 stage 2 (run AFTER DC01 is promoted and the
# domain ad.telcolab.internal exists).
#
#   - DNS via NetworkManager -> local dnsmasq (split horizon, no resolv.conf
#     hacks, no netplan - Debian 13 minimal has neither)
#   - AD join via realmd/sssd; sudoers drop-in for GG_Linux_Admins/GG_IT_Admins
#   - Zabbix 7.0 LTS (Debian repo) + frontend on nginx/php-fpm + local agent
#
# Run ON EDGE01 as root:  bash 02_edge01_ad_zabbix.sh
# Env: ADMIN_USER (default Administrator), DOMAIN (default ad.telcolab.internal)
# ============================================================================
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

DOMAIN=${DOMAIN:-ad.telcolab.internal}
ADMIN_USER=${ADMIN_USER:-Administrator}
# accept: bash 02_edge01_ad_zabbix.sh [-u join-user]
while [ $# -gt 0 ]; do
  case "$1" in -u) ADMIN_USER=$2; shift 2;; *) shift;; esac
done
ZABBIX_DB_PASS_FILE=/root/.zabbix_db_pass

log() { echo -e "\n=== $* ==="; }

# WAN iface = the one with the 10.0.2.x NAT address
WAN_IF=$(ip -4 -br addr | awk '/10\.0\.2\./{print $1; exit}')
[ -n "$WAN_IF" ] || WAN_IF=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: '/wan-dhcp/{print $2; exit}')
echo "DOMAIN=$DOMAIN ADMIN_USER=$ADMIN_USER WAN_IF=$WAN_IF"

# ---------------------------------------------------------------------------
# 1. DNS - point WAN NM connection at local dnsmasq (same as 01b did)
# ---------------------------------------------------------------------------
log "1. DNS via nmcli"
if nmcli -t -f NAME con show wan-dhcp >/dev/null 2>&1; then
  nmcli con mod wan-dhcp ipv4.ignore-auto-dns yes \
      ipv4.dns "127.0.0.1" ipv4.dns-search "$DOMAIN"
  nmcli con up wan-dhcp >/dev/null
else
  echo "WARN: wan-dhcp connection not found - run 01b_edge01_nm.sh first"
fi
sleep 1
dig +short "$DOMAIN" @127.0.0.1 || echo "WARN: $DOMAIN not resolving - is DC01 promoted?"

# ---------------------------------------------------------------------------
# 2. AD join (realmd + sssd)
# ---------------------------------------------------------------------------
log "2. realmd/sssd packages"
apt-get install -y -qq realmd sssd sssd-tools libnss-sss libpam-sss adcli \
    samba-common-bin oddjob oddjob-mkhomedir krb5-user packagekit

# Time sync BEFORE join - Kerberos fails if skew > 5 min
chronyc sources || true

if realm list 2>/dev/null | grep -qi "$DOMAIN"; then
  echo "Already joined to $DOMAIN - skipping realm join."
else
  log "2b. realm discover + join"
  realm discover "$DOMAIN" || true
  read -r -p "Join as which user? [${ADMIN_USER}@${DOMAIN}]: " JOIN_USER
  JOIN_USER=${JOIN_USER:-${ADMIN_USER}@${DOMAIN}}
  realm join -U "$JOIN_USER" "$DOMAIN" || {
    echo "realm join failed - retry manually: realm join -U <user@$DOMAIN> $DOMAIN"
    exit 1
  }
fi

# sssd config: AD provider, short names, sudo group allowlist
cat > /etc/sssd/sssd.conf <<EOF
[sssd]
domains = $DOMAIN
config_file_version = 2
services = nss, pam

[domain/$DOMAIN]
id_provider = ad
access_provider = simple
auth_provider = ad
chpass_provider = ad
ad_domain = $DOMAIN
krb5_realm = $(echo "$DOMAIN" | tr '[:lower:]' '[:upper:]')
ldap_id_mapping = True
case_sensitive = false
simple_allow_groups = GG_Linux_Admins, GG_IT_Admins
cache_credentials = True
fallback_homedir = /home/%u
default_shell = /bin/bash
use_fully_qualified_names = False
EOF
chmod 600 /etc/sssd/sssd.conf

# sudoers drop-in - group names as sssd sees them (short names)
cat > /etc/sudoers.d/ad-admins <<'EOF'
%gg_linux_admins ALL=(ALL) ALL
%gg_it_admins ALL=(ALL) ALL
EOF
chmod 440 /etc/sudoers.d/ad-admins
visudo -cf /etc/sudoers.d/ad-admins

pam-auth-update --enable mkhomedir || true
systemctl enable --now oddjobd
systemctl restart sssd
realm list
id adm_arber 2>/dev/null || id "adm_arber@$DOMAIN" || \
  echo "WARN: 'id adm_arber' failed - has 03_bulk_onboarding.ps1 run yet?"

# ---------------------------------------------------------------------------
# 3. Zabbix - Debian repo packages (server + frontend + local agent)
#    Frontend served by nginx + php-fpm; reached via SSH tunnel:
#      ssh -L 8080:127.0.0.1:80 labadmin@127.0.0.1 -p 2222
# ---------------------------------------------------------------------------
log "3. Zabbix packages"
# dbconfig-common must not prompt - we configure postgres ourselves
export DEBIAN_FRONTEND=noninteractive
echo "zabbix-frontend-php zabbix-frontend-php/dbconfig-common/dbconfig-install boolean false" \
  | debconf-set-selections 2>/dev/null || true
apt-get install -y -qq zabbix-server-pgsql zabbix-frontend-php \
    zabbix-agent nginx php-fpm php-pgsql php-mbstring php-xml php-bcmath \
    php-gd postgresql
if dpkg -l apache2 2>/dev/null | grep -q '^ii'; then
  echo "WARN: apache2 is installed - remove it to avoid port-80 conflict"
fi

# --- Postgres + zabbix DB (password persisted, reused on re-run) ---
systemctl enable --now postgresql
if [ -f "$ZABBIX_DB_PASS_FILE" ]; then
  ZABBIX_DB_PASS=$(cat "$ZABBIX_DB_PASS_FILE")
else
  ZABBIX_DB_PASS=$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)
  (umask 077; echo "$ZABBIX_DB_PASS" > "$ZABBIX_DB_PASS_FILE")
fi
sudo -u postgres psql -c "CREATE USER zabbix WITH PASSWORD '$ZABBIX_DB_PASS';" 2>/dev/null || true
sudo -u postgres psql -c "CREATE DATABASE zabbix OWNER zabbix ENCODING 'UTF8';" 2>/dev/null || true
sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE zabbix TO zabbix;" 2>/dev/null || true

# --- Point zabbix-server at postgres ---
log "3b. zabbix_server.conf"
ZSVR=/etc/zabbix/zabbix_server.conf
sed -i -E "s|^#?\s*DBHost=.*|DBHost=localhost|" "$ZSVR"
sed -i -E "s|^#?\s*DBPassword=.*|DBPassword=$ZABBIX_DB_PASS|" "$ZSVR"
grep -E '^(DBHost|DBPassword|DBName)' "$ZSVR" | sed 's/=.*/=***/'

# --- Import schema (skip if already populated) ---
log "3c. schema import"
if sudo -u postgres psql -d zabbix -tAc "SELECT 1 FROM users LIMIT 1" 2>/dev/null | grep -q 1; then
  echo "zabbix DB already populated - skipping schema import"
else
  FOUND=0
  for base in /usr/share/zabbix-server-pgsql /usr/share/zabbix-sql-scripts/postgresql; do
    [ -d "$base" ] || continue
    for f in "$base"/schema.sql*; do
      [ -e "$f" ] || continue
      FOUND=1
      echo "importing $f"
      case "$f" in *.gz) zcat "$f" ;; *) cat "$f" ;; esac | sudo -u postgres psql -d zabbix -q
    done
    for f in "$base"/images.sql* "$base"/data.sql*; do
      [ -e "$f" ] || continue
      FOUND=1
      echo "importing $f"
      case "$f" in *.gz) zcat "$f" ;; *) cat "$f" ;; esac | sudo -u postgres psql -d zabbix -q
    done
  done
  [ "$FOUND" = 1 ] || echo "WARN: no schema files found - check package layout"
  # Schema was imported as postgres - grant the zabbix user full DML rights
  # on every table/sequence or the server fails with 'permission denied'.
  sudo -u postgres psql -d zabbix -c \
    "GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO zabbix;" || true
  sudo -u postgres psql -d zabbix -c \
    "GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO zabbix;" || true
fi

# --- PHP-FPM socket + frontend paths ---
PHP_SOCK=$(ls /run/php/php*-fpm.sock 2>/dev/null | head -1)
[ -n "$PHP_SOCK" ] || { echo "FATAL: no php-fpm socket"; exit 1; }
WEBROOT=$(dpkg -L zabbix-frontend-php 2>/dev/null | grep '/share/zabbix$' | head -1)
WEBROOT=${WEBROOT:-/usr/share/zabbix}
ZBXCONF_DIR=$(dirname "$(dpkg -L zabbix-frontend-php 2>/dev/null | grep 'conf/zabbix.conf.php' | head -1)")
ZBXCONF=${ZBXCONF_DIR:-/etc/zabbix/web}/zabbix.conf.php
mkdir -p "$(dirname "$ZBXCONF")"

# --- PHP limits + timezone (all fpm pools) ---
for d in /etc/php/*/fpm/conf.d; do
  [ -d "$d" ] || continue
  cat > "$d/99-zabbix.ini" <<'EOF'
memory_limit = 256M
post_max_size = 16M
upload_max_filesize = 16M
max_execution_time = 300
max_input_time = 300
date.timezone = Europe/Belgrade
EOF
done

# --- nginx site ---
log "3d. nginx vhost"
cat > /etc/nginx/sites-available/zabbix <<NGX
server {
    listen 80 default_server;
    root $WEBROOT;
    index index.php;
    server_name _;
    access_log /var/log/nginx/zabbix.access.log;
    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }
    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:$PHP_SOCK;
    }
}
NGX
ln -sf /etc/nginx/sites-available/zabbix /etc/nginx/sites-enabled/zabbix
rm -f /etc/nginx/sites-enabled/default

cat > "$ZBXCONF" <<EOF
<?php
\$DB['TYPE'] = 'POSTGRESQL';
\$DB['SERVER'] = 'localhost';
\$DB['DATABASE'] = 'zabbix';
\$DB['USER'] = 'zabbix';
\$DB['PASSWORD'] = '$ZABBIX_DB_PASS';
\$DB['SCHEMA'] = '';
\$ZBX_SERVER = 'localhost';
\$ZBX_SERVER_PORT = '10051';
\$ZBX_PROXY = '';
\$ZBX_SERVER_NAME = 'TelcoLab EDGE01';
EOF
# The setup wizard cannot write this file itself - it must exist with
# root:www-data 640 so php-fpm (www-data) can read the DB password.
chown root:www-data "$ZBXCONF" 2>/dev/null || true
chmod 640 "$ZBXCONF"

systemctl enable --now zabbix-server zabbix-agent nginx postgresql
systemctl restart zabbix-server zabbix-agent nginx 'php*-fpm' postgresql 2>/dev/null || true
systemctl is-active zabbix-server zabbix-agent nginx postgresql || true

# --- local agent: loopback only (port 10050 never leaves EDGE01) ---
ZAGENT=/etc/zabbix/zabbix_agentd.conf
if [ -f "$ZAGENT" ]; then
  sed -i -E 's|^#?\s*Server=.*|Server=127.0.0.1|' "$ZAGENT"
  sed -i -E 's|^#?\s*ServerActive=.*|ServerActive=127.0.0.1|' "$ZAGENT"
  # 'host not found' for the local agent - give it a fixed hostname
  sed -i -E 's|^#?\s*Hostname=.*|Hostname=Zabbix server|' "$ZAGENT"
  grep -q '^Hostname=' "$ZAGENT" || echo 'Hostname=Zabbix server' >> "$ZAGENT"
  grep -q '^ListenIP=' "$ZAGENT" || echo 'ListenIP=127.0.0.1' >> "$ZAGENT"
  systemctl restart zabbix-agent
fi

# ---------------------------------------------------------------------------
# 4. Health check - fail loudly; do NOT print DONE if anything is down
# ---------------------------------------------------------------------------
log "4. Health check"
FAILED=0
for svc in postgresql zabbix-server zabbix-agent nginx sssd oddjobd; do
  if systemctl is-active --quiet "$svc"; then
    echo "  ok    $svc"
  else
    echo "  FAIL  $svc"; FAILED=1
  fi
done
for unit in $(systemctl list-units 'php*-fpm.service' --no-legend --plain 2>/dev/null | awk '{print $1}'); do
  if systemctl is-active --quiet "${unit%.service}"; then
    echo "  ok    $unit"
  else
    echo "  FAIL  $unit"; FAILED=1
  fi
done
if [ "$FAILED" -ne 0 ]; then
  echo "HEALTH CHECK FAILED - resolve the services above before continuing."
  exit 1
fi

log "DONE"
SSH_USER=${ADMIN_USER%%@*}
echo "Zabbix UI: ssh -L 8080:127.0.0.1:80 ${SSH_USER}@127.0.0.1 -p 2222  then http://localhost:8080"
echo "Default Zabbix login: Admin / zabbix  (change it!)"
echo "DB password stored in $ZABBIX_DB_PASS_FILE (chmod 600)"
