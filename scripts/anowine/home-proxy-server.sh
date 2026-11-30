#!/bin/bash
# Sets up a home proxy server for Ano's per-bottle proxy on a Raspberry Pi (or
# any 64-bit Debian-style Linux with systemd): Xray with VLESS + REALITY +
# Vision on one TCP port. Hiddify (or any Xray/sing-box client) connects with
# the vless:// link it prints. To a network in between, the connection looks
# like a visit to $SNI; a stranger who connects is shown $SNI's real site.
#
# Usage, on the Pi:
#   curl -fsSL -o home-proxy-server.sh \
#     https://raw.githubusercontent.com/HighStormPVP/AnoWine/main/scripts/anowine/home-proxy-server.sh
#   sudo bash home-proxy-server.sh             # set up, or show the link again
#   sudo bash home-proxy-server.sh --new-link  # new keys; the old link stops working
#
# Environment: PORT (default 8443), SNI (default www.microsoft.com).
# The router must send outside TCP $PORT to this machine.
# Tested by the workflow "Ano Home Proxy" (arm64 Linux runner with systemd).
set -euo pipefail

PORT="${PORT:-8443}"
SNI="${SNI:-www.microsoft.com}"
XRAY_VERSION=v26.11.9
INSTALLER_URL=https://raw.githubusercontent.com/XTLS/Xray-install/9d3ad49a3294d4c1d042f1fb6a16360b4d1befd1/install-release.sh
INSTALLER_SHA256=91fd40e9b6f222b5819f3ba91f0bfb4bb8c4d425a7c0ffe9d8b155d25ed79609
XRAY=/usr/local/bin/xray
CONF=/usr/local/etc/xray/config.json
TAG=ano-home-proxy

say() { printf '\n== %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# xray x25519 prints "PrivateKey: <k>" and "Password (PublicKey): <k>"
# (older versions: "Private key:" and "Public key:").
key_from() { awk -F': *' -v want="$1" 'tolower($1) ~ want {print $2; exit}'; }

server_config() { # uuid private-key short-id
  cat <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "$TAG",
      "port": $PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$1", "flow": "xtls-rprx-vision" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "target": "$SNI:443",
          "serverNames": [ "$SNI" ],
          "privateKey": "$2",
          "shortIds": [ "$3" ]
        }
      }
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": [ "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10" ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
}

make_link() { # uuid host public-key short-id
  printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#Home-Pi\n' \
    "$1" "$2" "$PORT" "$SNI" "$3" "$4"
}

link_param() { # link name
  local q="${1#*\?}"
  q="${q%%#*}"
  printf '%s\n' "$q" | tr '&' '\n' | awk -F= -v k="$2" '$1 == k {print $2; exit}'
}

# A client built from the link alone connects to this server on 127.0.0.1 and
# fetches this machine's public address through it.
self_test() { # link
  local link="$1" tmp socks pid out direct id port
  id="${link#vless://}"; id="${id%%@*}"
  port="${link#*@}"; port="${port%%\?*}"; port="${port##*:}"
  socks=20808
  while ss -tlnH "sport = :$socks" | grep . >/dev/null; do socks=$((socks + 1)); done
  tmp="$(mktemp -d)"
  cat >"$tmp/client.json" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [ { "listen": "127.0.0.1", "port": $socks, "protocol": "socks", "settings": { "udp": false } } ],
  "outbounds": [
    {
      "protocol": "vless",
      "settings": { "address": "127.0.0.1", "port": $port, "id": "$id",
                    "flow": "$(link_param "$link" flow)", "encryption": "none" },
      "streamSettings": {
        "network": "$(link_param "$link" type)",
        "security": "$(link_param "$link" security)",
        "realitySettings": {
          "serverName": "$(link_param "$link" sni)",
          "fingerprint": "$(link_param "$link" fp)",
          "password": "$(link_param "$link" pbk)",
          "shortId": "$(link_param "$link" sid)"
        }
      }
    }
  ]
}
EOF
  "$XRAY" run -config "$tmp/client.json" >"$tmp/client.log" 2>&1 &
  pid=$!
  for _ in $(seq 20); do
    ss -tlnH "sport = :$socks" | grep . >/dev/null && break
    sleep 0.5
  done
  out="$(curl -fsS --max-time 20 --socks5-hostname "127.0.0.1:$socks" https://api.ipify.org 2>"$tmp/curl.err")" || out=""
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  direct="$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null)" || direct=""
  if [ -n "$out" ] && [ "$out" = "$direct" ]; then
    echo "Self-test OK: a client using the link got through and came out as this home connection."
    rm -rf "$tmp"
    return 0
  fi
  echo "Self-test FAILED. Through the proxy: '${out}'. Direct: '${direct}'." >&2
  echo "--- curl" >&2; cat "$tmp/curl.err" >&2
  echo "--- test client log" >&2; cat "$tmp/client.log" >&2
  echo "--- server log" >&2; journalctl -u xray -n 30 --no-pager >&2 || true
  rm -rf "$tmp"
  return 1
}

