#!/bin/sh
# ==============================================================================
# Mahin Wi-Fi Zone v4 - All-in-One Production Setup for DroidSpaces OpenWrt
# New in v4:
#   - Fixed Admin Tab Bar layout (flex: 0 0 auto + flex-start) so "Overview &
#     Sessions" never clips on mobile viewports
#   - Fixed literal ($voucher_count) variable expansion in Vouchers header
#   - Live Countdown Timer on Generated Vouchers: displays real-time ticking
#     remaining time for active redeemed vouchers, plus Ready / Expired badges
#   - Includes all v3 features: Active Package Guard, Tabbed Admin Panel, and
#     custom typed Speed (Mbps) & Duration controls across sessions/vouchers/pkgs
# ==============================================================================

set -e

echo "=========================================================="
echo "  Installing Mahin Wi-Fi Zone v4 Captive Portal System"
echo "=========================================================="

# 1. Create required directories & initialize flat-file databases
mkdir -p /etc/mahin-wifi /www/cgi-bin

touch /etc/mahin-wifi/transactions.db \
      /etc/mahin-wifi/sessions.db \
      /etc/mahin-wifi/emergency.db \
      /etc/mahin-wifi/vouchers.db \
      /etc/mahin-wifi/packages.db \
      /etc/mahin-wifi/pushed.db \
      /etc/mahin-wifi/notice.txt \
      /etc/mahin-wifi/logo.txt

# Remove any corrupted 'unknown' rows from previous runs
sed -i '/^unknown|/d;/|unknown|/d' /etc/mahin-wifi/transactions.db 2>/dev/null || true

# Default configuration (editable from Admin Panel)
if [ ! -f /etc/mahin-wifi/config.env ]; then
cat << 'EOF_CFG' > /etc/mahin-wifi/config.env
PORTAL_IP="10.90.10.80"
VAP_IFACE="vaplan0"
VAP_SUBNET="10.90.10.0/24"
MGMT_SUBNET="172.28.0.0/16"
ZONE_NAME="Mahin Wi-Fi Zone"
LOGO_TEXT="M"
ACCENT_COLOR="#007AFF"
FEATURED_PKG=""
BKASH_NUM="01794302595"
NAGAD_NUM="01794302595"
ADMIN_PASS="admin1234"
EOF_CFG
fi

# Seed default packages if packages.db is empty
# Format: ID|NAME_EN|NAME_BN|PRICE|DURATION_SEC|SPEED_MBPS|TAG_EN|TAG_BN|DESC_EN|DESC_BN|VISIBLE
if [ ! -s /etc/mahin-wifi/packages.db ]; then
cat << 'EOF_PKGS' > /etc/mahin-wifi/packages.db
1h|1 Hour|১ ঘণ্টা|15|3600|5|Quick Pass|দ্রুত প্যাক|High-speed browsing & streaming for 60 minutes.|৬০ মিনিটের জন্য হাই-স্পিড ইন্টারনেট।|1
1d|1 Day|১ দিন (২৪ ঘণ্টা)|40|86400|10|Popular|জনপ্রিয়|24 hours non-stop Wi-Fi with zero data cap.|২৪ ঘণ্টা বিরতিহীন আনলিমিটেড ওয়াই-ফাই।|1
7d|Weekly Pro|সাপ্তাহিক প্রো (৭ দিন)|150|604800|15|Best Value|সেরা অফার|7 days full-speed internet for gaming & HD video.|৭ দিন ফুল-স্পিড ইন্টারনেট ও গেমিং।|1
30d|Monthly Ultra|মাসিক আল্ট্রা (৩০ দিন)|450|2592000|25|30 Days|৩০ দিন|30 days ultra-fast priority bandwidth & relink.|৩০ দিন আল্ট্রা-ফাস্ট স্পিড ও রিলিংক সুবিধা।|1
EOF_PKGS
fi

