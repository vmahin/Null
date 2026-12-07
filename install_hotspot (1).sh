#!/bin/sh
# ==============================================================================
# OpenWrt 24.10 Minimal (iptables-legacy + fw3) Captive Portal & Hotspot Billing
# Tuned for: VirtualAP Managed-Hotspot (vaplan0), Droidspaces Gateway (eth1),
#            and USB Arsenal Gateway (usb0) on Android Kernels
# Features: Buyer Portal (:8080), Admin Dashboard (:8081), Vouchers, bKash/Nagad
#           TrxID Queue, SMS Auto-Approve Webhook, Quota/Speed/Window Limits,
#           Pause/Resume, MAC/IP Drift Sync, Emergency Access, fw3 Persistence
# ==============================================================================
set -e
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"

# Default settings (override via CLI flags or edit /etc/hotspot/portal.conf later)
HOTSPOT_IFACE=""
WIFI_NAME="Mahin Wi-Fi Zone"
BKASH_NUM="01XXXXXXXXX"
NAGAD_NUM="01XXXXXXXXX"
WA_NUM="8801XXXXXXXXX"
ADMIN_PASS="admin1234"
AUTO_SECRET="HOTSPOT2026"
SKIP_OPKG=0

while [ $# -gt 0 ]; do
  case "$1" in
    --iface) HOTSPOT_IFACE="$2"; shift 2 ;;
    --wifi) WIFI_NAME="$2"; shift 2 ;;
    --bkash) BKASH_NUM="$2"; shift 2 ;;
    --nagad) NAGAD_NUM="$2"; shift 2 ;;
    --wa) WA_NUM="$2"; shift 2 ;;
    --pass) ADMIN_PASS="$2"; shift 2 ;;
    --secret) AUTO_SECRET="$2"; shift 2 ;;
    --skip-opkg) SKIP_OPKG=1; shift ;;
    -h|--help)
      echo "Usage: sh $0 [--iface vaplan0|eth1|usb0] [--wifi NAME] [--bkash NUM] [--nagad NUM] [--wa NUM] [--pass PASS] [--secret KEY] [--skip-opkg]"
      exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

echo "[1/7] Checking iptables-legacy and minimal OpenWrt dependencies..."
if [ "$SKIP_OPKG" -eq 0 ] && command -v opkg >/dev/null 2>&1; then
  opkg update >/dev/null 2>&1 || true
  for pkg in iptables-legacy iptables-mod-conntrack-extra tc-tiny kmod-sched-core kmod-sched-htb kmod-sched-sfq conntrack; do
    opkg install "$pkg" >/dev/null 2>&1 || true
  done
fi

IPT_BIN=$(command -v iptables-legacy 2>/dev/null || command -v iptables 2>/dev/null || true)
if [ -z "$IPT_BIN" ]; then
  echo "ERROR: iptables-legacy / iptables not found in PATH."
  exit 1
fi

echo "[2/7] Creating directories, configs, and flat-file databases..."
mkdir -p /etc/hotspot /www/hotspot/cgi-bin /www/hotspot-admin/cgi-bin
touch /etc/hotspot/vouchers.db /etc/hotspot/active.db /etc/hotspot/paused.db \
      /etc/hotspot/trx.db /etc/hotspot/emergency.db /etc/hotspot/windows.db /var/log/hotspot.log

cat << EOF > /etc/hotspot/portal.conf
HOTSPOT_IFACE="${HOTSPOT_IFACE}"
WIFI_NAME="${WIFI_NAME}"
BKASH_NUM="${BKASH_NUM}"
NAGAD_NUM="${NAGAD_NUM}"
WA_NUM="${WA_NUM}"
AUTO_SECRET="${AUTO_SECRET}"
IPT_BIN="${IPT_BIN}"
EOF

cat << EOF > /etc/hotspot-admin.conf
/:admin:${ADMIN_PASS}
EOF
chmod 600 /etc/hotspot-admin.conf

if [ ! -s /etc/hotspot/packs.db ]; then
  cat << 'EOF' > /etc/hotspot/packs.db
1d|1 Day|10 Tk|86400|10240|5120|2048|1|00:00-23:59
7d|7 Days|60 Tk|604800|20480|9216|15360|1|00:00-23:59
30d|30 Days|110 Tk|2592000|35840|20480|0|1|00:00-23:59
EOF
fi

echo "[3/7] Installing VirtualAP/Droidspaces/USB-Arsenal detectors & iptables-legacy engine..."
cat << 'EOF' > /etc/hotspot/get_iface.sh
#!/bin/sh
. /etc/hotspot/portal.conf 2>/dev/null
# 1. Explicit CLI / config override
if [ -n "$HOTSPOT_IFACE" ] && [ "$HOTSPOT_IFACE" != "auto" ] && ip link show "$HOTSPOT_IFACE" >/dev/null 2>&1; then
  echo "$HOTSPOT_IFACE"; exit 0
fi
# 2. Priority auto-detection: VirtualAP -> Droidspaces Gateway -> USB Arsenal Gateway
for cand in vaplan0 eth1 usb0; do
  if ip link show "$cand" >/dev/null 2>&1; then
    echo "$cand"; exit 0
  fi
done
# 3. UCI network fallback
for net in hotspot guest lan; do
  dev=$(uci -q get network.${net}.device 2>/dev/null)
  [ -z "$dev" ] && dev=$(uci -q get network.${net}.ifname 2>/dev/null)
  if [ -n "$dev" ] && ip link show "$dev" >/dev/null 2>&1; then
    echo "$dev"; exit 0
  fi
done
ip -4 route show 2>/dev/null | awk '/default/{next} /src/{print $3;exit}'
EOF

cat << 'EOF' > /etc/hotspot/get_ip.sh
#!/bin/sh
IFACE=$(/etc/hotspot/get_iface.sh 2>/dev/null)
IP=$(ip -4 addr show dev "$IFACE" 2>/dev/null | awk '/inet /{print $2}' | cut -d'/' -f1 | head -n 1)
[ -z "$IP" ] && IP=$(uci -q get network.lan.ipaddr 2>/dev/null | cut -d'/' -f1)
[ -z "$IP" ] && IP="10.90.10.80"
echo "$IP"
EOF
chmod +x /etc/hotspot/get_iface.sh /etc/hotspot/get_ip.sh

cat << 'EOF' > /etc/hotspot/init.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
IFACE=$(/etc/hotspot/get_iface.sh)
GW_IP=$(/etc/hotspot/get_ip.sh)
[ -z "$IFACE" ] && exit 1

# Enable IPv4 forwarding on Android kernel
echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

# Allow Buyer (:8080) and Admin (:8081) portals on hotspot interface in fw3 INPUT
$IPT -N HOTSPOT_INPUT 2>/dev/null || true
$IPT -F HOTSPOT_INPUT
$IPT -C INPUT -i "$IFACE" -j HOTSPOT_INPUT 2>/dev/null || \
  $IPT -I INPUT 1 -i "$IFACE" -j HOTSPOT_INPUT
$IPT -A HOTSPOT_INPUT -p tcp --dport 8080 -j ACCEPT
$IPT -A HOTSPOT_INPUT -p tcp --dport 8081 -j ACCEPT

# Captive Portal HTTP (80 -> 8080) redirection
$IPT -t nat -N HOTSPOT_PREROUTING 2>/dev/null || true
$IPT -t nat -F HOTSPOT_PREROUTING
$IPT -t nat -C PREROUTING -i "$IFACE" -j HOTSPOT_PREROUTING 2>/dev/null || \
  $IPT -t nat -I PREROUTING 1 -i "$IFACE" -j HOTSPOT_PREROUTING
