#!/usr/bin/env bash
# ============================================================================
# 01b_edge01_nm.sh - EDGE01 stage 1 via NetworkManager (Debian 13 minimal has
# no netplan). Interfaces mapped by MAC - deterministic regardless of enp*
# naming. Idempotent: safe to re-run.
#
# Run as root ON EDGE01:  bash 01b_edge01_nm.sh
# Env overrides: WAN_IF=.. SRV_IF=.. IT_IF=.. OPS_IF=..
# ============================================================================
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

DOMAIN_FWD='ad.telcolab.internal'
log() { echo -e "\n=== $* ==="; }

# --- MAC -> interface mapping (from VBoxManage showvminfo EDGE01) -----------
WAN_MAC='08:00:27:cd:40:f7'   # nic1 NAT
SRV_MAC='08:00:27:5b:8a:cc'   # nic2 intnet-lab-srv
IT_MAC='08:00:27:0d:ec:f0'   # nic3 intnet-lab-it
OPS_MAC='08:00:27:38:ea:19'  # nic4 intnet-lab-ops

mac_to_if() {
  for d in /sys/class/net/*; do
    n=$(basename "$d")
    [ "$(cat "$d/address" 2>/dev/null)" = "$1" ] && { echo "$n"; return; }
  done
  echo ""
}
WAN_IF=${WAN_IF:-$(mac_to_if "$WAN_MAC")}
SRV_IF=${SRV_IF:-$(mac_to_if "$SRV_MAC")}
IT_IF=${IT_IF:-$(mac_to_if "$IT_MAC")}
OPS_IF=${OPS_IF:-$(mac_to_if "$OPS_MAC")}
echo "WAN=$WAN_IF SRV=$SRV_IF IT=$IT_IF OPS=$OPS_IF"

# Fallback: SRV = the physical NIC that is NOT wan/it/ops.
if [ -z "$SRV_IF" ]; then
  for d in /sys/class/net/*; do
    n=$(basename "$d")
    case "$n" in lo|"$WAN_IF"|"$IT_IF"|"$OPS_IF") continue;; esac
    [ -f "$d/address" ] && [ "$(cat "$d/address")" != "00:00:00:00:00:00" ] && SRV_IF=$n
  done
  echo "SRV fallback -> $SRV_IF"
fi
for v in "$WAN_IF" "$SRV_IF" "$IT_IF" "$OPS_IF"; do
  [ -n "$v" ] || { echo "FATAL: interface detection failed"; exit 1; }
done

# SSH-safe connection helper: modify if it exists, add if not. Never delete
# wan-dhcp blindly - that is the connection carrying our SSH session.
ensure_con() { # name ifname <extra nmcli args...>
  local name=$1 ifname=$2; shift 2
  if nmcli -t -f NAME con show "$name" >/dev/null 2>&1; then
    nmcli con mod "$name" "$@" connection.autoconnect yes
  else
    nmcli con add type ethernet con-name "$name" ifname "$ifname" "$@" \
      connection.autoconnect yes ipv6.method disabled
  fi
  nmcli con up "$name" >/dev/null
}

# ---------------------------------------------------------------------------
# 1. Packages (idempotent). No samba/winbind - backup target is the E: VDI.
# ---------------------------------------------------------------------------
log "1. Packages"
apt-get update -qq
apt-get install -y -qq chrony dnsmasq nftables conntrack iperf3 tcpdump \
    openssh-server dbus
# Samba/winbind are NOT part of this lab (backup target is DC01's E: VDI).
# Purge leftovers from earlier runs so sssd/realmd never conflicts with them.
if dpkg -s samba >/dev/null 2>&1 || dpkg -s winbind >/dev/null 2>&1; then
  log "1b. purging leftover samba/winbind"
  apt-get purge -y samba winbind || true
  apt-get autoremove -y || true
fi
apt-get install -y -qq isc-dhcp-relay 2>/dev/null || \
  echo "WARN: isc-dhcp-relay unavailable - will fall back to dnsmasq relay"

# ---------------------------------------------------------------------------
# 2. NetworkManager config - WAN DHCP, LAN statics
# ---------------------------------------------------------------------------
log "2. nmcli LAN addressing"
ensure_con wan-dhcp  "$WAN_IF" ipv4.method auto
ensure_con edge-srv  "$SRV_IF" ipv4.method manual ipv4.addresses 10.10.10.1/24
ensure_con edge-it   "$IT_IF"  ipv4.method manual ipv4.addresses 10.10.20.1/24
ensure_con edge-ops  "$OPS_IF" ipv4.method manual ipv4.addresses 10.10.30.1/24
ip -4 -br addr | grep -E '10\.0\.2|10\.10\.'

# ---------------------------------------------------------------------------
# 3. IP forwarding
# ---------------------------------------------------------------------------
log "3. sysctl forwarding"
printf 'net.ipv4.ip_forward = 1\nnet.ipv4.conf.all.rp_filter = 2\nnet.ipv4.icmp_echo_ignore_broadcasts = 1\n' \
  > /etc/sysctl.d/99-router.conf
sysctl --system >/dev/null
sysctl net.ipv4.ip_forward

# ---------------------------------------------------------------------------
# 4. nftables - NAT + ACL matrix
# ---------------------------------------------------------------------------
log "4. nftables"
cat > /tmp/nftables.conf.new <<EOF
#!/usr/sbin/nft -f
flush ruleset
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    iif "lo" accept
    iif "$WAN_IF" tcp dport 22 accept
    # DHCP relay: client broadcasts arrive with saddr 0.0.0.0 - no saddr filter
    iifname { "$IT_IF", "$OPS_IF" } udp dport 67 accept
    # replies from the DCs back to the relay (unicast, server side)
    iif "$SRV_IF" ip saddr { 10.10.10.11, 10.10.10.12 } udp dport 67 accept
    # DNS (udp+tcp) + NTP to EDGE01 itself, per zone
    iif "$SRV_IF" ip saddr 10.10.10.0/24 udp dport { 53, 123 } accept
    iif "$SRV_IF" ip saddr 10.10.10.0/24 tcp dport 53 accept
    iif "$IT_IF"  ip saddr 10.10.20.0/24 udp dport { 53, 123 } accept
    iif "$IT_IF"  ip saddr 10.10.20.0/24 tcp dport { 53, 80 } accept
    iif "$OPS_IF" ip saddr 10.10.30.0/24 udp dport { 53, 123 } accept
    iif "$OPS_IF" ip saddr 10.10.30.0/24 tcp dport 53 accept
    # Zabbix server: active-agent checks only, SRV+IT may report; OPS blocked
    iif "$SRV_IF" ip saddr 10.10.10.0/24 tcp dport 10051 accept
    iif "$IT_IF"  ip saddr 10.10.20.0/24 tcp dport 10051 accept
    iif "$IT_IF"  ip saddr 10.10.20.0/24 tcp dport 22 log prefix "fw-it-ssh " accept
    iif "$SRV_IF" ip saddr 10.10.10.0/24 icmp type echo-request accept
    iif "$IT_IF"  ip saddr 10.10.20.0/24 icmp type echo-request accept
    iif "$OPS_IF" ip saddr 10.10.30.0/24 icmp type echo-request log prefix "fw-ops-ping " accept
    counter log prefix "fw-input-drop " drop
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    iif "$IT_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 accept
    iif "$OPS_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 ip protocol udp udp dport { 53, 67, 123, 88, 464 } accept
    iif "$OPS_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 ip protocol tcp tcp dport { 53, 88, 135, 389, 445, 636, 3268, 3269 } accept
    iif "$OPS_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 ip protocol udp udp dport 389 accept
    iif "$OPS_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 ip protocol tcp tcp dport 49152-65535 accept
    # unicast DHCP lease renewals -> the DCs
    iifname { "$IT_IF", "$OPS_IF" } oif "$SRV_IF" ip daddr { 10.10.10.11, 10.10.10.12 } udp dport 67 accept
    iif "$OPS_IF" oif "$SRV_IF" ip daddr 10.10.10.0/24 tcp dport { 22, 80, 443, 3389, 5985, 5986, 10050, 10051 } log prefix "fw-ops-srv-mgmt " drop
    iif "$OPS_IF" oif "$WAN_IF" log prefix "fw-ops-wan " drop
    iif "$OPS_IF" oif "$IT_IF" log prefix "fw-ops-it " drop
    iif "$SRV_IF" oif "$WAN_IF" ip daddr { 1.1.1.1, 8.8.8.8 } accept
    iif "$SRV_IF" oif "$WAN_IF" tcp dport { 80, 443 } accept
    iif "$SRV_IF" oif "$WAN_IF" udp dport { 53, 123 } accept
    iif "$IT_IF" oif "$WAN_IF" tcp dport { 80, 443 } accept
    iif "$IT_IF" oif "$WAN_IF" udp dport { 53, 123 } accept
    counter log prefix "fw-forward-drop " drop
  }
}
table ip nat {
  chain postrouting {
    type nat hook postrouting priority 100;
    oif "$WAN_IF" ip saddr 10.10.0.0/16 masquerade
  }
}
EOF
nft -c -f /tmp/nftables.conf.new && mv /tmp/nftables.conf.new /etc/nftables.conf
systemctl enable --now nftables
systemctl reload nftables

# ---------------------------------------------------------------------------
# 5. chrony - lab NTP server (drop-in, do NOT overwrite chrony.conf)
# ---------------------------------------------------------------------------
log "5. chrony"
mkdir -p /etc/chrony/conf.d
cat > /etc/chrony/conf.d/telcolab.conf <<'EOF'
allow 10.10.10.0/24
allow 10.10.20.0/24
allow 10.10.30.0/24
local stratum 10
EOF
# Debian's stock chrony.conf ends with 'confdir /etc/chrony/conf.d' - earlier
# runs overwrote chrony.conf wholesale, which silently disabled this drop-in.
# Re-add the directive if it went missing.
if ! grep -qE '^\s*confdir\s+/etc/chrony/conf\.d' /etc/chrony/chrony.conf; then
  echo 'confdir /etc/chrony/conf.d' >> /etc/chrony/chrony.conf
  echo "restored 'confdir /etc/chrony/conf.d' in chrony.conf"
fi
systemctl restart chrony
systemctl enable chrony

# ---------------------------------------------------------------------------
# 6. dnsmasq - split-horizon DNS forwarder (no DHCP)
#    /etc/dnsmasq.d/telcolab.conf is the source of truth.
# ---------------------------------------------------------------------------
log "6. dnsmasq"
mkdir -p /etc/dnsmasq.d
cat > /etc/dnsmasq.d/telcolab.conf <<EOF
# TelcoLab DNS forwarder - generated by 01b_edge01_nm.sh
interface=lo
interface=$SRV_IF
interface=$IT_IF
interface=$OPS_IF
bind-interfaces
port=53
no-resolv
server=/$DOMAIN_FWD/10.10.10.11
server=/$DOMAIN_FWD/10.10.10.12
server=/10.10.10.in-addr.arpa/10.10.10.11
server=/10.10.10.in-addr.arpa/10.10.10.12
server=/20.10.10.in-addr.arpa/10.10.10.11
server=/20.10.10.in-addr.arpa/10.10.10.12
server=/30.10.10.in-addr.arpa/10.10.10.11
server=/30.10.10.in-addr.arpa/10.10.10.12
local=/10.10.in-addr.arpa/
server=1.1.1.1
server=8.8.8.8
cache-size=1000
EOF
# Keep /etc/dnsmasq.conf minimal BUT it must retain the conf-dir include -
# without 'conf-dir=/etc/dnsmasq.d/,*.conf' our drop-in is never read.
printf '# TelcoLab: all config in /etc/dnsmasq.d/telcolab.conf\nconf-dir=/etc/dnsmasq.d/,*.conf\n' > /etc/dnsmasq.conf
systemctl restart dnsmasq && systemctl enable dnsmasq

# Wait until dnsmasq is actually listening on 127.0.0.1:53 BEFORE we point
# WAN DNS at it - otherwise the host loses name resolution entirely.
for i in $(seq 1 20); do
  ss -lun | grep -q '127\.0\.0\.1:53' && break
  sleep 1
done
ss -lun | grep ':53 ' || { echo "FATAL: dnsmasq not listening"; exit 1; }

# Now safe: WAN resolver = local dnsmasq (split-horizon, no NAT-DNS leak).
nmcli con mod wan-dhcp ipv4.ignore-auto-dns yes \
    ipv4.dns "127.0.0.1" ipv4.dns-search "$DOMAIN_FWD"
nmcli con up wan-dhcp >/dev/null
resolvectl status 2>/dev/null | grep -A2 "$WAN_IF" || true
getent hosts "$DOMAIN_FWD" || echo "NOTE: $DOMAIN_FWD not resolving yet - expected until DC01 is promoted"

# ---------------------------------------------------------------------------
# 7. DHCP relay - ISC preferred; dnsmasq dhcp-relay fallback
# ---------------------------------------------------------------------------
log "7. dhcp relay"
if dpkg -s isc-dhcp-relay >/dev/null 2>&1; then
  cat > /etc/default/isc-dhcp-relay <<EOF
INTERFACES="$SRV_IF $IT_IF $OPS_IF"
SERVERS="10.10.10.11 10.10.10.12"
OPTIONS="-4"
EOF
  systemctl enable isc-dhcp-relay 2>/dev/null || true
  systemctl restart isc-dhcp-relay 2>/dev/null || \
    echo "relay idle until DCs exist (expected)"
else
  # Fallback: dnsmasq pure-relay. NOTE: dnsmasq relay-only
  # operation still wants a dhcp-range for each relayed subnet on some
  # builds - test with 'dnsmasq --test' after enabling.
  cat >> /etc/dnsmasq.d/telcolab.conf <<EOF
dhcp-relay=10.10.10.11,10.10.10.1
dhcp-relay=10.10.10.12,10.10.10.1
dhcp-relay=10.10.10.11,10.10.20.1
dhcp-relay=10.10.10.12,10.10.20.1
dhcp-relay=10.10.10.11,10.10.30.1
dhcp-relay=10.10.10.12,10.10.30.1
EOF
  dnsmasq --test
systemctl restart dnsmasq
  echo "WARN: using dnsmasq dhcp-relay fallback - VERIFY lease flow on live lab"
fi

# ---------------------------------------------------------------------------
# 8. sshd on WAN for NAT pf 2222->22
# ---------------------------------------------------------------------------
log "8. sshd"
systemctl enable --now ssh
ss -tln | grep ':22 '

log "DONE"
echo "Verify: ping 1.1.1.1 | ip -4 -br a | nft list ruleset | wc -l | dig +short $DOMAIN_FWD @127.0.0.1"
