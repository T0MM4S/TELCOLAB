#!/usr/bin/env bash
# ============================================================================
# fix_apt.sh - repair apt sources on EDGE01 (Debian 13 trixie) and install
# VirtualBox guest additions. Backs up existing sources before touching them.
# Run as root. Idempotent.
# ============================================================================
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

BK=/root/apt-sources-backup
mkdir -p "$BK"
[ -f /etc/apt/sources.list ] && cp -a /etc/apt/sources.list "$BK/" || true
if [ -d /etc/apt/sources.list.d ]; then
  cp -a /etc/apt/sources.list.d/. "$BK/" 2>/dev/null || true
fi
echo "existing apt sources backed up to $BK"

# Disable legacy one-line format; use deb822 .sources (trixie default)
: > /etc/apt/sources.list
rm -f /etc/apt/sources.list.d/* 2>/dev/null || true

cat > /etc/apt/sources.list.d/debian.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://deb.debian.org/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

apt-get update
apt-get install -y virtualbox-guest-utils || \
  echo "WARN: virtualbox-guest-utils unavailable - optional, continuing"