$IPT -t nat -A HOTSPOT_PREROUTING -d "$GW_IP" -j RETURN
$IPT -t nat -A HOTSPOT_PREROUTING -p tcp --dport 80 -j REDIRECT --to-ports 8080

# Client Forwarding Gate (allow DNS + DHCP, drop unauthenticated traffic)
$IPT -N HOTSPOT_FORWARD 2>/dev/null || true
$IPT -F HOTSPOT_FORWARD
$IPT -C FORWARD -i "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || \
  $IPT -I FORWARD 1 -i "$IFACE" -j HOTSPOT_FORWARD
$IPT -C FORWARD -o "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || \
  $IPT -I FORWARD 1 -o "$IFACE" -j HOTSPOT_FORWARD

$IPT -A HOTSPOT_FORWARD -p udp --dport 53 -j ACCEPT
$IPT -A HOTSPOT_FORWARD -p tcp --dport 53 -j ACCEPT
$IPT -A HOTSPOT_FORWARD -p udp --sport 53 -j ACCEPT
$IPT -A HOTSPOT_FORWARD -p tcp --sport 53 -j ACCEPT
$IPT -A HOTSPOT_FORWARD -p udp --dport 67:68 -j ACCEPT
$IPT -A HOTSPOT_FORWARD -j DROP

# Optional HTB/SFQ QoS shaping (graceful no-op if stripped from Android kernel)
if command -v tc >/dev/null 2>&1; then
  tc qdisc del dev "$IFACE" root 2>/dev/null || true
  tc qdisc del dev "$IFACE" ingress 2>/dev/null || true
  tc qdisc add dev "$IFACE" root handle 1: htb default 999 2>/dev/null || true
  tc class add dev "$IFACE" parent 1: classid 1:1 htb rate 1000mbit ceil 1000mbit 2>/dev/null || true
  tc class add dev "$IFACE" parent 1:1 classid 1:999 htb rate 100mbit ceil 100mbit 2>/dev/null || true
  tc qdisc add dev "$IFACE" handle ffff: ingress 2>/dev/null || true
fi
EOF
chmod +x /etc/hotspot/init.sh

cat << 'EOF' > /etc/hotspot/restore.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
/etc/hotspot/init.sh >/dev/null 2>&1 || exit 0
IFACE=$(/etc/hotspot/get_iface.sh)
[ -z "$IFACE" ] && exit 0
NOW=$(date +%s)

# Restore active sessions
TMP="/tmp/active_boot.tmp"; : > "$TMP"
while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
  [ -z "$MAC" ] && continue
  PREV_USED="${PREV_USED:-0}"
  if [ "$NOW" -lt "$EXP" ]; then
    $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || \
      $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC" -j RETURN 2>/dev/null || true
    $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
      $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -j ACCEPT 2>/dev/null || true
    $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
      $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -j ACCEPT 2>/dev/null || true
    if command -v tc >/dev/null 2>&1; then
      [ "${DOWN:-0}" -gt 0 ] && tc class replace dev "$IFACE" parent 1:1 classid 1:$SLOT htb rate ${DOWN}kbit ceil ${DOWN}kbit 2>/dev/null || true
      [ "${DOWN:-0}" -gt 0 ] && tc qdisc replace dev "$IFACE" parent 1:$SLOT handle ${SLOT}: sfq perturb 10 2>/dev/null || true
      [ "${DOWN:-0}" -gt 0 ] && tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${IP}/32 flowid 1:$SLOT 2>/dev/null || true
      [ "${UP:-0}" -gt 0 ] && tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${IP}/32 police rate ${UP}kbit burst 64k drop flowid :1 2>/dev/null || true
    fi
    echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$TMP"
  fi
done < /etc/hotspot/active.db
mv "$TMP" /etc/hotspot/active.db

# Restore active emergency sessions
if [ -s /etc/hotspot/emergency.db ]; then
  ETMP="/tmp/emerg_boot.tmp"; : > "$ETMP"
  while IFS='|' read -r EMAC EEXP; do
    [ -z "$EMAC" ] && continue
    if [ "$NOW" -lt "$EEXP" ]; then
      EIP=$(awk -v m="$EMAC" 'tolower($4)==m && $1!=""{print $1;exit}' /proc/net/arp)
      if [ -n "$EIP" ]; then
        $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$EMAC" -m comment --comment "EMERG:${EMAC}" -j RETURN 2>/dev/null || true
        $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$EIP" -m mac --mac-source "$EMAC" -m comment --comment "EMERG:${EMAC}" -j ACCEPT 2>/dev/null || true
        $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$EIP" -m comment --comment "EMERG:${EMAC}" -j ACCEPT 2>/dev/null || true
      fi
      echo "${EMAC}|${EEXP}" >> "$ETMP"
    elif [ "$NOW" -lt $((EEXP + 86400)) ]; then
      echo "${EMAC}|${EEXP}" >> "$ETMP"
    fi
  done < /etc/hotspot/emergency.db
  mv "$ETMP" /etc/hotspot/emergency.db
fi
EOF
chmod +x /etc/hotspot/restore.sh

echo "[4/7] Installing CLI, cleanup cron, pause/resume, and backup tools..."
cat << 'EOF' > /etc/hotspot/bklg.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
case "$1" in
  log) shift; echo "$(date '+%Y-%m-%d %H:%M:%S') | $*" >> /var/log/hotspot.log ;;
  backup)
    OUT="/tmp/hotspot_bak_$(date +%Y%m%d_%H%M%S).tar.gz"
    tar -czf "$OUT" /etc/hotspot /etc/hotspot-admin.conf /etc/init.d/hotspot /etc/firewall.user 2>/dev/null
    echo "$OUT" ;;
esac
EOF
chmod +x /etc/hotspot/bklg.sh