# A stranger who connects (no key) must get $SNI's real site and certificate.
camouflage_check() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 \
    --resolve "$SNI:$PORT:127.0.0.1" "https://$SNI:$PORT/" 2>/dev/null)" || code=000
  if [ "$code" != 000 ]; then
    echo "Camouflage OK: a stranger who connects gets $SNI's real site (HTTP $code)."
  else
    echo "WARNING: a stranger who connects does not get $SNI's site. Can this machine reach https://$SNI ?" >&2
  fi
}

[ "$(id -u)" -eq 0 ] || die "Run it with sudo: sudo bash $0"
command -v systemctl >/dev/null || die "This needs a Linux with systemd (Raspberry Pi OS has it)."
for tool in curl openssl ss awk sha256sum; do
  command -v "$tool" >/dev/null || die "Missing program: $tool"
done

NEW_LINK=0
case "${1:-}" in
  --new-link) NEW_LINK=1 ;;
  "") ;;
  *) die "Unknown option: $1 (use --new-link or nothing)" ;;
esac

OWNER="${SUDO_USER:-root}"
OWNER_HOME="$(getent passwd "$OWNER" | cut -d: -f6)"
LINK_FILE="$OWNER_HOME/ano-home-proxy-link.txt"

if [ "$NEW_LINK" -eq 0 ] && [ -f "$CONF" ] && grep -q "\"$TAG\"" "$CONF" && [ -s "$LINK_FILE" ]; then
  say "Already set up. Your link (also in $LINK_FILE):"
  cat "$LINK_FILE"
  if systemctl is-active --quiet xray; then
    echo "Xray is running."
  else
    echo "WARNING: Xray is not running: sudo systemctl status xray" >&2
  fi
  exit 0
fi

listener="$(ss -tlnpH "sport = :$PORT" || true)"
if [ -n "$listener" ] && ! printf '%s' "$listener" | grep '"xray"' >/dev/null; then
  die "Port $PORT is already used by another program:
$listener
Pick another port, e.g.: sudo PORT=9443 bash $0"
fi

say "Installing Xray $XRAY_VERSION (official installer, pinned)"
tmp="$(mktemp -d)"
curl -fsSL -o "$tmp/install-release.sh" "$INSTALLER_URL"
echo "$INSTALLER_SHA256  $tmp/install-release.sh" | sha256sum -c --quiet - || die "The installer download does not match its checksum."
bash "$tmp/install-release.sh" install --version "$XRAY_VERSION"
rm -rf "$tmp"
[ -x "$XRAY" ] || die "Xray did not install."

say "Making keys and the server settings"
UUID="$("$XRAY" uuid)"
KEYS="$("$XRAY" x25519)"
PRIV="$(printf '%s\n' "$KEYS" | key_from 'private')"
PUB="$(printf '%s\n' "$KEYS" | key_from 'public|password')"
SID="$(openssl rand -hex 8)"
if [ -z "$UUID" ] || [ -z "$PRIV" ] || [ -z "$PUB" ]; then
  die "Could not read Xray's keys:
$KEYS"
fi

if [ -s "$CONF" ] && [ "$(tr -d ' \n\t' <"$CONF")" != "{}" ]; then
  cp -p "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
  echo "Kept the old settings as $CONF.bak-*"
fi
install -m 640 -o 0 -g xray /dev/null "$CONF"
server_config "$UUID" "$PRIV" "$SID" >"$CONF"
"$XRAY" run -test -config "$CONF" || die "Xray rejected the settings in $CONF"

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep 'Status: active' >/dev/null; then
  ufw allow "$PORT/tcp" >/dev/null && echo "Firewall (ufw): opened TCP $PORT."
fi

say "Starting Xray"
systemctl enable xray >/dev/null 2>&1 || true
systemctl restart xray
for _ in $(seq 20); do
  ss -tlnpH "sport = :$PORT" | grep '"xray"' >/dev/null && break
  sleep 0.5
done
ss -tlnpH "sport = :$PORT" | grep '"xray"' >/dev/null || {
  journalctl -u xray -n 30 --no-pager >&2 || true
  die "Xray is not listening on port $PORT."
}
echo "Xray is running and listening on TCP $PORT."

HOST="$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null)" || HOST=""
if [ -z "$HOST" ]; then
  HOST="YOUR-HOME-IP"
  echo "WARNING: could not find your public address; put it in place of YOUR-HOME-IP in the link." >&2
fi
LINK="$(make_link "$UUID" "$HOST" "$PUB" "$SID")"

say "Checking it works"
self_test "$LINK" || die "The self-test failed (details above)."
camouflage_check

printf '%s\n' "$LINK" >"$LINK_FILE"
chown "$OWNER" "$LINK_FILE"
chmod 600 "$LINK_FILE"

LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
say "Done. Your link for Hiddify (keep it private; also saved in $LINK_FILE):"
echo "$LINK"
echo
echo "Router: forward outside TCP port $PORT to ${LAN_IP:-this machine} port $PORT."
