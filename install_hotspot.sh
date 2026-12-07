#!/bin/sh
# ==============================================================================
# OpenWrt Universal Captive Portal & Hotspot Billing Auto-Installer
# Supports: Any OpenWrt router (fw4/nftables or fw3/iptables), any interface
# Features: Buyer Portal (:8080), Admin Dashboard (:8081), Vouchers, bKash/Nagad
#           TrxID Queue, SMS Auto-Approve API, Quota/Speed/Window Limits,
#           Pause/Resume, MAC/IP Drift Sync, Emergency Access, Boot Persistence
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
      echo "Usage: sh $0 [--iface IFACE] [--wifi NAME] [--bkash NUM] [--nagad NUM] [--wa NUM] [--pass PASS] [--secret KEY] [--skip-opkg]"
      exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

echo "[1/7] Checking dependencies..."
if [ "$SKIP_OPKG" -eq 0 ] && command -v opkg >/dev/null 2>&1; then
  opkg update >/dev/null 2>&1 || true
  for pkg in iptables-nft iptables-mod-conntrack-extra tc-tiny kmod-sched-core kmod-sched-htb kmod-sched-sfq conntrack; do
    opkg install "$pkg" >/dev/null 2>&1 || true
  done
fi

echo "[2/7] Creating directories and databases..."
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
EOF

if [ ! -s /etc/hotspot/packs.db ]; then
  cat << 'EOF' > /etc/hotspot/packs.db
1d|1 Day|10 Tk|86400|10240|5120|2048|1|00:00-23:59
7d|7 Days|60 Tk|604800|20480|9216|15360|1|00:00-23:59
30d|30 Days|110 Tk|2592000|35840|20480|0|1|00:00-23:59
EOF
fi

echo "[3/7] Installing interface/IP detectors and firewall engine..."
cat << 'EOF' > /etc/hotspot/get_iface.sh
#!/bin/sh
. /etc/hotspot/portal.conf 2>/dev/null
if [ -n "$HOTSPOT_IFACE" ] && ip link show "$HOTSPOT_IFACE" >/dev/null 2>&1; then
  echo "$HOTSPOT_IFACE"; exit 0
fi
if ip link show vaplan0 >/dev/null 2>&1; then
  echo "vaplan0"; exit 0
fi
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
[ -z "$IP" ] && IP="192.168.1.1"
echo "$IP"
EOF
chmod +x /etc/hotspot/get_iface.sh /etc/hotspot/get_ip.sh

cat << 'EOF' > /etc/hotspot/init.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
IFACE=$(/etc/hotspot/get_iface.sh)
GW_IP=$(/etc/hotspot/get_ip.sh)
[ -z "$IFACE" ] && exit 1

iptables -t nat -N HOTSPOT_PREROUTING 2>/dev/null || true
iptables -t nat -F HOTSPOT_PREROUTING
iptables -t nat -C PREROUTING -i "$IFACE" -j HOTSPOT_PREROUTING 2>/dev/null || \
  iptables -t nat -I PREROUTING 1 -i "$IFACE" -j HOTSPOT_PREROUTING
iptables -t nat -A HOTSPOT_PREROUTING -d "$GW_IP" -j RETURN
iptables -t nat -A HOTSPOT_PREROUTING -p tcp --dport 80 -j REDIRECT --to-ports 8080

iptables -N HOTSPOT_FORWARD 2>/dev/null || true
iptables -F HOTSPOT_FORWARD
iptables -C FORWARD -i "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || \
  iptables -I FORWARD 1 -i "$IFACE" -j HOTSPOT_FORWARD
iptables -C FORWARD -o "$IFACE" -j HOTSPOT_FORWARD 2>/dev/null || \
  iptables -I FORWARD 1 -o "$IFACE" -j HOTSPOT_FORWARD

iptables -A HOTSPOT_FORWARD -p udp --dport 53 -j ACCEPT
iptables -A HOTSPOT_FORWARD -p tcp --dport 53 -j ACCEPT
iptables -A HOTSPOT_FORWARD -p udp --sport 53 -j ACCEPT
iptables -A HOTSPOT_FORWARD -p tcp --sport 53 -j ACCEPT
iptables -A HOTSPOT_FORWARD -p udp --dport 67:68 -j ACCEPT
iptables -A HOTSPOT_FORWARD -j DROP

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
/etc/hotspot/init.sh >/dev/null 2>&1 || exit 0
IFACE=$(/etc/hotspot/get_iface.sh)
[ -z "$IFACE" ] && exit 0
NOW=$(date +%s)
TMP="/tmp/active_boot.tmp"; : > "$TMP"
while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
  [ -z "$MAC" ] && continue
  if [ "$NOW" -lt "$EXP" ]; then
    iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    tc class replace dev "$IFACE" parent 1:1 classid 1:$SLOT htb rate ${DOWN}kbit ceil ${DOWN}kbit 2>/dev/null || true
    tc qdisc replace dev "$IFACE" parent 1:$SLOT handle ${SLOT}: sfq perturb 10 2>/dev/null || true
    tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${IP}/32 flowid 1:$SLOT 2>/dev/null || true
    tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${IP}/32 police rate ${UP}kbit burst 64k drop flowid :1 2>/dev/null || true
    echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
  fi
done < /etc/hotspot/active.db
mv "$TMP" /etc/hotspot/active.db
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
    tar -czf "$OUT" /etc/hotspot /etc/hotspot-admin.conf /etc/init.d/hotspot 2>/dev/null
    echo "$OUT" ;;
esac
EOF
chmod +x /etc/hotspot/bklg.sh

cat << 'EOF' > /etc/hotspot/pause_ctl.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
ADB="/etc/hotspot/active.db"; PDB="/etc/hotspot/paused.db"
touch "$ADB" "$PDB"
IFACE=$(/etc/hotspot/get_iface.sh); [ -z "$IFACE" ] && exit 1
MODE="$1"; TARGET="$2"; [ -z "$TARGET" ] && exit 1
if [ "$MODE" = "pause" ]; then
  TMP="/tmp/act_p.tmp"; : > "$TMP"
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
    [ -z "$MAC" ] && continue
    if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
      iptables -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
      iptables -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      iptables -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$PDB"
    else
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
    fi
  done < "$ADB"; mv "$TMP" "$ADB"
elif [ "$MODE" = "resume" ]; then
  TMP="/tmp/psd_r.tmp"; : > "$TMP"
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
    [ -z "$MAC" ] && continue
    if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
      iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
      iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$ADB"
    else
      echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
    fi
  done < "$PDB"; mv "$TMP" "$PDB"
fi
EOF
chmod +x /etc/hotspot/pause_ctl.sh

cat << 'EOF' > /etc/hotspot/cleanup.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
ADB="/etc/hotspot/active.db"; WDB="/etc/hotspot/windows.db"; TDB="/etc/hotspot/trx.db"
touch "$ADB" "$WDB" "$TDB"
IFACE=$(/etc/hotspot/get_iface.sh); [ -z "$IFACE" ] && exit 0
NOW=$(date +%s); CUR_HHMM=$(date +%H%M)
TMP="/tmp/active.tmp"; : > "$TMP"
while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
  [ -z "$MAC" ] && continue
  MAC_L=$(echo "$MAC" | tr 'A-F' 'a-f')
  CUR_IP=$(awk -v m="$MAC_L" 'tolower($4)==m && $1!=""{print $1;exit}' /proc/net/arp)
  [ -z "$CUR_IP" ] && CUR_IP=$(awk -v m="$MAC_L" 'tolower($2)==m{print $3;exit}' /tmp/dhcp.leases 2>/dev/null)
  [ -z "$CUR_IP" ] && CUR_IP="$IP"
  if [ "$CUR_IP" != "$IP" ]; then
    iptables -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    iptables -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CUR_IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CUR_IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    tc filter replace dev "$IFACE" protocol ip parent 1: prio "$SLOT" u32 match ip dst "${CUR_IP}/32" flowid 1:"$SLOT" 2>/dev/null || true
    tc filter replace dev "$IFACE" parent ffff: protocol ip prio "$SLOT" u32 match ip src "${CUR_IP}/32" police rate "${UP}"kbit burst 64k drop flowid :1 2>/dev/null || true
    IP="$CUR_IP"
  fi
  USED=$(iptables -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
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
    iptables -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    iptables -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    iptables -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
    tc filter del dev "$IFACE" parent 1: prio "$SLOT" 2>/dev/null || true
    tc class del dev "$IFACE" classid 1:"$SLOT" 2>/dev/null || true
    tc filter del dev "$IFACE" parent ffff: protocol ip prio "$SLOT" 2>/dev/null || true
    sed -i "/^${CODE}|/d" "$WDB" 2>/dev/null || true
    /etc/hotspot/bklg.sh log "EXPIRED $CODE ($MAC_L) used=${USED}B"
  elif [ "$OUTSIDE" -eq 1 ]; then
    iptables -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    echo "${SLOT}|${MAC_L}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
  else
    iptables -t nat -C HOTSPOT_PREROUTING -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || \
      iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$MAC_L" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
    echo "${SLOT}|${MAC_L}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
  fi
done < "$ADB"; mv "$TMP" "$ADB"
CUT=$((NOW - 604800))
awk -F'|' -v c="$CUT" '$8=="PENDING" || $2 >= c' "$TDB" > /tmp/trx_p.tmp && mv /tmp/trx_p.tmp "$TDB"
LOGSZ=$(wc -c < /var/log/hotspot.log 2>/dev/null || echo 0)
[ "$LOGSZ" -gt 204800 ] && tail -n 200 /var/log/hotspot.log > /tmp/hlog.tmp && mv /tmp/hlog.tmp /var/log/hotspot.log
EOF
chmod +x /etc/hotspot/cleanup.sh

cat << 'EOF' > /usr/bin/hotspot
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
VDB="/etc/hotspot/vouchers.db"; ADB="/etc/hotspot/active.db"; PDB="/etc/hotspot/packs.db"
IFACE=$(/etc/hotspot/get_iface.sh)
case "$1" in
  gen)
    PACK="$2"; COUNT="${3:-1}"; DEVS=1; WIN="00:00-23:59"
    if [ "$PACK" = "custom" ]; then
      SEC="${4:-86400}"; DOWN="${5:-5120}"; UP="${6:-2048}"; QUOTA="${7:-0}"; DEVS="${8:-1}"; WIN="${9:-00:00-23:59}"
    else
      PROW=$(grep "^${PACK}|" "$PDB" 2>/dev/null | head -n 1); [ -z "$PROW" ] && echo "Invalid pack" && exit 1
      SEC=$(echo "$PROW"|cut -d'|' -f4); DOWN=$(echo "$PROW"|cut -d'|' -f5); UP=$(echo "$PROW"|cut -d'|' -f6)
      QUOTA=$(echo "$PROW"|cut -d'|' -f7); DEVS=$(echo "$PROW"|cut -d'|' -f8); WIN=$(echo "$PROW"|cut -d'|' -f9)
      [ -z "$DEVS" ] && DEVS=1; [ -z "$WIN" ] && WIN="00:00-23:59"
    fi
    i=1
    while [ "$i" -le "$COUNT" ]; do
      CODE=$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789' | head -c 6)
      if ! grep -q "^${CODE}|" "$VDB" 2>/dev/null && ! awk -F'|' -v c="$CODE" '$8==c{f=1} END{exit !f}' "$ADB" 2>/dev/null; then
        echo "${CODE}|${SEC}|${DOWN}|${UP}|${QUOTA}|${DEVS}|${WIN}" >> "$VDB"; echo "$CODE"; i=$((i + 1))
      fi
    done ;;
  status)
    NOW=$(date +%s); printf "%-14s %-17s %-15s %-10s %-14s\n" "BUY_ID" "MAC" "IP" "REMAINING" "USED / QUOTA"
    while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
      [ -z "$MAC" ] && continue
      REM=$((EXP - NOW)); [ "$REM" -lt 0 ] && REM=0; HRS=$((REM / 3600)); MINS=$(((REM % 3600) / 60))
      USED=$(iptables -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
      USED_MB=$(awk -v b="$USED" 'BEGIN{printf "%.1fMB",b/1048576}')
      [ "$QBYTES" -gt 0 ] && Q_MB=$(awk -v b="$QBYTES" 'BEGIN{printf "%.0fMB",b/1048576}') || Q_MB="Unlim"
      printf "%-14s %-17s %-15s %-10s %-14s\n" "$CODE" "$MAC" "$IP" "${HRS}h ${MINS}m" "${USED_MB}/${Q_MB}"
    done < "$ADB" ;;
  kick)
    TARGET="$2"; [ -z "$TARGET" ] && exit 1; TMP="/tmp/kick.tmp"; : > "$TMP"
    while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
      [ -z "$MAC" ] && continue
      if [ "$CODE" = "$TARGET" ] || [ "$MAC" = "$TARGET" ]; then
        iptables -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j RETURN 2>/dev/null || true
        iptables -D HOTSPOT_FORWARD -i "$IFACE" -s "$IP" -m mac --mac-source "$MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
        iptables -D HOTSPOT_FORWARD -o "$IFACE" -d "$IP" -m comment --comment "PACK:${CODE}" -j ACCEPT 2>/dev/null || true
        tc filter del dev "$IFACE" parent 1: prio $SLOT 2>/dev/null || true
        tc class del dev "$IFACE" classid 1:$SLOT 2>/dev/null || true
        tc filter del dev "$IFACE" parent ffff: protocol ip prio $SLOT 2>/dev/null || true
      else
        echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP"
      fi
    done < "$ADB"; mv "$TMP" "$ADB"
    TMP_P="/tmp/kick_p.tmp"; : > "$TMP_P"
    while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES CODE; do
      [ -z "$MAC" ] && continue
      [ "$CODE" != "$TARGET" ] && [ "$MAC" != "$TARGET" ] && echo "${SLOT}|${MAC}|${IP}|${EXP}|${DOWN}|${UP}|${QBYTES}|${CODE}" >> "$TMP_P"
    done < /etc/hotspot/paused.db; mv "$TMP_P" /etc/hotspot/paused.db ;;
  pause|resume) /etc/hotspot/pause_ctl.sh "$1" "$2" ;;
  backup) /etc/hotspot/bklg.sh backup ;;
  restart) /etc/hotspot/restore.sh ;;
  *) echo "Usage: hotspot {gen|status|kick|pause|resume|backup|restart}" ;;