cat << 'EOF' > /etc/hotspot/pause_ctl.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
ADB="/etc/hotspot/active.db"; PDB="/etc/hotspot/paused.db"
touch "$ADB" "$PDB"
IFACE=$(/etc/hotspot/get_iface.sh); [ -z "$IFACE" ] && exit 1
MODE="$1"; TARGET="$2"; [ -z "$TARGET" ] && exit 1
if [ "$MODE" = "pause" ]; then
  TMP="/tmp/act_p.tmp"; : > "$TMP"
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
    [ -z "$MAC" ] && continue
    PREV_USED="${PREV_USED:-0}"
    if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
      LIVE_B=$($IPT -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
      PREV_USED=$((PREV_USED + LIVE_B))
      $IPT -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
      $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$PDB"
    else
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$TMP"
    fi
  done < "$ADB"; mv "$TMP" "$ADB"
elif [ "$MODE" = "resume" ]; then
  TMP="/tmp/psd_r.tmp"; : > "$TMP"
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
    [ -z "$MAC" ] && continue
    PREV_USED="${PREV_USED:-0}"
    if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
      $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
      $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$ADB"
    else
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$TMP"
    fi
  done < "$PDB"; mv "$TMP" "$PDB"
fi
EOF
chmod +x /etc/hotspot/pause_ctl.sh

cat << 'EOF' > /etc/hotspot/cleanup.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
ADB="/etc/hotspot/active.db"; WDB="/etc/hotspot/windows.db"; TDB="/etc/hotspot/trx.db"; EDB="/etc/hotspot/emergency.db"
touch "$ADB" "$WDB" "$TDB" "$EDB"
IFACE=$(/etc/hotspot/get_iface.sh); [ -z "$IFACE" ] && exit 0
NOW=$(date +%s); CUR_HHMM=$(date +%H%M)
TMP="/tmp/active.tmp"; : > "$TMP"

while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
  [ -z "$MAC" ] && continue
  PREV_USED="${PREV_USED:-0}"
  MAC_L=$(echo "$MAC" | tr 'A-F' 'a-f')
  CUR_IP=$(awk -v m="$MAC_L" 'tolower($4)==m && $1!=""{print $1;exit}' /proc/net/arp)
  [ -z "$CUR_IP" ] && CUR_IP=$(awk -v m="$MAC_L" 'tolower($2)==m{print $3;exit}' /tmp/dhcp.leases 2>/dev/null)
  [ -z "$CUR_IP" ] && CUR_IP="$IP"

  LIVE_B=$($IPT -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
  USED=$((PREV_USED + LIVE_B))

  if [ "$CUR_IP" != "$IP" ]; then
    PREV_USED="$USED"
    $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CUR_IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CUR_IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    if command -v tc >/dev/null 2>&1; then
      tc filter replace dev "$IFACE" protocol ip parent 1: prio "$SLOT" u32 match ip dst "${CUR_IP}/32" flowid 1:"$SLOT" 2>/dev/null || true
      tc filter replace dev "$IFACE" parent ffff: protocol ip prio "$SLOT" u32 match ip src "${CUR_IP}/32" police rate "${UP}"kbit burst 64k drop flowid :1 2>/dev/null || true
    fi
    IP="$CUR_IP"
  fi

  EXPIRED=0
  [ "$NOW" -ge "$EXP" ] && EXPIRED=1
  [ "$QBYTES" -gt 0 ] && [ "$USED" -ge "$QBYTES" ] && EXPIRED=1

  WIN=$(awk -F'|' -v c="$CODE" '$1==c{print $2;exit}' "$WDB" 2>/dev/null)
  OUTSIDE=0
  if [ -n "$WIN" ] && [ "$WIN" != "00:00-23:59" ]; then
    ST_H=$(echo "$WIN" | cut -d'-' -f1 | tr -d ':'); EN_H=$(echo "$WIN" | cut -d'-' -f2 | tr -d ':')
    if [ "$ST_H" -le "$EN_H" ]; then
      { [ "$CUR_HHMM" -lt "$ST_H" ] || [ "$CUR_HHMM" -gt "$EN_H" ]; } && OUTSIDE=1
    else
      { [ "$CUR_HHMM" -lt "$ST_H" ] && [ "$CUR_HHMM" -gt "$EN_H" ]; } && OUTSIDE=1
    fi
  fi

  if [ "$EXPIRED" -eq 1 ]; then
    $IPT -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    if command -v tc >/dev/null 2>&1; then
      tc filter del dev "$IFACE" parent 1: prio "$SLOT" 2>/dev/null || true
      tc class del dev "$IFACE" classid 1:"$SLOT" 2>/dev/null || true
      tc filter del dev "$IFACE" parent ffff: protocol ip prio "$SLOT" 2>/dev/null || true
    fi
    sed -i "/^${CODE}|/d" "$WDB" 2>/dev/null || true
    /etc/hotspot/bklg.sh log "EXPIRED $CODE ($MAC_L) used=${USED}B"
  elif [ "$OUTSIDE" -eq 1 ]; then
    PREV_USED="$USED"
    $IPT -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    echo "${SLOT}|${MAC_L}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$TMP"
  else
    $IPT -t nat -C HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || \
      $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    $IPT -C HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
      $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    $IPT -C HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
      $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    echo "${SLOT}|${MAC_L}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED}" >> "$TMP"
  fi
done < "$ADB"; mv "$TMP" "$ADB"

# Cleanup expired emergency sessions
ETMP="/tmp/emerg_c.tmp"; : > "$ETMP"
while IFS='|' read -r EMAC EEXP; do
  [ -z "$EMAC" ] && continue
  if [ "$NOW" -ge "$EEXP" ]; then
    EIP=$(awk -v m="$EMAC" 'tolower($4)==m && $1!=""{print $1;exit}' /proc/net/arp)
    $IPT -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$EMAC" -m comment --comment "EMERG:${EMAC}" -j RETURN 2>/dev/null || true
    [ -n "$EIP" ] && $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$EIP" -m mac --mac-source "$EMAC" -m comment --comment "EMERG:${EMAC}" -j ACCEPT 2>/dev/null || true
    [ -n "$EIP" ] && $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$EIP" -m comment --comment "EMERG:${EMAC}" -j ACCEPT 2>/dev/null || true
  fi
  [ "$NOW" -lt $((EEXP + 86400)) ] && echo "${EMAC}|${EEXP}" >> "$ETMP"
done < "$EDB"; mv "$ETMP" "$EDB"

CUT=$((NOW - 604800))
awk -F'|' -v c="$CUT" '$8=="PENDING" || $2 >= c' "$TDB" > /tmp/trx_p.tmp && mv /tmp/trx_p.tmp "$TDB"
LOGSZ=$(wc -c < /var/log/hotspot.log 2>/dev/null || echo 0)
[ "$LOGSZ" -gt 204800 ] && tail -n 200 /var/log/hotspot.log > /tmp/hlog.tmp && mv /tmp/hlog.tmp /var/log/hotspot.log
EOF
chmod +x /etc/hotspot/cleanup.sh

cat << 'EOF' > /usr/bin/hotspot
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
VDB="/etc/hotspot/vouchers.db"; ADB="/etc/hotspot/active.db"; PDB="/etc/hotspot/packs.db"
IFACE=$(/etc/hotspot/get_iface.sh)

case "$1" in
  gen)
    PACK="$2"; COUNT="${3:-1}"; DEVS=1; WIN="00:00-23:59"
    if [ "$PACK" = "custom" ]; then
      SEC="${4:-86400}"; DOWN="${5:-5120}"; UP="${6:-2048}"; QUOTA_MB="${7:-0}"; DEVS="${8:-1}"; WIN="${9:-00:00-23:59}"
    else
      PROW=$(grep "^${PACK}|" "$PDB" 2>/dev/null | head -n 1)
      [ -z "$PROW" ] && { echo "Unknown pack: $PACK (available: $(cut -d'|' -f1 "$PDB" | tr '\n' ' '))"; exit 1; }
      SEC=$(echo "$PROW" | cut -d'|' -f4)
      DOWN=$(echo "$PROW" | cut -d'|' -f5)
      UP=$(echo "$PROW" | cut -d'|' -f6)
      QUOTA_MB=$(echo "$PROW" | cut -d'|' -f7)
      DEVS=$(echo "$PROW" | cut -d'|' -f8)
      WIN=$(echo "$PROW" | cut -d'|' -f9)
    fi
    QBYTES=$((QUOTA_MB * 1048576))
    NOW=$(date +%s)
    i=0
    while [ "$i" -lt "$COUNT" ]; do
      CODE=$(head -c 16 /dev/urandom | tr -dc 'A-HJ-NP-Z2-9' | head -c 6)
      [ ${#CODE} -lt 6 ] && continue
      grep -q "^${CODE}|" "$VDB" 2>/dev/null && continue
      echo "${CODE}|${PACK}|${SEC}|${QBYTES}|${DOWN}|${UP}|${DEVS}|${WIN}|${NOW}" >> "$VDB"
      echo "$CODE"
      i=$((i + 1))
    done
    ;;
  status)
    GW_IP=$(/etc/hotspot/get_ip.sh)
    echo "Interface : ${IFACE} (${GW_IP})"
    echo "Backend   : ${IPT}"
    echo "--- Active Sessions ---"
    NOW=$(date +%s)
    while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
      [ -z "$MAC" ] && continue
      LIVE_B=$($IPT -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
      USED_MB=$(( (${PREV_USED:-0} + LIVE_B) / 1048576 ))
      REM_MIN=$(( (EXP - NOW) / 60 ))
      echo "Code: $CODE | MAC: $MAC | IP: $IP | Used: ${USED_MB}MB | Rem: ${REM_MIN}m | Speed: ${DOWN}/${UP}k"
    done < "$ADB"
    echo "Unused Vouchers: $(wc -l < "$VDB" 2>/dev/null || echo 0) | Pending TrxIDs: $(grep -c '|PENDING|' /etc/hotspot/trx.db 2>/dev/null || echo 0)"
    ;;
  kick)
    TARGET="$2"; [ -z "$TARGET" ] && { echo "Usage: hotspot kick <CODE|MAC>"; exit 1; }
    TMP="/tmp/act_k.tmp"; : > "$TMP"
    while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
      [ -z "$MAC" ] && continue
      if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
        $IPT -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
        $IPT -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
        $IPT -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
        if command -v tc >/dev/null 2>&1; then
          tc filter del dev "$IFACE" parent 1: prio "$SLOT" 2>/dev/null || true
          tc class del dev "$IFACE" classid 1:"$SLOT" 2>/dev/null || true
          tc filter del dev "$IFACE" parent ffff: protocol ip prio "$SLOT" 2>/dev/null || true
        fi
        /etc/hotspot/bklg.sh log "KICKED $TARGET"
        echo "Kicked: $TARGET"
      else
        echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|${PREV_USED:-0}" >> "$TMP"
      fi
    done < "$ADB"; mv "$TMP" "$ADB"
    ;;
  pause) /etc/hotspot/pause_ctl.sh pause "$2"; echo "Paused: $2" ;;
  resume) /etc/hotspot/pause_ctl.sh resume "$2"; echo "Resumed: $2" ;;
  backup) /etc/hotspot/bklg.sh backup ;;
  restart)
    /etc/hotspot/restore.sh
    /etc/init.d/uhttpd restart >/dev/null 2>&1 || true
    echo "Hotspot restarted on $(/etc/hotspot/get_iface.sh) ($(/etc/hotspot/get_ip.sh))"
    ;;
  *)
    echo "Usage: hotspot {gen|status|kick|pause|resume|backup|restart}"
    exit 1 ;;
