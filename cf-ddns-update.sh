#!/usr/bin/env bash
set -euo pipefail

# Cloudflare DDNS updater for VLESS+REALITY (DNS-only / proxied: false)
: "${CF_API_TOKEN:?CF_API_TOKEN is not set in /etc/cf-ddns/env}"
: "${CF_ZONE_ID:?CF_ZONE_ID is not set in /etc/cf-ddns/env}"
: "${CF_RECORD_NAME:?CF_RECORD_NAME is not set in /etc/cf-ddns/env}"

if [[ "$CF_API_TOKEN" == REPLACE_WITH_* || "$CF_ZONE_ID" == REPLACE_WITH_* ]]; then
  echo "[cf-ddns] ERROR: Please set real CF_API_TOKEN and CF_ZONE_ID in /etc/cf-ddns/env." >&2
  exit 1
fi

IFACE="${CF_IFACE:-}"
STATE_DIR="/var/lib/cf-ddns"
STATE_FILE="${STATE_DIR}/last_ip"
mkdir -p "$STATE_DIR"

CURRENT_IP=""
if [[ -n "$IFACE" ]]; then
  CURRENT_IP="$(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
fi

if [[ -z "$CURRENT_IP" || "$CURRENT_IP" =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.) ]]; then
  CURRENT_IP=""
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    candidate="$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$candidate" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      CURRENT_IP="$candidate"
      break
    fi
  done
fi

if [[ ! "$CURRENT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  echo "[cf-ddns] ERROR: Could not determine valid public IPv4 (got: '$CURRENT_IP')" >&2
  exit 1
fi

CURRENT_STATE="${CF_RECORD_NAME}:${CURRENT_IP}"
LAST_STATE=""
if [[ -f "$STATE_FILE" ]]; then
  LAST_STATE="$(cat "$STATE_FILE")"
fi

if [[ "$CURRENT_STATE" == "$LAST_STATE" ]]; then
  echo "[cf-ddns] Record and IP unchanged (${CF_RECORD_NAME} -> ${CURRENT_IP}), skipping API call."
  exit 0
fi

API_BASE="https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records"
AUTH_HEADER="Authorization: Bearer ${CF_API_TOKEN}"

LOOKUP_RESP="$(curl -sS --max-time 15 -X GET \
  "${API_BASE}?type=A&name=${CF_RECORD_NAME}" \
  -H "$AUTH_HEADER" \
  -H "Content-Type: application/json")"

if ! echo "$LOOKUP_RESP" | jq -e '.success == true' >/dev/null 2>&1; then
  echo "[cf-ddns] ERROR: Cloudflare lookup failed: $LOOKUP_RESP" >&2
  exit 1
fi

RECORD_ID="$(echo "$LOOKUP_RESP" | jq -r '.result[0].id // empty')"
RECORD_IP="$(echo "$LOOKUP_RESP" | jq -r '.result[0].content // empty')"
RECORD_PROXIED="$(echo "$LOOKUP_RESP" | jq -r '.result[0].proxied // false')"

PAYLOAD="$(jq -n \
  --arg name "$CF_RECORD_NAME" \
  --arg content "$CURRENT_IP" \
  '{type: "A", name: $name, content: $content, ttl: 120, proxied: false}')"

if [[ -z "$RECORD_ID" ]]; then
  echo "[cf-ddns] Creating DNS-only A record ${CF_RECORD_NAME} -> ${CURRENT_IP}..."
  WRITE_RESP="$(curl -sS --max-time 15 -X POST "$API_BASE" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    --data "$PAYLOAD")"
elif [[ "$RECORD_IP" != "$CURRENT_IP" || "$RECORD_PROXIED" != "false" ]]; then
  echo "[cf-ddns] Updating DNS-only A record ${CF_RECORD_NAME}: ${RECORD_IP} (proxied=${RECORD_PROXIED}) -> ${CURRENT_IP} (proxied=false)..."
  WRITE_RESP="$(curl -sS --max-time 15 -X PUT "${API_BASE}/${RECORD_ID}" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    --data "$PAYLOAD")"
else
  echo "[cf-ddns] Cloudflare already up-to-date (${CF_RECORD_NAME} -> ${CURRENT_IP}, proxied=false)."
  echo "$CURRENT_STATE" > "$STATE_FILE"
  exit 0
fi

if ! echo "$WRITE_RESP" | jq -e '.success == true' >/dev/null 2>&1; then
  echo "[cf-ddns] ERROR: Cloudflare write failed: $WRITE_RESP" >&2
  exit 1
fi

echo "$CURRENT_STATE" > "$STATE_FILE"
echo "[cf-ddns] Successfully set ${CF_RECORD_NAME} -> ${CURRENT_IP} (DNS-only)."