esac
EOF
chmod +x /usr/bin/hotspot

echo "[5/7] Installing Buyer Portal (:8080)..."
cat << 'EOF' > /etc/hotspot/render_portal.sh
#!/bin/sh
PDB="/etc/hotspot/packs.db"; OUT="/www/hotspot/index.html"
. /etc/hotspot/portal.conf 2>/dev/null
[ -z "$WIFI_NAME" ] && WIFI_NAME="Mahin Wi-Fi Zone"
[ -z "$BKASH_NUM" ] && BKASH_NUM="01XXXXXXXXX"
[ -z "$NAGAD_NUM" ] && NAGAD_NUM="01XXXXXXXXX"
[ -z "$WA_NUM" ] && WA_NUM="8801XXXXXXXXX"
cat << HTML1 > "$OUT"
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${WIFI_NAME}</title><style>
*{box-sizing:border-box}body{font-family:system-ui,-apple-system,sans-serif;background:#080d18;color:#f8fafc;margin:0;padding:16px 12px;display:flex;justify-content:center;align-items:center;min-height:100vh}
.card{width:100%;max-width:396px;background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.15);border-radius:22px;padding:20px 16px}
.pane{background:rgba(15,23,42,.55);border:1px solid rgba(255,255,255,.1);border-radius:15px;padding:13px;margin-bottom:12px}
.st{font-size:11px;font-weight:700;text-transform:uppercase;color:#94a3b8;margin:0 0 8px}
input,select{width:100%;padding:10px;border-radius:10px;border:1px solid rgba(255,255,255,.15);background:rgba(10,15,28,.7);color:#fff;font-size:14px;font-weight:600}
.btn{width:100%;padding:11px;margin-top:9px;border-radius:11px;border:none;font-size:14px;font-weight:700;cursor:pointer}
.btn-g{background:#22c55e;color:#032211}.btn-b{background:#38bdf8;color:#041e2e}
.btn-s{background:rgba(255,255,255,.12);color:#e2e8f0;border:1px solid rgba(255,255,255,.18);border-radius:8px;padding:5px 10px;font-size:12px;font-weight:700}
.emg{display:flex;justify-content:space-between;align-items:center;padding:11px 13px;margin-bottom:12px;border-radius:14px;background:rgba(251,191,36,.16);border:1px solid rgba(251,191,36,.38);color:#fde68a;text-decoration:none;font-size:13px;font-weight:700}
.row{display:flex;justify-content:space-between;padding:5px 0;font-size:13px;border-bottom:1px solid rgba(255,255,255,.07)}.row:last-child{border:none}
.pay{display:flex;justify-content:space-between;align-items:center;background:rgba(255,255,255,.05);padding:8px 10px;border-radius:10px;margin-bottom:7px;font-size:13px}
.wa{display:block;text-align:center;padding:11px;border-radius:11px;background:rgba(37,211,102,.16);border:1px solid rgba(37,211,102,.35);color:#86efac;text-decoration:none;font-weight:700;font-size:13px}
</style><script>
function cp(n,b){if(navigator.clipboard)navigator.clipboard.writeText(n);var o=b.innerText;b.innerText="Copied";setTimeout(function(){b.innerText=o;},1200);}
function lk(f,l){var b=f.querySelector("button[type=submit]");if(b){b.disabled=true;b.innerText=l;}}
document.addEventListener("DOMContentLoaded",function(){
  fetch("/cgi-bin/status_me.sh?_="+Date.now(),{cache:"no-store"}).then(function(r){return r.text();})
  .then(function(h){var e=document.getElementById("myStatus");if(e&&h.trim())e.innerHTML=h;}).catch(function(){});
});
</script></head><body><div class="card">
<h2 style="text-align:center;margin:0 0 4px">${WIFI_NAME}</h2>
<div style="text-align:center;font-size:12px;color:#94a3b8;margin-bottom:14px">Activate with voucher or submit payment TrxID</div>
<div id="myStatus"></div>
<a class="emg" href="/cgi-bin/emergency.sh"><span>Emergency 10 Minutes Free (3-day reset)</span><span style="background:#fbbf24;color:#291302;padding:3px 8px;border-radius:7px;font-size:11px">START</span></a>
<div class="pane"><div class="st">Already Have a Voucher?</div>
<form action="/cgi-bin/login.sh" method="GET" onsubmit="lk(this,'Activating...')">
<input type="text" name="code" placeholder="ENTER VOUCHER CODE" style="text-align:center;text-transform:uppercase" required autocomplete="off">
<button type="submit" class="btn btn-g">Activate Internet</button></form></div>
<div class="pane"><div class="st">1. Send Money (Personal)</div>
<div class="pay"><span><b>bKash:</b> <code>${BKASH_NUM}</code></span><button type="button" class="btn-s" onclick="cp('${BKASH_NUM}',this)">Copy</button></div>
<div class="pay"><span><b>Nagad:</b> <code>${NAGAD_NUM}</code></span><button type="button" class="btn-s" onclick="cp('${NAGAD_NUM}',this)">Copy</button></div>
HTML1
while IFS='|' read -r PID PLABEL PPRICE PSEC PDOWN PUP PQUOTA PDEVS PWIN; do
  [ -z "$PID" ] && continue
  DSTR=$(awk -v d="$PDOWN" 'BEGIN{v=sprintf("%.1f",d/1024);sub(/\.0$/,"",v);print v}')
  [ "$PQUOTA" -eq 0 ] && QSTR="Unlim" || QSTR="${PQUOTA}MB"
  echo "<div class='row'><span>${PLABEL} &bull; ${QSTR} (${DSTR}M)</span><b style='color:#4ade80'>${PPRICE}</b></div>" >> "$OUT"
done < "$PDB"
cat << HTML2 >> "$OUT"
<div class="st" style="margin-top:12px">2. Submit Transaction Code</div>
<form action="/cgi-bin/submit_trx.sh" method="GET" onsubmit="lk(this,'Submitting...')">
<div style="display:grid;grid-template-columns:1fr 1fr;gap:7px;margin-bottom:8px">
<select name="method"><option value="bKash">bKash</option><option value="Nagad">Nagad</option></select>
<select name="pack">
HTML2
while IFS='|' read -r PID PLABEL PPRICE PSEC PDOWN PUP PQUOTA PDEVS PWIN; do
  [ -z "$PID" ] && continue
  echo "<option value='${PID}'>${PLABEL} (${PPRICE})</option>" >> "$OUT"
done < "$PDB"
cat << HTML3 >> "$OUT"
</select></div>
<input type="text" name="trx" placeholder="Enter TrxID" style="text-transform:uppercase" required autocomplete="off">
<button type="submit" class="btn btn-b">Submit TrxID</button></form></div>
<div class="pane"><div class="st">Changed Phone / MAC? Re-link</div>
<form action="/cgi-bin/relink.sh" method="GET" style="display:flex;gap:6px" onsubmit="lk(this,'Linking...')">
<input type="text" name="buyid" placeholder="Buying ID / TrxID" style="text-transform:uppercase" required>
<button type="submit" class="btn-s">Re-link</button></form></div>
<a class="wa" href="https://wa.me/${WA_NUM}">Need Help? WhatsApp</a></div></body></html>
HTML3
EOF
chmod +x /etc/hotspot/render_portal.sh && /etc/hotspot/render_portal.sh

cat << 'EOF' > /www/hotspot/cgi-bin/status_me.sh
#!/bin/sh
echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
IP="${REMOTE_ADDR#::ffff:}"
MAC=$(awk -v ip="$IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp)
[ -z "$MAC" ] && MAC=$(awk -v ip="$IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
[ -z "$MAC" ] && exit 0
NOW=$(date +%s)
ROW=$(awk -F'|' -v m="$MAC" 'tolower($2)==m{print;exit}' /etc/hotspot/active.db 2>/dev/null)
if [ -n "$ROW" ]; then
  EXP=$(echo "$ROW"|cut -d'|' -f4); DOWN=$(echo "$ROW"|cut -d'|' -f5); UP=$(echo "$ROW"|cut -d'|' -f6)
  QBYTES=$(echo "$ROW"|cut -d'|' -f7); CODE=$(echo "$ROW"|cut -d'|' -f8)
  REM=$((EXP - NOW)); [ "$REM" -lt 0 ] && REM=0
  HRS=$((REM / 3600)); MINS=$(((REM % 3600) / 60))
  USED=$(iptables -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${CODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
  USED_MB=$(awk -v b="$USED" 'BEGIN{printf "%.1f MB",b/1048576}')
  [ "$QBYTES" -gt 0 ] && Q_MB=$(awk -v b="$QBYTES" 'BEGIN{printf "%.0f MB",b/1048576}') || Q_MB="Unlim"
  SPD=$(awk -v d="$DOWN" -v u="$UP" 'BEGIN{ds=sprintf("%.1f",d/1024);us=sprintf("%.1f",u/1024);sub(/\.0$/,"",ds);sub(/\.0$/,"",us);print ds "M/" us "M"}')
  echo "<div style='background:rgba(16,185,129,.16);border:1px solid rgba(52,211,153,.4);border-radius:16px;padding:13px;margin-bottom:14px'>"
  echo "  <div style='display:flex;justify-content:space-between;align-items:center'>"
  echo "    <span style='font-size:11px;font-weight:700;color:#6ee7b7'>ACTIVE: ${CODE}</span>"
  echo "    <span style='font-size:12px;font-weight:700;color:#4ade80'>${HRS}h ${MINS}m left</span></div>"
  echo "  <div style='font-size:12px;color:#e2e8f0;margin-top:5px'>Used: <b>${USED_MB}</b> / ${Q_MB} &bull; <b>${SPD}</b></div></div>"
  exit 0
fi
LAST_E=$(awk -F'|' -v m="$MAC" 'tolower($1)==m{print $2;exit}' /etc/hotspot/emergency.db 2>/dev/null)
if [ -n "$LAST_E" ]; then
  LEFT=$((259200 - (NOW - LAST_E)))
  if [ "$LEFT" -gt 0 ]; then
    EH=$((LEFT / 3600)); EM=$(((LEFT % 3600) / 60))
    echo "<div style='background:rgba(251,191,36,.12);border:1px solid rgba(251,191,36,.32);border-radius:14px;padding:10px 12px;margin-bottom:14px;font-size:12px;color:#fde68a'>"
    echo "Emergency 10m resets in <b>${EH}h ${EM}m</b>.</div>"
  fi
fi
EOF
chmod +x /www/hotspot/cgi-bin/status_me.sh

cat << 'EOF' > /www/hotspot/cgi-bin/login.sh
#!/bin/sh
echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
RAW=$(echo "$QUERY_STRING" | sed -n 's/^.*code=\([^&]*\).*$/\1/p')
CODE=$(echo "$RAW" | sed 's/%[0-9A-Fa-f][0-9A-Fa-f]//g; s/+//g' | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')
CLIENT_IP="${REMOTE_ADDR#::ffff:}"
ROUTER_IP=$(/etc/hotspot/get_ip.sh)
IFACE=$(/etc/hotspot/get_iface.sh)
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(ip neigh show "$CLIENT_IP" 2>/dev/null | awk '/lladdr/{print tolower($5);exit}')

echo "<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Status</title>"
echo "<style>body{font-family:system-ui,sans-serif;background:#080d18;color:#f8fafc;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0;padding:16px}.card{width:100%;max-width:380px;background:#1e293b;border-radius:20px;padding:22px;text-align:center}.btn{display:inline-block;margin-top:12px;padding:11px 20px;border-radius:11px;background:#38bdf8;color:#041e2e;text-decoration:none;font-weight:700}</style></head><body><div class='card'>"

MATCH=$(grep "^${CODE}|" /etc/hotspot/vouchers.db 2>/dev/null | head -n 1)
if [ -z "$MATCH" ] || [ -z "$CLIENT_MAC" ] || [ -z "$IFACE" ]; then
  echo "<h2 style='color:#fca5a5'>Invalid or Used Voucher</h2><p>Code <b>${CODE}</b> is invalid or device MAC not ready.</p><a href='http://${ROUTER_IP}:8080/' class='btn'>Try Again</a></div></body></html>"
  exit 0
fi

SECONDS=$(echo "$MATCH"|cut -d'|' -f2); DOWN_KBPS=$(echo "$MATCH"|cut -d'|' -f3); UP_KBPS=$(echo "$MATCH"|cut -d'|' -f4)
QUOTA_MB=$(echo "$MATCH"|cut -d'|' -f5); DEVS=$(echo "$MATCH"|cut -d'|' -f6); WIN=$(echo "$MATCH"|cut -d'|' -f7)
[ -z "$DEVS" ] && DEVS=1; [ -z "$WIN" ] && WIN="00:00-23:59"; QUOTA_BYTES=$((QUOTA_MB * 1048576))
EXIST_EXP=$(awk -F'|' -v c="$CODE" '$8==c{print $4;exit}' /etc/hotspot/active.db 2>/dev/null)
[ -n "$EXIST_EXP" ] && EXPIRE_AT="$EXIST_EXP" || EXPIRE_AT=$(( $(date +%s) + SECONDS ))

REM_DEVS=$((DEVS - 1))
if [ "$REM_DEVS" -le 0 ]; then
  sed -i "/^${CODE}|/d" /etc/hotspot/vouchers.db
else
  awk -F'|' -v OFS='|' -v c="$CODE" -v d="$REM_DEVS" '$1==c{$6=d} {print}' /etc/hotspot/vouchers.db > /tmp/vdb.tmp && mv /tmp/vdb.tmp /etc/hotspot/vouchers.db
fi

[ "$WIN" != "00:00-23:59" ] && echo "${CODE}|${WIN}" >> /etc/hotspot/windows.db
/usr/bin/hotspot kick "$CLIENT_MAC" >/dev/null 2>&1
SLOT=10; while grep -q "^${SLOT}|" /etc/hotspot/active.db 2>/dev/null; do SLOT=$((SLOT + 1)); done

iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j RETURN
iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT
iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "PACK:${CODE}" -j ACCEPT
tc class replace dev "$IFACE" parent 1:1 classid 1:$SLOT htb rate ${DOWN_KBPS}kbit ceil ${DOWN_KBPS}kbit 2>/dev/null || true
tc qdisc replace dev "$IFACE" parent 1:$SLOT handle ${SLOT}: sfq perturb 10 2>/dev/null || true
tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${CLIENT_IP}/32 flowid 1:$SLOT 2>/dev/null || true
tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${CLIENT_IP}/32 police rate ${UP_KBPS}kbit burst 64k drop flowid :1 2>/dev/null || true
command -v conntrack >/dev/null 2>&1 && conntrack -D -s "$CLIENT_IP" >/dev/null 2>&1 || true

echo "${SLOT}|${CLIENT_MAC}|${CLIENT_IP}|${EXPIRE_AT}|${DOWN_KBPS}|${UP_KBPS}|${QUOTA_BYTES}|${CODE}" >> /etc/hotspot/active.db
/etc/hotspot/bklg.sh log "LOGIN code=$CODE mac=$CLIENT_MAC ip=$CLIENT_IP"
echo "<h2 style='color:#4ade80'>Connected!</h2><p>ID <b>${CODE}</b> is active.</p><script>setTimeout(function(){location.replace('http://connectivitycheck.gstatic.com/generate_204');},1800);</script></div></body></html>"
EOF
chmod +x /www/hotspot/cgi-bin/login.sh

cat << 'EOF' > /www/hotspot/cgi-bin/emergency.sh
#!/bin/sh
echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
EDB="/etc/hotspot/emergency.db"; touch "$EDB"
CLIENT_IP="${REMOTE_ADDR#::ffff:}"; ROUTER_IP=$(/etc/hotspot/get_ip.sh); IFACE=$(/etc/hotspot/get_iface.sh)
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp)
[ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
NOW=$(date +%s)
echo "<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Emergency</title>"
echo "<style>body{font-family:system-ui,sans-serif;background:#080d18;color:#f8fafc;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0;padding:16px}.card{width:100%;max-width:380px;background:#1e293b;border-radius:20px;padding:22px;text-align:center}.btn{display:inline-block;margin-top:12px;padding:11px 20px;border-radius:11px;background:#38bdf8;color:#041e2e;text-decoration:none;font-weight:700}</style></head><body><div class='card'>"
[ -z "$CLIENT_MAC" ] && echo "<h2 style='color:#fca5a5'>Device Not Detected</h2><a href='http://${ROUTER_IP}:8080/' class='btn'>Back</a></div></body></html>" && exit 0
LAST=$(awk -F'|' -v m="$CLIENT_MAC" 'tolower($1)==m{print $2;exit}' "$EDB")
if [ -n "$LAST" ] && [ $((NOW - LAST)) -lt 259200 ]; then
  echo "<h2 style='color:#fde68a'>Cooldown Active</h2><p>Emergency 10m resets every 3 days.</p><a href='http://${ROUTER_IP}:8080/' class='btn'>Back</a></div></body></html>"; exit 0
fi
awk -F'|' -v m="$CLIENT_MAC" 'tolower($1)!=m' "$EDB" > /tmp/edb.tmp && mv /tmp/edb.tmp "$EDB"
echo "${CLIENT_MAC}|${NOW}" >> "$EDB"
CODE="EMG$(echo "$CLIENT_MAC" | tr -d ':' | tail -c 5 | tr 'a-z' 'A-Z')"
/usr/bin/hotspot kick "$CLIENT_MAC" >/dev/null 2>&1
SLOT=10; while grep -q "^${SLOT}|" /etc/hotspot/active.db 2>/dev/null; do SLOT=$((SLOT + 1)); done
EXP=$((NOW + 600))
iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j RETURN
iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${CODE}" -j ACCEPT
iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "PACK:${CODE}" -j ACCEPT
echo "${SLOT}|${CLIENT_MAC}|${CLIENT_IP}|${EXP}|3072|1536|52428800|${CODE}" >> /etc/hotspot/active.db
/etc/hotspot/bklg.sh log "EMERGENCY mac=$CLIENT_MAC ip=$CLIENT_IP"
echo "<h2 style='color:#4ade80'>10 Minutes Active!</h2><script>setTimeout(function(){location.replace('http://connectivitycheck.gstatic.com/generate_204');},1800);</script></div></body></html>"
EOF
chmod +x /www/hotspot/cgi-bin/emergency.sh

cat << 'EOF' > /www/hotspot/cgi-bin/submit_trx.sh
#!/bin/sh
echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
TDB="/etc/hotspot/trx.db"; touch "$TDB"
METHOD=$(echo "$QUERY_STRING"|sed -n 's/^.*method=\([^&]*\).*$/\1/p'|tr -cd 'A-Za-z')
PACK=$(echo "$QUERY_STRING"|sed -n 's/^.*pack=\([^&]*\).*$/\1/p'|tr -cd 'A-Za-z0-9')
TRX=$(echo "$QUERY_STRING"|sed -n 's/^.*trx=\([^&]*\).*$/\1/p'|sed 's/%[0-9A-Fa-f][0-9A-Fa-f]//g;s/+//g'|tr 'a-z' 'A-Z'|tr -cd 'A-Z0-9')
IP="${REMOTE_ADDR#::ffff:}"; ROUTER=$(/etc/hotspot/get_ip.sh)
MAC=$(awk -v ip="$IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp); [ -z "$MAC" ] && MAC="UNKNOWN"
echo "<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Payment</title>"
echo "<style>body{font-family:system-ui,sans-serif;background:#080d18;color:#f8fafc;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0;padding:16px}.card{width:100%;max-width:380px;background:#1e293b;border-radius:20px;padding:22px;text-align:center}.btn{display:inline-block;margin-top:12px;padding:11px 20px;border-radius:11px;background:#38bdf8;color:#041e2e;text-decoration:none;font-weight:700}</style></head><body><div class='card'>"
[ -z "$TRX" ] && echo "<h2 style='color:#fca5a5'>Invalid TrxID</h2><a href='http://${ROUTER}:8080/' class='btn'>Back</a></div></body></html>" && exit 0
DUP=$(awk -F'|' -v t="$TRX" '$7==t && ($8=="PENDING"||$8=="APPROVED"){print $8;exit}' "$TDB")
[ -n "$DUP" ] && echo "<h2 style='color:#fde68a'>Already ${DUP}</h2><p>TrxID <b>${TRX}</b> already exists.</p><a href='http://${ROUTER}:8080/' class='btn'>Back</a></div></body></html>" && exit 0
REQID="T$(dd if=/dev/urandom bs=32 count=1 2>/dev/null | tr -dc 'A-Z2-9' | head -c 5)"
echo "${REQID}|$(date +%s)|${MAC}|${IP}|${METHOD:-bKash}|${PACK}|${TRX}|PENDING|-" >> "$TDB"
echo "<h2 style='color:#fbbf24'>Waiting for Approval</h2><p>Received ${METHOD:-bKash} TrxID:<br><b style='color:#38bdf8;font-family:monospace'>${TRX}</b></p><a href='http://${ROUTER}:8080/' class='btn'>Back to Portal</a></div></body></html>"
EOF
chmod +x /www/hotspot/cgi-bin/submit_trx.sh

cat << 'EOF' > /www/hotspot/cgi-bin/relink.sh
#!/bin/sh
echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
BUYID=$(echo "$QUERY_STRING"|sed -n 's/^.*buyid=\([^&]*\).*$/\1/p'|sed 's/%[0-9A-Fa-f][0-9A-Fa-f]//g;s/+//g'|tr 'a-z' 'A-Z'|tr -cd 'A-Z0-9-')
CLIENT_IP="${REMOTE_ADDR#::ffff:}"; ROUTER_IP=$(/etc/hotspot/get_ip.sh); IFACE=$(/etc/hotspot/get_iface.sh)
CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp)
echo "<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Re-link</title>"
echo "<style>body{font-family:system-ui,sans-serif;background:#080d18;color:#f8fafc;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0;padding:16px}.card{width:100%;max-width:380px;background:#1e293b;border-radius:20px;padding:22px;text-align:center}.btn{display:inline-block;margin-top:12px;padding:11px 20px;border-radius:11px;background:#38bdf8;color:#041e2e;text-decoration:none;font-weight:700}</style></head><body><div class='card'>"
ROW=$(awk -F'|' -v id="$BUYID" '$8==id{print;exit}' /etc/hotspot/active.db 2>/dev/null)
if [ -z "$ROW" ] || [ -z "$CLIENT_MAC" ]; then
  echo "<h2 style='color:#fca5a5'>Session Not Found</h2><a href='http://${ROUTER_IP}:8080/' class='btn'>Back</a></div></body></html>"; exit 0
fi
SLOT=$(echo "$ROW"|cut -d'|' -f1); OLD_MAC=$(echo "$ROW"|cut -d'|' -f2); OLD_IP=$(echo "$ROW"|cut -d'|' -f3); UP=$(echo "$ROW"|cut -d'|' -f6)
iptables -t nat -D HOTSPOT_PREROUTING -m mac --mac-source "$OLD_MAC" -m comment --comment "PACK:${BUYID}" -j RETURN 2>/dev/null || true
iptables -D HOTSPOT_FORWARD -i "$IFACE" -s "$OLD_IP" -m mac --mac-source "$OLD_MAC" -m comment --comment "PACK:${BUYID}" -j ACCEPT 2>/dev/null || true
iptables -D HOTSPOT_FORWARD -o "$IFACE" -d "$OLD_IP" -m comment --comment "PACK:${BUYID}" -j ACCEPT 2>/dev/null || true
iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${BUYID}" -j RETURN
iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${BUYID}" -j ACCEPT
iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "PACK:${BUYID}" -j ACCEPT
tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${CLIENT_IP}/32 flowid 1:$SLOT 2>/dev/null || true
tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${CLIENT_IP}/32 police rate ${UP}kbit burst 64k drop flowid :1 2>/dev/null || true
awk -F'|' -v OFS='|' -v s="$SLOT" -v m="$CLIENT_MAC" -v ip="$CLIENT_IP" '$1==s{$2=m;$3=ip} {print}' /etc/hotspot/active.db > /tmp/act_r.tmp && mv /tmp/act_r.tmp /etc/hotspot/active.db
/etc/hotspot/bklg.sh log "RELINK id=$BUYID new_mac=$CLIENT_MAC"
echo "<h2 style='color:#4ade80'>Device Re-linked!</h2><script>setTimeout(function(){location.replace('http://connectivitycheck.gstatic.com/generate_204');},1500);</script></div></body></html>"
EOF
chmod +x /www/hotspot/cgi-bin/relink.sh

echo "[6/7] Installing Admin Dashboard (:8081) and Auto-Approve API..."
echo "/:admin:${ADMIN_PASS}" > /etc/hotspot-admin.conf
cat << 'EOF' > /www/hotspot-admin/index.html
<!DOCTYPE html><html><head><meta http-equiv="refresh" content="0;url=/cgi-bin/index.sh"></head><body></body></html>
EOF

cat << 'EOF' > /www/hotspot-admin/cgi-bin/auto_approve.sh
#!/bin/sh
echo "Content-Type: text/plain; charset=utf-8"
echo ""
. /etc/hotspot/portal.conf 2>/dev/null
SECRET=$(echo "$QUERY_STRING"|sed -n 's/^.*secret=\([^&]*\).*$/\1/p')
TRX=$(echo "$QUERY_STRING"|sed -n 's/^.*trx=\([^&]*\).*$/\1/p'|tr 'a-z' 'A-Z'|tr -cd 'A-Z0-9')
[ "$SECRET" != "${AUTO_SECRET:-HOTSPOT2026}" ] && echo "ERR_AUTH" && exit 0
[ -z "$TRX" ] && echo "ERR_NO_TRX" && exit 0
ROW=$(awk -F'|' -v t="$TRX" '$7==t && $8=="PENDING"{print;exit}' /etc/hotspot/trx.db)
[ -z "$ROW" ] && echo "NOT_FOUND" && exit 0
REQID=$(echo "$ROW"|cut -d'|' -f1); PACK=$(echo "$ROW"|cut -d'|' -f6)
QUERY_STRING="action=approve_trx&reqid=${REQID}&pack=${PACK}" /www/hotspot-admin/cgi-bin/index.sh >/dev/null 2>&1
echo "APPROVED:${TRX}"
EOF
chmod +x /www/hotspot-admin/cgi-bin/auto_approve.sh

cat << 'EOF' > /www/hotspot-admin/cgi-bin/index.sh
#!/bin/sh
export PATH="/sbin:/usr/sbin:/bin:/usr/bin"
VDB="/etc/hotspot/vouchers.db"
ADB="/etc/hotspot/active.db"
PDB_PAUSED="/etc/hotspot/paused.db"
TDB="/etc/hotspot/trx.db"
PDB="/etc/hotspot/packs.db"
WDB="/etc/hotspot/windows.db"
PCONF="/etc/hotspot/portal.conf"
LOCK="/tmp/hotspot_trx.lock"
touch "$VDB" "$ADB" "$PDB_PAUSED" "$TDB" "$PDB" "$WDB" "$PCONF"

. "$PCONF" 2>/dev/null
[ -z "$WIFI_NAME" ] && WIFI_NAME="Mahin Wi-Fi Zone"
[ -z "$BKASH_NUM" ] && BKASH_NUM="01XXXXXXXXX"
[ -z "$NAGAD_NUM" ] && NAGAD_NUM="01XXXXXXXXX"
[ -z "$WA_NUM" ] && WA_NUM="8801XXXXXXXXX"

lock_db() {
  local i=0
  while ! mkdir "$LOCK" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -ge 30 ] && rmdir "$LOCK" 2>/dev/null
    usleep 50000 2>/dev/null || sleep 1
  done
}
unlock_db() { rmdir "$LOCK" 2>/dev/null; }
get_param() { echo "$QUERY_STRING" | sed -n "s/^.*${1}=\([^&]*\).*$/\1/p"; }
urldec() { printf '%b' "$(echo "$1" | sed 's/+/ /g; s/%/\\x/g')" | tr -d '|\r\n"\\' | sed 's/[$]//g'; }
log_ev() { [ -x /etc/hotspot/bklg.sh ] && /etc/hotspot/bklg.sh log "$*" || true; }

get_host() {
  awk -v m="$1" -v ip="$2" '(tolower($2)==m || $3==ip) && $4!="*" && $4!=""{print $4;exit}' /tmp/dhcp.leases 2>/dev/null
}

pack_options() {
  local SEL="$1"
  while IFS='|' read -r PID PLABEL PPRICE PSEC PDOWN PUP PQUOTA PDEVS PWIN; do
    [ -z "$PID" ] && continue
    [ "$PID" = "$SEL" ] && S="selected" || S=""
    echo "<option value='${PID}' ${S}>${PLABEL} (${PPRICE})</option>"
  done < "$PDB"
}

render_trx_body() {
  local NOW=$(date +%s)
  local HAS_PENDING=0
  while IFS='|' read -r RID RTIME RMAC RIP RMETHOD RPACK RTRX RSTATUS RVCODE; do
    [ "$RSTATUS" != "PENDING" ] || [ -z "$RID" ] && continue
    HAS_PENDING=1
    AGO=$(( (NOW - RTIME) / 60 ))
    [ "$RMETHOD" = "Nagad" ] && MTAG="<span class='tag-nagad'>Nagad</span>" || MTAG="<span class='tag-bkash'>bKash</span>"
    PLBL=$(awk -F'|' -v p="$RPACK" '$1==p{print $2;exit}' "$PDB")
    [ -z "$PLBL" ] && PLBL="$RPACK"
    HNAME=$(get_host "$RMAC" "$RIP")
    [ -n "$HNAME" ] && HTAG=" &bull; <b>${HNAME}</b>" || HTAG=""
    echo "<div class='trx-card'><div class='trx-top'><div>${MTAG}<span class='trx-code'>${RTRX}</span></div>"
    echo "<button type='button' class='btn btn-gray' onclick=\"copyText('${RTRX}',this)\">Copy</button></div>"
    echo "<div class='sub'><b>${PLBL}</b> &bull; ${AGO}m ago${HTAG} &bull; ${RIP} (${RMAC})</div>"
    echo "<form action='/cgi-bin/index.sh' method='GET' class='trx-actions' onsubmit=\"lockBtn(this,'Approving...')\">"
    echo "<input type='hidden' name='action' value='approve_trx'><input type='hidden' name='reqid' value='${RID}'>"
    echo "<select name='pack'>"; pack_options "$RPACK"; echo "</select>"
    echo "<button type='submit' class='btn btn-green'>Approve</button>"
    echo "<a href='/cgi-bin/index.sh?action=reject_trx&reqid=${RID}' class='btn btn-red'>Reject</a></form></div>"
  done < "$TDB"
  [ "$HAS_PENDING" -eq 0 ] && echo "<div class='sub'>No pending TrxID submissions.</div>"
}

POLL=$(get_param poll | tr -cd '0-9')
if [ "$POLL" = "1" ]; then
  echo "Content-Type: text/html; charset=utf-8"
  echo "Cache-Control: no-store"
  echo ""
  PCOUNT=$(awk -F'|' 'NF==9 && $8=="PENDING"{c++} END{print c+0}' "$TDB")
  echo "<div id='meta' data-pending='${PCOUNT}'></div>"
  render_trx_body
  exit 0
fi

echo "Content-Type: text/html; charset=utf-8"
echo "Cache-Control: no-store"
echo ""

TAB=$(get_param tab | tr -cd 'a-z_'); [ -z "$TAB" ] && TAB="active"
ACTION=$(get_param action | tr -cd 'a-z_')
PACK=$(get_param pack | tr -cd '0-9a-zA-Z')
COUNT=$(get_param count | tr -cd '0-9')
DUR_VAL=$(get_param dur_val | tr -cd '0-9.')
DUR_UNIT=$(get_param dur_unit | tr -cd 'mhsd')
DOWN_M=$(get_param down | tr -cd '0-9.')
UP_M=$(get_param up | tr -cd '0-9.')
QUOTA_M=$(get_param quota | tr -cd '0-9')
DEVS_IN=$(get_param devs | tr -cd '0-9')
WIN_IN=$(urldec "$(get_param win)" | tr -cd '0-9:-')
TARGET=$(get_param target | tr -cd 'A-Za-z0-9:-')
EXT_SEC=$(get_param ext | tr -cd '0-9')
CODE=$(get_param code | tr -cd 'A-Z0-9')
REQID=$(get_param reqid | tr -cd 'A-Z0-9')
POPUP=$(get_param popup | tr -cd 'a-z')
PID_IN=$(get_param pid | tr -cd '0-9a-zA-Z')
PLABEL_IN=$(urldec "$(get_param plabel)")
PPRICE_IN=$(urldec "$(get_param pprice)")
WIFI_IN=$(urldec "$(get_param wifi_name)")
BKASH_IN=$(urldec "$(get_param bkash_num)" | tr -cd '0-9+')
NAGAD_IN=$(urldec "$(get_param nagad_num)" | tr -cd '0-9+')
WA_IN=$(urldec "$(get_param wa_num)" | tr -cd '0-9')
ADMIN_PASS=$(urldec "$(get_param admin_pass)" | tr -cd 'A-Za-z0-9@#_-')

MSG=""; NEW_CODES=""
if [ "$ACTION" = "save_portal" ]; then
  [ -n "$WIFI_IN" ] && WIFI_NAME="$WIFI_IN"
  [ -n "$BKASH_IN" ] && BKASH_NUM="$BKASH_IN"
  [ -n "$NAGAD_IN" ] && NAGAD_NUM="$NAGAD_IN"
  [ -n "$WA_IN" ] && WA_NUM="$WA_IN"
  printf 'HOTSPOT_IFACE="%s"\nWIFI_NAME="%s"\nBKASH_NUM="%s"\nNAGAD_NUM="%s"\nWA_NUM="%s"\nAUTO_SECRET="%s"\n' \
    "$HOTSPOT_IFACE" "$WIFI_NAME" "$BKASH_NUM" "$NAGAD_NUM" "$WA_NUM" "$AUTO_SECRET" > "$PCONF"
  if [ -n "$ADMIN_PASS" ]; then
    echo "/:admin:${ADMIN_PASS}" > /etc/hotspot-admin.conf
    /etc/init.d/uhttpd reload >/dev/null 2>&1 || true
  fi
  /etc/hotspot/render_portal.sh >/dev/null 2>&1
  log_ev "PORTAL_SAVED wifi=$WIFI_NAME"
  MSG="Saved portal & security settings."
elif [ "$ACTION" = "extend" ] && [ -n "$TARGET" ] && [ -n "$EXT_SEC" ]; then
  awk -F'|' -v OFS='|' -v t="$TARGET" -v e="$EXT_SEC" '$8==t{$4=$4+e} {print}' "$ADB" > /tmp/adb_e.tmp && mv /tmp/adb_e.tmp "$ADB"
  awk -F'|' -v OFS='|' -v t="$TARGET" -v e="$EXT_SEC" '$8==t{$4=$4+e} {print}' "$PDB_PAUSED" > /tmp/pdb_e.tmp && mv /tmp/pdb_e.tmp "$PDB_PAUSED"
  log_ev "EXTEND $TARGET +${EXT_SEC}s"
  MSG="Extended ${TARGET} by ${EXT_SEC}s."
elif [ "$ACTION" = "pause" ] && [ -n "$TARGET" ]; then
  /etc/hotspot/pause_ctl.sh pause "$TARGET"
  log_ev "PAUSED $TARGET"
  MSG="Paused session ${TARGET}."
elif [ "$ACTION" = "resume" ] && [ -n "$TARGET" ]; then
  /etc/hotspot/pause_ctl.sh resume "$TARGET"
  log_ev "RESUMED $TARGET"
  MSG="Resumed session ${TARGET}."
elif [ "$ACTION" = "custom" ]; then
  [ -z "$COUNT" ] && COUNT=1; [ "$COUNT" -lt 1 ] && COUNT=1; [ "$COUNT" -gt 50 ] && COUNT=50
  [ -z "$DUR_VAL" ] && DUR_VAL=6
  case "$DUR_UNIT" in s|m|h|d) ;; *) DUR_UNIT="h" ;; esac
  MULT=3600; [ "$DUR_UNIT" = "s" ] && MULT=1; [ "$DUR_UNIT" = "m" ] && MULT=60; [ "$DUR_UNIT" = "d" ] && MULT=86400
  SEC=$(awk -v v="$DUR_VAL" -v m="$MULT" 'BEGIN{s=int(v*m+0.5);if(s<60)s=60;print s}')
  DOWN_K=$(awk -v m="${DOWN_M:-5}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  UP_K=$(awk -v m="${UP_M:-2}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  [ -z "$QUOTA_M" ] && QUOTA_M=0; [ -z "$DEVS_IN" ] && DEVS_IN=1; [ -z "$WIN_IN" ] && WIN_IN="00:00-23:59"
  NEW_CODES=$(/usr/bin/hotspot gen custom "$COUNT" "$SEC" "$DOWN_K" "$UP_K" "$QUOTA_M" "$DEVS_IN" "$WIN_IN" | tr '\n' ' ')
  MSG="Generated ${COUNT} custom voucher(s):"
elif [ "$ACTION" = "save_pack" ] && [ -n "$PID_IN" ]; then
  [ -z "$PLABEL_IN" ] && PLABEL_IN="Package"; [ -z "$PPRICE_IN" ] && PPRICE_IN="15 Tk"
  [ -z "$DUR_VAL" ] && DUR_VAL=1; case "$DUR_UNIT" in s|m|h|d) ;; *) DUR_UNIT="d" ;; esac
  MULT=86400; [ "$DUR_UNIT" = "s" ] && MULT=1; [ "$DUR_UNIT" = "m" ] && MULT=60; [ "$DUR_UNIT" = "h" ] && MULT=3600
  SEC=$(awk -v v="$DUR_VAL" -v m="$MULT" 'BEGIN{s=int(v*m+0.5);if(s<60)s=60;print s}')
  DOWN_K=$(awk -v m="${DOWN_M:-5}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  UP_K=$(awk -v m="${UP_M:-2}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  [ -z "$QUOTA_M" ] && QUOTA_M=0; [ -z "$DEVS_IN" ] && DEVS_IN=1; [ -z "$WIN_IN" ] && WIN_IN="00:00-23:59"
  awk -F'|' -v OFS='|' -v id="$PID_IN" -v l="$PLABEL_IN" -v pr="$PPRICE_IN" -v s="$SEC" -v d="$DOWN_K" -v u="$UP_K" -v q="$QUOTA_M" -v dv="$DEVS_IN" -v w="$WIN_IN" \
    '$1==id{$2=l;$3=pr;$4=s;$5=d;$6=u;$7=q;$8=dv;$9=w} {print}' "$PDB" > /tmp/pdb.tmp && mv /tmp/pdb.tmp "$PDB"
  /etc/hotspot/render_portal.sh >/dev/null 2>&1
  MSG="Updated package ${PLABEL_IN}."
elif [ "$ACTION" = "add_pack" ]; then
  [ -z "$PLABEL_IN" ] && PLABEL_IN="New Pack"; [ -z "$PPRICE_IN" ] && PPRICE_IN="50 Tk"
  [ -z "$DUR_VAL" ] && DUR_VAL=3; case "$DUR_UNIT" in s|m|h|d) ;; *) DUR_UNIT="d" ;; esac
  MULT=86400; [ "$DUR_UNIT" = "s" ] && MULT=1; [ "$DUR_UNIT" = "m" ] && MULT=60; [ "$DUR_UNIT" = "h" ] && MULT=3600
  SEC=$(awk -v v="$DUR_VAL" -v m="$MULT" 'BEGIN{s=int(v*m+0.5);if(s<60)s=60;print s}')
  DOWN_K=$(awk -v m="${DOWN_M:-8}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  UP_K=$(awk -v m="${UP_M:-3}" 'BEGIN{v=int(m*1024+0.5);if(v<64)v=64;print v}')
  [ -z "$QUOTA_M" ] && QUOTA_M=5120; [ -z "$DEVS_IN" ] && DEVS_IN=1; [ -z "$WIN_IN" ] && WIN_IN="00:00-23:59"
  NEW_PID="p$(date +%s | tail -c 4)"
  echo "${NEW_PID}|${PLABEL_IN}|${PPRICE_IN}|${SEC}|${DOWN_K}|${UP_K}|${QUOTA_M}|${DEVS_IN}|${WIN_IN}" >> "$PDB"
  /etc/hotspot/render_portal.sh >/dev/null 2>&1
  MSG="Added package ${PLABEL_IN}."
elif [ "$ACTION" = "del_pack" ] && [ -n "$PID_IN" ]; then
  [ "$(grep -c '|' "$PDB" 2>/dev/null || echo 0)" -gt 1 ] && awk -F'|' -v id="$PID_IN" '$1!=id' "$PDB" > /tmp/pdb.tmp && mv /tmp/pdb.tmp "$PDB" && /etc/hotspot/render_portal.sh >/dev/null 2>&1
  MSG="Deleted package ${PID_IN}."
elif [ "$ACTION" = "del_all_unused" ]; then
  : > "$VDB"
  log_ev "CLEARED_ALL_UNUSED"
  MSG="Cleared all unused vouchers."
elif [ "$ACTION" = "gen" ] && [ -n "$PACK" ]; then
  [ -z "$COUNT" ] && COUNT=1; [ "$COUNT" -lt 1 ] && COUNT=1; [ "$COUNT" -gt 50 ] && COUNT=50
  NEW_CODES=$(/usr/bin/hotspot gen "$PACK" "$COUNT" | tr '\n' ' ')
  MSG="Generated ${COUNT} (${PACK}) voucher(s):"
elif [ "$ACTION" = "kick" ] && [ -n "$TARGET" ]; then
  /usr/bin/hotspot kick "$TARGET" >/dev/null 2>&1
  log_ev "KICK $TARGET"
  MSG="Disconnected ${TARGET}."
elif [ "$ACTION" = "del" ] && [ -n "$CODE" ]; then
  sed -i "/^${CODE}|/d" "$VDB" 2>/dev/null
  MSG="Deleted voucher ${CODE}."
elif [ "$ACTION" = "approve_trx" ] && [ -n "$REQID" ]; then
  lock_db
  ROW=$(grep "^${REQID}|" "$TDB" | head -n 1)
  if [ -n "$ROW" ]; then
    CLIENT_MAC=$(echo "$ROW" | cut -d'|' -f3); CLIENT_IP=$(echo "$ROW" | cut -d'|' -f4)
    ORIG_PACK=$(echo "$ROW" | cut -d'|' -f6); TRXID=$(echo "$ROW" | cut -d'|' -f7 | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9' | head -c 20)
    [ -z "$PACK" ] && PACK="$ORIG_PACK"
    PROW=$(grep "^${PACK}|" "$PDB" 2>/dev/null | head -n 1); [ -z "$PROW" ] && PROW=$(head -n 1 "$PDB")
    SECONDS=$(echo "$PROW" | cut -d'|' -f4); DOWN_KBPS=$(echo "$PROW" | cut -d'|' -f5)
    UP_KBPS=$(echo "$PROW" | cut -d'|' -f6); QUOTA_MB=$(echo "$PROW" | cut -d'|' -f7); PWIN=$(echo "$PROW" | cut -d'|' -f9)
    if [ -z "$CLIENT_MAC" ] || [ "$CLIENT_MAC" = "UNKNOWN" ]; then
      CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$1==ip && $4!="00:00:00:00:00:00"{print tolower($4);exit}' /proc/net/arp)
      [ -z "$CLIENT_MAC" ] && CLIENT_MAC=$(awk -v ip="$CLIENT_IP" '$3==ip{print tolower($2);exit}' /tmp/dhcp.leases 2>/dev/null)
    fi
    COLLISION=0; [ -z "$TRXID" ] && COLLISION=1
    awk -F'|' -v id="$TRXID" '$8==id{f=1} END{exit !f}' "$ADB" 2>/dev/null && COLLISION=1
    awk -F'|' -v id="$TRXID" '$1==id{f=1} END{exit !f}' "$VDB" 2>/dev/null && COLLISION=1
    [ "$COLLISION" -eq 1 ] && BUY_ID=$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | tr -dc 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789' | head -c 6) || BUY_ID="$TRXID"
    QUOTA_BYTES=$((QUOTA_MB * 1048576)); EXPIRE_AT=$(( $(date +%s) + SECONDS ))
    IFACE=$(/etc/hotspot/get_iface.sh 2>/dev/null)
    if [ -n "$CLIENT_MAC" ] && [ "$CLIENT_MAC" != "UNKNOWN" ] && [ -n "$IFACE" ]; then
      /usr/bin/hotspot kick "$CLIENT_MAC" >/dev/null 2>&1
      SLOT=10; while grep -q "^${SLOT}|" "$ADB" 2>/dev/null; do SLOT=$((SLOT + 1)); done
      iptables -t nat -I HOTSPOT_PREROUTING 1 -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${BUY_ID}" -j RETURN 2>/dev/null || true
      iptables -I HOTSPOT_FORWARD 1 -i "$IFACE" -s "$CLIENT_IP" -m mac --mac-source "$CLIENT_MAC" -m comment --comment "PACK:${BUY_ID}" -j ACCEPT 2>/dev/null || true
      iptables -I HOTSPOT_FORWARD 1 -o "$IFACE" -d "$CLIENT_IP" -m comment --comment "PACK:${BUY_ID}" -j ACCEPT 2>/dev/null || true
      tc class replace dev "$IFACE" parent 1:1 classid 1:$SLOT htb rate ${DOWN_KBPS}kbit ceil ${DOWN_KBPS}kbit 2>/dev/null || true
      tc qdisc replace dev "$IFACE" parent 1:$SLOT handle ${SLOT}: sfq perturb 10 2>/dev/null || true
      tc filter replace dev "$IFACE" protocol ip parent 1: prio $SLOT u32 match ip dst ${CLIENT_IP}/32 flowid 1:$SLOT 2>/dev/null || true
      tc filter replace dev "$IFACE" parent ffff: protocol ip prio $SLOT u32 match ip src ${CLIENT_IP}/32 police rate ${UP_KBPS}kbit burst 64k drop flowid :1 2>/dev/null || true
      command -v conntrack >/dev/null 2>&1 && conntrack -D -s "$CLIENT_IP" >/dev/null 2>&1 || true
      [ -n "$PWIN" ] && [ "$PWIN" != "00:00-23:59" ] && echo "${BUY_ID}|${PWIN}" >> "$WDB"
      echo "${SLOT}|${CLIENT_MAC}|${CLIENT_IP}|${EXPIRE_AT}|${DOWN_KBPS}|${UP_KBPS}|${QUOTA_BYTES}|${BUY_ID}" >> "$ADB"
    fi
    awk -F'|' -v OFS='|' -v id="$REQID" -v vc="$BUY_ID" -v pk="$PACK" '$1==id{$6=pk;$8="APPROVED";$9=vc} {print}' "$TDB" > /tmp/trx.tmp && mv /tmp/trx.tmp "$TDB"
    log_ev "APPROVED trx=$TRXID buy_id=$BUY_ID pack=$PACK"
    MSG="Approved ${TRXID} &bull; ID: ${BUY_ID}"
  fi
  unlock_db
elif [ "$ACTION" = "reject_trx" ] && [ -n "$REQID" ]; then
  lock_db
  awk -F'|' -v OFS='|' -v id="$REQID" '$1==id{$8="REJECTED"} {print}' "$TDB" > /tmp/trx.tmp && mv /tmp/trx.tmp "$TDB"
  unlock_db
  MSG="Rejected ${REQID}."
fi

DAY_START=$(( $(date +%s) - 86400 ))
REV_STATS=$(awk -F'|' -v ds="$DAY_START" '
  NR==FNR { gsub(/[^0-9]/,"",$3); price[$1]=$3+0; next }
  $8=="APPROVED" { p=price[$6]; tot+=p; cnt++; if($5=="bKash") bk+=p; else ng+=p; if($2>=ds){ today+=p; tcnt++; } }
  END { printf "%d|%d|%d|%d|%d|%d", today+0, tcnt+0, tot+0, cnt+0, bk+0, ng+0 }
' "$PDB" "$TDB")
REV_TODAY=$(echo "$REV_STATS" | cut -d'|' -f1); CNT_TODAY=$(echo "$REV_STATS" | cut -d'|' -f2)
REV_ALL=$(echo "$REV_STATS" | cut -d'|' -f3); CNT_ALL=$(echo "$REV_STATS" | cut -d'|' -f4)
REV_BK=$(echo "$REV_STATS" | cut -d'|' -f5); REV_NG=$(echo "$REV_STATS" | cut -d'|' -f6)

ACTIVE_COUNT=$(grep -c '|' "$ADB" 2>/dev/null || echo 0)
PAUSED_COUNT=$(grep -c '|' "$PDB_PAUSED" 2>/dev/null || echo 0)
UNUSED_COUNT=$(grep -c '|' "$VDB" 2>/dev/null || echo 0)
PACK_COUNT=$(grep -c '|' "$PDB" 2>/dev/null || echo 0)
PENDING_COUNT=$(awk -F'|' 'NF==9 && $8=="PENDING"{c++} END{print c+0}' "$TDB")
SHOW_MODAL="none"; [ "$PENDING_COUNT" -gt 0 ] || [ "$POPUP" = "trx" ] && SHOW_MODAL="flex"

cat << 'CSS_EOF'
<!DOCTYPE html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Hotspot Admin</title><style>
*{box-sizing:border-box}
body{font-family:system-ui,-apple-system,sans-serif;background:#080d18;color:#f8fafc;margin:0;padding:12px}
.shell{max-width:920px;margin:0 auto;display:flex;flex-direction:column;gap:12px}
.topbar{display:flex;justify-content:space-between;align-items:center;gap:8px;background:rgba(255,255,255,.06);
border:1px solid rgba(255,255,255,.14);border-radius:16px;padding:10px 12px}
h1{font-size:16px;margin:0;color:#7dd3fc}.live-dot{width:8px;height:8px;border-radius:50%;background:#4ade80;display:inline-block;margin-right:6px}
.nav{display:flex;gap:6px;overflow-x:auto;padding-bottom:2px}
.nav a{padding:9px 12px;border-radius:12px;text-decoration:none;font-size:12px;font-weight:700;color:#cbd5e1;
background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.12);white-space:nowrap}
.nav a.on{background:#0284c7;color:#fff;border-color:#38bdf8}
.btn{display:inline-block;padding:7px 10px;border-radius:10px;text-decoration:none;font-weight:700;
font-size:12px;border:1px solid rgba(255,255,255,.16);cursor:pointer;white-space:nowrap}
.btn-blue{background:#0284c7;color:#fff}.btn-green{background:#22c55e;color:#032211}
.btn-amber{background:#fbbf24;color:#291302}.btn-red{background:rgba(239,68,68,.25);color:#fecaca}
.btn-gray{background:rgba(255,255,255,.09);color:#e2e8f0}
.card{background:rgba(255,255,255,.05);border:1px solid rgba(255,255,255,.12);border-radius:18px;padding:14px;margin-bottom:12px}
.card h2{font-size:12px;margin:0 0 10px;color:#94a3b8;text-transform:uppercase;letter-spacing:.6px}
.grid-2{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-bottom:8px}
.grid-3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:6px;margin-bottom:8px}
.dur-split{display:flex;gap:6px}.dur-split input{flex:1;min-width:0}.dur-split select{flex:1;min-width:0}
.field label{display:block;font-size:11px;color:#94a3b8;margin-bottom:3px}
select,input[type=number],input[type=text]{width:100%;background:rgba(10,15,28,.7);color:#fff;
border:1px solid rgba(255,255,255,.14);border-radius:10px;padding:8px;font-size:13px}
.item{background:rgba(15,23,42,.5);border:1px solid rgba(255,255,255,.08);border-radius:14px;
padding:11px;margin-bottom:8px;display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap}
.badge{font-family:monospace;font-weight:700;font-size:14px;color:#38bdf8}.sub{font-size:12px;color:#94a3b8}
.rev-val{font-size:18px;font-weight:800;color:#4ade80}.alert{background:rgba(16,185,129,.18);border:1px solid rgba(52,211,153,.35);padding:12px;border-radius:14px;margin-bottom:12px;font-size:13px}
.code-box{font-family:monospace;font-size:16px;font-weight:700;color:#4ade80;margin:6px 0}
.modal-bg{position:fixed;inset:0;background:rgba(4,8,18,.75);justify-content:center;align-items:center;padding:14px;z-index:999}
.modal-box{width:100%;max-width:440px;background:#0f172a;border:1px solid rgba(255,255,255,.18);border-radius:20px;padding:16px}
.modal-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:10px}
.trx-card{background:rgba(10,15,28,.7);border:1px solid rgba(255,255,255,.12);border-radius:14px;padding:11px;margin-bottom:8px}
.trx-top{display:flex;justify-content:space-between;align-items:center;margin-bottom:4px}
.trx-code{font-family:monospace;font-size:15px;font-weight:700;color:#4ade80;margin-left:6px}
.trx-actions{display:flex;gap:6px;margin-top:8px;align-items:center}.trx-actions select{padding:7px;font-size:12px;flex:1}
.tag-bkash{background:#e2136e;color:#fff;font-size:11px;padding:2px 7px;border-radius:6px}
.tag-nagad{background:#f6921e;color:#111;font-size:11px;padding:2px 7px;border-radius:6px}
@media(min-width:760px){
  .body-grid{display:grid;grid-template-columns:205px 1fr;gap:14px;align-items:start}
  .nav{flex-direction:column;background:rgba(255,255,255,.04);border:1px solid rgba(255,255,255,.1);border-radius:16px;padding:8px}
}
</style><script>
var lastPending=0;
document.addEventListener("DOMContentLoaded",function(){
  var b=document.getElementById("trxBtn");if(b)lastPending=parseInt(b.getAttribute("data-count")||"0",10);
});
function dingAlert(){try{if(navigator.vibrate)navigator.vibrate([200,100,200]);}catch(e){}}
function copyText(t,b){if(navigator.clipboard)navigator.clipboard.writeText(t);var o=b.innerText;b.innerText="Copied";setTimeout(function(){b.innerText=o;},1200);}
function lockBtn(f,l){var b=f.querySelector("button[type=submit]");if(b){b.disabled=true;b.innerText=l;}}
function openTrxModal(){var m=document.getElementById("trxModal");if(m)m.style.display="flex";}
function closeTrxModal(){var m=document.getElementById("trxModal");if(m)m.style.display="none";}
function filterList(id,sel){
  var q=(document.getElementById(id).value||"").toLowerCase();
  document.querySelectorAll(sel).forEach(function(e){e.style.display=e.innerText.toLowerCase().indexOf(q)>-1?"flex":"none";});
}
setInterval(function(){
  var ae=document.activeElement;if(ae&&(ae.tagName==="SELECT"||ae.tagName==="INPUT"))return;
  fetch("/cgi-bin/index.sh?poll=1&_="+Date.now(),{cache:"no-store"}).then(function(r){return r.text();})
  .then(function(h){var d=document.createElement("div");d.innerHTML=h;var m=d.querySelector("#meta");if(!m)return;
    var p=parseInt(m.getAttribute("data-pending")||"0",10);m.remove();
    var b=document.getElementById("trxBtn");if(b){b.setAttribute("data-count",p);b.innerText="TrxID ("+p+")";}
    var body=document.getElementById("trxBody");if(body)body.innerHTML=d.innerHTML;
    if(p>lastPending){openTrxModal();dingAlert();}lastPending=p;
  }).catch(function(){});
},3000);
</script></head><body><div class="shell">
CSS_EOF

T_ACT=""; T_VOU=""; T_PCK=""; T_OVR=""
case "$TAB" in
  vouchers) T_VOU="on" ;;
  packages) T_PCK="on" ;;
  overview) T_OVR="on" ;;
  *) T_ACT="on"; TAB="active" ;;
esac

echo "<div class='topbar'><div><span class='live-dot'></span><b>${WIFI_NAME} Admin</b></div>"
echo "<div style='display:flex;gap:6px'><button id='trxBtn' data-count='${PENDING_COUNT}' type='button' class='btn btn-amber' onclick='openTrxModal()'>TrxID (${PENDING_COUNT})</button>"
echo "<a href='/cgi-bin/index.sh?tab=${TAB}' class='btn btn-blue'>Refresh</a></div></div>"

if [ -n "$MSG" ]; then
  echo "<div class='alert'><div>${MSG}</div>"
  [ -n "$NEW_CODES" ] && echo "<div class='code-box'>${NEW_CODES}</div><button class='btn btn-green' onclick=\"copyText('${NEW_CODES}',this)\">Copy All</button>"
  echo "</div>"
fi

echo "<div id='trxModal' class='modal-bg' style='display:${SHOW_MODAL};' onclick=\"if(event.target===this)closeTrxModal()\"><div class='modal-box'>"
echo "<div class='modal-head'><b>Payment TrxID Queue (${PENDING_COUNT})</b><button type='button' class='btn btn-gray' onclick='closeTrxModal()'>&times;</button></div>"
echo "<div id='trxBody'>"; render_trx_body; echo "</div></div></div>"

echo "<div class='body-grid'><div class='nav'>"
echo "  <a class='${T_ACT}' href='/cgi-bin/index.sh?tab=active'>Active Users (${ACTIVE_COUNT})</a>"
echo "  <a class='${T_VOU}' href='/cgi-bin/index.sh?tab=vouchers'>Unused Vouchers (${UNUSED_COUNT})</a>"
echo "  <a class='${T_PCK}' href='/cgi-bin/index.sh?tab=packages'>Portal Packages (${PACK_COUNT})</a>"
echo "  <a class='${T_OVR}' href='/cgi-bin/index.sh?tab=overview'>Overview &amp; Tools</a>"
echo "</div><div class='main'>"

if [ "$TAB" = "active" ]; then
  NOW=$(date +%s)
  echo "<div class='card'><div style='display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:10px'>"
  echo "<h2 style='margin:0'>Active Buyers (${ACTIVE_COUNT})</h2>"
  echo "<input type='text' id='fltAct' placeholder='Filter ID/IP/MAC...' onkeyup=\"filterList('fltAct','.act-item')\" style='max-width:170px'></div>"
  HAS_A=0
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES VCODE; do
    [ -z "$MAC" ] && continue; HAS_A=1
    REM=$((EXP - NOW)); [ "$REM" -lt 0 ] && REM=0
    HRS=$((REM / 3600)); MINS=$(((REM % 3600) / 60))
    USED=$(iptables -L HOTSPOT_FORWARD -v -n -x 2>/dev/null | awk -v tag="/* PACK:${VCODE} */" 'index($0,tag)>0{s+=$2} END{print s+0}')
    USED_MB=$(awk -v b="$USED" 'BEGIN{printf "%.1f MB",b/1048576}')
    [ "$QBYTES" -gt 0 ] && Q_MB=$(awk -v b="$QBYTES" 'BEGIN{printf "%.0f MB",b/1048576}') || Q_MB="Unlim"
    HNAME=$(get_host "$MAC" "$IP"); [ -n "$HNAME" ] && HTAG=" &bull; <b>${HNAME}</b>" || HTAG=""
    echo "<div class='item act-item'><div><div><span class='badge'>${VCODE}</span> &bull; <b>${HRS}h ${MINS}m</b></div>"
    echo "<div class='sub'>${USED_MB}/${Q_MB} &bull; ${IP} (${MAC})${HTAG}</div></div>"
    echo "<div style='display:flex;gap:4px;flex-wrap:wrap'>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=extend&target=${VCODE}&ext=1800' class='btn btn-gray'>+30m</a>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=extend&target=${VCODE}&ext=3600' class='btn btn-gray'>+1h</a>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=extend&target=${VCODE}&ext=86400' class='btn btn-gray'>+1d</a>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=pause&target=${VCODE}' class='btn btn-amber'>Pause</a>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=kick&target=${VCODE}' class='btn btn-red'>Kick</a></div></div>"
  done < "$ADB"
  [ "$HAS_A" -eq 0 ] && echo "<div class='sub'>No active buyers.</div>"
  echo "</div>"

  echo "<div class='card'><h2>Paused Buyers (${PAUSED_COUNT})</h2>"
  HAS_P=0
  while IFS='|' read -r SLOT MAC IP EXP DOWN UP QBYTES VCODE; do
    [ -z "$MAC" ] && continue; HAS_P=1
    echo "<div class='item'><div><span class='badge'>${VCODE}</span> <span class='sub'>&bull; ${IP} (${MAC})</span></div>"
    echo "<div style='display:flex;gap:4px'><a href='/cgi-bin/index.sh?tab=active&action=resume&target=${VCODE}' class='btn btn-green'>Resume</a>"
    echo "<a href='/cgi-bin/index.sh?tab=active&action=kick&target=${VCODE}' class='btn btn-red'>Kick</a></div></div>"
  done < "$PDB_PAUSED"
  [ "$HAS_P" -eq 0 ] && echo "<div class='sub'>No paused buyers.</div>"
  echo "</div>"

elif [ "$TAB" = "vouchers" ]; then
  echo "<div class='card'><h2>Quick Preset Vouchers</h2>"
  echo "<form action='/cgi-bin/index.sh' method='GET' style='display:flex;gap:8px' onsubmit=\"lockBtn(this,'Creating...')\">"
  echo "<input type='hidden' name='tab' value='vouchers'><input type='hidden' name='action' value='gen'>"
  echo "<select name='pack'>"; pack_options ""; echo "</select>"
  echo "<input type='number' name='count' value='1' min='1' max='50' style='width:70px'>"
  echo "<button type='submit' class='btn btn-green'>Create</button></form></div>"

  echo "<div class='card'><h2>Custom Voucher Builder</h2>"
  echo "<form action='/cgi-bin/index.sh' method='GET' onsubmit=\"lockBtn(this,'Creating...')\">"
  echo "<input type='hidden' name='tab' value='vouchers'><input type='hidden' name='action' value='custom'>"
  echo "<div class='grid-2'><div class='field'><label>Duration</label><div class='dur-split'>"
  echo "<input type='number' name='dur_val' value='6' min='1' step='0.5' required>"
  echo "<select name='dur_unit'><option value='m'>Min</option><option value='h' selected>Hour</option><option value='d'>Day</option></select></div></div>"
  echo "<div class='field'><label>Quota (MB, 0=Unlim)</label><input type='number' name='quota' value='1024' min='0' required></div>"
  echo "<div class='field'><label>Down (Mbps)</label><input type='number' name='down' value='5' min='0.5' step='0.5' required></div>"
  echo "<div class='field'><label>Up (Mbps)</label><input type='number' name='up' value='2' min='0.5' step='0.5' required></div>"
  echo "<div class='field'><label>Devices</label><input type='number' name='devs' value='1' min='1' max='10' required></div>"
  echo "<div class='field'><label>Window</label><input type='text' name='win' value='00:00-23:59' required></div></div>"
  echo "<div style='display:flex;gap:8px'><input type='number' name='count' value='1' min='1' max='50' style='width:75px'>"
  echo "<button type='submit' class='btn btn-amber' style='flex:1'>Generate Custom</button></div></form></div>"

  echo "<div class='card'><div style='display:flex;justify-content:space-between;align-items:center;gap:8px;margin-bottom:10px'>"
  echo "<h2 style='margin:0'>Unused Vouchers (${UNUSED_COUNT})</h2>"
  echo "<div style='display:flex;gap:6px'><input type='text' id='fltUnu' placeholder='Code...' onkeyup=\"filterList('fltUnu','.unu-item')\" style='max-width:110px'>"
  echo "<a href='/cgi-bin/index.sh?tab=vouchers&action=del_all_unused' class='btn btn-red' onclick=\"return confirm('Clear all unused vouchers?')\">Clear All</a></div></div>"
  HAS_U=0
  while IFS='|' read -r VCODE SEC DOWN UP QUOTA DEVS WIN; do
    [ -z "$VCODE" ] && continue; HAS_U=1
    echo "<div class='item unu-item'><div><span class='badge'>${VCODE}</span> <span class='sub'>&bull; ${SEC}s &bull; ${QUOTA}MB &bull; ${DEVS:-1}dev</span></div>"
    echo "<div style='display:flex;gap:6px'><button class='btn btn-gray' onclick=\"copyText('${VCODE}',this)\">Copy</button>"
    echo "<a href='/cgi-bin/index.sh?tab=vouchers&action=del&code=${VCODE}' class='btn btn-red'>Del</a></div></div>"
  done < "$VDB"
  [ "$HAS_U" -eq 0 ] && echo "<div class='sub'>No unused vouchers.</div>"
  echo "</div>"

elif [ "$TAB" = "packages" ]; then
  echo "<div class='card'><h2>Portal Packages (${PACK_COUNT})</h2>"
  while IFS='|' read -r PID PLABEL PPRICE PSEC PDOWN PUP PQUOTA PDEVS PWIN; do
    [ -z "$PID" ] && continue
    [ -z "$PDEVS" ] && PDEVS=1; [ -z "$PWIN" ] && PWIN="00:00-23:59"
    DM=$(awk -v d="$PDOWN" 'BEGIN{v=sprintf("%.1f",d/1024);sub(/\.0$/,"",v);print v}')
    UM=$(awk -v u="$PUP" 'BEGIN{v=sprintf("%.1f",u/1024);sub(/\.0$/,"",v);print v}')
    echo "<form action='/cgi-bin/index.sh' method='GET' class='card' style='margin-bottom:10px' onsubmit=\"lockBtn(this,'Saving...')\">"
    echo "<input type='hidden' name='tab' value='packages'><input type='hidden' name='action' value='save_pack'><input type='hidden' name='pid' value='${PID}'>"
    echo "<div class='grid-2'><div class='field'><label>Name</label><input type='text' name='plabel' value=\"${PLABEL}\" required></div>"
    echo "<div class='field'><label>Price</label><input type='text' name='pprice' value=\"${PPRICE}\" required></div></div>"
    echo "<div class='grid-2'><div class='field'><label>Seconds</label><input type='number' name='dur_val' value='${PSEC}' min='60' required><input type='hidden' name='dur_unit' value='s'></div>"
    echo "<div class='field'><label>Quota (MB)</label><input type='number' name='quota' value='${PQUOTA}' min='0' required></div></div>"
    echo "<div class='grid-2'><div class='field'><label>Devices</label><input type='number' name='devs' value='${PDEVS}' min='1' max='10' required></div>"
    echo "<div class='field'><label>Window</label><input type='text' name='win' value='${PWIN}' required></div></div>"
    echo "<div class='grid-3'><div class='field'><label>Down (M)</label><input type='number' name='down' value='${DM}' step='0.5' required></div>"
    echo "<div class='field'><label>Up (M)</label><input type='number' name='up' value='${UM}' step='0.5' required></div>"
    echo "<div class='field'><label>&nbsp;</label><div style='display:flex;gap:4px'><button type='submit' class='btn btn-green' style='flex:1'>Save</button>"
    echo "<a href='/cgi-bin/index.sh?tab=packages&action=del_pack&pid=${PID}' class='btn btn-red'>Del</a></div></div></div></form>"
  done < "$PDB"

  echo "<form action='/cgi-bin/index.sh' method='GET' class='card' style='border-style:dashed' onsubmit=\"lockBtn(this,'Adding...')\">"
  echo "<input type='hidden' name='tab' value='packages'><input type='hidden' name='action' value='add_pack'>"
  echo "<div class='sub' style='font-weight:700;margin-bottom:8px;color:#7dd3fc'>+ ADD PACKAGE</div>"
  echo "<div class='grid-2'><div class='field'><label>Name</label><input type='text' name='plabel' required></div>"
  echo "<div class='field'><label>Price</label><input type='text' name='pprice' required></div></div>"
  echo "<div class='grid-2'><div class='field'><label>Duration</label><div class='dur-split'>"
  echo "<input type='number' name='dur_val' value='1' min='1' step='0.5' required>"
  echo "<select name='dur_unit'><option value='m'>Min</option><option value='h'>Hour</option><option value='d' selected>Day</option></select></div></div>"
  echo "<div class='field'><label>Quota (MB)</label><input type='number' name='quota' value='0' min='0' required></div></div>"
  echo "<div class='grid-2'><div class='field'><label>Devices</label><input type='number' name='devs' value='1' min='1' max='10' required></div>"
  echo "<div class='field'><label>Window</label><input type='text' name='win' value='00:00-23:59' required></div></div>"
  echo "<div class='grid-3'><div class='field'><label>Down (M)</label><input type='number' name='down' value='10' step='0.5' required></div>"
  echo "<div class='field'><label>Up (M)</label><input type='number' name='up' value='4' step='0.5' required></div>"
  echo "<div class='field'><label>&nbsp;</label><button type='submit' class='btn btn-amber' style='width:100%'>Add</button></div></div></form></div>"

else
  echo "<div class='card'><h2>Revenue Summary</h2><div class='grid-2'>"
  echo "<div><div class='sub'>24h (${CNT_TODAY} sales)</div><div class='rev-val'>${REV_TODAY} Tk</div></div>"
  echo "<div><div class='sub'>7d (${CNT_ALL} sales)</div><div class='rev-val'>${REV_ALL} Tk</div></div></div>"
  echo "<div class='sub'>bKash: <b>${REV_BK} Tk</b> &bull; Nagad: <b>${REV_NG} Tk</b></div></div>"

  echo "<div class='card'><h2>Portal &amp; Security Settings</h2>"
  echo "<form action='/cgi-bin/index.sh' method='GET' onsubmit=\"lockBtn(this,'Saving...')\">"
  echo "<input type='hidden' name='tab' value='overview'><input type='hidden' name='action' value='save_portal'>"
  echo "<div class='grid-2'><div class='field'><label>Wi-Fi Name</label><input type='text' name='wifi_name' value=\"${WIFI_NAME}\" required></div>"
  echo "<div class='field'><label>WhatsApp (880...)</label><input type='text' name='wa_num' value='${WA_NUM}' required></div>"
  echo "<div class='field'><label>bKash</label><input type='text' name='bkash_num' value='${BKASH_NUM}' required></div>"
  echo "<div class='field'><label>Nagad</label><input type='text' name='nagad_num' value='${NAGAD_NUM}' required></div></div>"
  echo "<div class='field' style='margin-bottom:8px'><label>New Admin Password</label><input type='text' name='admin_pass' placeholder='Leave blank to keep'></div>"
  echo "<button type='submit' class='btn btn-green' style='width:100%'>Save Settings</button></form></div>"
fi

echo "</div></div></div></body></html>"
EOF
chmod +x /www/hotspot-admin/cgi-bin/index.sh

echo "[7/7] Configuring uhttpd, boot service, and 1-minute cron..."
uci set uhttpd.hotspot=uhttpd
uci set uhttpd.hotspot.listen_http='0.0.0.0:8080'
uci set uhttpd.hotspot.home='/www/hotspot'
uci set uhttpd.hotspot.cgi_prefix='/cgi-bin'
uci set uhttpd.hotspot.script_timeout='30'
uci set uhttpd.hotspot.network_timeout='30'
uci set uhttpd.hotspot.error_page='/index.html'

uci set uhttpd.admin=uhttpd
uci set uhttpd.admin.listen_http='0.0.0.0:8081'
uci set uhttpd.admin.home='/www/hotspot-admin'
uci set uhttpd.admin.cgi_prefix='/cgi-bin'
uci set uhttpd.admin.config='/etc/hotspot-admin.conf'
uci set uhttpd.admin.script_timeout='30'
uci set uhttpd.admin.network_timeout='30'
uci commit uhttpd

cat << 'EOF' > /etc/init.d/hotspot
#!/bin/sh /etc/rc.common
START=95
STOP=10
USE_PROCD=1
start_service() { /etc/hotspot/restore.sh; }
EOF
chmod +x /etc/init.d/hotspot
/etc/init.d/hotspot enable

mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -q "/etc/hotspot/cleanup.sh" /etc/crontabs/root || echo "* * * * * /etc/hotspot/cleanup.sh" >> /etc/crontabs/root
/etc/init.d/cron enable >/dev/null 2>&1 || true
/etc/init.d/cron restart >/dev/null 2>&1 || true
/etc/init.d/uhttpd restart >/dev/null 2>&1 || true
/etc/hotspot/restore.sh

DET_IFACE=$(/etc/hotspot/get_iface.sh)
DET_IP=$(/etc/hotspot/get_ip.sh)
echo "=========================================================="
echo " Hotspot Setup Complete!"
echo " Interface     : ${DET_IFACE}"
echo " Buyer Portal  : http://${DET_IP}:8080"
echo " Admin Panel   : http://${DET_IP}:8081 (user: admin / pass: ${ADMIN_PASS})"
echo " CLI Commands  : hotspot {gen|status|kick|pause|resume|backup|restart}"
echo "=========================================================="