esac
EOF
chmod +x /usr/bin/hotspot

echo "[5/7] Installing Buyer Captive Portal (:8080)..."
cat << 'EOF' > /www/hotspot/index.html
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="0;url=/cgi-bin/login.sh"></head>
<body><script>location.replace('/cgi-bin/login.sh');</script></body></html>
EOF

cat << 'EOF' > /www/hotspot/cgi-bin/login.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
GW_IP=$(/etc/hotspot/get_ip.sh)
CLIENT_IP="${REMOTE_ADDR}"
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC="unknown"

MSG=$(echo "$QUERY_STRING" | sed -n 's/.*msg=\([^&]*\).*/\1/p' | awk '{gsub(/\+/," ");while(match($0,/%[0-9A-Fa-f][0-9A-Fa-f]/)){c=sprintf("%c",strtonum("0x"substr($0,RSTART+1,2)));$0=substr($0,1,RSTART-1) c substr($0,RSTART+3)}print}')
ERR=$(echo "$QUERY_STRING" | sed -n 's/.*err=\([^&]*\).*/\1/p' | awk '{gsub(/\+/," ");while(match($0,/%[0-9A-Fa-f][0-9A-Fa-f]/)){c=sprintf("%c",strtonum("0x"substr($0,RSTART+1,2)));$0=substr($0,1,RSTART-1) c substr($0,RSTART+3)}print}')

NOW=$(date +%s)
ACT_ROW=$(grep "|${CLIENT_MAC}|" /etc/hotspot/active.db 2>/dev/null | head -n 1)
PSD_ROW=$(grep "|${CLIENT_MAC}|" /etc/hotspot/paused.db 2>/dev/null | head -n 1)
PEND_TRX=$(awk -F'|' -v m="$CLIENT_MAC" '$5==m && $8=="PENDING"{print $1;exit}' /etc/hotspot/trx.db 2>/dev/null)

echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store, no-cache, must-revalidate"
echo ""
cat << HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<title>${WIFI_NAME} - Wi-Fi Login</title>
<style>
*{box-sizing:border-box;margin:0;padding:0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
body{background:#0b1120;color:#f1f5f9;min-height:100vh;padding:16px;display:flex;justify-content:center}
.wrap{width:100%;max-width:440px}
.card{background:#1e293b;border:1px solid #334155;border-radius:16px;padding:18px;margin-bottom:14px;box-shadow:0 10px 25px rgba(0,0,0,.35)}
h1{font-size:1.35rem;text-align:center;color:#38bdf8;margin-bottom:4px}
.sub{text-align:center;font-size:.82rem;color:#94a3b8;margin-bottom:12px}
.badge{display:inline-block;background:#0f172a;border:1px solid #334155;padding:4px 10px;border-radius:99px;font-size:.75rem;color:#cbd5e1}
.alert{padding:10px 12px;border-radius:10px;font-size:.85rem;margin-bottom:12px}
.ok{background:#064e3b;border:1px solid #10b981;color:#a7f3d0}
.bad{background:#7f1d1d;border:1px solid #ef4444;color:#fecaca}
label{display:block;font-size:.8rem;color:#cbd5e1;margin:8px 0 4px}
input,select{width:100%;padding:11px 12px;border-radius:10px;border:1px solid #475569;background:#0f172a;color:#fff;font-size:.95rem}
.btn{width:100%;padding:12px;border:none;border-radius:10px;font-weight:700;font-size:.95rem;cursor:pointer;margin-top:10px}
.btn-pri{background:linear-gradient(135deg,#0284c7,#2563eb);color:#fff}
.btn-grn{background:linear-gradient(135deg,#059669,#10b981);color:#fff}
.btn-sec{background:#334155;color:#e2e8f0;font-size:.85rem;padding:9px}
.packs{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin:10px 0}
.pk{background:#0f172a;border:1px solid #334155;border-radius:12px;padding:10px 6px;text-align:center}
.pk b{display:block;color:#38bdf8;font-size:.95rem}
.pk span{display:block;font-size:.85rem;color:#10b981;font-weight:700;margin:2px 0}
.pk small{font-size:.7rem;color:#94a3b8}
.paybox{background:#0f172a;border-radius:10px;padding:10px;font-size:.82rem;line-height:1.5;margin:8px 0;border:1px dashed #475569}
.row{display:flex;justify-content:space-between;align-items:center;margin:4px 0}
.copy{background:#1e293b;border:1px solid #475569;color:#38bdf8;padding:2px 8px;border-radius:6px;font-size:.75rem;cursor:pointer}
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>${WIFI_NAME}</h1>
    <div class="sub">High-Speed Wi-Fi Portal &bull; <span class="badge">${CLIENT_IP} | ${CLIENT_MAC}</span></div>
HTML

[ -n "$MSG" ] && echo "<div class='alert ok'>${MSG}</div>"
[ -n "$ERR" ] && echo "<div class='alert bad'>${ERR}</div>"

if [ -n "$ACT_ROW" ]; then
  ACODE=$(echo "$ACT_ROW" | cut -d'|' -f8)
  AEXP=$(echo "$ACT_ROW" | cut -d'|' -f4)
  AQB=$(echo "$ACT_ROW" | cut -d'|' -f7)
  APREV=$(echo "$ACT_ROW" | cut -d'|' -f9)
  LIVE_B=$($IPT -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${ACODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
  USED_MB=$(( (${APREV:-0} + LIVE_B) / 1048576 ))
  REM_SEC=$((AEXP - NOW))
  [ "$REM_SEC" -lt 0 ] && REM_SEC=0
  REM_H=$((REM_SEC / 3600)); REM_M=$(((REM_SEC % 3600) / 60))
  Q_TXT="Unlimited"
  [ "${AQB:-0}" -gt 0 ] && Q_TXT="$((AQB / 1048576)) MB"
  cat << HTML
    <div class="alert ok">
      <b>Connected!</b> Active Voucher: <code>${ACODE}</code><br>
      Time Left: <b>${REM_H}h ${REM_M}m</b> &bull; Used: <b>${USED_MB} MB / ${Q_TXT}</b>
    </div>
HTML
elif [ -n "$PSD_ROW" ]; then
  echo "<div class='alert bad'><b>Session Paused</b> by admin. Contact support to resume.</div>"
elif [ -n "$PEND_TRX" ]; then
  cat << HTML
    <div class="alert ok">
      Payment TrxID <code>${PEND_TRX}</code> is awaiting approval...<br>
      <small>Auto-checking every 4 seconds. Your internet will start automatically.</small>
    </div>
    <script>setInterval(()=>fetch('/cgi-bin/status_me.sh').then(r=>r.text()).then(t=>{if(t.trim()==='ACTIVE')location.reload();}),4000);</script>
HTML
fi

cat << HTML
    <form method="GET" action="/cgi-bin/activate.sh">
      <label>Enter Voucher Code</label>
      <input type="text" name="code" placeholder="e.g. A7K9P2" maxlength="12" style="text-transform:uppercase;letter-spacing:2px;font-weight:700" required>
      <button class="btn btn-pri" type="submit">Connect Now</button>
    </form>
  </div>

  <div class="card">
    <h2 style="font-size:1.05rem;margin-bottom:6px;color:#f8fafc">Buy Internet Package</h2>
    <div class="packs">
HTML

while IFS='|' read -r PID PNAME PPRICE PSEC PDOWN PUP PQMB PDEVS PWIN; do
  [ -z "$PID" ] && continue
  QSTR="Unlimited"; [ "${PQMB:-0}" -gt 0 ] && QSTR="${PQMB} MB"
  echo "<div class='pk'><b>${PNAME}</b><span>${PPRICE}</span><small>${QSTR}</small></div>"
done < /etc/hotspot/packs.db

cat << HTML
    </div>
    <div class="paybox">
      <div class="row"><span>bKash Send Money: <b>${BKASH_NUM}</b></span><button type="button" class="copy" onclick="navigator.clipboard.writeText('${BKASH_NUM}')">Copy</button></div>
      <div class="row"><span>Nagad Send Money: <b>${NAGAD_NUM}</b></span><button type="button" class="copy" onclick="navigator.clipboard.writeText('${NAGAD_NUM}')">Copy</button></div>
    </div>
    <form method="GET" action="/cgi-bin/submit_trx.sh">
      <label>Select Package</label>
      <select name="pack">
HTML

while IFS='|' read -r PID PNAME PPRICE PSEC PDOWN PUP PQMB PDEVS PWIN; do
  [ -z "$PID" ] && continue
  echo "<option value='${PID}'>${PNAME} - ${PPRICE}</option>"
done < /etc/hotspot/packs.db

cat << HTML
      </select>
      <label>Payment Method</label>
      <select name="method"><option value="bKash">bKash</option><option value="Nagad">Nagad</option></select>
      <label>Transaction ID (TrxID)</label>
      <input type="text" name="trxid" placeholder="e.g. BHG72K91X" required>
      <label>Your Sender Number (Optional)</label>
      <input type="text" name="phone" placeholder="01XXXXXXXXX">
      <button class="btn btn-grn" type="submit">Submit Payment &amp; Activate</button>
    </form>
  </div>

  <div class="card" style="text-align:center">
    <form method="GET" action="/cgi-bin/emergency.sh" style="margin-bottom:8px">
      <button class="btn btn-sec" type="submit">10-Minute Free Emergency Access</button>
    </form>
    <a href="https://wa.me/${WA_NUM}" style="color:#38bdf8;font-size:.85rem;text-decoration:none">Need Help? Chat on WhatsApp</a>
  </div>
</div>
</body></html>
HTML
EOF
chmod +x /www/hotspot/cgi-bin/login.sh

cat << 'EOF' > /www/hotspot/cgi-bin/activate.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
VDB="/etc/hotspot/vouchers.db"; ADB="/etc/hotspot/active.db"; WDB="/etc/hotspot/windows.db"
IFACE=$(/etc/hotspot/get_iface.sh)
CLIENT_IP="${REMOTE_ADDR}"
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)

CODE=$(echo "$QUERY_STRING" | sed -n 's/.*code=\([^&]*\).*/\1/p' | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')
redir() {
  echo "Status: 302 Found"
  echo "Location: /cgi-bin/login.sh?$1"
  echo ""
  exit 0
}

[ -z "$CODE" ] && redir "err=Enter+a+valid+voucher+code"
[ -z "$CLIENT_MAC" ] && redir "err=MAC+not+detected.+Reconnect+Wi-Fi"

VROW=$(grep "^${CODE}|" "$VDB" 2>/dev/null | head -n 1)
[ -z "$VROW" ] && redir "err=Invalid+or+already+used+voucher"

SEC=$(echo "$VROW" | cut -d'|' -f3)
QBYTES=$(echo "$VROW" | cut -d'|' -f4)
DOWN=$(echo "$VROW" | cut -d'|' -f5)
UP=$(echo "$VROW" | cut -d'|' -f6)
DEVS=$(echo "$VROW" | cut -d'|' -f7)
WIN=$(echo "$VROW" | cut -d'|' -f8)

# Remove any existing session for this MAC first
if grep -q "|${CLIENT_MAC}|" "$ADB" 2>/dev/null; then
  OLD_CODE=$(grep "|${CLIENT_MAC}|" "$ADB" | head -n 1 | cut -d'|' -f8)
  /usr/bin/hotspot kick "$OLD_CODE" >/dev/null 2>&1 || true
fi

# Find free tc slot (10..990)
SLOT=10
while [ "$SLOT" -lt 990 ]; do
  grep -q "^${SLOT}|" "$ADB" 2>/dev/null || break
  SLOT=$((SLOT + 1))
done

NOW=$(date +%s)
EXP=$((NOW + SEC))

$IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || \
  $IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -j RETURN 2>/dev/null || true
$IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
  $IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -j ACCEPT 2>/dev/null || true
$IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || \
  $IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -j ACCEPT 2>/dev/null || true

if command -v tc >/dev/null 2>&1; then
  [ "${DOWN:-0}" -gt 0 ] && tc class replace dev "$IFACE" parent 1:1 classid 1:$SLOT htb rate ${DOWN}kbit ceil ${DOWN}kbit 2>/dev/null || true
  [ "${DOWN:-0}" -gt 0 ] && tc qdisc replace dev "$IFACE" parent 1:$SLOT handle ${SLOT}: sfq perturb 10 2>/dev/null || true
  [ "${DOWN:-0}" -gt 0 ] && tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${CLIENT_IP}/32 flowid 1:$SLOT 2>/dev/null || true
  [ "${UP:-0}" -gt 0 ] && tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${CLIENT_IP}/32 police rate ${UP}kbit burst 64k drop flowid :1 2>/dev/null || true
fi

echo "${SLOT}|${CLIENT_MAC}|${CLIENT_IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}|0" >> "$ADB"
[ -n "$WIN" ] && [ "$WIN" != "00:00-23:59" ] && echo "${CODE}|${WIN}" >> "$WDB"

# Consume voucher (single-use default)
sed -i "/^${CODE}|/d" "$VDB" 2>/dev/null || true
/etc/hotspot/bklg.sh log "ACTIVATED $CODE on $CLIENT_MAC ($CLIENT_IP)"
redir "msg=Internet+Activated!+Voucher+${CODE}+is+now+live."
EOF
chmod +x /www/hotspot/cgi-bin/activate.sh

cat << 'EOF' > /www/hotspot/cgi-bin/submit_trx.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
TDB="/etc/hotspot/trx.db"
CLIENT_IP="${REMOTE_ADDR}"
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC="unknown"

PACK=$(echo "$QUERY_STRING" | sed -n 's/.*pack=\([^&]*\).*/\1/p' | tr -cd 'a-zA-Z0-9_-')
METHOD=$(echo "$QUERY_STRING" | sed -n 's/.*method=\([^&]*\).*/\1/p' | tr -cd 'a-zA-Z0-9')
TRXID=$(echo "$QUERY_STRING" | sed -n 's/.*trxid=\([^&]*\).*/\1/p' | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')
PHONE=$(echo "$QUERY_STRING" | sed -n 's/.*phone=\([^&]*\).*/\1/p' | tr -cd '0-9+')

redir() {
  echo "Status: 302 Found"
  echo "Location: /cgi-bin/login.sh?$1"
  echo ""
  exit 0
}

[ -z "$TRXID" ] && redir "err=Transaction+ID+is+required"
grep -q "^${TRXID}|" "$TDB" 2>/dev/null && redir "err=This+TrxID+was+already+submitted"

NOW=$(date +%s)
echo "${TRXID}|${NOW}|${METHOD}|${PACK}|${CLIENT_MAC}|${CLIENT_IP}|${PHONE}|PENDING|-" >> "$TDB"
/etc/hotspot/bklg.sh log "TRX_SUBMIT $TRXID ($METHOD $PACK) from $CLIENT_MAC ($CLIENT_IP)"
redir "msg=TrxID+${TRXID}+submitted.+Stay+on+this+page+for+auto-activation."
EOF
chmod +x /www/hotspot/cgi-bin/submit_trx.sh

cat << 'EOF' > /www/hotspot/cgi-bin/emergency.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
EDB="/etc/hotspot/emergency.db"
IFACE=$(/etc/hotspot/get_iface.sh)
CLIENT_IP="${REMOTE_ADDR}"
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)

redir() {
  echo "Status: 302 Found"
  echo "Location: /cgi-bin/login.sh?$1"
  echo ""
  exit 0
}

[ -z "$CLIENT_MAC" ] && redir "err=Unable+to+detect+device+MAC"
NOW=$(date +%s)
LAST=$(awk -F'|' -v m="$CLIENT_MAC" '$1==m{print $2;exit}' "$EDB" 2>/dev/null)
if [ -n "$LAST" ] && [ "$NOW" -lt $((LAST + 86400)) ]; then
  redir "err=Emergency+access+already+used+in+the+last+24+hours"
fi

sed -i "/^${CLIENT_MAC}|/d" "$EDB" 2>/dev/null || true
EEXP=$((NOW + 600))
echo "${CLIENT_MAC}|${EEXP}" >> "$EDB"

$IPT -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "EMERG:${CLIENT_MAC}" -j RETURN 2>/dev/null || true
$IPT -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "EMERG:${CLIENT_MAC}" -j ACCEPT 2>/dev/null || true
$IPT -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "EMERG:${CLIENT_MAC}" -j ACCEPT 2>/dev/null || true

/etc/hotspot/bklg.sh log "EMERGENCY 10m granted to $CLIENT_MAC ($CLIENT_IP)"
redir "msg=10-Minute+Emergency+Access+Activated!"
EOF
chmod +x /www/hotspot/cgi-bin/emergency.sh

cat << 'EOF' > /www/hotspot/cgi-bin/status_me.sh
#!/bin/sh
CLIENT_IP="${REMOTE_ADDR}"
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip{print tolower($4);exit}' /proc/net/arp)
echo "Content-Type: text/plain"
echo "Cache-Control: no-store"
echo ""
if [ -n "$CLIENT_MAC" ] && grep -q "|${CLIENT_MAC}|" /etc/hotspot/active.db 2>/dev/null; then
  echo "ACTIVE"
else
  echo "WAITING"
fi
EOF
chmod +x /www/hotspot/cgi-bin/status_me.sh

echo "[6/7] Installing Admin Dashboard (:8081) & SMS Auto-Approve Webhook..."
cat << 'EOF' > /www/hotspot-admin/index.html
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="0;url=/cgi-bin/admin.sh"></head>
<body><script>location.replace('/cgi-bin/admin.sh');</script></body></html>
EOF

cat << 'EOF' > /www/hotspot-admin/cgi-bin/admin.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
ADB="/etc/hotspot/active.db"; PDB="/etc/hotspot/paused.db"; VDB="/etc/hotspot/vouchers.db"; TDB="/etc/hotspot/trx.db"; WDB="/etc/hotspot/windows.db"
IFACE=$(/etc/hotspot/get_iface.sh); GW_IP=$(/etc/hotspot/get_ip.sh)

ACT=$(echo "$QUERY_STRING" | sed -n 's/.*act=\([^&]*\).*/\1/p')
TARGET=$(echo "$QUERY_STRING" | sed -n 's/.*target=\([^&]*\).*/\1/p' | tr -cd 'a-zA-Z0-9:_-')
NOTICE=""

if [ "$ACT" = "approve" ] && [ -n "$TARGET" ]; then
  TROW=$(grep "^${TARGET}|" "$TDB" 2>/dev/null | head -n 1)
  if [ -n "$TROW" ]; then
    PACK=$(echo "$TROW" | cut -d'|' -f4)
    TMAC=$(echo "$TROW" | cut -d'|' -f5)
    TIP=$(echo "$TROW" | cut -d'|' -f6)
    CODE=$(/usr/bin/hotspot gen "$PACK" 1 | head -n 1)
    if [ -n "$CODE" ] && [ "$TMAC" != "unknown" ] && [ -n "$TIP" ]; then
      REMOTE_ADDR="$TIP" QUERY_STRING="code=${CODE}" /www/hotspot/cgi-bin/activate.sh >/dev/null 2>&1 || true
    fi
    awk -F'|' -v id="$TARGET" -v c="$CODE" 'BEGIN{OFS="|"} $1==id{$8="APPROVED";$9=c} {print}' "$TDB" > /tmp/trx_a.tmp && mv /tmp/trx_a.tmp "$TDB"
    NOTICE="Approved ${TARGET} -> Voucher ${CODE}"
  fi
elif [ "$ACT" = "reject" ] && [ -n "$TARGET" ]; then
  awk -F'|' -v id="$TARGET" 'BEGIN{OFS="|"} $1==id{$8="REJECTED"} {print}' "$TDB" > /tmp/trx_r.tmp && mv /tmp/trx_r.tmp "$TDB"
  NOTICE="Rejected TrxID ${TARGET}"
elif [ "$ACT" = "kick" ] && [ -n "$TARGET" ]; then
  /usr/bin/hotspot kick "$TARGET" >/dev/null 2>&1
  NOTICE="Kicked ${TARGET}"
elif [ "$ACT" = "pause" ] && [ -n "$TARGET" ]; then
  /usr/bin/hotspot pause "$TARGET" >/dev/null 2>&1
  NOTICE="Paused ${TARGET}"
elif [ "$ACT" = "resume" ] && [ -n "$TARGET" ]; then
  /usr/bin/hotspot resume "$TARGET" >/dev/null 2>&1
  NOTICE="Resumed ${TARGET}"
elif [ "$ACT" = "gen" ]; then
  GPACK=$(echo "$QUERY_STRING" | sed -n 's/.*pack=\([^&]*\).*/\1/p' | tr -cd 'a-zA-Z0-9_-')
  GCNT=$(echo "$QUERY_STRING" | sed -n 's/.*cnt=\([^&]*\).*/\1/p' | tr -cd '0-9')
  [ -z "$GCNT" ] && GCNT=1
  CODES=$(/usr/bin/hotspot gen "$GPACK" "$GCNT" | tr '\n' ' ')
  NOTICE="Generated (${GPACK}): ${CODES}"
elif [ "$ACT" = "restart" ]; then
  /etc/hotspot/restore.sh >/dev/null 2>&1
  NOTICE="Firewall & rules reloaded on ${IFACE}"
fi

echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
cat << HTML
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${WIFI_NAME} - Admin</title>
<style>
*{box-sizing:border-box;margin:0;padding:0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
body{background:#090d16;color:#e2e8f0;padding:14px}
.wrap{max-width:920px;margin:0 auto}
.card{background:#131b2e;border:1px solid #26334d;border-radius:14px;padding:16px;margin-bottom:14px}
h1{font-size:1.25rem;color:#38bdf8}
.meta{font-size:.8rem;color:#94a3b8;margin-top:4px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(130px,1fr));gap:10px;margin:12px 0}
.stat{background:#0b1120;border:1px solid #26334d;border-radius:10px;padding:12px;text-align:center}
.stat b{display:block;font-size:1.35rem;color:#38bdf8}
.stat span{font-size:.75rem;color:#94a3b8}
table{width:100%;border-collapse:collapse;font-size:.82rem;margin-top:8px}
th,td{padding:8px 6px;border-bottom:1px solid #26334d;text-align:left}
th{color:#94a3b8;font-weight:600}
.btn{display:inline-block;padding:5px 10px;border-radius:7px;text-decoration:none;font-size:.75rem;font-weight:600;border:none;cursor:pointer;color:#fff}
.bg{background:#059669}.br{background:#dc2626}.by{background:#d97706}.bb{background:#2563eb}
input,select{padding:8px 10px;border-radius:8px;border:1px solid #334155;background:#0b1120;color:#fff;font-size:.85rem}
.note{background:#064e3b;border:1px solid #10b981;color:#a7f3d0;padding:10px;border-radius:10px;margin-bottom:12px;font-size:.85rem}
</style></head><body><div class="wrap">
  <div class="card">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px">
      <div><h1>${WIFI_NAME} &mdash; Admin Dashboard</h1><div class="meta">Interface: <b>${IFACE}</b> (${GW_IP}) &bull; Engine: <b>iptables-legacy + fw3</b></div></div>
      <a class="btn bb" href="?act=restart">Reload Firewall</a>
    </div>
    <div class="grid">
      <div class="stat"><b>$(wc -l < "$ADB" 2>/dev/null || echo 0)</b><span>Active Users</span></div>
      <div class="stat"><b>$(grep -c '|PENDING|' "$TDB" 2>/dev/null || echo 0)</b><span>Pending TrxID</span></div>
      <div class="stat"><b>$(wc -l < "$VDB" 2>/dev/null || echo 0)</b><span>Unused Vouchers</span></div>
      <div class="stat"><b>$(wc -l < "$PDB" 2>/dev/null || echo 0)</b><span>Paused Users</span></div>
    </div>
  </div>
HTML

[ -n "$NOTICE" ] && echo "<div class='note'>${NOTICE}</div>"

cat << HTML
  <div class="card">
    <h2 style="font-size:1rem;margin-bottom:8px">Quick Generate Vouchers</h2>
    <form method="GET" action="/cgi-bin/admin.sh" style="display:flex;gap:8px;flex-wrap:wrap">
      <input type="hidden" name="act" value="gen">
      <select name="pack">
HTML
while IFS='|' read -r PID PNAME PPRICE REST; do
  [ -z "$PID" ] && continue
  echo "<option value='${PID}'>${PNAME} (${PPRICE})</option>"
done < /etc/hotspot/packs.db
cat << HTML
      </select>
      <input type="number" name="cnt" value="5" min="1" max="50" style="width:80px">
      <button class="btn bb" type="submit" style="padding:8px 14px">Generate</button>
    </form>
    <div style="margin-top:10px;font-size:.8rem;color:#94a3b8">Latest Unused Codes: <b style="color:#f8fafc">$(tail -n 15 "$VDB" | cut -d'|' -f1 | tr '\n' ' ')</b></div>
  </div>

  <div class="card">
    <h2 style="font-size:1rem">Pending bKash / Nagad Payments</h2>
    <table><tr><th>TrxID</th><th>Method</th><th>Pack</th><th>Client</th><th>Phone</th><th>Action</th></tr>
HTML

grep '|PENDING|' "$TDB" 2>/dev/null | while IFS='|' read -r TID TTS TMETH TPACK TMAC TIP TPHONE TSTAT TCODE; do
  echo "<tr><td><b>${TID}</b></td><td>${TMETH}</td><td>${TPACK}</td><td>${TIP}<br><small>${TMAC}</small></td><td>${TPHONE}</td><td><a class='btn bg' href='?act=approve&target=${TID}'>Approve</a> <a class='btn br' href='?act=reject&target=${TID}'>Reject</a></td></tr>"
done

cat << HTML
    </table>
  </div>

  <div class="card">
    <h2 style="font-size:1rem">Active Sessions</h2>
    <table><tr><th>Code</th><th>Device</th><th>Used / Quota</th><th>Left</th><th>Action</th></tr>
HTML

NOW=$(date +%s)
while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
  [ -z "$MAC" ] && continue
  LIVE_B=$($IPT -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
  USED_MB=$(( (${PREV_USED:-0} + LIVE_B) / 1048576 ))
  Q_MB="Unl"; [ "${QBYTES:-0}" -gt 0 ] && Q_MB="$((QBYTES / 1048576))MB"
  REM_M=$(( (EXP - NOW) / 60 ))
  echo "<tr><td><b>${CODE}</b></td><td>${IP}<br><small>${MAC}</small></td><td>${USED_MB}MB / ${Q_MB}</td><td>${REM_M}m</td><td><a class='btn by' href='?act=pause&target=${CODE}'>Pause</a> <a class='btn br' href='?act=kick&target=${CODE}'>Kick</a></td></tr>"
done < "$ADB"

while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE PREV_USED; do
  [ -z "$MAC" ] && continue
  echo "<tr style='opacity:.7'><td><b>${CODE}</b> (PAUSED)</td><td>${IP}<br><small>${MAC}</small></td><td>-</td><td>-</td><td><a class='btn bg' href='?act=resume&target=${CODE}'>Resume</a> <a class='btn br' href='?act=kick&target=${CODE}'>Kick</a></td></tr>"
done < "$PDB"

cat << HTML
    </table>
  </div>
</div></body></html>
HTML
EOF
chmod +x /www/hotspot-admin/cgi-bin/admin.sh

# SMS Auto-Approve Webhook (Tasker / MacroDroid / SMS Forwarder compatible)
cat << 'EOF' > /www/hotspot/cgi-bin/auto_sms.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
. /etc/hotspot/portal.conf 2>/dev/null
TDB="/etc/hotspot/trx.db"
echo "Content-Type: text/plain"
echo ""

KEY=$(echo "$QUERY_STRING" | sed -n 's/.*secret=\([^&]*\).*/\1/p')
TRXID=$(echo "$QUERY_STRING" | sed -n 's/.*trxid=\([^&]*\).*/\1/p' | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')

if [ "$KEY" != "$AUTO_SECRET" ] || [ -z "$TRXID" ]; then
  echo "ERR:UNAUTHORIZED_OR_MISSING_TRXID"
  exit 0
fi

TROW=$(grep "^${TRXID}|" "$TDB" 2>/dev/null | head -n 1)
if [ -z "$TROW" ]; then
  echo "ERR:TRXID_NOT_FOUND"
  exit 0
fi

STAT=$(echo "$TROW" | cut -d'|' -f8)
if [ "$STAT" = "APPROVED" ]; then
  echo "OK:ALREADY_APPROVED"
  exit 0
fi

PACK=$(echo "$TROW" | cut -d'|' -f4)
TMAC=$(echo "$TROW" | cut -d'|' -f5)
TIP=$(echo "$TROW" | cut -d'|' -f6)
CODE=$(/usr/bin/hotspot gen "$PACK" 1 | head -n 1)
if [ -n "$CODE" ] && [ "$TMAC" != "unknown" ] && [ -n "$TIP" ]; then
  REMOTE_ADDR="$TIP" QUERY_STRING="code=${CODE}" /www/hotspot/cgi-bin/activate.sh >/dev/null 2>&1 || true
fi
awk -F'|' -v id="$TRXID" -v c="$CODE" 'BEGIN{OFS="|"} $1==id{$8="APPROVED";$9=c} {print}' "$TDB" > /tmp/trx_auto.tmp && mv /tmp/trx_auto.tmp "$TDB"
/etc/hotspot/bklg.sh log "AUTO_SMS_APPROVED $TRXID -> $CODE ($TMAC)"
echo "OK:APPROVED:${CODE}"
EOF
chmod +x /www/hotspot/cgi-bin/auto_sms.sh

echo "[7/7] Configuring uhttpd, fw3 firewall.user hook, boot service, and cron..."
uci -q delete uhttpd.hotspot || true
uci set uhttpd.hotspot=uhttpd
uci set uhttpd.hotspot.listen_http='0.0.0.0:8080'
uci set uhttpd.hotspot.home='/www/hotspot'
uci set uhttpd.hotspot.cgi_prefix='/cgi-bin'
uci set uhttpd.hotspot.error_page='/cgi-bin/login.sh'
uci set uhttpd.hotspot.script_timeout='30'
uci set uhttpd.hotspot.network_timeout='30'

uci -q delete uhttpd.hotspot_admin || true
uci set uhttpd.hotspot_admin=uhttpd
uci set uhttpd.hotspot_admin.listen_http='0.0.0.0:8081'
uci set uhttpd.hotspot_admin.home='/www/hotspot-admin'
uci set uhttpd.hotspot_admin.cgi_prefix='/cgi-bin'
uci set uhttpd.hotspot_admin.config='/etc/hotspot-admin.conf'
uci set uhttpd.hotspot_admin.script_timeout='30'
uci set uhttpd.hotspot_admin.network_timeout='30'
uci commit uhttpd

# Hook restore.sh into fw3 (/etc/firewall.user) so fw3 reloads preserve hotspot chains
touch /etc/firewall.user
grep -q '/etc/hotspot/restore.sh' /etc/firewall.user 2>/dev/null || \
  echo '/etc/hotspot/restore.sh >/dev/null 2>&1 &' >> /etc/firewall.user
uci -q delete firewall.hotspot_include || true
uci set firewall.hotspot_include=include
uci set firewall.hotspot_include.type='script'
uci set firewall.hotspot_include.path='/etc/firewall.user'
uci set firewall.hotspot_include.fw4_compatible='0'
uci set firewall.hotspot_include.reload='1'
uci commit firewall

cat << 'EOF' > /etc/init.d/hotspot
#!/bin/sh /etc/rc.common
START=99
STOP=10

start() {
  /etc/hotspot/restore.sh
}

reload() {
  /etc/hotspot/restore.sh
}

stop() {
  . /etc/hotspot/portal.conf 2>/dev/null
  IPT="${IPT_BIN:-$(command -v iptables-legacy 2>/dev/null || command -v iptables)}"
  IFACE=$(/etc/hotspot/get_iface.sh)
  [ -z "$IFACE" ] && return 0
  $IPT -t nat -D PREROUTING -i "$IFACE" -j HOTSPOT_PREROUTING 2>/dev/null || true
  $IPT -t nat -F HOTSPOT_PREROUTING 2>/dev/null || true
  $IPT -D FORWARD -i "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || true
  $IPT -D FORWARD -o "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || true
  $IPT -F HOTSPOT_FORWARD 2>/dev/null || true
  $IPT -D INPUT -i "$IFACE" -j HOTSPOT_INPUT 2>/dev/null || true
  $IPT -F HOTSPOT_INPUT 2>/dev/null || true
}
EOF
chmod +x /etc/init.d/hotspot
/etc/init.d/hotspot enable

mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -v '/etc/hotspot/cleanup.sh' /etc/crontabs/root > /tmp/cron.tmp 2>/dev/null || true
echo '* * * * * /etc/hotspot/cleanup.sh' >> /tmp/cron.tmp
mv /tmp/cron.tmp /etc/crontabs/root
/etc/init.d/cron enable >/dev/null 2>&1 || true
/etc/init.d/cron restart >/dev/null 2>&1 || true

/etc/hotspot/restore.sh
/etc/init.d/uhttpd restart

DET_IFACE=$(/etc/hotspot/get_iface.sh)
DET_IP=$(/etc/hotspot/get_ip.sh)
echo "=========================================================="
echo " OpenWrt 24.10 Minimal (iptables-legacy) Hotspot Ready!"
echo " Interface     : ${DET_IFACE}"
echo " Buyer Portal  : http://${DET_IP}:8080"
echo " Admin Panel   : http://${DET_IP}:8081 (user: admin / pass: ${ADMIN_PASS})"
echo " SMS Webhook   : http://${DET_IP}:8080/cgi-bin/auto_sms.sh?secret=${AUTO_SECRET}&trxid=TRX"
echo " CLI Commands  : hotspot {gen|status|kick|pause|resume|backup|restart}"
echo "=========================================================="