chmod 755 /etc/mahin-wifi
chmod 666 /etc/mahin-wifi/*.db /etc/mahin-wifi/notice.txt /etc/mahin-wifi/logo.txt /etc/mahin-wifi/config.env

# 2. Shared POSIX Shell Helper Library (/etc/mahin-wifi/common.sh)
cat << 'EOF_COMMON' > /etc/mahin-wifi/common.sh
#!/bin/sh
[ -f /etc/mahin-wifi/config.env ] && . /etc/mahin-wifi/config.env
PORTAL_IP="${PORTAL_IP:-10.90.10.80}"
VAP_IFACE="${VAP_IFACE:-vaplan0}"
VAP_SUBNET="${VAP_SUBNET:-10.90.10.0/24}"
MGMT_SUBNET="${MGMT_SUBNET:-172.28.0.0/16}"
ZONE_NAME="${ZONE_NAME:-Mahin Wi-Fi Zone}"
LOGO_TEXT="${LOGO_TEXT:-M}"
ACCENT_COLOR="${ACCENT_COLOR:-#007AFF}"
FEATURED_PKG="${FEATURED_PKG:-}"
BKASH_NUM="${BKASH_NUM:-01794302595}"
NAGAD_NUM="${NAGAD_NUM:-01794302595}"
ADMIN_PASS="${ADMIN_PASS:-admin1234}"

IPT="iptables"
command -v iptables-legacy >/dev/null 2>&1 && IPT="iptables-legacy"

read_post_data() {
    if [ "$REQUEST_METHOD" = "POST" ] && [ -n "$CONTENT_LENGTH" ] && [ "$CONTENT_LENGTH" -gt 0 ] 2>/dev/null; then
        dd bs=1 count="$CONTENT_LENGTH" 2>/dev/null
    fi
}

urldecode() {
    printf '%s' "$1" | tr '+' ' ' | awk '
    BEGIN {
        for (i = 0; i < 16; i++) {
            h = sprintf("%x", i); hex[h] = i
            H = sprintf("%X", i); hex[H] = i
        }
    }
    {
        out = ""
        len = length($0)
        for (i = 1; i <= len; i++) {
            c = substr($0, i, 1)
            if (c == "%" && i + 2 <= len) {
                h1 = substr($0, i + 1, 1)
                h2 = substr($0, i + 2, 1)
                if ((h1 in hex) && (h2 in hex)) {
                    out = out sprintf("%c", hex[h1] * 16 + hex[h2])
                    i += 2
                    continue
                }
            }
            out = out c
        }
        print out
    }'
}

get_param() {
    raw="$1"
    key="$2"
    val=$(printf '%s' "$raw" | tr '&' '\n' | awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }')
    urldecode "$val" | tr -d '\r\n|'
}

get_param_raw_b64() {
    raw="$1"
    key="$2"
    val=$(printf '%s' "$raw" | tr '&' '\n' | awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }')
    urldecode "$val" | tr -d '\r\n'
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/	/\\t/g' | tr '\n' ' '
}

html_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

get_client_mac() {
    ip="$1"
    mac=$(awk -v ip="$ip" '$1 == ip && $4 != "00:00:00:00:00:00" { print tolower($4); exit }' /proc/net/arp 2>/dev/null)
    [ -z "$mac" ] && mac="none"
    printf '%s' "$mac"
}

lookup_pkg_row() {
    q="$1"
    awk -F'|' -v q="$q" '$1 == q || $2 == q { print; exit }' /etc/mahin-wifi/packages.db 2>/dev/null
}

pkg_name() {
    row=$(lookup_pkg_row "$1")
    if [ -n "$row" ]; then
        printf '%s' "$row" | cut -d'|' -f2
        return
    fi
    case "$1" in
        1h|"1 Hour"|*Hour*) printf '1 Hour' ;;
        1d|"1 Day"|*Day*) printf '1 Day' ;;
        7d|"Weekly Pro"|*Week*) printf 'Weekly Pro' ;;
        30d|"Monthly Ultra"|*Month*) printf 'Monthly Ultra' ;;
        *) printf '%s' "$1" ;;
    esac
}

pkg_duration() {
    row=$(lookup_pkg_row "$1")
    if [ -n "$row" ]; then
        d=$(printf '%s' "$row" | cut -d'|' -f5)
        [ -n "$d" ] && [ "$d" -gt 0 ] 2>/dev/null && echo "$d" && return
    fi
    case "$1" in
        1h|"1 Hour"|*Hour*) echo 3600 ;;
        1d|"1 Day"|*Day*) echo 86400 ;;
        7d|"Weekly Pro"|*Week*) echo 604800 ;;
        30d|"Monthly Ultra"|*Month*) echo 2592000 ;;
        5m|"Emergency 5m") echo 300 ;;
        *) echo 86400 ;;
    esac
}

pkg_price() {
    row=$(lookup_pkg_row "$1")
    if [ -n "$row" ]; then
        p=$(printf '%s' "$row" | cut -d'|' -f4)
        [ -n "$p" ] && echo "$p" && return
    fi
    case "$1" in
        1h|"1 Hour"|*Hour*) echo 15 ;;
        1d|"1 Day"|*Day*) echo 40 ;;
        7d|"Weekly Pro"|*Week*) echo 150 ;;
        30d|"Monthly Ultra"|*Month*) echo 450 ;;
        *) echo 0 ;;
    esac
}

pkg_speed() {
    row=$(lookup_pkg_row "$1")
    if [ -n "$row" ]; then
        s=$(printf '%s' "$row" | cut -d'|' -f6)
        [ -n "$s" ] && echo "$s" && return
    fi
    case "$1" in
        5m|"Emergency 5m") echo 2 ;;
        *) echo 0 ;;
    esac
}

is_speed_unlimited() {
    awk -v m="${1:-0}" 'BEGIN { exit ((m + 0) <= 0 ? 0 : 1) }'
}

format_speed_label() {
    if is_speed_unlimited "$1"; then
        printf 'Unlimited'
    else
        printf '%s Mbps' "$1"
    fi
}

format_dur_human() {
    sec="$1"
    if [ "$sec" -ge 86400 ] 2>/dev/null && [ $((sec % 86400)) -eq 0 ]; then
        echo "$((sec / 86400))d"
    elif [ "$sec" -ge 3600 ] 2>/dev/null && [ $((sec % 3600)) -eq 0 ]; then
        echo "$((sec / 3600))h"
    else
        echo "$(( (sec + 59) / 60 ))m"
    fi
}

format_countdown_human() {
    sec="$1"
    if [ -z "$sec" ] || [ "$sec" -le 0 ] 2>/dev/null; then
        printf '00:00'
        return
    fi
    d=$((sec / 86400))
    h=$(((sec % 86400) / 3600))
    m=$(((sec % 3600) / 60))
    s=$((sec % 60))
    if [ "$d" -gt 0 ]; then
        printf '%dd %dh %02dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then
        printf '%dh %02dm %02ds' "$h" "$m" "$s"
    else
        printf '%02dm %02ds' "$m" "$s"
    fi
}

calc_duration_sec() {
    val="$1"
    unit="$2"
    awk -v v="${val:-1}" -v u="$unit" 'BEGIN {
        n = v + 0
        if (n <= 0) n = 1
        if (u == "min") printf "%d", n * 60
        else if (u == "day") printf "%d", n * 86400
        else printf "%d", n * 3600
    }'
}

# Traffic Control (tc) per-IP Bandwidth Limiter (Supports integer & decimal Mbps)
init_tc_root() {
    command -v tc >/dev/null 2>&1 || return 0
    if ! tc qdisc show dev "$VAP_IFACE" 2>/dev/null | grep -q "htb 1:"; then
        tc qdisc del dev "$VAP_IFACE" root 2>/dev/null || true
        tc qdisc add dev "$VAP_IFACE" root handle 1: htb default 9999 2>/dev/null || true
        tc class add dev "$VAP_IFACE" parent 1: classid 1:9999 htb rate 1000mbit ceil 1000mbit 2>/dev/null || true
    fi
    if ! tc qdisc show dev "$VAP_IFACE" 2>/dev/null | grep -q "ingress"; then
        tc qdisc add dev "$VAP_IFACE" handle ffff: ingress 2>/dev/null || true
    fi
}

ip_class_id() {
    last=$(printf '%s' "$1" | awk -F. '{print $4}')
    [ -z "$last" ] && last=100
    echo $((last + 10))
}

clear_speed_limit() {
    cip="$1"
    command -v tc >/dev/null 2>&1 || return 0
    [ -z "$cip" ] || [ "$cip" = "none" ] && return 0
    cid=$(ip_class_id "$cip")

    for pref in $(tc filter show dev "$VAP_IFACE" parent 1: 2>/dev/null | awk -v c="1:${cid}" '$0 ~ c { for(i=1;i<=NF;i++) if($i=="pref") print $(i+1) }'); do
        tc filter del dev "$VAP_IFACE" parent 1: pref "$pref" 2>/dev/null || true
    done
    tc class del dev "$VAP_IFACE" classid "1:${cid}" 2>/dev/null || true

    hex_ip=$(printf '%s' "$cip" | awk -F. '{printf "%02x%02x%02x%02x", $1, $2, $3, $4}')
    for pref in $(tc filter show dev "$VAP_IFACE" parent ffff: 2>/dev/null | awk -v h="$hex_ip" '
        /pref/ { for(i=1;i<=NF;i++) if($i=="pref") p=$(i+1) }
        tolower($0) ~ h { print p }
    '); do
        tc filter del dev "$VAP_IFACE" parent ffff: pref "$pref" 2>/dev/null || true
    done
}

apply_speed_limit() {
    cip="$1"
    mbps="$2"
    command -v tc >/dev/null 2>&1 || return 0
    [ -z "$cip" ] || [ "$cip" = "none" ] && return 0
    clear_speed_limit "$cip"
    kbit=$(awk -v m="${mbps:-0}" 'BEGIN { printf "%d", (m + 0) * 1000 }')
    [ -z "$kbit" ] || [ "$kbit" -le 0 ] 2>/dev/null && return 0

    init_tc_root
    cid=$(ip_class_id "$cip")
    tc class add dev "$VAP_IFACE" parent 1: classid "1:${cid}" htb rate "${kbit}kbit" ceil "${kbit}kbit" 2>/dev/null || true
    tc qdisc add dev "$VAP_IFACE" parent "1:${cid}" handle "${cid}:" sfq perturb 10 2>/dev/null || true
    tc filter add dev "$VAP_IFACE" protocol ip parent 1: prio "$cid" u32 match ip dst "${cip}/32" flowid "1:${cid}" 2>/dev/null || true
    tc filter add dev "$VAP_IFACE" parent ffff: protocol ip prio "$cid" u32 match ip src "${cip}/32" police rate "${kbit}kbit" burst 256k drop flowid :1 2>/dev/null || true
}

revoke_fw_access() {
    cip="$1"
    cmac="$2"
    if [ -n "$cip" ] && [ "$cip" != "none" ]; then
        while $IPT -t nat -D mahin_wifi -s "$cip" -j RETURN 2>/dev/null; do :; done
        while $IPT -D mahin_wifi -s "$cip" -j ACCEPT 2>/dev/null; do :; done
        clear_speed_limit "$cip"
    fi
    if [ -n "$cmac" ] && [ "$cmac" != "none" ]; then
        while $IPT -t nat -D mahin_wifi -m mac --mac-source "$cmac" -j RETURN 2>/dev/null; do :; done
        while $IPT -D mahin_wifi -m mac --mac-source "$cmac" -j ACCEPT 2>/dev/null; do :; done
    fi
}

grant_fw_access() {
    cip="$1"
    cmac="$2"
    spd="${3:-0}"
    revoke_fw_access "$cip" "$cmac"
    if [ -n "$cip" ] && [ "$cip" != "none" ]; then
        $IPT -t nat -I mahin_wifi 1 -s "$cip" -j RETURN 2>/dev/null || true
        $IPT -I mahin_wifi 1 -s "$cip" -j ACCEPT 2>/dev/null || true
        apply_speed_limit "$cip" "$spd"
    fi
    if [ -n "$cmac" ] && [ "$cmac" != "none" ]; then
        $IPT -t nat -I mahin_wifi 1 -m mac --mac-source "$cmac" -j RETURN 2>/dev/null || true
        $IPT -I mahin_wifi 1 -m mac --mac-source "$cmac" -j ACCEPT 2>/dev/null || true
    fi
}

# sessions.db format: IP|MAC|CODE|PKG_NAME|START_TS|EXP_TS|SPEED_MBPS
activate_session() {
    cip="$1"
    cmac="$2"
    code="$3"
    pname="$4"
    dur="$5"
    spd="${6:-0}"
    now=$(date +%s)
    exp=$((now + dur))
    tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
    awk -F'|' -v ip="$cip" -v mac="$cmac" -v c="$code" '
        $1 != ip && ($2 == "none" || $2 != mac) && $3 != c { print }
    ' /etc/mahin-wifi/sessions.db > "$tmp" 2>/dev/null || true
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$cip" "$cmac" "$code" "$pname" "$now" "$exp" "$spd" >> "$tmp"
    mv "$tmp" /etc/mahin-wifi/sessions.db
    chmod 666 /etc/mahin-wifi/sessions.db
    grant_fw_access "$cip" "$cmac" "$spd"
    printf '%s' "$exp"
}
EOF_COMMON
chmod 755 /etc/mahin-wifi/common.sh

# 3. Firewall Script (/etc/mahin-wifi/firewall.sh) - Android Kernel & DroidSpaces Safe
cat << 'EOF_FW' > /etc/mahin-wifi/firewall.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

WAN_IF=$(ip route 2>/dev/null | awk '/^default/ {print $5; exit}')
[ -z "$WAN_IF" ] && WAN_IF="eth0"

echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

$IPT -N mahin_wifi 2>/dev/null || true
$IPT -t nat -N mahin_wifi 2>/dev/null || true

$IPT -F mahin_wifi
$IPT -t nat -F mahin_wifi

# Always protect SSH (22) and Management Subnet (172.28.0.0/16) at the top
$IPT -D INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || true
$IPT -I INPUT 1 -p tcp --dport 22 -j ACCEPT
$IPT -D INPUT -s "$MGMT_SUBNET" -j ACCEPT 2>/dev/null || true
$IPT -I INPUT 1 -s "$MGMT_SUBNET" -j ACCEPT
$IPT -D FORWARD -s "$MGMT_SUBNET" -j ACCEPT 2>/dev/null || true
$IPT -I FORWARD 1 -s "$MGMT_SUBNET" -j ACCEPT
$IPT -D FORWARD -d "$MGMT_SUBNET" -j ACCEPT 2>/dev/null || true
$IPT -I FORWARD 1 -d "$MGMT_SUBNET" -j ACCEPT

# Allow essential local services on Virtual AP
for rule in \
    "-i $VAP_IFACE -p udp --dport 67:68 -j ACCEPT" \
    "-i $VAP_IFACE -p udp --dport 53 -j ACCEPT" \
    "-i $VAP_IFACE -p tcp --dport 53 -j ACCEPT" \
    "-i $VAP_IFACE -p tcp --dport 80 -j ACCEPT" \
    "-i $VAP_IFACE -p icmp -j ACCEPT" \
    "-i $VAP_IFACE -p tcp --dport 853 -j REJECT --reject-with tcp-reset"
do
    eval "$IPT -D INPUT $rule" 2>/dev/null || true
    eval "$IPT -I INPUT 3 $rule"
done

# NAT PREROUTING
$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -j mahin_wifi 2>/dev/null || true
$IPT -t nat -I PREROUTING 1 -i "$VAP_IFACE" -j mahin_wifi

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -p udp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53" 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" -p udp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53"

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -p tcp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53" 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" -p tcp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53"

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" ! -d "$PORTAL_IP" -p tcp --dport 80 -j REDIRECT --to-ports 80 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" ! -d "$PORTAL_IP" -p tcp --dport 80 -j REDIRECT --to-ports 80

if [ "$WAN_IF" != "$VAP_IFACE" ]; then
    $IPT -t nat -C POSTROUTING -s "$VAP_SUBNET" -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
    $IPT -t nat -A POSTROUTING -s "$VAP_SUBNET" -o "$WAN_IF" -j MASQUERADE
fi

# FORWARD chain
$IPT -D FORWARD -i "$VAP_IFACE" -j mahin_wifi 2>/dev/null || true
$IPT -I FORWARD 3 -i "$VAP_IFACE" -j mahin_wifi

$IPT -D FORWARD -o "$VAP_IFACE" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
$IPT -I FORWARD 3 -o "$VAP_IFACE" -m state --state RELATED,ESTABLISHED -j ACCEPT

$IPT -D FORWARD -i "$VAP_IFACE" -p tcp --dport 443 -j REJECT --reject-with tcp-reset 2>/dev/null || true
$IPT -A FORWARD -i "$VAP_IFACE" -p tcp --dport 443 -j REJECT --reject-with tcp-reset

$IPT -D FORWARD -i "$VAP_IFACE" -p tcp --dport 853 -j REJECT --reject-with tcp-reset 2>/dev/null || true
$IPT -A FORWARD -i "$VAP_IFACE" -p tcp --dport 853 -j REJECT --reject-with tcp-reset

$IPT -D FORWARD -i "$VAP_IFACE" -p udp --dport 443 -j DROP 2>/dev/null || true
$IPT -A FORWARD -i "$VAP_IFACE" -p udp --dport 443 -j DROP

$IPT -D FORWARD -i "$VAP_IFACE" -j DROP 2>/dev/null || true
$IPT -A FORWARD -i "$VAP_IFACE" -j DROP

init_tc_root

# Re-hydrate active non-expired sessions & speed limits
now=$(date +%s)
if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
        [ -z "$sip" ] && continue
        if [ "$sexp" -gt "$now" ] 2>/dev/null; then
            grant_fw_access "$sip" "$smac" "${sspd:-0}"
        fi
    done < /etc/mahin-wifi/sessions.db
fi
EOF_FW
chmod 755 /etc/mahin-wifi/firewall.sh

# 4. Cron Session Cleanup Script (/etc/mahin-wifi/cleanup.sh)
cat << 'EOF_CLEAN' > /etc/mahin-wifi/cleanup.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

now=$(date +%s)
[ ! -s /etc/mahin-wifi/sessions.db ] && exit 0

tmp="/etc/mahin-wifi/sessions.db.clean.$$"
: > "$tmp"

while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
    [ -z "$sip" ] && continue
    if [ "$sexp" -gt "$now" ] 2>/dev/null; then
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$sip" "$smac" "$scode" "$spkg" "$sstart" "$sexp" "${sspd:-0}" >> "$tmp"
    else
        revoke_fw_access "$sip" "$smac"
    fi
done < /etc/mahin-wifi/sessions.db

mv "$tmp" /etc/mahin-wifi/sessions.db
chmod 666 /etc/mahin-wifi/sessions.db
EOF_CLEAN
chmod 755 /etc/mahin-wifi/cleanup.sh

# 5. CGI: redirect.sh
cat << 'EOF_REDIR' > /www/cgi-bin/redirect.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

uri="${REQUEST_URI%%\?*}"
host="${HTTP_HOST%%:*}"

case "$uri" in
    /generate_204|/gen_204|/hotspot-detect.html|/library/test/success.html|/connecttest.txt|/ncsi.txt|/redirect)
        printf "Status: 302 Found\r\nLocation: http://%s/\r\nCache-Control: no-store, no-cache, must-revalidate\r\n\r\n" "$PORTAL_IP"
        exit 0
        ;;
esac

if [ -n "$host" ] && [ "$host" != "$PORTAL_IP" ] && [ "$host" != "172.28.1.7" ] && [ "$host" != "localhost" ]; then
    printf "Status: 302 Found\r\nLocation: http://%s/\r\nCache-Control: no-store, no-cache, must-revalidate\r\n\r\n" "$PORTAL_IP"
    exit 0
fi

printf "Status: 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
cat /www/index.html
EOF_REDIR
chmod 755 /www/cgi-bin/redirect.sh

# 6. CGI: capport.sh (RFC 8910 Captive Portal JSON API)
cat << 'EOF_CAPPORT' > /www/cgi-bin/capport.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)
rem=0

if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
        if [ "$sip" = "$cip" ] || { [ "$cmac" != "none" ] && [ "$smac" = "$cmac" ]; }; then
            if [ "$sexp" -gt "$now" ] 2>/dev/null; then
                rem=$((sexp - now))
                break
            fi
        fi
    done < /etc/mahin-wifi/sessions.db
fi

printf "Content-Type: application/captive+json\r\nCache-Control: no-store\r\n\r\n"
if [ "$rem" -gt 0 ]; then
    printf '{"captive":false,"seconds-remaining":%s}\n' "$rem"
else
    printf '{"captive":true,"user-portal-url":"http://%s/"}\n' "$PORTAL_IP"
fi
EOF_CAPPORT
chmod 755 /www/cgi-bin/capport.sh

# 7. CGI: packages.sh (Dynamic Packages JSON API for Portal)
cat << 'EOF_PKGS_CGI' > /www/cgi-bin/packages.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
printf '{"featured":"%s","packages":[' "$(json_escape "$FEATURED_PKG")"

first=1
if [ -s /etc/mahin-wifi/packages.db ]; then
    while IFS='|' read -r pid nen nbn price dur spd ten tbn den dbn vis; do
        [ -z "$pid" ] && continue
        [ "$vis" != "1" ] && continue
        [ "$first" -eq 0 ] && printf ','
        first=0
        printf '{"id":"%s","name_en":"%s","name_bn":"%s","price":%s,"duration_sec":%s,"speed_mbps":%s,"tag_en":"%s","tag_bn":"%s","desc_en":"%s","desc_bn":"%s"}' \
            "$(json_escape "$pid")" \
            "$(json_escape "$nen")" \
            "$(json_escape "${nbn:-$nen}")" \
            "${price:-0}" \
            "${dur:-3600}" \
            "${spd:-0}" \
            "$(json_escape "$ten")" \
            "$(json_escape "${tbn:-$ten}")" \
            "$(json_escape "$den")" \
            "$(json_escape "${dbn:-$den}")"
    done < /etc/mahin-wifi/packages.db
fi
printf ']}\n'
EOF_PKGS_CGI
chmod 755 /www/cgi-bin/packages.sh

# 8. CGI: submit_trx.sh (Submit bKash/Nagad Payment - Blocks if a Pack is Already Running)
cat << 'EOF_SUBMIT' > /www/cgi-bin/submit_trx.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

POST_DATA=$(read_post_data)
RAW="${POST_DATA}&${QUERY_STRING}"

pkg_raw=$(get_param "$RAW" "package")
method=$(get_param "$RAW" "method")
sender=$(get_param "$RAW" "sender" | tr -d ' ')
trxid=$(get_param "$RAW" "trxid" | tr -d ' ' | tr 'a-z' 'A-Z')

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)

# Prevent buying a new package while an existing package is still running
if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
        if [ "$sip" = "$cip" ] || { [ "$cmac" != "none" ] && [ "$smac" = "$cmac" ]; }; then
            if [ "$sexp" -gt "$now" ] 2>/dev/null && [ "$spkg" != "Emergency 5m" ]; then
                printf '{"ok":false,"status":"active_exists","message":"একটি প্যাক অলরেডি রানিং চলছে (%s)। প্যাকটি শেষ হলে পরে কিনুন।"}\n' "$(json_escape "$spkg")"
                exit 0
            fi
        fi
    done < /etc/mahin-wifi/sessions.db
fi

if [ -z "$pkg_raw" ] || [ -z "$method" ] || [ -z "$sender" ] || [ -z "$trxid" ]; then
    printf '{"ok":false,"message":"Please fill in Package, Method, Sender Number, and TrxID."}\n'
    exit 0
fi

if [ "${#sender}" -lt 6 ] || [ "${#trxid}" -lt 4 ]; then
    printf '{"ok":false,"message":"Invalid Sender Number or Transaction ID length."}\n'
    exit 0
fi

pname=$(pkg_name "$pkg_raw")

existing=$(awk -F'|' -v t="$trxid" '$2 == t { print $6 "|" $5; exit }' /etc/mahin-wifi/transactions.db 2>/dev/null)
if [ -n "$existing" ]; then
    st="${existing%%|*}"
    epkg="${existing#*|}"
    if [ "$st" = "approved" ]; then
        printf '{"ok":true,"status":"approved","trxid":"%s","package":"%s","message":"Already approved! Activating connection..."}\n' "$trxid" "$(json_escape "$epkg")"
        exit 0
    elif [ "$st" = "pending" ]; then
        printf '{"ok":true,"status":"pending","trxid":"%s","package":"%s","method":"%s","message":"Payment already submitted. Waiting for admin approval."}\n' "$trxid" "$(json_escape "$epkg")" "$(json_escape "$method")"
        exit 0
    else
        printf '{"ok":false,"status":"rejected","message":"This Transaction ID was rejected. Please contact admin."}\n'
        exit 0
    fi
fi

printf '%s|%s|%s|%s|%s|pending|%s|%s\n' "$now" "$trxid" "$method" "$sender" "$pname" "$cip" "$cmac" >> /etc/mahin-wifi/transactions.db
chmod 666 /etc/mahin-wifi/transactions.db

printf '{"ok":true,"status":"pending","trxid":"%s","package":"%s","method":"%s","message":"Payment submitted! Waiting for admin approval."}\n' \
    "$trxid" "$(json_escape "$pname")" "$(json_escape "$method")"
EOF_SUBMIT
chmod 755 /www/cgi-bin/submit_trx.sh

# 9. CGI: login.sh (Login with Approved TrxID OR Custom-Speed Voucher Code)
cat << 'EOF_LOGIN' > /www/cgi-bin/login.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

POST_DATA=$(read_post_data)
RAW="${POST_DATA}&${QUERY_STRING}"

code=$(get_param "$RAW" "trxid")
[ -z "$code" ] && code=$(get_param "$RAW" "code")
code=$(printf '%s' "$code" | tr -d ' ' | tr 'a-z' 'A-Z')

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"

if [ -z "$code" ]; then
    printf '{"ok":false,"message":"Please enter your Transaction ID or Voucher Code."}\n'
    exit 0
fi

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")

# 1. Check Voucher Codes (CODE|PKG_NAME|DURATION_SEC|SPEED_MBPS|MAX_USES|USED_COUNT|CREATED_TS)
if [ -s /etc/mahin-wifi/vouchers.db ]; then
    vline=$(awk -F'|' -v c="$code" '$1 == c { print; exit }' /etc/mahin-wifi/vouchers.db)
    if [ -n "$vline" ]; then
        vpkg=$(printf '%s' "$vline" | cut -d'|' -f2)
        vdur=$(printf '%s' "$vline" | cut -d'|' -f3)
        vspd=$(printf '%s' "$vline" | cut -d'|' -f4)
        vmax=$(printf '%s' "$vline" | cut -d'|' -f5)
        vused=$(printf '%s' "$vline" | cut -d'|' -f6)

        if [ "$vused" -ge "$vmax" ] 2>/dev/null; then
            printf '{"ok":false,"status":"used","message":"This voucher code has reached its usage limit."}\n'
            exit 0
        fi

        new_used=$((vused + 1))
        tmp="/etc/mahin-wifi/vouchers.db.tmp.$$"
        awk -F'|' -v c="$code" -v nu="$new_used" 'BEGIN{OFS="|"} $1 == c {$6 = nu} {print}' /etc/mahin-wifi/vouchers.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db

        [ -z "$vdur" ] || [ "$vdur" -le 0 ] 2>/dev/null && vdur=$(pkg_duration "$vpkg")
        [ -z "$vspd" ] && vspd=$(pkg_speed "$vpkg")
        exp=$(activate_session "$cip" "$cmac" "$code" "$vpkg" "$vdur" "$vspd")
        printf '{"ok":true,"status":"approved","package":"%s","speed_mbps":%s,"expires_at":%s,"message":"Voucher activated! You are now online."}\n' \
            "$(json_escape "$vpkg")" "${vspd:-0}" "$exp"
        exit 0
    fi
fi

# 2. Check bKash/Nagad Transactions
tline=$(awk -F'|' -v c="$code" '$2 == c { print; exit }' /etc/mahin-wifi/transactions.db 2>/dev/null)
if [ -z "$tline" ]; then
    printf '{"ok":false,"status":"invalid","message":"Invalid Transaction ID or Voucher Code."}\n'
    exit 0
fi

tpkg=$(printf '%s' "$tline" | cut -d'|' -f5)
tstatus=$(printf '%s' "$tline" | cut -d'|' -f6)

case "$tstatus" in
    pending)
        printf '{"ok":false,"status":"pending","message":"Payment is still waiting for admin approval. Please wait a moment."}\n'
        ;;
    rejected)
        printf '{"ok":false,"status":"rejected","message":"This Transaction ID was rejected by the administrator."}\n'
        ;;
    approved)
        pname=$(pkg_name "$tpkg")
        dur=$(pkg_duration "$tpkg")
        spd=$(pkg_speed "$tpkg")
        exp=$(activate_session "$cip" "$cmac" "$code" "$pname" "$dur" "$spd")
        printf '{"ok":true,"status":"approved","package":"%s","speed_mbps":%s,"expires_at":%s,"message":"Connected! Internet access is now active."}\n' \
            "$(json_escape "$pname")" "${spd:-0}" "$exp"
        ;;
    *)
        printf '{"ok":false,"status":"invalid","message":"Invalid Transaction Status."}\n'
        ;;
esac
EOF_LOGIN
chmod 755 /www/cgi-bin/login.sh

# 10. CGI: emergency.sh (5-Minute Free Emergency Access @ 2 Mbps)
cat << 'EOF_EMERG' > /www/cgi-bin/emergency.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)
cooldown=86400

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"

last_ts=$(awk -F'|' -v ip="$cip" -v mac="$cmac" '
    ($2 == ip || (mac != "none" && $1 == mac)) { print $3 }
' /etc/mahin-wifi/emergency.db 2>/dev/null | tail -n 1)

if [ -n "$last_ts" ] && [ $((now - last_ts)) -lt "$cooldown" ] 2>/dev/null; then
    wait_hrs=$(( (cooldown - (now - last_ts) + 3599) / 3600 ))
    printf '{"ok":false,"message":"Emergency access already used today. Try again in ~%s hour(s)."}\n' "$wait_hrs"
    exit 0
fi

printf '%s|%s|%s\n' "$cmac" "$cip" "$now" >> /etc/mahin-wifi/emergency.db
chmod 666 /etc/mahin-wifi/emergency.db

exp=$(activate_session "$cip" "$cmac" "EMERG-$now" "Emergency 5m" 300 2)
printf '{"ok":true,"package":"Emergency 5m","speed_mbps":2,"expires_at":%s,"message":"5 minutes of Emergency Internet activated!"}\n' "$exp"
EOF_EMERG
chmod 755 /www/cgi-bin/emergency.sh

# 11. CGI: relink.sh (Transfer Approved Session + Speed Limit to Randomized MAC / New IP)
cat << 'EOF_RELINK' > /www/cgi-bin/relink.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

POST_DATA=$(read_post_data)
RAW="${POST_DATA}&${QUERY_STRING}"
code=$(get_param "$RAW" "trxid" | tr -d ' ' | tr 'a-z' 'A-Z')

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"

if [ -z "$code" ]; then
    printf '{"ok":false,"message":"Enter your approved Transaction ID to relink this device."}\n'
    exit 0
fi

tline=$(awk -F'|' -v c="$code" '$2 == c && $6 == "approved" { print; exit }' /etc/mahin-wifi/transactions.db 2>/dev/null)
if [ -z "$tline" ]; then
    printf '{"ok":false,"message":"No approved transaction found for this TrxID."}\n'
    exit 0
fi

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)

sline=$(awk -F'|' -v c="$code" '$3 == c { print; exit }' /etc/mahin-wifi/sessions.db 2>/dev/null)
if [ -n "$sline" ]; then
    old_ip=$(printf '%s' "$sline" | cut -d'|' -f1)
    old_mac=$(printf '%s' "$sline" | cut -d'|' -f2)
    spkg=$(printf '%s' "$sline" | cut -d'|' -f4)
    sexp=$(printf '%s' "$sline" | cut -d'|' -f6)
    sspd=$(printf '%s' "$sline" | cut -d'|' -f7)
    if [ "$sexp" -le "$now" ] 2>/dev/null; then
        printf '{"ok":false,"message":"This package has already expired."}\n'
        exit 0
    fi
    revoke_fw_access "$old_ip" "$old_mac"
    rem=$((sexp - now))
    exp=$(activate_session "$cip" "$cmac" "$code" "$spkg" "$rem" "${sspd:-0}")
    printf '{"ok":true,"package":"%s","expires_at":%s,"message":"Device relinked! Your remaining session is now active here."}\n' "$(json_escape "$spkg")" "$exp"
    exit 0
fi

tpkg=$(printf '%s' "$tline" | cut -d'|' -f5)
pname=$(pkg_name "$tpkg")
dur=$(pkg_duration "$tpkg")
spd=$(pkg_speed "$tpkg")
exp=$(activate_session "$cip" "$cmac" "$code" "$pname" "$dur" "$spd")
printf '{"ok":true,"package":"%s","expires_at":%s,"message":"Device linked and activated!"}\n' "$(json_escape "$pname")" "$exp"
EOF_RELINK
chmod 755 /www/cgi-bin/relink.sh

# 12. CGI: status_me.sh (Live Telemetry, Branding, Pushed Package Alert & Notice)
cat << 'EOF_STATUS' > /www/cgi-bin/status_me.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)

connected="false"
pkg="None"
trxid=""
rem=0
total=3600
spd=0

if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
        if [ "$sip" = "$cip" ] || { [ "$cmac" != "none" ] && [ "$smac" = "$cmac" ]; }; then
            if [ "$sexp" -gt "$now" ] 2>/dev/null; then
                connected="true"
                pkg="$spkg"
                trxid="$scode"
                rem=$((sexp - now))
                total=$((sexp - sstart))
                [ "$total" -le 0 ] && total=3600
                spd="${sspd:-0}"
                break
            fi
        fi
    done < /etc/mahin-wifi/sessions.db
fi

pushed_alert=""
if [ -s /etc/mahin-wifi/pushed.db ]; then
    pline=$(awk -F'|' -v ip="$cip" -v mac="$cmac" '
        ($1 == ip || (mac != "none" && $2 == mac)) { print; exit }
    ' /etc/mahin-wifi/pushed.db 2>/dev/null)
    if [ -n "$pline" ]; then
        pushed_alert=$(printf '%s' "$pline" | cut -d'|' -f3)
        tmp="/etc/mahin-wifi/pushed.db.tmp.$$"
        awk -F'|' -v ip="$cip" -v mac="$cmac" '
            !($1 == ip || (mac != "none" && $2 == mac)) { print }
        ' /etc/mahin-wifi/pushed.db > "$tmp" 2>/dev/null || true
        mv "$tmp" /etc/mahin-wifi/pushed.db
        chmod 666 /etc/mahin-wifi/pushed.db
    fi
fi

notice_txt=""
[ -s /etc/mahin-wifi/notice.txt ] && notice_txt=$(cat /etc/mahin-wifi/notice.txt)

logo_data=""
[ -s /etc/mahin-wifi/logo.txt ] && logo_data=$(cat /etc/mahin-wifi/logo.txt)

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
printf '{"connected":%s,"ip":"%s","mac":"%s","package":"%s","trxid":"%s","remaining_sec":%s,"total_sec":%s,"speed_mbps":%s,"bkash":"%s","nagad":"%s","notice":"%s","zone_name":"%s","logo_text":"%s","accent_color":"%s","logo_data":"%s","pushed_alert":"%s"}\n' \
    "$connected" \
    "$(json_escape "$cip")" \
    "$(json_escape "$cmac")" \
    "$(json_escape "$pkg")" \
    "$(json_escape "$trxid")" \
    "$rem" \
    "$total" \
    "$spd" \
    "$(json_escape "$BKASH_NUM")" \
    "$(json_escape "$NAGAD_NUM")" \
    "$(json_escape "$notice_txt")" \
    "$(json_escape "$ZONE_NAME")" \
    "$(json_escape "$LOGO_TEXT")" \
    "$(json_escape "$ACCENT_COLOR")" \
    "$(json_escape "$logo_data")" \
    "$(json_escape "$pushed_alert")"
EOF_STATUS
chmod 755 /www/cgi-bin/status_me.sh

# 13. CGI: admin.sh (Tabbed Admin Control Center - Fixed Tab Overflow & Live Voucher Countdown)
cat << 'EOF_ADMIN' > /www/cgi-bin/admin.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

POST_DATA=$(read_post_data)
RAW="${POST_DATA}&${QUERY_STRING}"

COOKIE_AUTH=""
if [ -n "$HTTP_COOKIE" ]; then
    COOKIE_AUTH=$(printf '%s' "$HTTP_COOKIE" | tr ';' '\n' | awk -F= '$1 ~ /^[[:space:]]*mahin_admin$/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')
fi

action=$(get_param "$RAW" "action")
active_tab=$(get_param "$RAW" "tab")
[ -z "$active_tab" ] && active_tab="overview"

if [ "$action" = "logout" ]; then
    printf "Status: 302 Found\r\nSet-Cookie: mahin_admin=; Path=/cgi-bin; Max-Age=0; HttpOnly; SameSite=Lax\r\nLocation: /cgi-bin/admin.sh\r\n\r\n"
    exit 0
fi

login_err=""
if [ "$action" = "login" ]; then
    pass=$(get_param "$RAW" "pass")
    if [ "$pass" = "$ADMIN_PASS" ]; then
        token=$(printf '%s' "mahin_${ADMIN_PASS}_salt" | md5sum | awk '{print $1}')
        printf "Status: 302 Found\r\nSet-Cookie: mahin_admin=%s; Path=/cgi-bin; HttpOnly; SameSite=Lax\r\nLocation: /cgi-bin/admin.sh\r\n\r\n" "$token"
        exit 0
    else
        login_err="Incorrect admin password."
    fi
fi

expected_token=$(printf '%s' "mahin_${ADMIN_PASS}_salt" | md5sum | awk '{print $1}')

if [ "$COOKIE_AUTH" != "$expected_token" ]; then
    printf "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
    cat << EOF_LOGIN_HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Admin Sign In - $(html_escape "$ZONE_NAME")</title>
<style>
  :root { --bg:#F2F2F7; --card:#FFFFFF; --text:#1C1C1E; --sub:#6E6E73; --accent:$ACCENT_COLOR; --border:#E5E5EA; }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#000000; --card:#1C1C1E; --text:#F5F5F7; --sub:#98989D; --border:#2C2C2E; }
  }
  * { box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",system-ui,sans-serif; }
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; background:var(--bg); color:var(--text); padding:20px; }
  .box { width:100%; max-width:380px; background:var(--card); border:1px solid var(--border); border-radius:24px; padding:28px 24px; box-shadow:0 12px 32px rgba(0,0,0,0.08); text-align:center; }
  h1 { margin:0 0 6px; font-size:22px; font-weight:700; }
  p { margin:0 0 22px; font-size:14px; color:var(--sub); }
  input { width:100%; padding:14px 16px; font-size:16px; border-radius:14px; border:1px solid var(--border); background:var(--bg); color:var(--text); margin-bottom:14px; outline:none; }
  button { width:100%; padding:14px; font-size:16px; font-weight:600; border:none; border-radius:999px; background:var(--accent); color:#fff; cursor:pointer; }
  .err { background:rgba(255,59,48,0.14); color:#FF3B30; padding:10px; border-radius:12px; font-size:13px; margin-bottom:14px; }
</style>
</head>
<body>
<div class="box">
  <h1>$(html_escape "$ZONE_NAME")</h1>
  <p>Admin Control Panel</p>
  $([ -n "$login_err" ] && printf '<div class="err">%s</div>' "$login_err")
  <form method="POST" action="/cgi-bin/admin.sh">
    <input type="hidden" name="action" value="login">
    <input type="password" name="pass" placeholder="Enter Admin Password" required autofocus>
    <button type="submit">Sign In</button>
  </form>
</div>
</body>
</html>
EOF_LOGIN_HTML
    exit 0
fi

save_config_env() {
    cat << EOF_NEWCFG > /etc/mahin-wifi/config.env
PORTAL_IP="$PORTAL_IP"
VAP_IFACE="$VAP_IFACE"
VAP_SUBNET="$VAP_SUBNET"
MGMT_SUBNET="$MGMT_SUBNET"
ZONE_NAME="$ZONE_NAME"
LOGO_TEXT="$LOGO_TEXT"
ACCENT_COLOR="$ACCENT_COLOR"
FEATURED_PKG="$FEATURED_PKG"
BKASH_NUM="$BKASH_NUM"
NAGAD_NUM="$NAGAD_NUM"
ADMIN_PASS="$ADMIN_PASS"
EOF_NEWCFG
    chmod 666 /etc/mahin-wifi/config.env
}

toast_msg=""
case "$action" in
    approve)
        target=$(get_param "$RAW" "trxid" | tr 'a-z' 'A-Z')
        tline=$(awk -F'|' -v t="$target" '$2 == t { print; exit }' /etc/mahin-wifi/transactions.db)
        if [ -n "$tline" ]; then
            tmp="/etc/mahin-wifi/transactions.db.tmp.$$"
            awk -F'|' -v t="$target" 'BEGIN{OFS="|"} $2 == t {$6 = "approved"} {print}' /etc/mahin-wifi/transactions.db > "$tmp"
            mv "$tmp" /etc/mahin-wifi/transactions.db
            chmod 666 /etc/mahin-wifi/transactions.db

            tpkg=$(printf '%s' "$tline" | cut -d'|' -f5)
            tip=$(printf '%s' "$tline" | cut -d'|' -f7)
            tmac=$(printf '%s' "$tline" | cut -d'|' -f8)
            pname=$(pkg_name "$tpkg")
            dur=$(pkg_duration "$tpkg")
            spd=$(pkg_speed "$tpkg")
            if [ -n "$tip" ] && [ "$tip" != "none" ]; then
                activate_session "$tip" "$tmac" "$target" "$pname" "$dur" "$spd" >/dev/null
            fi
            toast_msg="Approved $target & connected ($(format_speed_label "$spd"))!"
        fi
        ;;
    reject)
        target=$(get_param "$RAW" "trxid" | tr 'a-z' 'A-Z')
        tmp="/etc/mahin-wifi/transactions.db.tmp.$$"
        awk -F'|' -v t="$target" 'BEGIN{OFS="|"} $2 == t {$6 = "rejected"} {print}' /etc/mahin-wifi/transactions.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/transactions.db
        chmod 666 /etc/mahin-wifi/transactions.db
        toast_msg="Rejected transaction $target."
        ;;
    del_trx)
        target=$(get_param "$RAW" "trxid" | tr 'a-z' 'A-Z')
        tmp="/etc/mahin-wifi/transactions.db.tmp.$$"
        awk -F'|' -v t="$target" '$2 != t {print}' /etc/mahin-wifi/transactions.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/transactions.db
        chmod 666 /etc/mahin-wifi/transactions.db
        toast_msg="Deleted record $target."
        ;;
    adjust_session_time)
        target=$(get_param "$RAW" "code")
        tmode=$(get_param "$RAW" "tmode")
        tval=$(get_param "$RAW" "tval")
        tunit=$(get_param "$RAW" "tunit")
        delta=$(calc_duration_sec "$tval" "$tunit")
        now_t=$(date +%s)
        sline=$(awk -F'|' -v c="$target" '$3 == c { print; exit }' /etc/mahin-wifi/sessions.db)
        if [ -n "$sline" ] && [ "$delta" -gt 0 ] 2>/dev/null; then
            tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
            awk -F'|' -v c="$target" -v m="$tmode" -v d="$delta" -v n="$now_t" 'BEGIN{OFS="|"}
                $3 == c {
                    if (m == "sub") {
                        $6 = $6 - d
                    } else if (m == "set") {
                        $5 = n
                        $6 = n + d
                    } else {
                        $6 = $6 + d
                    }
                }
                { print }
            ' /etc/mahin-wifi/sessions.db > "$tmp"
            mv "$tmp" /etc/mahin-wifi/sessions.db
            chmod 666 /etc/mahin-wifi/sessions.db
            dh=$(format_dur_human "$delta")
            case "$tmode" in
                sub) toast_msg="Reduced $target session time by -${dh}." ;;
                set) toast_msg="Set $target remaining duration to ${dh} from now." ;;
                *)   toast_msg="Added +${dh} custom time to $target!" ;;
            esac
        fi
        ;;
    set_session_speed)
        target=$(get_param "$RAW" "code")
        new_spd=$(get_param "$RAW" "spd" | tr -d ' ')
        [ -z "$new_spd" ] && new_spd=0
        sline=$(awk -F'|' -v c="$target" '$3 == c { print; exit }' /etc/mahin-wifi/sessions.db)
        if [ -n "$sline" ]; then
            oip=$(printf '%s' "$sline" | cut -d'|' -f1)
            apply_speed_limit "$oip" "$new_spd"
            tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
            awk -F'|' -v c="$target" -v ns="$new_spd" 'BEGIN{OFS="|"} $3 == c {$7 = ns} {print}' /etc/mahin-wifi/sessions.db > "$tmp"
            mv "$tmp" /etc/mahin-wifi/sessions.db
            chmod 666 /etc/mahin-wifi/sessions.db
            toast_msg="Updated $target speed limit to $(format_speed_label "$new_spd")!"
        fi
        ;;
    revoke)
        target=$(get_param "$RAW" "code")
        sline=$(awk -F'|' -v c="$target" '$3 == c { print; exit }' /etc/mahin-wifi/sessions.db)
        if [ -n "$sline" ]; then
            oip=$(printf '%s' "$sline" | cut -d'|' -f1)
            omac=$(printf '%s' "$sline" | cut -d'|' -f2)
            revoke_fw_access "$oip" "$omac"
            tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
            awk -F'|' -v c="$target" '$3 != c {print}' /etc/mahin-wifi/sessions.db > "$tmp"
            mv "$tmp" /etc/mahin-wifi/sessions.db
            chmod 666 /etc/mahin-wifi/sessions.db
            toast_msg="Revoked & disconnected $target."
        fi
        ;;
    add_pkg)
        active_tab="packages"
        p_en=$(get_param "$RAW" "name_en")
        p_bn=$(get_param "$RAW" "name_bn")
        p_price=$(get_param "$RAW" "price")
        p_dval=$(get_param "$RAW" "dur_val")
        p_dunit=$(get_param "$RAW" "dur_unit")
        p_spd=$(get_param "$RAW" "speed_mbps" | tr -d ' ')
        p_tag=$(get_param "$RAW" "tag_en")
        p_desc=$(get_param "$RAW" "desc_en")
        p_vis=$(get_param "$RAW" "visible")
        [ -z "$p_bn" ] && p_bn="$p_en"
        [ -z "$p_tag" ] && p_tag="Custom"
        [ -z "$p_desc" ] && p_desc="High-speed Wi-Fi access package."
        [ -z "$p_vis" ] && p_vis="1"
        [ -z "$p_spd" ] && p_spd="0"
        [ -z "$p_price" ] && p_price="0"
        p_sec=$(calc_duration_sec "$p_dval" "$p_dunit")
        if [ -n "$p_en" ]; then
            pid="pkg_$(head -c 2 /dev/urandom | hexdump -ve '1/1 "%02x"')"
            printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$pid" "$p_en" "$p_bn" "$p_price" "$p_sec" "$p_spd" "$p_tag" "$p_tag" "$p_desc" "$p_desc" "$p_vis" >> /etc/mahin-wifi/packages.db
            chmod 666 /etc/mahin-wifi/packages.db
            toast_msg="Created package '$p_en' ($(format_dur_human "$p_sec"), $(format_speed_label "$p_spd"))!"
        fi
        ;;
    edit_pkg)
        active_tab="packages"
        pid=$(get_param "$RAW" "pid")
        new_price=$(get_param "$RAW" "price" | tr -d ' ')
        new_spd=$(get_param "$RAW" "speed_mbps" | tr -d ' ')
        new_dval=$(get_param "$RAW" "dur_val" | tr -d ' ')
        new_dunit=$(get_param "$RAW" "dur_unit")
        if [ -n "$pid" ]; then
            new_sec=""
            [ -n "$new_dval" ] && new_sec=$(calc_duration_sec "$new_dval" "$new_dunit")
            tmp="/etc/mahin-wifi/packages.db.tmp.$$"
            awk -F'|' -v id="$pid" -v pr="$new_price" -v sp="$new_spd" -v du="$new_sec" 'BEGIN{OFS="|"}
                $1 == id {
                    if (pr != "") $4 = pr
                    if (du != "") $5 = du
                    if (sp != "") $6 = sp
                }
                { print }
            ' /etc/mahin-wifi/packages.db > "$tmp"
            mv "$tmp" /etc/mahin-wifi/packages.db
            chmod 666 /etc/mahin-wifi/packages.db
            toast_msg="Updated package settings!"
        fi
        ;;
    toggle_pkg_vis)
        active_tab="packages"
        pid=$(get_param "$RAW" "pid")
        tmp="/etc/mahin-wifi/packages.db.tmp.$$"
        awk -F'|' -v id="$pid" 'BEGIN{OFS="|"} $1 == id {$11 = ($11 == "1" ? "0" : "1")} {print}' /etc/mahin-wifi/packages.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/packages.db
        chmod 666 /etc/mahin-wifi/packages.db
        toast_msg="Updated package portal visibility!"
        ;;
    feature_pkg)
        active_tab="packages"
        pid=$(get_param "$RAW" "pid")
        if [ "$FEATURED_PKG" = "$pid" ]; then
            FEATURED_PKG=""
            toast_msg="Removed featured highlight from portal."
        else
            FEATURED_PKG="$pid"
            toast_msg="Pushed package as Featured Hero Deal on Portal!"
        fi
        save_config_env
        ;;
    del_pkg)
        active_tab="packages"
        pid=$(get_param "$RAW" "pid")
        tmp="/etc/mahin-wifi/packages.db.tmp.$$"
        awk -F'|' -v id="$pid" '$1 != id {print}' /etc/mahin-wifi/packages.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/packages.db
        chmod 666 /etc/mahin-wifi/packages.db
        toast_msg="Deleted package."
        ;;
    push_to_client)
        active_tab="push"
        target_ip=$(get_param "$RAW" "target_ip" | tr -d ' ')
        push_pkg=$(get_param "$RAW" "push_pkg")
        custom_spd=$(get_param "$RAW" "custom_spd" | tr -d ' ')
        custom_dval=$(get_param "$RAW" "custom_dval" | tr -d ' ')
        custom_dunit=$(get_param "$RAW" "custom_dunit")
        if [ -n "$target_ip" ]; then
            tmac=$(get_client_mac "$target_ip")
            if [ "$push_pkg" = "custom" ]; then
                pname="Custom Push"
                dur=$(calc_duration_sec "${custom_dval:-1}" "${custom_dunit:-hour}")
                spd="${custom_spd:-0}"
            else
                pname=$(pkg_name "$push_pkg")
                dur=$(pkg_duration "$push_pkg")
                spd=$(pkg_speed "$push_pkg")
                [ -n "$custom_dval" ] && dur=$(calc_duration_sec "$custom_dval" "$custom_dunit")
                [ -n "$custom_spd" ] && spd="$custom_spd"
            fi
            now=$(date +%s)
            pcode="PUSH-$now"
            activate_session "$target_ip" "$tmac" "$pcode" "$pname" "$dur" "$spd" >/dev/null
            printf '%s|%s|Admin pushed "%s" (%s, %s) to your device!\n' \
                "$target_ip" "$tmac" "$pname" "$(format_dur_human "$dur")" "$(format_speed_label "$spd")" >> /etc/mahin-wifi/pushed.db
            chmod 666 /etc/mahin-wifi/pushed.db
            toast_msg="Pushed '$pname' ($(format_dur_human "$dur"), $(format_speed_label "$spd")) to $target_ip!"
        fi
        ;;
    gen_voucher)
        active_tab="vouchers"
        vpkg_id=$(get_param "$RAW" "vpkg")
        cdval=$(get_param "$RAW" "cdval" | tr -d ' ')
        cdunit=$(get_param "$RAW" "cdunit")
        vspd=$(get_param "$RAW" "vspd" | tr -d ' ')
        vmax=$(get_param "$RAW" "vmax" | tr -d ' ')
        vprefix=$(get_param "$RAW" "vprefix" | tr -d ' ' | tr 'a-z' 'A-Z')
        [ -z "$vmax" ] || [ "$vmax" -le 0 ] 2>/dev/null && vmax=1
        [ -z "$vprefix" ] && vprefix="MAHIN"

        if [ "$vpkg_id" = "custom" ] || [ -z "$vpkg_id" ]; then
            vdur=$(calc_duration_sec "${cdval:-1}" "${cdunit:-hour}")
            vpkg="Custom $(format_dur_human "$vdur")"
            [ -z "$vspd" ] && vspd=0
        else
            vpkg=$(pkg_name "$vpkg_id")
            vdur=$(pkg_duration "$vpkg_id")
            [ -n "$cdval" ] && vdur=$(calc_duration_sec "$cdval" "$cdunit")
            if [ -z "$vspd" ]; then
                vspd=$(pkg_speed "$vpkg_id")
            fi
        fi

        rand_hex=$(head -c 3 /dev/urandom | hexdump -ve '1/1 "%02X"')
        vcode="${vprefix}-${rand_hex}"
        now=$(date +%s)
        printf '%s|%s|%s|%s|%s|0|%s\n' "$vcode" "$vpkg" "$vdur" "${vspd:-0}" "$vmax" "$now" >> /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db
        toast_msg="Created Voucher $vcode (${vpkg}, $(format_dur_human "$vdur"), $(format_speed_label "${vspd:-0}"))"
        ;;
    del_voucher)
        active_tab="vouchers"
        vcode=$(get_param "$RAW" "vcode")
        tmp="/etc/mahin-wifi/vouchers.db.tmp.$$"
        awk -F'|' -v c="$vcode" '$1 != c {print}' /etc/mahin-wifi/vouchers.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db
        toast_msg="Deleted voucher $vcode."
        ;;
    save_branding)
        active_tab="push"
        nzone=$(get_param "$RAW" "zone_name")
        nltxt=$(get_param "$RAW" "logo_text")
        nacc=$(get_param "$RAW" "accent_color")
        nlogo=$(get_param_raw_b64 "$RAW" "logo_data")
        clear_logo=$(get_param "$RAW" "clear_logo")
        [ -n "$nzone" ] && ZONE_NAME="$nzone"
        [ -n "$nltxt" ] && LOGO_TEXT="$nltxt"
        [ -n "$nacc" ] && ACCENT_COLOR="$nacc"
        if [ "$clear_logo" = "1" ]; then
            : > /etc/mahin-wifi/logo.txt
        elif [ -n "$nlogo" ]; then
            printf '%s' "$nlogo" > /etc/mahin-wifi/logo.txt
        fi
        chmod 666 /etc/mahin-wifi/logo.txt
        save_config_env
        toast_msg="Hotspot Zone Name & Logo updated across the portal!"
        ;;
    save_notice)
        active_tab="push"
        ntxt=$(get_param "$RAW" "notice")
        printf '%s' "$ntxt" > /etc/mahin-wifi/notice.txt
        chmod 666 /etc/mahin-wifi/notice.txt
        toast_msg="Announcement banner updated!"
        ;;
    save_settings)
        active_tab="push"
        nbkash=$(get_param "$RAW" "bkash" | tr -d ' ')
        nnagad=$(get_param "$RAW" "nagad" | tr -d ' ')
        npass=$(get_param "$RAW" "newpass")
        [ -n "$nbkash" ] && BKASH_NUM="$nbkash"
        [ -n "$nnagad" ] && NAGAD_NUM="$nnagad"
        [ -n "$npass" ] && ADMIN_PASS="$npass"
        save_config_env
        toast_msg="Merchant numbers & password saved!"
        ;;
esac

# Compute Dashboard Metrics
now=$(date +%s)
pending_count=$(awk -F'|' '$6 == "pending" {c++} END {print c+0}' /etc/mahin-wifi/transactions.db 2>/dev/null)
active_count=$(awk -F'|' -v n="$now" '$6 > n {c++} END {print c+0}' /etc/mahin-wifi/sessions.db 2>/dev/null)
pkg_count=$(awk -F'|' '$1 != "" {c++} END {print c+0}' /etc/mahin-wifi/packages.db 2>/dev/null)
voucher_count=$(awk -F'|' '$1 != "" {c++} END {print c+0}' /etc/mahin-wifi/vouchers.db 2>/dev/null)
total_rev=0
if [ -s /etc/mahin-wifi/transactions.db ]; then
    while IFS='|' read -r ts trx mth snd pkg st ip mac; do
        if [ "$st" = "approved" ]; then
            p=$(pkg_price "$pkg")
            total_rev=$((total_rev + p))
        fi
    done < /etc/mahin-wifi/transactions.db
fi

notice_val=""
[ -s /etc/mahin-wifi/notice.txt ] && notice_val=$(html_escape "$(cat /etc/mahin-wifi/notice.txt)")

logo_preview=""
[ -s /etc/mahin-wifi/logo.txt ] && logo_preview=$(cat /etc/mahin-wifi/logo.txt)

printf "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
cat << EOF_DASH_TOP
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Admin - $(html_escape "$ZONE_NAME")</title>
<style>
  :root {
    --bg:#F2F2F7; --card:#FFFFFF; --fill:#E5E5EA; --text:#1C1C1E; --sub:#6E6E73;
    --blue:$ACCENT_COLOR; --green:#34C759; --red:#FF3B30; --orange:#FF9500; --border:#E5E5EA;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg:#000000; --card:#1C1C1E; --fill:#2C2C2E; --text:#F5F5F7; --sub:#98989D;
      --green:#30D158; --red:#FF453A; --orange:#FF9F0A; --border:#2C2C2E;
    }
  }
  * { box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",system-ui,sans-serif; }
  body { margin:0; background:var(--bg); color:var(--text); padding-bottom:48px; }
  header {
    position:sticky; top:0; z-index:30;
    background:var(--card); border-bottom:1px solid var(--border);
  }
  .hdr-top {
    display:flex; align-items:center; justify-content:space-between;
    padding:12px 16px; gap:8px; max-width:980px; margin:0 auto;
  }
  .hdr-brand { display:flex; align-items:center; gap:10px; min-width:0; }
  .hdr-logo {
    width:34px; height:34px; border-radius:10px; background:var(--blue); color:#fff;
    display:flex; align-items:center; justify-content:center; font-weight:800; overflow:hidden; flex-shrink:0;
  }
  .hdr-logo img { width:100%; height:100%; object-fit:cover; }
  header h1 { margin:0; font-size:17px; font-weight:700; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
  .hdr-actions { display:flex; gap:6px; flex-wrap:wrap; flex-shrink:0; }
  .btn-sm {
    padding:7px 12px; border-radius:999px; border:none; font-size:12px; font-weight:700;
    cursor:pointer; text-decoration:none; display:inline-flex; align-items:center; justify-content:center;
  }
  .btn-ghost { background:var(--fill); color:var(--text); }

  /* Sticky Admin Tab Bar - Left-aligned & non-shrinking to prevent mobile clipping */
  .admin-tabs {
    display:flex; justify-content:flex-start; align-items:center;
    gap:8px; overflow-x:auto; -webkit-overflow-scrolling:touch;
    padding:8px 16px 10px; max-width:980px; margin:0 auto; scrollbar-width:none;
  }
  .admin-tabs::-webkit-scrollbar { display:none; }
  .tab-btn {
    flex:0 0 auto; padding:10px 15px; border-radius:12px; border:none;
    background:var(--fill); color:var(--sub); font-size:13px; font-weight:700;
    cursor:pointer; white-space:nowrap; transition:0.15s;
    display:inline-flex; align-items:center; justify-content:center; gap:6px;
  }
  .tab-btn.active {
    background:var(--blue); color:#fff; box-shadow:0 4px 12px rgba(0,122,255,0.25);
  }
  .tab-pill {
    padding:2px 7px; border-radius:999px; font-size:11px;
    background:rgba(255,255,255,0.24); color:inherit;
  }

  .tab-panel { display:none; }
  .tab-panel.active { display:block; animation:fadeIn 0.16s ease; }
  @keyframes fadeIn { from { opacity:0; transform:translateY(3px); } to { opacity:1; transform:none; } }

  .wrap { max-width:980px; margin:0 auto; padding:16px; }
  .toast { background:rgba(52,199,89,0.16); color:var(--green); padding:12px 16px; border-radius:14px; font-weight:600; font-size:14px; margin-bottom:16px; }
  .stats { display:grid; grid-template-columns:repeat(2,1fr); gap:10px; margin-bottom:18px; }
  @media (min-width:640px) { .stats { grid-template-columns:repeat(4,1fr); } }
  .stat { background:var(--card); border:1px solid var(--border); border-radius:18px; padding:14px 16px; }
  .stat .lbl { font-size:11px; color:var(--sub); font-weight:700; text-transform:uppercase; }
  .stat .val { font-size:24px; font-weight:800; margin-top:4px; font-variant-numeric:tabular-nums; }
  h2 { font-size:16px; font-weight:700; margin:18px 0 10px; display:flex; align-items:center; justify-content:space-between; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:18px; padding:16px; margin-bottom:12px; }
  .row-top { display:flex; justify-content:space-between; align-items:center; gap:8px; flex-wrap:wrap; margin-bottom:8px; }
  .trx { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:15px; font-weight:700; }
  .badge { padding:4px 10px; border-radius:999px; font-size:12px; font-weight:700; display:inline-flex; align-items:center; gap:4px; }
  .b-bkash { background:rgba(226,19,110,0.15); color:#E2136E; }
  .b-nagad { background:rgba(246,146,30,0.15); color:#F6921E; }
  .b-ok { background:rgba(52,199,89,0.15); color:var(--green); }
  .b-blue { background:rgba(0,122,255,0.15); color:var(--blue); }
  .b-pend { background:rgba(255,149,0,0.15); color:var(--orange); }
  .b-rej { background:rgba(255,59,48,0.15); color:var(--red); }
  .live-cd { font-variant-numeric:tabular-nums; }
  .meta { font-size:13px; color:var(--sub); line-height:1.5; margin-bottom:12px; }
  .actions { display:flex; gap:8px; flex-wrap:wrap; }
  .btn-act { flex:1; min-width:96px; min-height:40px; border:none; border-radius:12px; font-size:13px; font-weight:700; cursor:pointer; color:#fff; padding:0 12px; }
  .btn-approve { background:var(--green); }
  .btn-reject { background:var(--red); }
  .btn-blue { background:var(--blue); }
  .btn-orange { background:var(--orange); }
  .form-grid { display:grid; grid-template-columns:1fr; gap:10px; }
  @media (min-width:640px) { .form-grid.cols-2 { grid-template-columns:1fr 1fr; } .form-grid.cols-3 { grid-template-columns:1fr 1fr 1fr; } }
  .form-row { display:flex; gap:8px; flex-wrap:wrap; align-items:center; }
  input, select { width:100%; min-width:85px; padding:11px 12px; font-size:15px; border-radius:12px; border:1px solid var(--border); background:var(--bg); color:var(--text); }
  label.lbl-sm { display:block; font-size:12px; font-weight:600; color:var(--sub); margin-bottom:4px; }
  .empty { text-align:center; padding:20px; color:var(--sub); font-size:14px; background:var(--card); border-radius:18px; border:1px dashed var(--border); }
  .sub-box { background:var(--bg); border:1px solid var(--border); border-radius:14px; padding:10px; margin-bottom:10px; }
</style>
</head>
<body>
<header>
  <div class="hdr-top">
    <div class="hdr-brand">
      <div class="hdr-logo">
        $(if [ -n "$logo_preview" ]; then printf '<img src="%s" alt="Logo">' "$(html_escape "$logo_preview")"; else html_escape "$LOGO_TEXT"; fi)
      </div>
      <h1>$(html_escape "$ZONE_NAME")</h1>
    </div>
    <div class="hdr-actions">
      <a class="btn-sm btn-ghost" href="/">Portal</a>
      <a class="btn-sm btn-ghost" href="/cgi-bin/admin.sh?tab=$active_tab">Refresh</a>
      <form method="POST" action="/cgi-bin/admin.sh" style="margin:0;">
        <input type="hidden" name="action" value="logout">
        <button class="btn-sm btn-ghost" type="submit">Logout</button>
      </form>
    </div>
  </div>
  <nav class="admin-tabs">
    <button type="button" class="tab-btn $([ "$active_tab" = "overview" ] && echo active)" data-atab="overview" onclick="switchAdminTab('overview')">
      Overview &amp; Sessions <span class="tab-pill">$active_count</span>
    </button>
    <button type="button" class="tab-btn $([ "$active_tab" = "packages" ] && echo active)" data-atab="packages" onclick="switchAdminTab('packages')">
      Packages <span class="tab-pill">$pkg_count</span>
    </button>
    <button type="button" class="tab-btn $([ "$active_tab" = "vouchers" ] && echo active)" data-atab="vouchers" onclick="switchAdminTab('vouchers')">
      Vouchers <span class="tab-pill">$voucher_count</span>
    </button>
    <button type="button" class="tab-btn $([ "$active_tab" = "push" ] && echo active)" data-atab="push" onclick="switchAdminTab('push')">
      Push &amp; Branding
    </button>
  </nav>
</header>

<div class="wrap">
  $([ -n "$toast_msg" ] && printf '<div class="toast">%s</div>' "$(html_escape "$toast_msg")")

  <!-- ===================================================================== -->
  <!-- TAB 1: OVERVIEW, PENDING PAYMENTS & ACTIVE SESSIONS                   -->
  <!-- ===================================================================== -->
  <div id="panel-overview" class="tab-panel $([ "$active_tab" = "overview" ] && echo active)">
    <div class="stats">
      <div class="stat"><div class="lbl">Pending</div><div class="val" style="color:var(--orange);">$pending_count</div></div>
      <div class="stat"><div class="lbl">Active Users</div><div class="val" style="color:var(--green);">$active_count</div></div>
      <div class="stat"><div class="lbl">Revenue</div><div class="val">&#2547;$total_rev</div></div>
      <div class="stat"><div class="lbl">Vouchers</div><div class="val">$voucher_count</div></div>
    </div>

    <h2>Pending Payments (Awaiting Approval)</h2>
EOF_DASH_TOP

has_pending=0
if [ -s /etc/mahin-wifi/transactions.db ]; then
    while IFS='|' read -r ts trx mth snd pkg st ip mac; do
        [ "$st" != "pending" ] && continue
        has_pending=1
        tstr=$(date -d "@$ts" "+%d %b %H:%M" 2>/dev/null || printf '%s' "$ts")
        bcls="b-bkash"
        [ "$mth" = "Nagad" ] && bcls="b-nagad"
        cat << EOF_PEND_CARD
    <div class="card">
      <div class="row-top">
        <span class="trx">$(html_escape "$trx")</span>
        <span class="badge $bcls">$(html_escape "$mth") &bull; $(html_escape "$pkg")</span>
      </div>
      <div class="meta">
        Sender: <strong>$(html_escape "$snd")</strong> &bull; Time: $tstr<br>
        Client: $(html_escape "$ip") ($mac)
      </div>
      <div class="actions">
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="approve">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="trxid" value="$(html_escape "$trx")">
          <button class="btn-act btn-approve" type="submit" style="width:100%;">Approve &amp; Connect</button>
        </form>
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="reject">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="trxid" value="$(html_escape "$trx")">
          <button class="btn-act btn-reject" type="submit" style="width:100%;">Reject</button>
        </form>
      </div>
    </div>
EOF_PEND_CARD
    done < /etc/mahin-wifi/transactions.db
fi
[ "$has_pending" -eq 0 ] && printf '<div class="empty">No pending payment requests right now.</div>\n'

printf '<h2>Active Sessions &mdash; Custom Speed &amp; Custom Duration</h2>\n'
has_active=0
if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp sspd; do
        [ "$sexp" -le "$now" ] 2>/dev/null && continue
        has_active=1
        rem_sec=$((sexp - now))
        rem_human=$(format_countdown_human "$rem_sec")
        spd_lbl=$(format_speed_label "${sspd:-0}")
        cat << EOF_ACT_CARD
    <div class="card">
      <div class="row-top">
        <span class="trx">$(html_escape "$scode")</span>
        <span class="badge b-ok">$(html_escape "$spkg") &bull; <span class="live-cd" data-rem="$rem_sec">$rem_human</span> left &bull; $spd_lbl</span>
      </div>
      <div class="meta">IP: $(html_escape "$sip") &bull; MAC: $(html_escape "$smac")</div>

      <!-- Custom Typed Speed Limit Control -->
      <div class="sub-box">
        <label class="lbl-sm">Custom Speed Limit (Type Mbps, 0 = Unlimited)</label>
        <form method="POST" action="/cgi-bin/admin.sh" class="form-row" style="margin:0;">
          <input type="hidden" name="action" value="set_session_speed">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="code" value="$(html_escape "$scode")">
          <input type="number" name="spd" step="0.5" min="0" max="1000" value="$(html_escape "${sspd:-0}")" placeholder="Mbps (0 = Unlimited)" style="flex:2;" required>
          <button class="btn-act btn-orange" type="submit" style="flex:1;">Set Speed</button>
        </form>
      </div>

      <!-- Custom Typed Duration Adjustment Control -->
      <div class="sub-box">
        <label class="lbl-sm">Custom Duration Control (Add, Reduce, or Set Remaining Time)</label>
        <form method="POST" action="/cgi-bin/admin.sh" class="form-row" style="margin:0;">
          <input type="hidden" name="action" value="adjust_session_time">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="code" value="$(html_escape "$scode")">
          <select name="tmode" style="flex:1.2;">
            <option value="add" selected>+ Add</option>
            <option value="sub">- Reduce</option>
            <option value="set">= Set Exact</option>
          </select>
          <input type="number" name="tval" step="1" min="1" value="30" placeholder="Amount" style="flex:1;" required>
          <select name="tunit" style="flex:1.1;">
            <option value="min" selected>Mins</option>
            <option value="hour">Hours</option>
            <option value="day">Days</option>
          </select>
          <button class="btn-act btn-blue" type="submit" style="flex:1.2;">Apply Time</button>
        </form>
      </div>

      <div class="actions">
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="revoke">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="code" value="$(html_escape "$scode")">
          <button class="btn-act btn-reject" type="submit" style="width:100%;">Revoke / Disconnect User</button>
        </form>
      </div>
    </div>
EOF_ACT_CARD
    done < /etc/mahin-wifi/sessions.db
fi
[ "$has_active" -eq 0 ] && printf '<div class="empty">No active sessions right now.</div>\n'

printf '<h2>Recent Transaction History</h2>\n'
if [ -s /etc/mahin-wifi/transactions.db ]; then
    tail -n 15 /etc/mahin-wifi/transactions.db | while IFS='|' read -r ts trx mth snd pkg st ip mac; do
        [ "$st" = "pending" ] && continue
        bcls="b-ok"
        [ "$st" = "rejected" ] && bcls="b-rej"
        cat << EOF_HCARD
    <div class="card">
      <div class="row-top">
        <span class="trx">$(html_escape "$trx")</span>
        <span class="badge $bcls">$(html_escape "$st") &bull; $(html_escape "$pkg")</span>
      </div>
      <div class="meta">$(html_escape "$mth") &bull; Sender: $(html_escape "$snd")</div>
      <div class="actions">
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="del_trx">
          <input type="hidden" name="tab" value="overview">
          <input type="hidden" name="trxid" value="$(html_escape "$trx")">
          <button class="btn-act btn-ghost" style="color:var(--text);width:100%;" type="submit">Remove Record</button>
        </form>
      </div>
    </div>
EOF_HCARD
    done
fi

cat << EOF_TAB2_PACKAGES
  </div>

  <!-- ===================================================================== -->
  <!-- TAB 2: GENERATED PACKAGES & CUSTOM PACKAGE CREATOR                    -->
  <!-- ===================================================================== -->
  <div id="panel-packages" class="tab-panel $([ "$active_tab" = "packages" ] && echo active)">
    <h2>Create New Custom Package</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" class="form-grid cols-3">
        <input type="hidden" name="action" value="add_pkg">
        <input type="hidden" name="tab" value="packages">
        <div>
          <label class="lbl-sm">Package Name (English)</label>
          <input type="text" name="name_en" placeholder="e.g. Gaming Boost 3H" required>
        </div>
        <div>
          <label class="lbl-sm">Package Name (Bangla, optional)</label>
          <input type="text" name="name_bn" placeholder="যেমন: গেমিং প্যাক ৩ ঘণ্টা">
        </div>
        <div>
          <label class="lbl-sm">Price (BDT &#2547;)</label>
          <input type="number" name="price" min="0" placeholder="e.g. 25" required>
        </div>
        <div>
          <label class="lbl-sm">Custom Duration Value</label>
          <input type="number" name="dur_val" step="1" min="1" value="2" placeholder="Type number" required>
        </div>
        <div>
          <label class="lbl-sm">Duration Unit</label>
          <select name="dur_unit">
            <option value="min">Minutes</option>
            <option value="hour" selected>Hours</option>
            <option value="day">Days</option>
          </select>
        </div>
        <div>
          <label class="lbl-sm">Custom Speed Limit (Type Mbps, 0 = Unlimited)</label>
          <input type="number" name="speed_mbps" step="0.5" min="0" max="1000" value="10" placeholder="e.g. 5, 12.5, 0" required>
        </div>
        <div>
          <label class="lbl-sm">Badge Tag</label>
          <input type="text" name="tag_en" placeholder="e.g. Hot Deal / VIP">
        </div>
        <div>
          <label class="lbl-sm">Portal Visibility</label>
          <select name="visible">
            <option value="1" selected>Push to Portal Immediately</option>
            <option value="0">Save as Draft (Hidden)</option>
          </select>
        </div>
        <div style="display:flex;align-items:flex-end;">
          <button class="btn-act btn-blue" type="submit" style="width:100%;">Create Package</button>
        </div>
      </form>
    </div>

    <h2>All Generated Packages ($pkg_count)</h2>
EOF_TAB2_PACKAGES

if [ -s /etc/mahin-wifi/packages.db ]; then
    while IFS='|' read -r pid nen nbn price dur spd ten tbn den dbn vis; do
        [ -z "$pid" ] && continue
        dhuman=$(format_dur_human "$dur")
        spd_txt=$(format_speed_label "${spd:-0}")
        vis_badge='<span class="badge b-ok">Live on Portal</span>'
        vis_btn="Hide from Portal"
        if [ "$vis" != "1" ]; then
            vis_badge='<span class="badge b-pend">Hidden Draft</span>'
            vis_btn="Push to Portal"
        fi
        feat_badge=""
        feat_btn="Feature Hero"
        if [ "$FEATURED_PKG" = "$pid" ]; then
            feat_badge='<span class="badge b-blue">&#9733; Featured Hero</span>'
            feat_btn="Unfeature"
        fi
        cat << EOF_PKG_ITEM
    <div class="card">
      <div class="row-top">
        <span class="trx">$(html_escape "$nen") (&\#2547;$price)</span>
        <div>$vis_badge $feat_badge</div>
      </div>
      <div class="meta">Duration: <strong>$dhuman</strong> &bull; Speed: <strong>$spd_txt</strong> &bull; Tag: $(html_escape "$ten")</div>

      <!-- Quick Custom Edit Price, Duration & Speed -->
      <div class="sub-box">
        <label class="lbl-sm">Quick Edit Price, Duration &amp; Speed</label>
        <form method="POST" action="/cgi-bin/admin.sh" class="form-row" style="margin:0;">
          <input type="hidden" name="action" value="edit_pkg">
          <input type="hidden" name="tab" value="packages">
          <input type="hidden" name="pid" value="$(html_escape "$pid")">
          <input type="number" name="price" min="0" value="$price" placeholder="Price ৳" style="flex:1;">
          <input type="number" name="dur_val" min="1" placeholder="New Dur" style="flex:1;">
          <select name="dur_unit" style="flex:1;">
            <option value="min">Mins</option>
            <option value="hour" selected>Hours</option>
            <option value="day">Days</option>
          </select>
          <input type="number" name="speed_mbps" step="0.5" min="0" max="1000" value="${spd:-0}" placeholder="Mbps" style="flex:1;">
          <button class="btn-act btn-orange" type="submit" style="flex:1;">Update</button>
        </form>
      </div>

      <div class="actions">
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="toggle_pkg_vis">
          <input type="hidden" name="tab" value="packages">
          <input type="hidden" name="pid" value="$(html_escape "$pid")">
          <button class="btn-act btn-approve" type="submit" style="width:100%;">$vis_btn</button>
        </form>
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="feature_pkg">
          <input type="hidden" name="tab" value="packages">
          <input type="hidden" name="pid" value="$(html_escape "$pid")">
          <button class="btn-act btn-blue" type="submit" style="width:100%;">$feat_btn</button>
        </form>
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="del_pkg">
          <input type="hidden" name="tab" value="packages">
          <input type="hidden" name="pid" value="$(html_escape "$pid")">
          <button class="btn-act btn-reject" type="submit" style="width:100%;">Delete</button>
        </form>
      </div>
    </div>
EOF_PKG_ITEM
    done < /etc/mahin-wifi/packages.db
else
    printf '<div class="empty">No packages created yet.</div>\n'
fi

# =====================================================================
# TAB 3: GENERATED VOUCHERS & CUSTOM VOUCHER GENERATOR
# =====================================================================
cat << EOF_TAB3_VOUCHERS
  </div>

  <div id="panel-vouchers" class="tab-panel $([ "$active_tab" = "vouchers" ] && echo active)">
    <h2>Generate Custom Speed &amp; Duration Voucher</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" class="form-grid cols-3">
        <input type="hidden" name="action" value="gen_voucher">
        <input type="hidden" name="tab" value="vouchers">
        <div>
          <label class="lbl-sm">Base Package (or Custom)</label>
          <select name="vpkg">
            <option value="custom" selected>Custom Duration &amp; Speed</option>
EOF_TAB3_VOUCHERS

if [ -s /etc/mahin-wifi/packages.db ]; then
    while IFS='|' read -r pid nen nbn price dur spd ten tbn den dbn vis; do
        [ -z "$pid" ] && continue
        printf '<option value="%s">%s (&#2547;%s &bull; %s)</option>\n' \
            "$(html_escape "$pid")" "$(html_escape "$nen")" "$price" "$(format_speed_label "${spd:-0}")"
    done < /etc/mahin-wifi/packages.db
fi

cat << EOF_TAB3_VOUCHERS_MID
          </select>
        </div>
        <div>
          <label class="lbl-sm">Custom Duration (Type Value + Unit)</label>
          <div class="form-row">
            <input type="number" name="cdval" min="1" placeholder="e.g. 45 or 3" style="flex:1;">
            <select name="cdunit" style="flex:1;">
              <option value="min">Mins</option>
              <option value="hour" selected>Hours</option>
              <option value="day">Days</option>
            </select>
          </div>
        </div>
        <div>
          <label class="lbl-sm">Custom Speed (Type Mbps, 0 = Unlimited)</label>
          <input type="number" name="vspd" step="0.5" min="0" max="1000" placeholder="e.g. 3, 8.5, 0 (Blank=Pkg)">
        </div>
        <div>
          <label class="lbl-sm">Max Users (Type Number)</label>
          <input type="number" name="vmax" min="1" max="500" value="1" required>
        </div>
        <div>
          <label class="lbl-sm">Code Prefix</label>
          <input type="text" name="vprefix" value="MAHIN" maxlength="10">
        </div>
        <div style="display:flex;align-items:flex-end;">
          <button class="btn-act btn-blue" type="submit" style="width:100%;">Generate Voucher</button>
        </div>
      </form>
    </div>

    <h2>Generated Vouchers ($voucher_count)</h2>
EOF_TAB3_VOUCHERS_MID

if [ -s /etc/mahin-wifi/vouchers.db ]; then
    while IFS='|' read -r vcode vpkg vdur vspd vmax vused vts; do
        [ -z "$vcode" ] && continue
        vspd_lbl=$(format_speed_label "${vspd:-0}")
        vdur_lbl=$(format_dur_human "${vdur:-3600}")

        # Look up active session(s) in sessions.db matching this voucher code
        v_max_exp=0
        v_active_users=0
        if [ -s /etc/mahin-wifi/sessions.db ]; then
            sess_info=$(awk -F'|' -v c="$vcode" -v n="$now" '
                $3 == c && ($6 + 0) > n {
                    cnt++
                    if (($6 + 0) > maxe) maxe = ($6 + 0)
                }
                END { print cnt+0 "|" maxe+0 }
            ' /etc/mahin-wifi/sessions.db 2>/dev/null)
            v_active_users="${sess_info%%|*}"
            v_max_exp="${sess_info#*|}"
        fi

        if [ "$v_active_users" -gt 0 ] 2>/dev/null && [ "$v_max_exp" -gt "$now" ] 2>/dev/null; then
            v_rem=$((v_max_exp - now))
            v_cd_txt=$(format_countdown_human "$v_rem")
            status_badge="<span class=\"badge b-ok\">&#9203; Active &bull; <span class=\"live-cd\" data-rem=\"$v_rem\">$v_cd_txt</span> left</span>"
        elif [ "${vused:-0}" -ge "${vmax:-1}" ] 2>/dev/null; then
            status_badge='<span class="badge b-rej">Expired</span>'
        else
            status_badge='<span class="badge b-blue">Ready to Use</span>'
        fi

        cat << EOF_VCARD
    <div class="card">
      <div class="row-top">
        <span class="trx">$(html_escape "$vcode")</span>
        $status_badge
      </div>
      <div class="meta">
        Package: <strong>$(html_escape "$vpkg")</strong> ($vdur_lbl) &bull; Speed: <strong>$vspd_lbl</strong> &bull; Used: <strong>${vused:-0}/${vmax:-1}</strong>
      </div>
      <div class="actions">
        <button class="btn-act btn-blue" type="button" onclick="copyText('$(html_escape "$vcode")', this)">Copy Code</button>
        <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
          <input type="hidden" name="action" value="del_voucher">
          <input type="hidden" name="tab" value="vouchers">
          <input type="hidden" name="vcode" value="$(html_escape "$vcode")">
          <button class="btn-act btn-reject" type="submit" style="width:100%;">Delete</button>
        </form>
      </div>
    </div>
EOF_VCARD
    done < /etc/mahin-wifi/vouchers.db
else
    printf '<div class="empty">No vouchers generated yet.</div>\n'
fi

# =====================================================================
# TAB 4: PUSH PACKAGE TO DEVICE, ZONE BRANDING & SETTINGS
# =====================================================================
cat << EOF_TAB4_PUSH
  </div>

  <div id="panel-push" class="tab-panel $([ "$active_tab" = "push" ] && echo active)">
    <h2>Push Package Directly to Connected Device</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" class="form-grid cols-2">
        <input type="hidden" name="action" value="push_to_client">
        <input type="hidden" name="tab" value="push">
        <div>
          <label class="lbl-sm">Select Connected Client or Type IP</label>
          <input type="text" name="target_ip" list="arpClients" placeholder="e.g. 10.90.10.105" required>
          <datalist id="arpClients">
EOF_TAB4_PUSH

awk -v subp="${PORTAL_IP%.*}." '$1 ~ "^"subp && $4 != "00:00:00:00:00:00" { printf "<option value=\"%s\">%s (%s)</option>\n", $1, $1, $4 }' /proc/net/arp 2>/dev/null

cat << 'EOF_TAB4_PUSH_MID'
          </datalist>
        </div>
        <div>
          <label class="lbl-sm">Package Preset (or Custom Below)</label>
          <select name="push_pkg">
            <option value="custom">Custom Duration &amp; Speed Only</option>
EOF_TAB4_PUSH_MID

if [ -s /etc/mahin-wifi/packages.db ]; then
    while IFS='|' read -r pid nen nbn price dur spd ten tbn den dbn vis; do
        [ -z "$pid" ] && continue
        printf '<option value="%s">%s (&#2547;%s &bull; %s)</option>\n' \
            "$(html_escape "$pid")" "$(html_escape "$nen")" "$price" "$(format_speed_label "${spd:-0}")"
    done < /etc/mahin-wifi/packages.db
fi

cat << EOF_TAB4_BRANDING
          </select>
        </div>
        <div>
          <label class="lbl-sm">Custom Duration Override (Optional)</label>
          <div class="form-row">
            <input type="number" name="custom_dval" min="1" placeholder="e.g. 45 or 2" style="flex:1;">
            <select name="custom_dunit" style="flex:1;">
              <option value="min">Mins</option>
              <option value="hour" selected>Hours</option>
              <option value="day">Days</option>
            </select>
          </div>
        </div>
        <div>
          <label class="lbl-sm">Custom Speed Override (Type Mbps, 0 = Unlimited)</label>
          <input type="number" name="custom_spd" step="0.5" min="0" max="1000" placeholder="Leave blank for package default">
        </div>
        <div style="grid-column:1/-1;">
          <button class="btn-act btn-blue" type="submit" style="width:100%;">Push Package to User Now</button>
        </div>
      </form>
    </div>

    <h2>Hotspot Zone Name &amp; Logo Branding</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" id="brandingForm" class="form-grid cols-2">
        <input type="hidden" name="action" value="save_branding">
        <input type="hidden" name="tab" value="push">
        <input type="hidden" name="logo_data" id="logoDataInput" value="">
        <input type="hidden" name="clear_logo" id="clearLogoInput" value="0">
        <div>
          <label class="lbl-sm">Hotspot Zone Name</label>
          <input type="text" name="zone_name" value="$(html_escape "$ZONE_NAME")" placeholder="e.g. Mahin Wi-Fi Zone" required>
        </div>
        <div>
          <label class="lbl-sm">Fallback Monogram / Icon Text (1-4 chars)</label>
          <input type="text" name="logo_text" value="$(html_escape "$LOGO_TEXT")" maxlength="4" placeholder="e.g. M or MW">
        </div>
        <div>
          <label class="lbl-sm">Brand Theme Accent Color</label>
          <input type="color" name="accent_color" value="$(html_escape "$ACCENT_COLOR")" style="height:44px;padding:4px;">
        </div>
        <div>
          <label class="lbl-sm">Upload Custom Logo Image (PNG/JPG/WebP)</label>
          <input type="file" id="logoFileInput" accept="image/*" onchange="processLogoFile(this)">
        </div>
        <div class="form-row" style="grid-column:1/-1;">
          <button class="btn-act btn-blue" type="submit" style="flex:2;">Save Zone Name &amp; Logo</button>
          <button class="btn-act btn-ghost" type="button" style="flex:1;color:var(--text);" onclick="resetLogoImage()">Remove Logo</button>
        </div>
      </form>
    </div>

    <h2>Live Portal Notice Banner</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" class="form-row">
        <input type="hidden" name="action" value="save_notice">
        <input type="hidden" name="tab" value="push">
        <input type="text" name="notice" value="$notice_val" placeholder="e.g. Special Offer: Buy 7 Days Get 10 Mbps Turbo Speed!" style="flex:3;">
        <button class="btn-act btn-blue" type="submit" style="flex:1;">Publish Notice</button>
      </form>
    </div>

    <h2>Merchant Numbers &amp; Admin Password</h2>
    <div class="card">
      <form method="POST" action="/cgi-bin/admin.sh" class="form-grid cols-3">
        <input type="hidden" name="action" value="save_settings">
        <input type="hidden" name="tab" value="push">
        <div>
          <label class="lbl-sm">bKash Personal Number</label>
          <input type="text" name="bkash" value="$(html_escape "$BKASH_NUM")">
        </div>
        <div>
          <label class="lbl-sm">Nagad Personal Number</label>
          <input type="text" name="nagad" value="$(html_escape "$NAGAD_NUM")">
        </div>
        <div>
          <label class="lbl-sm">New Admin Password</label>
          <input type="password" name="newpass" placeholder="Leave blank to keep current">
        </div>
        <div style="grid-column:1/-1;">
          <button class="btn-act btn-blue" type="submit" style="width:100%;">Save Payment &amp; Security Settings</button>
        </div>
      </form>
    </div>
  </div>
</div>

<script>
function formatCountdownSec(sec) {
  if (!sec || sec <= 0) return '00:00';
  var d = Math.floor(sec / 86400);
  var h = Math.floor((sec % 86400) / 3600);
  var m = Math.floor((sec % 3600) / 60);
  var s = sec % 60;
  var mm = (m < 10 ? '0' : '') + m;
  var ss = (s < 10 ? '0' : '') + s;
  if (d > 0) return d + 'd ' + h + 'h ' + mm + 'm';
  if (h > 0) return h + 'h ' + mm + 'm ' + ss + 's';
  return mm + 'm ' + ss + 's';
}

setInterval(function() {
  var nodes = document.querySelectorAll('.live-cd[data-rem]');
  for (var i = 0; i < nodes.length; i++) {
    var rem = parseInt(nodes[i].getAttribute('data-rem'), 10);
    if (isNaN(rem)) continue;
    if (rem > 0) {
      rem--;
      nodes[i].setAttribute('data-rem', String(rem));
      nodes[i].textContent = formatCountdownSec(rem);
    } else {
      nodes[i].textContent = '00:00';
    }
  }
}, 1000);

function switchAdminTab(tab) {
  var panels = document.querySelectorAll('.tab-panel');
  for (var i = 0; i < panels.length; i++) panels[i].classList.remove('active');
  var target = document.getElementById('panel-' + tab);
  if (target) target.classList.add('active');

  var btns = document.querySelectorAll('[data-atab]');
  for (var j = 0; j < btns.length; j++) {
    if (btns[j].getAttribute('data-atab') === tab) btns[j].classList.add('active');
    else btns[j].classList.remove('active');
  }
  try {
    if (window.history && window.history.replaceState) {
      window.history.replaceState(null, '', '/cgi-bin/admin.sh?tab=' + encodeURIComponent(tab));
    }
  } catch (e) {}
}

function copyText(txt, btn) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(txt).catch(function(){});
  } else {
    var ta = document.createElement('textarea');
    ta.value = txt;
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand('copy'); } catch (e) {}
    document.body.removeChild(ta);
  }
  var orig = btn.textContent;
  btn.textContent = 'Copied!';
  setTimeout(function() { btn.textContent = orig; }, 1600);
}

function processLogoFile(input) {
  if (!input.files || !input.files[0]) return;
  var reader = new FileReader();
  reader.onload = function(e) {
    var img = new Image();
    img.onload = function() {
      var canvas = document.createElement('canvas');
      var size = 128;
      canvas.width = size;
      canvas.height = size;
      var ctx = canvas.getContext('2d');
      ctx.clearRect(0, 0, size, size);
      var scale = Math.max(size / img.width, size / img.height);
      var w = img.width * scale;
      var h = img.height * scale;
      ctx.drawImage(img, (size - w) / 2, (size - h) / 2, w, h);
      var dataUrl = canvas.toDataURL('image/png');
      document.getElementById('logoDataInput').value = dataUrl;
      document.getElementById('clearLogoInput').value = '0';
    };
    img.src = e.target.result;
  };
  reader.readAsDataURL(input.files[0]);
}

function resetLogoImage() {
  document.getElementById('logoDataInput').value = '';
  document.getElementById('clearLogoInput').value = '1';
  document.getElementById('brandingForm').submit();
}
</script>
</body>
</html>
EOF_TAB4_BRANDING
EOF_ADMIN
chmod 755 /www/cgi-bin/admin.sh

# 14. Frontend Portal (/www/index.html) - Active Package Guard + Dynamic Packages
cat << 'EOF_INDEX' > /www/index.html
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Wi-Fi Hotspot Portal</title>
<style>
  :root {
    --bg: #F2F2F7;
    --surface: #FFFFFF;
    --surface-2: #E5E5EA;
    --glass: rgba(255, 255, 255, 0.84);
    --text: #1C1C1E;
    --sub: #6E6E73;
    --accent: #007AFF;
    --accent-soft: rgba(0, 122, 255, 0.12);
    --green: #34C759;
    --red: #FF3B30;
    --orange: #FF9500;
    --bkash: #E2136E;
    --nagad: #F6921E;
    --border: rgba(60, 60, 67, 0.14);
    --shadow: 0 8px 24px rgba(0, 0, 0, 0.06);
  }
  html[data-theme="dark"] {
    --bg: #000000;
    --surface: #1C1C1E;
    --surface-2: #2C2C2E;
    --glass: rgba(28, 28, 30, 0.86);
    --text: #F5F5F7;
    --sub: #98989D;
    --accent: #0A84FF;
    --accent-soft: rgba(10, 132, 255, 0.18);
    --green: #30D158;
    --red: #FF453A;
    --orange: #FF9F0A;
    --border: rgba(255, 255, 255, 0.12);
    --shadow: 0 10px 30px rgba(0, 0, 0, 0.45);
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  body {
    margin: 0;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", system-ui, sans-serif;
    background: var(--bg);
    color: var(--text);
    line-height: 1.45;
  }

  .topbar {
    position: sticky; top: 0; z-index: 30;
    background: var(--glass);
    backdrop-filter: saturate(180%) blur(20px);
    -webkit-backdrop-filter: saturate(180%) blur(20px);
    border-bottom: 1px solid var(--border);
    padding: calc(10px + env(safe-area-inset-top)) 16px 10px;
  }
  .topbar-inner {
    max-width: 960px; margin: 0 auto;
    display: flex; align-items: center; justify-content: space-between; gap: 10px;
  }
  .brand { display: flex; align-items: center; gap: 10px; }
  .brand-logo {
    width: 36px; height: 36px; border-radius: 11px;
    background: var(--accent);
    display: flex; align-items: center; justify-content: center;
    color: #fff; font-weight: 800; font-size: 16px; overflow: hidden; flex-shrink: 0;
  }
  .brand-logo img { width: 100%; height: 100%; object-fit: cover; }
  .brand-title { font-size: 16px; font-weight: 700; letter-spacing: -0.02em; }
  .status-pill {
    display: inline-flex; align-items: center; gap: 5px;
    font-size: 11px; font-weight: 700; padding: 3px 9px; border-radius: 999px;
    background: var(--surface-2); color: var(--sub);
  }
  .status-pill.online { background: rgba(52, 199, 89, 0.16); color: var(--green); }
  .dot { width: 7px; height: 7px; border-radius: 50%; background: currentColor; }

  .controls { display: flex; align-items: center; gap: 8px; }
  .icon-btn {
    height: 36px; padding: 0 12px; border-radius: 999px;
    border: 1px solid var(--border); background: var(--surface);
    color: var(--text); font-size: 13px; font-weight: 700;
    cursor: pointer; touch-action: manipulation;
    display: inline-flex; align-items: center; justify-content: center;
  }
  .icon-btn:active { transform: scale(0.96); }

  .desktop-nav { display: none; }
  @media (min-width: 640px) {
    .desktop-nav {
      display: flex; max-width: 960px; margin: 16px auto 0; padding: 4px;
      background: var(--surface-2); border-radius: 14px; gap: 4px;
    }
    .desktop-nav button {
      flex: 1; height: 40px; border: none; border-radius: 10px;
      background: transparent; color: var(--sub); font-size: 14px; font-weight: 600;
      cursor: pointer; transition: 0.15s;
    }
    .desktop-nav button.active {
      background: var(--surface); color: var(--text); box-shadow: 0 2px 8px rgba(0,0,0,0.08);
    }
  }

  .main {
    max-width: 960px; margin: 0 auto;
    padding: 16px 16px calc(92px + env(safe-area-inset-bottom));
  }
  @media (min-width: 640px) {
    .main { padding-bottom: 36px; }
  }

  .notice-banner {
    display: none; background: var(--accent-soft); border: 1px solid var(--accent);
    color: var(--text); border-radius: 16px; padding: 12px 16px; margin-bottom: 14px;
    font-size: 14px; font-weight: 600; align-items: center; gap: 10px;
  }
  .notice-banner.show { display: flex; }

  .push-banner {
    display: none; background: rgba(52, 199, 89, 0.18); border: 1px solid var(--green);
    color: var(--green); border-radius: 16px; padding: 14px 16px; margin-bottom: 14px;
    font-size: 14px; font-weight: 700; align-items: center; justify-content: space-between; gap: 10px;
  }
  .push-banner.show { display: flex; }

  .running-warn-banner {
    display: none; background: rgba(255, 149, 0, 0.16); border: 1px solid var(--orange);
    color: var(--orange); border-radius: 16px; padding: 14px 16px; margin-bottom: 14px;
    font-size: 14px; font-weight: 700; align-items: center; justify-content: space-between; gap: 10px;
  }
  .running-warn-banner.show { display: flex; }

  .view { display: none; }
  .view.active { display: block; animation: fadeIn 0.18s ease; }
  @keyframes fadeIn { from { opacity: 0; transform: translateY(4px); } to { opacity: 1; transform: none; } }

  .pkg-grid {
    display: grid; grid-template-columns: 1fr; gap: 14px;
  }
  @media (min-width: 640px) {
    .pkg-grid { grid-template-columns: repeat(2, 1fr); gap: 16px; }
  }
  .pkg-card {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: 22px; padding: 20px; box-shadow: var(--shadow);
    display: flex; flex-direction: column; justify-content: space-between;
    position: relative;
  }
  .pkg-card.featured {
    border: 2px solid var(--accent);
    grid-column: 1 / -1;
  }
  .pkg-top { display: flex; justify-content: space-between; align-items: flex-start; gap: 8px; margin-bottom: 8px; }
  .pkg-name { font-size: 19px; font-weight: 700; letter-spacing: -0.02em; }
  .pkg-badges { display: flex; gap: 6px; flex-wrap: wrap; justify-content: flex-end; }
  .pkg-tag { font-size: 11px; font-weight: 700; padding: 4px 10px; border-radius: 999px; background: var(--accent-soft); color: var(--accent); }
  .pkg-spd { font-size: 11px; font-weight: 700; padding: 4px 10px; border-radius: 999px; background: rgba(52, 199, 89, 0.15); color: var(--green); }
  .pkg-price { font-size: 30px; font-weight: 800; font-variant-numeric: tabular-nums; margin: 4px 0 8px; }
  .pkg-desc { font-size: 13px; color: var(--sub); margin: 0 0 16px; }

  .btn-primary {
    width: 100%; min-height: 48px; border: none; border-radius: 999px;
    background: var(--accent); color: #fff; font-size: 16px; font-weight: 700;
    cursor: pointer; touch-action: manipulation; transition: transform 0.12s;
  }
  .btn-primary:active { transform: scale(0.98); }
  .btn-primary:disabled { opacity: 0.6; cursor: not-allowed; }
  .btn-locked { background: var(--surface-2); color: var(--sub); }

  .card-box {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: 22px; padding: 22px; box-shadow: var(--shadow);
    max-width: 520px; margin: 0 auto;
  }
  .card-box h2 { margin: 0 0 6px; font-size: 20px; letter-spacing: -0.02em; }
  .card-box p { margin: 0 0 18px; font-size: 14px; color: var(--sub); }

  .field { margin-bottom: 14px; }
  .field label { display: block; font-size: 13px; font-weight: 600; color: var(--sub); margin-bottom: 6px; }
  .field input {
    width: 100%; min-height: 48px; padding: 12px 14px; font-size: 16px;
    border-radius: 14px; border: 1px solid var(--border);
    background: var(--bg); color: var(--text); outline: none;
  }
  .field input:focus { border-color: var(--accent); }

  .alert-msg {
    display: none; padding: 12px 14px; border-radius: 14px; font-size: 14px; font-weight: 600; margin-top: 14px;
  }
  .alert-msg.ok { display: block; background: rgba(52, 199, 89, 0.16); color: var(--green); }
  .alert-msg.err { display: block; background: rgba(255, 59, 48, 0.16); color: var(--red); }
  .alert-msg.warn { display: block; background: rgba(255, 149, 0, 0.16); color: var(--orange); }

  .ring-wrap { position: relative; width: 168px; height: 168px; margin: 10px auto 18px; }
  .ring-wrap svg { transform: rotate(-90deg); width: 168px; height: 168px; }
  .ring-center {
    position: absolute; inset: 0; display: flex; flex-direction: column;
    align-items: center; justify-content: center; text-align: center;
  }
  .ring-time { font-size: 24px; font-weight: 800; font-variant-numeric: tabular-nums; }
  .ring-sub { font-size: 12px; color: var(--sub); font-weight: 600; }
  .kv-list { border-top: 1px solid var(--border); margin-top: 14px; padding-top: 10px; }
  .kv { display: flex; justify-content: space-between; padding: 8px 0; font-size: 14px; border-bottom: 1px solid var(--border); }
  .kv:last-child { border-bottom: none; }
  .kv span:first-child { color: var(--sub); }
  .kv span:last-child { font-weight: 700; font-variant-numeric: tabular-nums; }

  .bottom-nav {
    position: fixed; bottom: 0; left: 0; right: 0; z-index: 30;
    background: var(--glass);
    backdrop-filter: saturate(180%) blur(20px);
    -webkit-backdrop-filter: saturate(180%) blur(20px);
    border-top: 1px solid var(--border);
    display: flex; justify-content: space-around;
    padding: 6px 6px calc(8px + env(safe-area-inset-bottom));
  }
  @media (min-width: 640px) {
    .bottom-nav { display: none; }
  }
  .bottom-nav button {
    flex: 1; border: none; background: transparent; color: var(--sub);
    display: flex; flex-direction: column; align-items: center; gap: 3px;
    padding: 4px 2px; font-size: 11px; font-weight: 600;
    cursor: pointer; touch-action: manipulation;
  }
  .bottom-nav button .pill { padding: 4px 14px; border-radius: 999px; transition: 0.15s; }
  .bottom-nav button.active { color: var(--accent); }
  .bottom-nav button.active .pill { background: var(--accent-soft); }

  .modal-backdrop {
    display: none; pointer-events: none;
    position: fixed; inset: 0; z-index: 50;
    background: rgba(0, 0, 0, 0.55);
    align-items: flex-end; justify-content: center;
    padding: 16px;
  }
  @media (min-width: 640px) {
    .modal-backdrop { align-items: center; }
  }
  .modal-backdrop.open { display: flex; pointer-events: auto; }
  .modal-card {
    width: 100%; max-width: 440px;
    background: var(--surface); border-radius: 24px;
    padding: 22px; box-shadow: 0 20px 50px rgba(0,0,0,0.35);
    border: 1px solid var(--border);
  }
  .modal-hdr { display: flex; justify-content: space-between; align-items: center; margin-bottom: 14px; }
  .modal-hdr h3 { margin: 0; font-size: 19px; font-weight: 700; }
  .close-btn {
    width: 32px; height: 32px; border-radius: 50%; border: none;
    background: var(--surface-2); color: var(--text); font-size: 18px; font-weight: 700; cursor: pointer;
  }
  .pay-methods { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; margin-bottom: 14px; }
  .pay-opt {
    min-height: 46px; border-radius: 14px; border: 2px solid var(--border);
    background: var(--bg); color: var(--text); font-size: 15px; font-weight: 700;
    cursor: pointer; touch-action: manipulation;
  }
  .pay-opt.sel-bkash { border-color: var(--bkash); background: rgba(226, 19, 110, 0.12); color: var(--bkash); }
  .pay-opt.sel-nagad { border-color: var(--nagad); background: rgba(246, 146, 30, 0.12); color: var(--nagad); }

  .merchant-box {
    display: flex; align-items: center; justify-content: space-between;
    background: var(--bg); border: 1px solid var(--border);
    border-radius: 14px; padding: 12px 14px; margin-bottom: 14px;
  }
  .merchant-num { font-family: ui-monospace, monospace; font-size: 17px; font-weight: 800; }
  .copy-btn {
    padding: 6px 12px; border-radius: 999px; border: none;
    background: var(--accent); color: #fff; font-size: 12px; font-weight: 700; cursor: pointer;
  }

  .wait-box { display: none; text-align: center; padding: 14px 4px; }
  .wait-box.show { display: block; }
  .spinner {
    width: 44px; height: 44px; border: 4px solid var(--surface-2);
    border-top-color: var(--accent); border-radius: 50%;
    margin: 0 auto 14px; animation: spin 0.9s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
</style>
</head>
<body>

<header class="topbar">
  <div class="topbar-inner">
    <div class="brand">
      <div class="brand-logo" id="brandLogoBox">M</div>
      <div>
        <div class="brand-title" id="brandZoneTitle">Mahin Wi-Fi Zone</div>
        <div id="topStatusPill" class="status-pill"><span class="dot"></span><span id="topStatusText" data-en="Offline" data-bn="অফলাইন">Offline</span></div>
      </div>
    </div>
    <div class="controls">
      <button type="button" class="icon-btn" id="langBtn" onclick="toggleLang()">বাং</button>
      <button type="button" class="icon-btn" id="themeBtn" onclick="toggleTheme()">&#9790;</button>
    </div>
  </div>
</header>

<nav class="desktop-nav" id="desktopNav">
  <button type="button" class="active" data-tab="packages" onclick="switchTab('packages')" data-en="Packages" data-bn="প্যাকেজ">Packages</button>
  <button type="button" data-tab="login" onclick="switchTab('login')" data-en="Login / Voucher" data-bn="লগইন / ভাউচার">Login / Voucher</button>
  <button type="button" data-tab="emergency" onclick="switchTab('emergency')" data-en="Emergency" data-bn="জরুরি নেট">Emergency</button>
  <button type="button" data-tab="relink" onclick="switchTab('relink')" data-en="Relink" data-bn="রিলিংক">Relink</button>
  <button type="button" data-tab="status" onclick="switchTab('status')" data-en="My Status" data-bn="স্ট্যাটাস">My Status</button>
</nav>

<main class="main">
  <!-- Pushed Package Alert Banner -->
  <div id="pushBanner" class="push-banner">
    <span id="pushBannerText"></span>
    <button type="button" class="icon-btn" onclick="document.getElementById('pushBanner').classList.remove('show')">&times;</button>
  </div>

  <!-- Active Package Running Warning Banner -->
  <div id="runningWarnBanner" class="running-warn-banner">
    <span id="runningWarnText"></span>
    <button type="button" class="icon-btn" onclick="switchTab('status')" data-en="Status" data-bn="স্ট্যাটাস">Status</button>
  </div>

  <!-- Admin Notice Banner -->
  <div id="noticeBanner" class="notice-banner">
    <span>&#128227;</span>
    <span id="noticeText"></span>
  </div>

  <!-- TAB 1: DYNAMIC PACKAGES -->
  <section id="view-packages" class="view active">
    <div class="pkg-grid" id="pkgGrid"></div>
  </section>

  <!-- TAB 2: LOGIN / VOUCHER -->
  <section id="view-login" class="view">
    <div class="card-box">
      <h2 data-en="Connect with TrxID or Voucher" data-bn="TrxID বা ভাউচার দিয়ে কানেক্ট করুন">Connect with TrxID or Voucher</h2>
      <p data-en="Enter your approved bKash/Nagad Transaction ID or a Promo Voucher code." data-bn="আপনার অ্যাপ্রুভ হওয়া বিকাশ/নগদ TrxID অথবা ভাউচার কোড দিন।">Enter your approved bKash/Nagad Transaction ID or a Promo Voucher code.</p>
      <div class="field">
        <label data-en="Transaction ID / Voucher Code" data-bn="ট্রানজেকশন আইডি / ভাউচার কোড">Transaction ID / Voucher Code</label>
        <input type="text" id="loginCodeInput" placeholder="e.g. AFFE2843 or MAHIN-A1B2C3" autocomplete="off">
      </div>
      <button type="button" class="btn-primary" id="loginSubmitBtn" onclick="submitLogin()" data-en="Activate Internet" data-bn="ইন্টারনেট চালু করুন">Activate Internet</button>
      <div id="loginAlert" class="alert-msg"></div>
    </div>
  </section>

  <!-- TAB 3: EMERGENCY -->
  <section id="view-emergency" class="view">
    <div class="card-box">
      <h2 data-en="5-Minute Emergency Internet" data-bn="৫ মিনিট ফ্রি জরুরি ইন্টারনেট">5-Minute Emergency Internet</h2>
      <p data-en="Need to check your bKash/Nagad app for a Transaction ID? Get 5 minutes of free access once every 24 hours." data-bn="বিকাশ বা নগদ অ্যাপ থেকে TrxID দেখতে ২৪ ঘণ্টায় একবার ৫ মিনিট ফ্রি ইন্টারনেট নিন।">Need to check your bKash/Nagad app for a Transaction ID? Get 5 minutes of free access once every 24 hours.</p>
      <button type="button" class="btn-primary" id="emergBtn" onclick="requestEmergency()" data-en="Start 5-Min Free Access" data-bn="৫ মিনিট ফ্রি নেট চালু করুন">Start 5-Min Free Access</button>
      <div id="emergAlert" class="alert-msg"></div>
    </div>
  </section>

  <!-- TAB 4: RELINK -->
  <section id="view-relink" class="view">
    <div class="card-box">
      <h2 data-en="Relink Device" data-bn="ডিভাইস রিলিংক করুন">Relink Device</h2>
      <p data-en="Disconnected after phone Wi-Fi MAC randomization? Enter your active Transaction ID to restore access immediately." data-bn="ফোনের MAC পরিবর্তনের কারণে ডিসকানেক্ট হলে আপনার চালু থাকা TrxID দিয়ে পুনরায় কানেক্ট করুন।">Disconnected after phone Wi-Fi MAC randomization? Enter your active Transaction ID to restore access immediately.</p>
      <div class="field">
        <label data-en="Active Transaction ID" data-bn="চালু থাকা ট্রানজেকশন আইডি">Active Transaction ID</label>
        <input type="text" id="relinkCodeInput" placeholder="e.g. AFFE2843" autocomplete="off">
      </div>
      <button type="button" class="btn-primary" id="relinkBtn" onclick="submitRelink()" data-en="Relink My Device" data-bn="আমার ডিভাইস রিলিংক করুন">Relink My Device</button>
      <div id="relinkAlert" class="alert-msg"></div>
    </div>
  </section>

  <!-- TAB 5: STATUS -->
  <section id="view-status" class="view">
    <div class="card-box" style="text-align:center;">
      <h2 data-en="Connection Status" data-bn="কানেকশন স্ট্যাটাস">Connection Status</h2>
      <div class="ring-wrap">
        <svg viewBox="0 0 120 120">
          <circle cx="60" cy="60" r="52" fill="none" stroke="var(--surface-2)" stroke-width="10"/>
          <circle id="ringProgress" cx="60" cy="60" r="52" fill="none" stroke="var(--green)" stroke-width="10"
                  stroke-dasharray="326.7" stroke-dashoffset="326.7" stroke-linecap="round"/>
        </svg>
        <div class="ring-center">
          <div class="ring-time" id="stTimeLeft">--:--</div>
          <div class="ring-sub" id="stStateLabel" data-en="Not Connected" data-bn="সংযুক্ত নয়">Not Connected</div>
        </div>
      </div>
      <div class="kv-list" style="text-align:left;">
        <div class="kv"><span data-en="Package" data-bn="প্যাকেজ">Package</span><span id="stPkg">None</span></div>
        <div class="kv"><span data-en="Speed Tier" data-bn="স্পিড লিমিট">Speed Tier</span><span id="stSpeed">--</span></div>
        <div class="kv"><span data-en="IP Address" data-bn="আইপি অ্যাড্রেস">IP Address</span><span id="stIp">--</span></div>
        <div class="kv"><span data-en="MAC Address" data-bn="ম্যাক অ্যাড্রেস">MAC Address</span><span id="stMac">--</span></div>
        <div class="kv"><span data-en="Active Code" data-bn="অ্যাক্টিভ কোড">Active Code</span><span id="stTrx">--</span></div>
      </div>
      <div style="margin-top:16px;">
        <button type="button" class="btn-primary" onclick="refreshStatus()" data-en="Refresh Status" data-bn="স্ট্যাটাস রিফ্রেশ করুন">Refresh Status</button>
      </div>
    </div>
  </section>
</main>

<nav class="bottom-nav" id="bottomNav">
  <button type="button" class="active" data-tab="packages" onclick="switchTab('packages')">
    <span class="pill">&#128230;</span>
    <span data-en="Packages" data-bn="প্যাকেজ">Packages</span>
  </button>
  <button type="button" data-tab="login" onclick="switchTab('login')">
    <span class="pill">&#128273;</span>
    <span data-en="Login" data-bn="লগইন">Login</span>
  </button>
  <button type="button" data-tab="emergency" onclick="switchTab('emergency')">
    <span class="pill">&#9889;</span>
    <span data-en="Emergency" data-bn="জরুরি">Emergency</span>
  </button>
  <button type="button" data-tab="relink" onclick="switchTab('relink')">
    <span class="pill">&#128279;</span>
    <span data-en="Relink" data-bn="রিলিংক">Relink</span>
  </button>
  <button type="button" data-tab="status" onclick="switchTab('status')">
    <span class="pill">&#128202;</span>
    <span data-en="Status" data-bn="স্ট্যাটাস">Status</span>
  </button>
</nav>

<!-- ALREADY RUNNING PACKAGE MODAL -->
<div class="modal-backdrop" id="alreadyRunningModal" onclick="if(event.target===this)closeAlreadyRunningModal()">
  <div class="modal-card" style="text-align:center;">
    <div style="font-size:42px;margin-bottom:8px;">&#9203;</div>
    <h3 id="arTitle" style="margin:0 0 8px;font-size:20px;color:var(--orange);">একটি প্যাক অলরেডি রানিং চলছে!</h3>
    <p id="arDesc" style="margin:0 0 16px;font-size:15px;color:var(--text);font-weight:600;">
      আপনার বর্তমান প্যাকটি শেষ হলে পরে নতুন প্যাক কিনুন।
    </p>
    <div class="kv-list" style="text-align:left;margin-bottom:16px;">
      <div class="kv"><span data-en="Running Package" data-bn="চলমান প্যাক">Running Package</span><span id="arPkg">--</span></div>
      <div class="kv"><span data-en="Time Remaining" data-bn="বাকি সময়">Time Remaining</span><span id="arTime">--</span></div>
    </div>
    <div style="display:flex;gap:10px;">
      <button type="button" class="btn-primary" style="flex:1;" onclick="closeAlreadyRunningModal();switchTab('status');" data-en="View Status" data-bn="স্ট্যাটাস দেখুন">View Status</button>
      <button type="button" class="btn-primary btn-locked" style="flex:1;" onclick="closeAlreadyRunningModal()" data-en="OK" data-bn="ঠিক আছে">OK</button>
    </div>
  </div>
</div>

<!-- BUY PACKAGE MODAL -->
<div class="modal-backdrop" id="buyModal" onclick="if(event.target===this)closeBuyModal()">
  <div class="modal-card">
    <div class="modal-hdr">
      <h3 id="modalTitle">Buy Package</h3>
      <button type="button" class="close-btn" onclick="closeBuyModal()">&times;</button>
    </div>

    <div id="modalFormWrap">
      <div class="pay-methods">
        <button type="button" class="pay-opt sel-bkash" id="optBkash" onclick="selectMethod('bKash')">bKash Send Money</button>
        <button type="button" class="pay-opt" id="optNagad" onclick="selectMethod('Nagad')">Nagad Send Money</button>
      </div>

      <div class="merchant-box">
        <div>
          <div style="font-size:12px;color:var(--sub);" id="merchantLabel">Send Money (Personal)</div>
          <div class="merchant-num" id="merchantNumber">01794302595</div>
        </div>
        <button type="button" class="copy-btn" id="copyNumBtn" onclick="copyMerchantNumber()">Copy</button>
      </div>

      <div class="field">
        <label data-en="Your bKash / Nagad Number" data-bn="আপনার বিকাশ / নগদ নম্বর">Your bKash / Nagad Number</label>
        <input type="tel" id="paySenderInput" placeholder="01XXXXXXXXX" autocomplete="tel">
      </div>
      <div class="field">
        <label data-en="Transaction ID (TrxID)" data-bn="ট্রানজেকশন আইডি (TrxID)">Transaction ID (TrxID)</label>
        <input type="text" id="payTrxInput" placeholder="e.g. AFFE2843" autocomplete="off">
      </div>
      <button type="button" class="btn-primary" id="confirmPayBtn" onclick="submitPayment()" data-en="Confirm Payment" data-bn="পেমেন্ট কনফার্ম করুন">Confirm Payment</button>
      <div id="payAlert" class="alert-msg"></div>
    </div>

    <div id="modalWaitWrap" class="wait-box">
      <div class="spinner" id="waitSpinner"></div>
      <h3 id="waitHeading" style="margin:0 0 6px;">Payment Processing &mdash; Waiting for Approval</h3>
      <p id="waitSub" style="font-size:14px;color:var(--sub);margin:0 0 14px;">
        Your request has been sent to the admin. This screen checks automatically every 4 seconds and connects you once approved.
      </p>
      <div class="kv-list" style="text-align:left;margin-bottom:16px;">
        <div class="kv"><span>Package</span><span id="waitPkg">--</span></div>
        <div class="kv"><span>Method</span><span id="waitMethod">--</span></div>
        <div class="kv"><span>TrxID</span><span id="waitTrx">--</span></div>
      </div>
      <button type="button" class="btn-primary" onclick="closeBuyModal()" data-en="Minimize &amp; Check Status" data-bn="স্ট্যাটাস দেখুন">Minimize &amp; Check Status</button>
    </div>
  </div>
</div>

<script>
  var state = {
    lang: 'en',
    theme: 'light',
    connected: false,
    activePkg: '',
    remainingSec: 0,
    pkgCode: '1d',
    pkgName: '1 Day',
    pkgPrice: 40,
    method: 'bKash',
    bkashNum: '01794302595',
    nagadNum: '01794302595',
    packages: [],
    featuredPkg: '',
    pollTimer: null,
    tickTimer: null
  };

  function safeGet(k, def) {
    try { var v = localStorage.getItem(k); return v ? v : def; } catch (e) { return def; }
  }
  function safeSet(k, v) {
    try { localStorage.setItem(k, v); } catch (e) {}
  }

  function applyTheme(t) {
    state.theme = t;
    document.documentElement.setAttribute('data-theme', t);
    var btn = document.getElementById('themeBtn');
    if (btn) btn.innerHTML = (t === 'dark') ? '&#9728;' : '&#9790;';
    safeSet('mahin_theme', t);
  }

  function toggleTheme() {
    applyTheme(state.theme === 'dark' ? 'light' : 'dark');
  }

  function applyLang(l) {
    state.lang = l;
    var btn = document.getElementById('langBtn');
    if (btn) btn.textContent = (l === 'en') ? 'বাং' : 'EN';
    var nodes = document.querySelectorAll('[data-en]');
    for (var i = 0; i < nodes.length; i++) {
      var val = nodes[i].getAttribute(l === 'bn' ? 'data-bn' : 'data-en');
      if (val) nodes[i].innerHTML = val;
    }
    renderPackages();
    safeSet('mahin_lang', l);
  }

  function toggleLang() {
    applyLang(state.lang === 'en' ? 'bn' : 'en');
  }

  function escHtml(s) {
    return String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function hasRunningPaidPack() {
    return (state.connected && state.remainingSec > 0 && state.activePkg && state.activePkg !== 'Emergency 5m');
  }

  function renderPackages() {
    var grid = document.getElementById('pkgGrid');
    if (!grid) return;
    if (!state.packages || state.packages.length === 0) {
      grid.innerHTML = '<div class="card-box" style="text-align:center;">No packages available right now.</div>';
      return;
    }
    var html = '';
    var isBn = (state.lang === 'bn');
    var locked = hasRunningPaidPack();

    for (var i = 0; i < state.packages.length; i++) {
      var p = state.packages[i];
      var isFeat = (state.featuredPkg && state.featuredPkg === p.id);
      var name = isBn ? (p.name_bn || p.name_en) : p.name_en;
      var tag = isBn ? (p.tag_bn || p.tag_en) : p.tag_en;
      var desc = isBn ? (p.desc_bn || p.desc_en) : p.desc_en;
      var spdLabel = (p.speed_mbps && p.speed_mbps > 0)
        ? ('&#9889; ' + p.speed_mbps + ' Mbps')
        : (isBn ? '&#9889; আনলিমিটেড' : '&#9889; Unlimited');
      var btnTxt = isBn ? 'প্যাকেজ কিনুন' : 'Get Package';
      if (isFeat) tag = '&#9733; ' + tag;

      html += '<div class="pkg-card' + (isFeat ? ' featured' : '') + '">' +
        '<div>' +
          '<div class="pkg-top">' +
            '<span class="pkg-name">' + escHtml(name) + '</span>' +
            '<div class="pkg-badges">' +
              '<span class="pkg-spd">' + spdLabel + '</span>' +
              '<span class="pkg-tag">' + tag + '</span>' +
            '</div>' +
          '</div>' +
          '<div class="pkg-price">&#2547;' + p.price + '</div>' +
          '<p class="pkg-desc">' + escHtml(desc) + '</p>' +
        '</div>' +
        '<button type="button" class="btn-primary' + (locked ? ' btn-locked' : '') + '" onclick="openBuyModal(\'' + escHtml(p.id) + '\',\'' + escHtml(p.name_en) + '\',' + p.price + ')">' + btnTxt + '</button>' +
      '</div>';
    }
    grid.innerHTML = html;
  }

  function loadPackages() {
    var xhr = new XMLHttpRequest();
    xhr.open('GET', '/cgi-bin/packages.sh?t=' + Date.now(), true);
    xhr.onreadystatechange = function() {
      if (xhr.readyState === 4 && xhr.status === 200) {
        try {
          var d = JSON.parse(xhr.responseText);
          state.featuredPkg = d.featured || '';
          state.packages = d.packages || [];
          renderPackages();
        } catch (e) {}
      }
    };
    xhr.send();
  }

  function switchTab(tab) {
    var views = document.querySelectorAll('.view');
    for (var i = 0; i < views.length; i++) views[i].classList.remove('active');
    var target = document.getElementById('view-' + tab);
    if (target) target.classList.add('active');

    var btns = document.querySelectorAll('[data-tab]');
    for (var j = 0; j < btns.length; j++) {
      if (btns[j].getAttribute('data-tab') === tab) btns[j].classList.add('active');
      else btns[j].classList.remove('active');
    }
    if (tab === 'status') refreshStatus();
  }

  function showAlreadyRunningModal() {
    var isBn = (state.lang === 'bn');
    document.getElementById('arTitle').textContent = isBn
      ? 'একটি প্যাক অলরেডি রানিং চলছে!'
      : 'A Package Is Already Running!';
    document.getElementById('arDesc').textContent = isBn
      ? 'একটি প্যাকের উপর আরেকটি প্যাক কেনা যাবে না। বর্তমান প্যাকটি শেষ হলে পরে কিনুন।'
      : 'You cannot buy another package while one is active. Please buy after your current package ends.';
    document.getElementById('arPkg').textContent = state.activePkg || '--';
    document.getElementById('arTime').textContent = formatDuration(state.remainingSec);
    document.getElementById('alreadyRunningModal').classList.add('open');
  }

  function closeAlreadyRunningModal() {
    document.getElementById('alreadyRunningModal').classList.remove('open');
  }

  function openBuyModal(code, name, price) {
    if (hasRunningPaidPack()) {
      showAlreadyRunningModal();
      return;
    }
    state.pkgCode = code;
    state.pkgName = name;
    state.pkgPrice = price;
    document.getElementById('modalTitle').textContent = 'Buy ' + name + ' (৳' + price + ')';
    document.getElementById('modalFormWrap').style.display = 'block';
    document.getElementById('modalWaitWrap').classList.remove('show');
    hideAlert('payAlert');
    selectMethod(state.method);
    document.getElementById('buyModal').classList.add('open');
  }

  function closeBuyModal() {
    document.getElementById('buyModal').classList.remove('open');
  }

  function selectMethod(m) {
    state.method = m;
    var bBtn = document.getElementById('optBkash');
    var nBtn = document.getElementById('optNagad');
    bBtn.className = 'pay-opt' + (m === 'bKash' ? ' sel-bkash' : '');
    nBtn.className = 'pay-opt' + (m === 'Nagad' ? ' sel-nagad' : '');
    document.getElementById('merchantLabel').textContent = m + ' Send Money (Personal)';
    document.getElementById('merchantNumber').textContent = (m === 'Nagad') ? state.nagadNum : state.bkashNum;
  }

  function copyMerchantNumber() {
    var num = document.getElementById('merchantNumber').textContent;
    var btn = document.getElementById('copyNumBtn');
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(num).catch(function(){});
    } else {
      var ta = document.createElement('textarea');
      ta.value = num;
      document.body.appendChild(ta);
      ta.select();
      try { document.execCommand('copy'); } catch (e) {}
      document.body.removeChild(ta);
    }
    btn.textContent = 'Copied!';
    setTimeout(function() { btn.textContent = 'Copy'; }, 1800);
  }

  function showAlert(id, type, msg) {
    var el = document.getElementById(id);
    if (!el) return;
    el.className = 'alert-msg ' + type;
    el.textContent = msg;
  }
  function hideAlert(id) {
    var el = document.getElementById(id);
    if (el) { el.className = 'alert-msg'; el.textContent = ''; }
  }

  function postForm(url, params, cb) {
    var body = [];
    for (var k in params) {
      if (params.hasOwnProperty(k)) {
        body.push(encodeURIComponent(k) + '=' + encodeURIComponent(params[k]));
      }
    }
    var xhr = new XMLHttpRequest();
    xhr.open('POST', url, true);
    xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded');
    xhr.onreadystatechange = function() {
      if (xhr.readyState === 4) {
        var data = null;
        try { data = JSON.parse(xhr.responseText); } catch (e) {}
        cb(xhr.status, data);
      }
    };
    xhr.send(body.join('&'));
  }

  function submitPayment() {
    if (hasRunningPaidPack()) {
      closeBuyModal();
      showAlreadyRunningModal();
      return;
    }
    var sender = document.getElementById('paySenderInput').value.replace(/\s+/g, '');
    var trxid = document.getElementById('payTrxInput').value.replace(/\s+/g, '').toUpperCase();
    if (sender.length < 6) {
      showAlert('payAlert', 'err', 'Please enter your valid bKash/Nagad phone number.');
      return;
    }
    if (trxid.length < 4) {
      showAlert('payAlert', 'err', 'Please enter a valid Transaction ID (TrxID).');
      return;
    }
    var btn = document.getElementById('confirmPayBtn');
    btn.disabled = true;
    btn.textContent = 'Submitting...';

    postForm('/cgi-bin/submit_trx.sh', {
      package: state.pkgCode,
      method: state.method,
      sender: sender,
      trxid: trxid
    }, function(status, res) {
      btn.disabled = false;
      btn.textContent = (state.lang === 'bn') ? 'পেমেন্ট কনফার্ম করুন' : 'Confirm Payment';
      if (res && res.ok) {
        document.getElementById('modalFormWrap').style.display = 'none';
        document.getElementById('modalWaitWrap').classList.add('show');
        document.getElementById('waitPkg').textContent = res.package || state.pkgName;
        document.getElementById('waitMethod').textContent = state.method;
        document.getElementById('waitTrx').textContent = res.trxid || trxid;
        startApprovalPolling(res.trxid || trxid);
      } else {
        showAlert('payAlert', 'err', (res && res.message) ? res.message : 'Submission failed. Please try again.');
      }
    });
  }

  function startApprovalPolling(trxid) {
    if (state.pollTimer) clearInterval(state.pollTimer);
    state.pollTimer = setInterval(function() {
      postForm('/cgi-bin/login.sh', { trxid: trxid }, function(st, res) {
        if (res && res.ok) {
          clearInterval(state.pollTimer);
          document.getElementById('waitSpinner').style.display = 'none';
          document.getElementById('waitHeading').textContent = 'Approved & Connected!';
          document.getElementById('waitSub').textContent = res.message || 'Your Wi-Fi package is now active.';
          refreshStatus();
        }
      });
    }, 4000);
  }

  function submitLogin() {
    var code = document.getElementById('loginCodeInput').value.replace(/\s+/g, '').toUpperCase();
    if (!code) {
      showAlert('loginAlert', 'err', 'Please enter your Transaction ID or Voucher Code.');
      return;
    }
    var btn = document.getElementById('loginSubmitBtn');
    btn.disabled = true;
    postForm('/cgi-bin/login.sh', { trxid: code }, function(st, res) {
      btn.disabled = false;
      if (res && res.ok) {
        showAlert('loginAlert', 'ok', res.message || 'Connected!');
        refreshStatus();
      } else if (res && res.status === 'pending') {
        showAlert('loginAlert', 'warn', res.message);
      } else {
        showAlert('loginAlert', 'err', (res && res.message) ? res.message : 'Invalid Transaction ID.');
      }
    });
  }

  function requestEmergency() {
    var btn = document.getElementById('emergBtn');
    btn.disabled = true;
    postForm('/cgi-bin/emergency.sh', {}, function(st, res) {
      btn.disabled = false;
      if (res && res.ok) {
        showAlert('emergAlert', 'ok', res.message);
        refreshStatus();
      } else {
        showAlert('emergAlert', 'err', (res && res.message) ? res.message : 'Emergency access unavailable.');
      }
    });
  }

  function submitRelink() {
    var code = document.getElementById('relinkCodeInput').value.replace(/\s+/g, '').toUpperCase();
    if (!code) {
      showAlert('relinkAlert', 'err', 'Please enter your active Transaction ID.');
      return;
    }
    var btn = document.getElementById('relinkBtn');
    btn.disabled = true;
    postForm('/cgi-bin/relink.sh', { trxid: code }, function(st, res) {
      btn.disabled = false;
      if (res && res.ok) {
        showAlert('relinkAlert', 'ok', res.message);
        refreshStatus();
      } else {
        showAlert('relinkAlert', 'err', (res && res.message) ? res.message : 'Relink failed.');
      }
    });
  }

  function formatDuration(sec) {
    if (!sec || sec <= 0) return '00:00';
    var h = Math.floor(sec / 3600);
    var m = Math.floor((sec % 3600) / 60);
    var s = sec % 60;
    if (h > 0) return h + 'h ' + (m < 10 ? '0' : '') + m + 'm';
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
  }

  function startLocalTick() {
    if (state.tickTimer) clearInterval(state.tickTimer);
    state.tickTimer = setInterval(function() {
      if (state.connected && state.remainingSec > 0) {
        state.remainingSec--;
        document.getElementById('stTimeLeft').textContent = formatDuration(state.remainingSec);
        if (document.getElementById('alreadyRunningModal').classList.contains('open')) {
          document.getElementById('arTime').textContent = formatDuration(state.remainingSec);
        }
        if (state.remainingSec <= 0) {
          refreshStatus();
        }
      }
    }, 1000);
  }

  function refreshStatus() {
    var xhr = new XMLHttpRequest();
    xhr.open('GET', '/cgi-bin/status_me.sh?t=' + Date.now(), true);
    xhr.onreadystatechange = function() {
      if (xhr.readyState === 4 && xhr.status === 200) {
        var d = null;
        try { d = JSON.parse(xhr.responseText); } catch (e) {}
        if (!d) return;

        var prevLocked = hasRunningPaidPack();
        state.connected = !!d.connected;
        state.activePkg = d.package || '';
        state.remainingSec = d.remaining_sec || 0;

        if (d.bkash) state.bkashNum = d.bkash;
        if (d.nagad) state.nagadNum = d.nagad;

        if (d.zone_name) {
          document.title = d.zone_name;
          document.getElementById('brandZoneTitle').textContent = d.zone_name;
        }
        if (d.accent_color) {
          document.documentElement.style.setProperty('--accent', d.accent_color);
        }
        var logoBox = document.getElementById('brandLogoBox');
        if (d.logo_data && d.logo_data.indexOf('data:image/') === 0) {
          logoBox.innerHTML = '<img src="' + d.logo_data + '" alt="Logo">';
        } else if (d.logo_text) {
          logoBox.textContent = d.logo_text;
        }

        if (d.pushed_alert && d.pushed_alert.length > 0) {
          document.getElementById('pushBannerText').textContent = '🎉 ' + d.pushed_alert;
          document.getElementById('pushBanner').classList.add('show');
        }

        var rwEl = document.getElementById('runningWarnBanner');
        if (hasRunningPaidPack()) {
          document.getElementById('runningWarnText').textContent = (state.lang === 'bn')
            ? ('একটি প্যাক অলরেডি রানিং চলছে (' + state.activePkg + ')। প্যাকটি শেষ হলে পরে কিনুন।')
            : ('Package running: ' + state.activePkg + '. Buy a new pack after it ends.');
          rwEl.classList.add('show');
        } else {
          rwEl.classList.remove('show');
        }

        if (prevLocked !== hasRunningPaidPack()) {
          renderPackages();
        }

        var noticeEl = document.getElementById('noticeBanner');
        if (d.notice && d.notice.length > 0) {
          document.getElementById('noticeText').textContent = d.notice;
          noticeEl.classList.add('show');
        } else {
          noticeEl.classList.remove('show');
        }

        var pill = document.getElementById('topStatusPill');
        var ptxt = document.getElementById('topStatusText');
        if (d.connected) {
          pill.classList.add('online');
          ptxt.textContent = (state.lang === 'bn') ? 'অনলাইন' : 'Online';
          document.getElementById('stStateLabel').textContent = (state.lang === 'bn') ? 'সংযুক্ত' : 'Connected';
        } else {
          pill.classList.remove('online');
          ptxt.textContent = (state.lang === 'bn') ? 'অফলাইন' : 'Offline';
          document.getElementById('stStateLabel').textContent = (state.lang === 'bn') ? 'সংযুক্ত নয়' : 'Not Connected';
        }

        document.getElementById('stPkg').textContent = d.package || 'None';
        document.getElementById('stSpeed').textContent = d.connected
          ? ((d.speed_mbps && d.speed_mbps > 0) ? (d.speed_mbps + ' Mbps') : 'Unlimited')
          : '--';
        document.getElementById('stIp').textContent = d.ip || '--';
        document.getElementById('stMac').textContent = d.mac || '--';
        document.getElementById('stTrx').textContent = d.trxid || '--';
        document.getElementById('stTimeLeft').textContent = d.connected ? formatDuration(d.remaining_sec) : '--:--';

        var ring = document.getElementById('ringProgress');
        var circ = 326.7;
        var ratio = (d.connected && d.total_sec > 0) ? Math.min(1, Math.max(0, d.remaining_sec / d.total_sec)) : 0;
        ring.style.strokeDashoffset = (circ * (1 - ratio)).toFixed(1);
      }
    };
    xhr.send();
  }

  (function init() {
    var sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(safeGet('mahin_theme', sysDark ? 'dark' : 'light'));
    applyLang(safeGet('mahin_lang', 'en'));
    loadPackages();
    refreshStatus();
    startLocalTick();
  })();
</script>
</body>
</html>
EOF_INDEX
chmod 644 /www/index.html

# 15. Configure uhttpd (Port 80 ONLY - Remove any 8080/8081 conflicts)
if command -v uci >/dev/null 2>&1; then
    for sec in $(uci show uhttpd 2>/dev/null | awk -F'[.=]' '/=uhttpd$/ && $2 != "main" {print $2}'); do
        uci delete "uhttpd.$sec" 2>/dev/null || true
    done
    uci delete uhttpd.main.listen_http 2>/dev/null || true
    uci add_list uhttpd.main.listen_http='0.0.0.0:80'
    uci set uhttpd.main.home='/www'
    uci set uhttpd.main.index_page='index.html'
    uci set uhttpd.main.cgi_prefix='/cgi-bin'
    uci set uhttpd.main.error_page='/cgi-bin/redirect.sh'
    uci commit uhttpd
fi

# 16. Configure dnsmasq for Instant Captive Portal Popup on vaplan
if command -v uci >/dev/null 2>&1; then
    if uci get dhcp.vaplan >/dev/null 2>&1; then
        uci set dhcp.vaplan.interface='vaplan'
        uci set dhcp.vaplan.start='100'
        uci set dhcp.vaplan.limit='150'
        uci set dhcp.vaplan.leasetime='1h'
        uci set dhcp.vaplan.ra='disabled'
        uci set dhcp.vaplan.dhcpv6='disabled'
        uci delete dhcp.vaplan.dhcp_option 2>/dev/null || true
        uci add_list dhcp.vaplan.dhcp_option='3,10.90.10.80'
        uci add_list dhcp.vaplan.dhcp_option='6,10.90.10.80'
        uci add_list dhcp.vaplan.dhcp_option='114,http://10.90.10.80/cgi-bin/capport.sh'
    fi

    for dom in connectivitycheck.gstatic.com connectivitycheck.android.com clients3.google.com captive.apple.com www.msftconnecttest.com detectportal.firefox.com; do
        uci del_list "dhcp.@dnsmasq[0].address=/${dom}/10.90.10.80" 2>/dev/null || true
        uci add_list "dhcp.@dnsmasq[0].address=/${dom}/10.90.10.80"
    done
    uci del_list "dhcp.@dnsmasq[0].server=/use-application-dns.net/" 2>/dev/null || true
    uci add_list "dhcp.@dnsmasq[0].server=/use-application-dns.net/"
    uci commit dhcp
fi

# 17. Persist Firewall & Cron Cleanup across reboots
touch /etc/firewall.user /etc/rc.local
grep -q '/etc/mahin-wifi/firewall.sh' /etc/firewall.user || echo '/etc/mahin-wifi/firewall.sh' >> /etc/firewall.user
if ! grep -q '/etc/mahin-wifi/firewall.sh' /etc/rc.local; then
    sed -i 's|^exit 0|/etc/mahin-wifi/firewall.sh\nexit 0|' /etc/rc.local 2>/dev/null || echo '/etc/mahin-wifi/firewall.sh' >> /etc/rc.local
fi

mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -q '/etc/mahin-wifi/cleanup.sh' /etc/crontabs/root || echo '* * * * * /etc/mahin-wifi/cleanup.sh' >> /etc/crontabs/root

# 18. Validate Syntax of Every Shell Script
echo "Verifying POSIX shell syntax..."
for f in /etc/mahin-wifi/*.sh /www/cgi-bin/*.sh; do
    sh -n "$f" && echo "  [OK] $f"
done

# 19. Apply Firewall & Restart Services
/etc/mahin-wifi/firewall.sh
/etc/init.d/dnsmasq restart 2>/dev/null || true
/etc/init.d/uhttpd restart 2>/dev/null || true
/etc/init.d/cron restart 2>/dev/null || true

echo "=========================================================="
echo "  Mahin Wi-Fi Zone v4 Setup Complete!"
echo "  Portal URL : http://10.90.10.80/  (or http://172.28.1.7/)"
echo "  Admin URL  : http://10.90.10.80/cgi-bin/admin.sh"
echo "  Admin Pass : admin1234"
echo "=========================================================="
