#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root: sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${SCRIPT_DIR}/config.env" ]]; then
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/config.env"
fi

DDNS_DOMAIN="${DDNS_DOMAIN:?Please set DDNS_DOMAIN in config.env}"
REALITY_SNI="${REALITY_SNI:-aws.amazon.com}"
REALITY_PORT="${REALITY_PORT:-443}"
INITIAL_USER="${INITIAL_USER:-larry}"
NODE_PREFIX="${NODE_PREFIX:-OFFICE-REALITY}"
ENABLE_CF_DDNS="${ENABLE_CF_DDNS:-true}"

echo "=== [1/6] Installing required packages (curl, jq, openssl, unzip, qrencode) ==="
MISSING_PKGS=()
for cmd in curl jq openssl unzip qrencode; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING_PKGS+=("$cmd")
done
if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
  apt-get update -qq
  apt-get install -y -qq "${MISSING_PKGS[@]}"
fi

echo "=== [2/6] Enabling TCP BBR & socket buffer tuning ==="
modprobe tcp_bbr 2>/dev/null || true
install -m 644 "${SCRIPT_DIR}/99-xray-bbr.conf" /etc/sysctl.d/99-xray-bbr.conf
sysctl --system >/dev/null
echo "Active qdisc / congestion control / MTU probing:"
sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control net.ipv4.tcp_mtu_probing

echo "=== [3/6] Installing official Xray-core ==="
if [[ ! -x /usr/local/bin/xray ]]; then
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
else
  echo "Xray-core already installed: $(/usr/local/bin/xray version | head -n1)"
fi

echo "=== [4/6] Configuring Xray VLESS+REALITY ==="
mkdir -p /usr/local/etc/xray
if [[ ! -f /usr/local/etc/xray/reality.meta ]]; then
  KEY_OUT="$(/usr/local/bin/xray x25519)"
  PRIV_KEY="$(echo "$KEY_OUT" | awk -F': ' '/^(Private key|PrivateKey):/{print $2}' | tr -d '[:space:]')"
  PUB_KEY="$(echo "$KEY_OUT" | awk -F': ' '/^(Public key|Password( \(PublicKey\))?):/{print $2}' | tr -d '[:space:]')"

  if [[ -z "$PRIV_KEY" || -z "$PUB_KEY" ]]; then
    echo "ERROR: Failed to parse xray x25519 output:" >&2
    echo "$KEY_OUT" >&2
    exit 1
  fi

  SHORT_ID="$(openssl rand -hex 8)"
  INIT_UUID="$(/usr/local/bin/xray uuid)"

  cat > /usr/local/etc/xray/reality.meta <<EOF
REALITY_DOMAIN="${DDNS_DOMAIN}"
REALITY_PORT="${REALITY_PORT}"
REALITY_SNI="${REALITY_SNI}"
REALITY_PUBLIC_KEY="${PUB_KEY}"
REALITY_SHORT_ID="${SHORT_ID}"
REALITY_NODE_PREFIX="${NODE_PREFIX}"
EOF
  chmod 644 /usr/local/etc/xray/reality.meta

  cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-reality",
      "listen": "0.0.0.0",
      "port": ${REALITY_PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${INIT_UUID}",
            "flow": "xtls-rprx-vision",
            "email": "${INITIAL_USER}@vless"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${REALITY_SNI}:443",
          "xver": 0,
          "serverNames": [
            "${REALITY_SNI}"
          ],
          "privateKey": "${PRIV_KEY}",
          "shortIds": [
            "${SHORT_ID}"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
  chmod 640 /usr/local/etc/xray/config.json
  chown root:xray /usr/local/etc/xray/config.json 2>/dev/null || chown root:nogroup /usr/local/etc/xray/config.json 2>/dev/null || chown root:root /usr/local/etc/xray/config.json
else
  echo "Existing /usr/local/etc/xray/reality.meta found — preserving existing keys and config.json."
fi

/usr/local/bin/xray run -test -config /usr/local/etc/xray/config.json
systemctl enable --now xray
systemctl restart xray

echo "=== [5/6] Installing xray-users CLI ==="
install -m 755 "${SCRIPT_DIR}/xray-users" /usr/local/bin/xray-users

if [[ "${ENABLE_CF_DDNS}" == "true" ]]; then
  echo "=== [5b/6] Installing Cloudflare DDNS ==="
  install -m 755 "${SCRIPT_DIR}/cf-ddns-update.sh" /usr/local/bin/cf-ddns-update.sh
  install -m 644 "${SCRIPT_DIR}/cf-ddns.service" /etc/systemd/system/cf-ddns.service
  install -m 644 "${SCRIPT_DIR}/cf-ddns.timer" /etc/systemd/system/cf-ddns.timer

  mkdir -p /etc/cf-ddns
  if [[ ! -f /etc/cf-ddns/env ]]; then
    cat > /etc/cf-ddns/env <<EOF
CF_API_TOKEN="REPLACE_WITH_YOUR_CLOUDFLARE_API_TOKEN"
CF_ZONE_ID="REPLACE_WITH_YOUR_CLOUDFLARE_ZONE_ID"
CF_RECORD_NAME="${DDNS_DOMAIN}"
EOF
    chmod 600 /etc/cf-ddns/env
  fi

  systemctl daemon-reload
  systemctl enable cf-ddns.timer
fi

echo "=== [6/6] Checking UFW Firewall ==="
if command -v ufw >/dev/null 2>&1; then
  UFW_STATUS="$(ufw status | head -n1)"
  echo "UFW: ${UFW_STATUS}"
  if [[ "$UFW_STATUS" == *"Status: active"* ]]; then
    ufw allow "${REALITY_PORT}/tcp" comment 'Xray VLESS REALITY'
    ufw status verbose
  fi
fi

echo
echo "=== DONE! Initial client config for '${INITIAL_USER}' ==="
/usr/local/bin/xray-users export "${INITIAL_USER}"

if [[ "${ENABLE_CF_DDNS}" == "true" ]]; then
  echo "=== NEXT STEP: Enable Cloudflare DDNS ==="
  echo "1. Edit /etc/cf-ddns/env with your Cloudflare API Token + Zone ID:"
  echo "     sudo nano /etc/cf-ddns/env"
  echo "2. Start DDNS immediately and verify:"
  echo "     sudo systemctl start cf-ddns.service cf-ddns.timer"
  echo "     journalctl -u cf-ddns.service -n 20 --no-pager"
fi
