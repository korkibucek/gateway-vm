sudo -i
cat >/root/deploy-nord-gw.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# --- EDIT THESE ---
TV_NET="192.168.4.0/22"
TV_GW_IP="192.168.7.252"
TV_IF="eth1"
WAN_IF="eth0"

# DNS you want the TV clients to use (we will also intercept DNS to prevent leaks)
DNS1="1.1.1.1"
DNS2="1.0.0.1"

# OpenVPN client profile path
OVPN_SRC="/root/nordvpn-uk.ovpn"   # Put your UK ovpn here first
OVPN_DST="/etc/openvpn/client/nordvpn-uk.conf"

# Nord service credentials
NORD_USER="${NORD_USER:-}"
NORD_PASS="${NORD_PASS:-}"
# ---------------

if [[ -z "$NORD_USER" || -z "$NORD_PASS" ]]; then
  echo "ERROR: Set NORD_USER and NORD_PASS env vars before running."
  echo "Example: export NORD_USER='...' NORD_PASS='...'"
  exit 1
fi

apt-get update
apt-get install -y openvpn iproute2 nftables dnsmasq curl ca-certificates

# Enable IP forwarding
cat >/etc/sysctl.d/99-nord-gw.conf <<SYSCTL
net.ipv4.ip_forward=1
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
SYSCTL
sysctl --system >/dev/null

# Configure static IP on TV interface via systemd-networkd (Ubuntu Server typically supports it)
# If NetworkManager is in use, you can do it there instead; this is the most deterministic.
systemctl enable systemd-networkd --now >/dev/null 2>&1 || true

mkdir -p /etc/systemd/network
cat >/etc/systemd/network/10-tvif.network <<NET
[Match]
Name=${TV_IF}

[Network]
Address=${TV_GW_IP}/24
DHCPServer=yes

[DHCPServer]
DNS=${TV_GW_IP}
NET

# DNSMasq: DHCP/DNS for TV network (dnsmasq will answer at 192.168.50.1)
cat >/etc/dnsmasq.d/tv-net.conf <<DNSMASQ
interface=${TV_IF}
bind-interfaces
domain-needed
bogus-priv

# DHCP range for the TV side
dhcp-range=192.168.50.50,192.168.50.200,255.255.255.0,12h
dhcp-option=option:router,${TV_GW_IP}
dhcp-option=option:dns-server,${TV_GW_IP}

# Upstream resolvers for dnsmasq
server=${DNS1}
server=${DNS2}

# Optional: log queries while testing
# log-queries
# log-facility=/var/log/dnsmasq.log
DNSMASQ

# NordVPN OpenVPN auth file
install -m 0700 -d /etc/openvpn/credentials
cat >/etc/openvpn/credentials/nord.auth <<CREDS
${NORD_USER}
${NORD_PASS}
CREDS
chmod 600 /etc/openvpn/credentials/nord.auth

# OpenVPN profile
if [[ ! -f "${OVPN_SRC}" ]]; then
  echo "ERROR: ${OVPN_SRC} not found. Copy your UK .ovpn there first."
  exit 1
fi

# Convert .ovpn to OpenVPN 'client' config under /etc/openvpn/client/
cp "${OVPN_SRC}" "${OVPN_DST}"

# Ensure auth-user-pass points at our credentials file
if grep -q '^auth-user-pass' "${OVPN_DST}"; then
  sed -i 's|^auth-user-pass.*$|auth-user-pass /etc/openvpn/credentials/nord.auth|' "${OVPN_DST}"
else
  echo "auth-user-pass /etc/openvpn/credentials/nord.auth" >> "${OVPN_DST}"
fi

# Make sure we don't accept pushed DNS that overwrites server config unexpectedly (optional)
# Many people prefer accepting it; leaving as-is is ok. We'll enforce DNS via interception anyway.

# nftables: NAT + forwarding ONLY from TV_IF to VPN tunnel
cat >/etc/nftables.conf <<NFT
flush ruleset

define tv_if = "${TV_IF}"
define tv_net = ${TV_NET}

table inet filter {
  chain input {
    type filter hook input priority 0;
    policy drop;

    iif "lo" accept
    ct state established,related accept

    # Allow SSH from LAN for admin
    iif "${WAN_IF}" tcp dport 22 accept

    # Allow DHCP/DNS on TV interface
    iif \$tv_if udp dport {67,68,53} accept
    iif \$tv_if tcp dport 53 accept

    # ICMP helpful during testing
    ip protocol icmp accept
  }

  chain forward {
    type filter hook forward priority 0;
    policy drop;

    ct state established,related accept

    # Allow TV subnet to go OUT via VPN tunnel only
    iif \$tv_if ip saddr \$tv_net oif "tun0" accept

    # (Optional) allow TV to access LAN resources on WAN side - usually not needed:
    # iif \$tv_if ip saddr \$tv_net oif "${WAN_IF}" accept
  }

  chain output {
    type filter hook output priority 0;
    policy accept;
  }
}

table ip nat {
  chain prerouting {
    type nat hook prerouting priority -100;
    policy accept;

    # Force all DNS from TV clients to go to THIS box (prevents hardcoded 8.8.8.8 leaks)
    iif "${TV_IF}" udp dport 53 redirect to :53
    iif "${TV_IF}" tcp dport 53 redirect to :53
  }

  chain postrouting {
    type nat hook postrouting priority 100;
    policy accept;

    # NAT TV subnet out of VPN interface
    oif "tun0" ip saddr ${TV_NET} masquerade
  }
}
NFT

systemctl enable nftables --now
nft -f /etc/nftables.conf

# Start services
systemctl restart systemd-networkd || true
systemctl restart dnsmasq
systemctl enable dnsmasq --now

# Enable OpenVPN client
systemctl enable openvpn-client@nordvpn-uk --now

echo
echo "Deployment complete."
echo "Next checks:"
echo "  ip a; ip r"
echo "  systemctl status openvpn-client@nordvpn-uk --no-pager"
echo "  curl -4 ifconfig.me (should show UK exit IP)"
EOF

chmod +x /root/deploy-nord-gw.sh
echo "Script written to /root/deploy-nord-gw.sh"
