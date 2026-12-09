#!/bin/sh
# ==============================================================================
# Mahin Wi-Fi Zone - All-in-One Production Setup Script for DroidSpaces OpenWrt
# Direct Port 80 | Instant Captive Popup | Mobile + Desktop UI | Full CGI Suite
# ==============================================================================

set -e

echo "======================================================"
echo "  Installing Mahin Wi-Fi Zone Captive Portal System"
echo "======================================================"

# 1. Create required directories & initialize flat-file databases
mkdir -p /etc/mahin-wifi /www/cgi-bin

touch /etc/mahin-wifi/transactions.db \
      /etc/mahin-wifi/sessions.db \
      /etc/mahin-wifi/emergency.db \
      /etc/mahin-wifi/vouchers.db \
      /etc/mahin-wifi/notice.txt

# Remove any corrupted 'unknown' rows from previous runs
sed -i '/^unknown|/d;/|unknown|/d' /etc/mahin-wifi/transactions.db 2>/dev/null || true

# Default configuration (editable from Admin Panel later)
if [ ! -f /etc/mahin-wifi/config.env ]; then
cat << 'EOF_CFG' > /etc/mahin-wifi/config.env
PORTAL_IP="10.90.10.80"
VAP_IFACE="vaplan0"
VAP_SUBNET="10.90.10.0/24"
MGMT_SUBNET="172.28.0.0/16"
BKASH_NUM="01794302595"
NAGAD_NUM="01794302595"
ADMIN_PASS="admin1234"
EOF_CFG
fi

chmod 755 /etc/mahin-wifi
chmod 666 /etc/mahin-wifi/*.db /etc/mahin-wifi/notice.txt /etc/mahin-wifi/config.env

# 2. Shared POSIX Shell Helper Library (/etc/mahin-wifi/common.sh)
cat << 'EOF_COMMON' > /etc/mahin-wifi/common.sh
#!/bin/sh
[ -f /etc/mahin-wifi/config.env ] && . /etc/mahin-wifi/config.env
PORTAL_IP="${PORTAL_IP:-10.90.10.80}"
VAP_IFACE="${VAP_IFACE:-vaplan0}"
VAP_SUBNET="${VAP_SUBNET:-10.90.10.0/24}"
MGMT_SUBNET="${MGMT_SUBNET:-172.28.0.0/16}"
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

pkg_name() {
    case "$1" in
        1h|"1 Hour"|*Hour*) printf '1 Hour' ;;
        1d|"1 Day"|*Day*) printf '1 Day' ;;
        7d|"Weekly Pro"|*Week*) printf 'Weekly Pro' ;;
        30d|"Monthly Ultra"|*Month*) printf 'Monthly Ultra' ;;
        *) printf '%s' "$1" ;;
    esac
}

pkg_duration() {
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
    case "$1" in
        1h|"1 Hour"|*Hour*) echo 15 ;;
        1d|"1 Day"|*Day*) echo 40 ;;
        7d|"Weekly Pro"|*Week*) echo 150 ;;
        30d|"Monthly Ultra"|*Month*) echo 450 ;;
        *) echo 0 ;;
    esac
}

revoke_fw_access() {
    cip="$1"
    cmac="$2"
    if [ -n "$cip" ] && [ "$cip" != "none" ]; then
        while $IPT -t nat -D mahin_wifi -s "$cip" -j RETURN 2>/dev/null; do :; done
        while $IPT -D mahin_wifi -s "$cip" -j ACCEPT 2>/dev/null; do :; done
    fi
    if [ -n "$cmac" ] && [ "$cmac" != "none" ]; then
        while $IPT -t nat -D mahin_wifi -m mac --mac-source "$cmac" -j RETURN 2>/dev/null; do :; done
        while $IPT -D mahin_wifi -m mac --mac-source "$cmac" -j ACCEPT 2>/dev/null; do :; done
    fi
}

grant_fw_access() {
    cip="$1"
    cmac="$2"
    revoke_fw_access "$cip" "$cmac"
    if [ -n "$cip" ] && [ "$cip" != "none" ]; then
        $IPT -t nat -I mahin_wifi 1 -s "$cip" -j RETURN 2>/dev/null || true
        $IPT -I mahin_wifi 1 -s "$cip" -j ACCEPT 2>/dev/null || true
    fi
    if [ -n "$cmac" ] && [ "$cmac" != "none" ]; then
        $IPT -t nat -I mahin_wifi 1 -m mac --mac-source "$cmac" -j RETURN 2>/dev/null || true
        $IPT -I mahin_wifi 1 -m mac --mac-source "$cmac" -j ACCEPT 2>/dev/null || true
    fi
}

activate_session() {
    cip="$1"
    cmac="$2"
    code="$3"
    pname="$4"
    dur="$5"
    now=$(date +%s)
    exp=$((now + dur))
    tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
    awk -F'|' -v ip="$cip" -v mac="$cmac" -v c="$code" '
        $1 != ip && ($2 == "none" || $2 != mac) && $3 != c { print }
    ' /etc/mahin-wifi/sessions.db > "$tmp" 2>/dev/null || true
    printf '%s|%s|%s|%s|%s|%s\n' "$cip" "$cmac" "$code" "$pname" "$now" "$exp" >> "$tmp"
    mv "$tmp" /etc/mahin-wifi/sessions.db
    chmod 666 /etc/mahin-wifi/sessions.db
    grant_fw_access "$cip" "$cmac"
    printf '%s' "$exp"
}
EOF_COMMON
chmod 755 /etc/mahin-wifi/common.sh

# 3. Firewall Script (/etc/mahin-wifi/firewall.sh) - Android Kernel & DroidSpaces Safe
cat << 'EOF_FW' > /etc/mahin-wifi/firewall.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

# Detect WAN uplink interface automatically
WAN_IF=$(ip route 2>/dev/null | awk '/^default/ {print $5; exit}')
[ -z "$WAN_IF" ] && WAN_IF="eth0"

echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

# Create chains if missing
$IPT -N mahin_wifi 2>/dev/null || true
$IPT -t nat -N mahin_wifi 2>/dev/null || true

# Flush chains cleanly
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

# Allow essential local services on Virtual AP (DHCP, DNS, HTTP Portal)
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

# NAT PREROUTING: Authorized clients return; others get DNS/HTTP redirected to portal
$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -j mahin_wifi 2>/dev/null || true
$IPT -t nat -I PREROUTING 1 -i "$VAP_IFACE" -j mahin_wifi

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -p udp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53" 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" -p udp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53"

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" -p tcp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53" 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" -p tcp --dport 53 -j DNAT --to-destination "${PORTAL_IP}:53"

$IPT -t nat -D PREROUTING -i "$VAP_IFACE" ! -d "$PORTAL_IP" -p tcp --dport 80 -j REDIRECT --to-ports 80 2>/dev/null || true
$IPT -t nat -A PREROUTING -i "$VAP_IFACE" ! -d "$PORTAL_IP" -p tcp --dport 80 -j REDIRECT --to-ports 80

# NAT MASQUERADE for internet sharing
if [ "$WAN_IF" != "$VAP_IFACE" ]; then
    $IPT -t nat -C POSTROUTING -s "$VAP_SUBNET" -o "$WAN_IF" -j MASQUERADE 2>/dev/null || \
    $IPT -t nat -A POSTROUTING -s "$VAP_SUBNET" -o "$WAN_IF" -j MASQUERADE
fi

# FORWARD chain: Authorized clients pass; unauthorized get fast-reset on HTTPS/DoT for instant popup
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

# Re-hydrate active non-expired sessions into iptables
now=$(date +%s)
if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp; do
        [ -z "$sip" ] && continue
        if [ "$sexp" -gt "$now" ] 2>/dev/null; then
            grant_fw_access "$sip" "$smac"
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

while IFS='|' read -r sip smac scode spkg sstart sexp; do
    [ -z "$sip" ] && continue
    if [ "$sexp" -gt "$now" ] 2>/dev/null; then
        printf '%s|%s|%s|%s|%s|%s\n' "$sip" "$smac" "$scode" "$spkg" "$sstart" "$sexp" >> "$tmp"
    else
        revoke_fw_access "$sip" "$smac"
    fi
done < /etc/mahin-wifi/sessions.db

mv "$tmp" /etc/mahin-wifi/sessions.db
chmod 666 /etc/mahin-wifi/sessions.db
EOF_CLEAN
chmod 755 /etc/mahin-wifi/cleanup.sh

# 5. CGI: redirect.sh (Smart 302 for OS captive probes, 200 OK for direct portal URL)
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
    while IFS='|' read -r sip smac scode spkg sstart sexp; do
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

# 7. CGI: submit_trx.sh (Submit bKash/Nagad Payment -> Pending Approval)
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

if [ -z "$pkg_raw" ] || [ -z "$method" ] || [ -z "$sender" ] || [ -z "$trxid" ]; then
    printf '{"ok":false,"message":"Please fill in Package, Method, Sender Number, and TrxID."}\n'
    exit 0
fi

if [ "${#sender}" -lt 6 ] || [ "${#trxid}" -lt 4 ]; then
    printf '{"ok":false,"message":"Invalid Sender Number or Transaction ID length."}\n'
    exit 0
fi

pname=$(pkg_name "$pkg_raw")
cip="$REMOTE_ADDR"
cmac=$(get_client_mac "$cip")
now=$(date +%s)

# Check if TrxID already exists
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

# 8. CGI: login.sh (Login with Approved TrxID OR Voucher Code)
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

# 1. Check Voucher Codes first (CODE|PACKAGE|MAX_USES|USED_COUNT|CREATED_TS)
if [ -s /etc/mahin-wifi/vouchers.db ]; then
    vline=$(awk -F'|' -v c="$code" '$1 == c { print; exit }' /etc/mahin-wifi/vouchers.db)
    if [ -n "$vline" ]; then
        vpkg=$(printf '%s' "$vline" | cut -d'|' -f2)
        vmax=$(printf '%s' "$vline" | cut -d'|' -f3)
        vused=$(printf '%s' "$vline" | cut -d'|' -f4)
        if [ "$vused" -ge "$vmax" ] 2>/dev/null; then
            printf '{"ok":false,"status":"used","message":"This voucher code has reached its usage limit."}\n'
            exit 0
        fi
        new_used=$((vused + 1))
        tmp="/etc/mahin-wifi/vouchers.db.tmp.$$"
        awk -F'|' -v c="$code" -v nu="$new_used" 'BEGIN{OFS="|"} $1 == c {$4 = nu} {print}' /etc/mahin-wifi/vouchers.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db

        pname=$(pkg_name "$vpkg")
        dur=$(pkg_duration "$vpkg")
        exp=$(activate_session "$cip" "$cmac" "$code" "$pname" "$dur")
        printf '{"ok":true,"status":"approved","package":"%s","expires_at":%s,"message":"Voucher activated! You are now online."}\n' "$(json_escape "$pname")" "$exp"
        exit 0
    fi
fi

# 2. Check bKash/Nagad Transactions (TIMESTAMP|TRXID|METHOD|SENDER|PACKAGE|STATUS|IP|MAC)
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
        exp=$(activate_session "$cip" "$cmac" "$code" "$pname" "$dur")
        printf '{"ok":true,"status":"approved","package":"%s","expires_at":%s,"message":"Connected! Internet access is now active."}\n' "$(json_escape "$pname")" "$exp"
        ;;
    *)
        printf '{"ok":false,"status":"invalid","message":"Invalid Transaction Status."}\n'
        ;;
esac
EOF_LOGIN
chmod 755 /www/cgi-bin/login.sh

# 9. CGI: emergency.sh (5-Minute Free Emergency Access)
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

exp=$(activate_session "$cip" "$cmac" "EMERG-$now" "Emergency 5m" 300)
printf '{"ok":true,"package":"Emergency 5m","expires_at":%s,"message":"5 minutes of Emergency Internet activated!"}\n' "$exp"
EOF_EMERG
chmod 755 /www/cgi-bin/emergency.sh

# 10. CGI: relink.sh (Transfer Approved Session to Randomized MAC / New IP)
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

# Check existing active session for this code to preserve remaining time
sline=$(awk -F'|' -v c="$code" '$3 == c { print; exit }' /etc/mahin-wifi/sessions.db 2>/dev/null)
if [ -n "$sline" ]; then
    old_ip=$(printf '%s' "$sline" | cut -d'|' -f1)
    old_mac=$(printf '%s' "$sline" | cut -d'|' -f2)
    spkg=$(printf '%s' "$sline" | cut -d'|' -f4)
    sexp=$(printf '%s' "$sline" | cut -d'|' -f6)
    if [ "$sexp" -le "$now" ] 2>/dev/null; then
        printf '{"ok":false,"message":"This package has already expired."}\n'
        exit 0
    fi
    revoke_fw_access "$old_ip" "$old_mac"
    rem=$((sexp - now))
    exp=$(activate_session "$cip" "$cmac" "$code" "$spkg" "$rem")
    printf '{"ok":true,"package":"%s","expires_at":%s,"message":"Device relinked! Your remaining session is now active here."}\n' "$(json_escape "$spkg")" "$exp"
    exit 0
fi

# Otherwise activate fresh based on approved package
tpkg=$(printf '%s' "$tline" | cut -d'|' -f5)
pname=$(pkg_name "$tpkg")
dur=$(pkg_duration "$tpkg")
exp=$(activate_session "$cip" "$cmac" "$code" "$pname" "$dur")
printf '{"ok":true,"package":"%s","expires_at":%s,"message":"Device linked and activated!"}\n' "$(json_escape "$pname")" "$exp"
EOF_RELINK
chmod 755 /www/cgi-bin/relink.sh

# 11. CGI: status_me.sh (Live Telemetry, Countdown Ring Data & Notice Banner)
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

if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp; do
        if [ "$sip" = "$cip" ] || { [ "$cmac" != "none" ] && [ "$smac" = "$cmac" ]; }; then
            if [ "$sexp" -gt "$now" ] 2>/dev/null; then
                connected="true"
                pkg="$spkg"
                trxid="$scode"
                rem=$((sexp - now))
                total=$((sexp - sstart))
                [ "$total" -le 0 ] && total=3600
                break
            fi
        fi
    done < /etc/mahin-wifi/sessions.db
fi

pending_trx=$(awk -F'|' -v ip="$cip" -v mac="$cmac" '
    $6 == "pending" && ($7 == ip || (mac != "none" && $8 == mac)) { t = $2 }
    END { print t }
' /etc/mahin-wifi/transactions.db 2>/dev/null)

notice_txt=""
[ -s /etc/mahin-wifi/notice.txt ] && notice_txt=$(cat /etc/mahin-wifi/notice.txt)

printf "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
printf '{"connected":%s,"ip":"%s","mac":"%s","package":"%s","trxid":"%s","remaining_sec":%s,"total_sec":%s,"pending_trx":"%s","bkash":"%s","nagad":"%s","notice":"%s"}\n' \
    "$connected" "$(json_escape "$cip")" "$(json_escape "$cmac")" "$(json_escape "$pkg")" \
    "$(json_escape "$trxid")" "$rem" "$total" "$(json_escape "$pending_trx")" \
    "$(json_escape "$BKASH_NUM")" "$(json_escape "$NAGAD_NUM")" "$(json_escape "$notice_txt")"
EOF_STATUS
chmod 755 /www/cgi-bin/status_me.sh

# 12. CGI: admin.sh (Mobile + Desktop Responsive Apple-Styled Admin Dashboard)
cat << 'EOF_ADMIN' > /www/cgi-bin/admin.sh
#!/bin/sh
. /etc/mahin-wifi/common.sh

POST_DATA=$(read_post_data)
RAW="${POST_DATA}&${QUERY_STRING}"

# Check cookie authentication
COOKIE_AUTH=""
if [ -n "$HTTP_COOKIE" ]; then
    COOKIE_AUTH=$(printf '%s' "$HTTP_COOKIE" | tr ';' '\n' | awk -F= '$1 ~ /^[[:space:]]*mahin_admin$/ { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit }')
fi

action=$(get_param "$RAW" "action")

# Handle Logout
if [ "$action" = "logout" ]; then
    printf "Status: 302 Found\r\nSet-Cookie: mahin_admin=; Path=/cgi-bin; Max-Age=0; HttpOnly; SameSite=Lax\r\nLocation: /cgi-bin/admin.sh\r\n\r\n"
    exit 0
fi

# Handle Login POST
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

# Render Login Screen if not authenticated
if [ "$COOKIE_AUTH" != "$expected_token" ]; then
    printf "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
    cat << EOF_LOGIN_HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Admin Sign In - Mahin Wi-Fi Zone</title>
<style>
  :root { --bg:#F2F2F7; --card:#FFFFFF; --text:#1C1C1E; --sub:#6E6E73; --accent:#007AFF; --border:#E5E5EA; }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#000000; --card:#1C1C1E; --text:#F5F5F7; --sub:#98989D; --accent:#0A84FF; --border:#2C2C2E; }
  }
  * { box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",system-ui,sans-serif; }
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; background:var(--bg); color:var(--text); padding:20px; }
  .box { width:100%; max-width:380px; background:var(--card); border:1px solid var(--border); border-radius:24px; padding:28px 24px; box-shadow:0 12px 32px rgba(0,0,0,0.08); text-align:center; }
  h1 { margin:0 0 6px; font-size:22px; font-weight:700; letter-spacing:-0.02em; }
  p { margin:0 0 22px; font-size:14px; color:var(--sub); }
  input { width:100%; padding:14px 16px; font-size:16px; border-radius:14px; border:1px solid var(--border); background:var(--bg); color:var(--text); margin-bottom:14px; outline:none; }
  input:focus { border-color:var(--accent); }
  button { width:100%; padding:14px; font-size:16px; font-weight:600; border:none; border-radius:999px; background:var(--accent); color:#fff; cursor:pointer; }
  .err { background:rgba(255,59,48,0.14); color:#FF3B30; padding:10px; border-radius:12px; font-size:13px; margin-bottom:14px; }
</style>
</head>
<body>
<div class="box">
  <h1>Mahin Wi-Fi Admin</h1>
  <p>Sign in to manage payments, sessions &amp; vouchers</p>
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

# Authenticated Admin Actions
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
            if [ -n "$tip" ] && [ "$tip" != "none" ]; then
                activate_session "$tip" "$tmac" "$target" "$pname" "$dur" >/dev/null
            fi
            toast_msg="Approved $target & activated internet!"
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
    extend)
        target=$(get_param "$RAW" "code")
        tmp="/etc/mahin-wifi/sessions.db.tmp.$$"
        awk -F'|' -v c="$target" 'BEGIN{OFS="|"} $3 == c {$6 = $6 + 3600} {print}' /etc/mahin-wifi/sessions.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/sessions.db
        chmod 666 /etc/mahin-wifi/sessions.db
        toast_msg="Extended session $target by +1 Hour."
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
    gen_voucher)
        vpkg=$(get_param "$RAW" "vpkg")
        vmax=$(get_param "$RAW" "vmax")
        [ -z "$vmax" ] && vmax=1
        rand_hex=$(head -c 3 /dev/urandom | hexdump -ve '1/1 "%02X"')
        vcode="MAHIN-${rand_hex}"
        now=$(date +%s)
        printf '%s|%s|%s|0|%s\n' "$vcode" "$(pkg_name "$vpkg")" "$vmax" "$now" >> /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db
        toast_msg="Generated Voucher: $vcode"
        ;;
    del_voucher)
        vcode=$(get_param "$RAW" "vcode")
        tmp="/etc/mahin-wifi/vouchers.db.tmp.$$"
        awk -F'|' -v c="$vcode" '$1 != c {print}' /etc/mahin-wifi/vouchers.db > "$tmp"
        mv "$tmp" /etc/mahin-wifi/vouchers.db
        chmod 666 /etc/mahin-wifi/vouchers.db
        toast_msg="Deleted voucher $vcode."
        ;;
    save_notice)
        ntxt=$(get_param "$RAW" "notice")
        printf '%s' "$ntxt" > /etc/mahin-wifi/notice.txt
        chmod 666 /etc/mahin-wifi/notice.txt
        toast_msg="Announcement banner updated!"
        ;;
    save_settings)
        nbkash=$(get_param "$RAW" "bkash" | tr -d ' ')
        nnagad=$(get_param "$RAW" "nagad" | tr -d ' ')
        npass=$(get_param "$RAW" "newpass")
        [ -n "$nbkash" ] && BKASH_NUM="$nbkash"
        [ -n "$nnagad" ] && NAGAD_NUM="$nnagad"
        [ -n "$npass" ] && ADMIN_PASS="$npass"
        cat << EOF_NEWCFG > /etc/mahin-wifi/config.env
PORTAL_IP="$PORTAL_IP"
VAP_IFACE="$VAP_IFACE"
VAP_SUBNET="$VAP_SUBNET"
MGMT_SUBNET="$MGMT_SUBNET"
BKASH_NUM="$BKASH_NUM"
NAGAD_NUM="$NAGAD_NUM"
ADMIN_PASS="$ADMIN_PASS"
EOF_NEWCFG
        chmod 666 /etc/mahin-wifi/config.env
        toast_msg="Settings saved!"
        ;;
esac

# Compute Dashboard Metrics
now=$(date +%s)
pending_count=$(awk -F'|' '$6 == "pending" {c++} END {print c+0}' /etc/mahin-wifi/transactions.db 2>/dev/null)
active_count=$(awk -F'|' -v n="$now" '$6 > n {c++} END {print c+0}' /etc/mahin-wifi/sessions.db 2>/dev/null)
voucher_count=$(wc -l < /etc/mahin-wifi/vouchers.db 2>/dev/null | tr -d ' ')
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

printf "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"
cat << EOF_DASH_TOP
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Admin Dashboard - Mahin Wi-Fi Zone</title>
<style>
  :root {
    --bg:#F2F2F7; --card:#FFFFFF; --fill:#E5E5EA; --text:#1C1C1E; --sub:#6E6E73;
    --blue:#007AFF; --green:#34C759; --red:#FF3B30; --orange:#FF9500; --border:#E5E5EA;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg:#000000; --card:#1C1C1E; --fill:#2C2C2E; --text:#F5F5F7; --sub:#98989D;
      --blue:#0A84FF; --green:#30D158; --red:#FF453A; --orange:#FF9F0A; --border:#2C2C2E;
    }
  }
  * { box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",system-ui,sans-serif; }
  body { margin:0; background:var(--bg); color:var(--text); padding-bottom:40px; }
  header {
    position:sticky; top:0; z-index:20; display:flex; align-items:center; justify-content:space-between;
    padding:14px 18px; background:var(--card); border-bottom:1px solid var(--border);
  }
  header h1 { margin:0; font-size:18px; font-weight:700; letter-spacing:-0.02em; }
  .hdr-actions { display:flex; gap:8px; }
  .btn-sm {
    padding:8px 14px; border-radius:999px; border:none; font-size:13px; font-weight:600;
    cursor:pointer; text-decoration:none; display:inline-flex; align-items:center; justify-content:center;
  }
  .btn-ghost { background:var(--fill); color:var(--text); }
  .wrap { max-width:960px; margin:0 auto; padding:16px; }
  .toast { background:rgba(52,199,89,0.16); color:var(--green); padding:12px 16px; border-radius:14px; font-weight:600; font-size:14px; margin-bottom:16px; }
  .stats { display:grid; grid-template-columns:repeat(2,1fr); gap:12px; margin-bottom:20px; }
  @media (min-width:640px) { .stats { grid-template-columns:repeat(4,1fr); } }
  .stat { background:var(--card); border:1px solid var(--border); border-radius:18px; padding:14px 16px; }
  .stat .lbl { font-size:12px; color:var(--sub); font-weight:600; text-transform:uppercase; }
  .stat .val { font-size:24px; font-weight:700; margin-top:4px; font-variant-numeric:tabular-nums; }
  h2 { font-size:16px; font-weight:700; margin:22px 0 10px; display:flex; align-items:center; justify-content:space-between; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:18px; padding:16px; margin-bottom:12px; }
  .row-top { display:flex; justify-content:space-between; align-items:center; gap:8px; flex-wrap:wrap; margin-bottom:8px; }
  .trx { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:16px; font-weight:700; }
  .badge { padding:4px 10px; border-radius:999px; font-size:12px; font-weight:700; }
  .b-bkash { background:rgba(226,19,110,0.15); color:#E2136E; }
  .b-nagad { background:rgba(246,146,30,0.15); color:#F6921E; }
  .b-ok { background:rgba(52,199,89,0.15); color:var(--green); }
  .b-pend { background:rgba(255,149,0,0.15); color:var(--orange); }
  .b-rej { background:rgba(255,59,48,0.15); color:var(--red); }
  .meta { font-size:13px; color:var(--sub); line-height:1.5; margin-bottom:12px; }
  .actions { display:flex; gap:10px; flex-wrap:wrap; }
  .btn-act { flex:1; min-width:110px; min-height:42px; border:none; border-radius:12px; font-size:14px; font-weight:700; cursor:pointer; color:#fff; }
  .btn-approve { background:var(--green); }
  .btn-reject { background:var(--red); }
  .btn-blue { background:var(--blue); }
  .form-row { display:flex; gap:8px; flex-wrap:wrap; }
  input, select { flex:1; min-width:140px; padding:12px 14px; font-size:16px; border-radius:12px; border:1px solid var(--border); background:var(--bg); color:var(--text); }
  .empty { text-align:center; padding:22px; color:var(--sub); font-size:14px; background:var(--card); border-radius:18px; border:1px dashed var(--border); }
</style>
</head>
<body>
<header>
  <h1>Mahin Wi-Fi Admin</h1>
  <div class="hdr-actions">
    <a class="btn-sm btn-ghost" href="/">Portal</a>
    <a class="btn-sm btn-ghost" href="/cgi-bin/admin.sh">Refresh</a>
    <form method="POST" action="/cgi-bin/admin.sh" style="margin:0;">
      <input type="hidden" name="action" value="logout">
      <button class="btn-sm btn-ghost" type="submit">Logout</button>
    </form>
  </div>
</header>
<div class="wrap">
  $([ -n "$toast_msg" ] && printf '<div class="toast">%s</div>' "$(html_escape "$toast_msg")")
  <div class="stats">
    <div class="stat"><div class="lbl">Pending</div><div class="val" style="color:var(--orange);">$pending_count</div></div>
    <div class="stat"><div class="lbl">Active Users</div><div class="val" style="color:var(--green);">$active_count</div></div>
    <div class="stat"><div class="lbl">Revenue</div><div class="val">&#2547;$total_rev</div></div>
    <div class="stat"><div class="lbl">Vouchers</div><div class="val">$voucher_count</div></div>
  </div>

  <h2>Pending Payments (Awaiting Approval)</h2>
EOF_DASH_TOP

# Render Pending Transactions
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
        <input type="hidden" name="trxid" value="$(html_escape "$trx")">
        <button class="btn-act btn-approve" type="submit" style="width:100%;">Approve &amp; Connect</button>
      </form>
      <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
        <input type="hidden" name="action" value="reject">
        <input type="hidden" name="trxid" value="$(html_escape "$trx")">
        <button class="btn-act btn-reject" type="submit" style="width:100%;">Reject</button>
      </form>
    </div>
  </div>
EOF_PEND_CARD
    done < /etc/mahin-wifi/transactions.db
fi
[ "$has_pending" -eq 0 ] && printf '<div class="empty">No pending payment requests right now.</div>\n'

# Active Sessions Section
printf '<h2>Active Sessions</h2>\n'
has_active=0
if [ -s /etc/mahin-wifi/sessions.db ]; then
    while IFS='|' read -r sip smac scode spkg sstart sexp; do
        [ "$sexp" -le "$now" ] 2>/dev/null && continue
        has_active=1
        rem_min=$(( (sexp - now + 59) / 60 ))
        cat << EOF_ACT_CARD
  <div class="card">
    <div class="row-top">
      <span class="trx">$(html_escape "$scode")</span>
      <span class="badge b-ok">$(html_escape "$spkg") &bull; ${rem_min}m left</span>
    </div>
    <div class="meta">IP: $(html_escape "$sip") &bull; MAC: $(html_escape "$smac")</div>
    <div class="actions">
      <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
        <input type="hidden" name="action" value="extend">
        <input type="hidden" name="code" value="$(html_escape "$scode")">
        <button class="btn-act btn-blue" type="submit" style="width:100%;">+1 Hour Bonus</button>
      </form>
      <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
        <input type="hidden" name="action" value="revoke">
        <input type="hidden" name="code" value="$(html_escape "$scode")">
        <button class="btn-act btn-reject" type="submit" style="width:100%;">Revoke / Kick</button>
      </form>
    </div>
  </div>
EOF_ACT_CARD
    done < /etc/mahin-wifi/sessions.db
fi
[ "$has_active" -eq 0 ] && printf '<div class="empty">No active sessions right now.</div>\n'

# Voucher Generator & List
cat << 'EOF_VOUCHER_SEC'
  <h2>Voucher / Promo Codes</h2>
  <div class="card">
    <form method="POST" action="/cgi-bin/admin.sh" class="form-row">
      <input type="hidden" name="action" value="gen_voucher">
      <select name="vpkg">
        <option value="1h">1 Hour (&#2547;15)</option>
        <option value="1d" selected>1 Day (&#2547;40)</option>
        <option value="7d">Weekly Pro (&#2547;150)</option>
        <option value="30d">Monthly Ultra (&#2547;450)</option>
      </select>
      <select name="vmax">
        <option value="1">1 User</option>
        <option value="5">5 Users</option>
        <option value="10">10 Users</option>
      </select>
      <button class="btn-act btn-blue" type="submit">Generate Voucher</button>
    </form>
  </div>
EOF_VOUCHER_SEC

if [ -s /etc/mahin-wifi/vouchers.db ]; then
    while IFS='|' read -r vcode vpkg vmax vused vts; do
        [ -z "$vcode" ] && continue
        cat << EOF_VCARD
  <div class="card">
    <div class="row-top">
      <span class="trx">$(html_escape "$vcode")</span>
      <span class="badge b-ok">$(html_escape "$vpkg") &bull; Used $vused/$vmax</span>
    </div>
    <div class="actions">
      <form method="POST" action="/cgi-bin/admin.sh" style="flex:1;margin:0;">
        <input type="hidden" name="action" value="del_voucher">
        <input type="hidden" name="vcode" value="$(html_escape "$vcode")">
        <button class="btn-act btn-reject" type="submit" style="width:100%;">Delete Voucher</button>
      </form>
    </div>
  </div>
EOF_VCARD
    done < /etc/mahin-wifi/vouchers.db
fi

# Recent Transaction History (Approved/Rejected)
printf '<h2>Recent History</h2>\n'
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
        <input type="hidden" name="trxid" value="$(html_escape "$trx")">
        <button class="btn-act btn-ghost" style="color:var(--text);width:100%;" type="submit">Remove Record</button>
      </form>
    </div>
  </div>
EOF_HCARD
    done
fi

# Notice Banner & Settings
cat << EOF_SETTINGS
  <h2>Live Portal Notice Banner</h2>
  <div class="card">
    <form method="POST" action="/cgi-bin/admin.sh" class="form-row">
      <input type="hidden" name="action" value="save_notice">
      <input type="text" name="notice" value="$notice_val" placeholder="e.g. Eid Offer: Buy 7 Days Get 1 Day Extra! (Leave empty to hide)">
      <button class="btn-act btn-blue" type="submit">Publish Notice</button>
    </form>
  </div>

  <h2>Merchant Numbers &amp; Admin Password</h2>
  <div class="card">
    <form method="POST" action="/cgi-bin/admin.sh" class="form-row">
      <input type="hidden" name="action" value="save_settings">
      <input type="text" name="bkash" value="$(html_escape "$BKASH_NUM")" placeholder="bKash Number">
      <input type="text" name="nagad" value="$(html_escape "$NAGAD_NUM")" placeholder="Nagad Number">
      <input type="password" name="newpass" placeholder="New Admin Password (optional)">
      <button class="btn-act btn-blue" type="submit">Save Settings</button>
    </form>
  </div>
</div>
</body>
</html>
EOF_SETTINGS
EOF_ADMIN
chmod 755 /www/cgi-bin/admin.sh

# 13. Frontend Portal (/www/index.html) - 100% Self-Contained, Apple/M3 Hybrid, Mobile + Desktop
cat << 'EOF_INDEX' > /www/index.html
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<title>Mahin Wi-Fi Zone</title>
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

  /* Sticky Frosted Top Bar */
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
    width: 34px; height: 34px; border-radius: 10px;
    background: linear-gradient(135deg, #007AFF, #5856D6);
    display: flex; align-items: center; justify-content: center; color: #fff; font-weight: 800; font-size: 16px;
  }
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

  /* Desktop Segmented Navigation (Hidden on Mobile < 640px) */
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

  /* Main Content Container */
  .main {
    max-width: 960px; margin: 0 auto;
    padding: 16px 16px calc(92px + env(safe-area-inset-bottom));
  }
  @media (min-width: 640px) {
    .main { padding-bottom: 36px; }
  }

  /* Admin Notice Banner */
  .notice-banner {
    display: none; background: var(--accent-soft); border: 1px solid var(--accent);
    color: var(--text); border-radius: 16px; padding: 12px 16px; margin-bottom: 16px;
    font-size: 14px; font-weight: 600; align-items: center; gap: 10px;
  }
  .notice-banner.show { display: flex; }

  /* Views */
  .view { display: none; }
  .view.active { display: block; animation: fadeIn 0.18s ease; }
  @keyframes fadeIn { from { opacity: 0; transform: translateY(4px); } to { opacity: 1; transform: none; } }

  /* Package Grid */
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
  }
  .pkg-top { display: flex; justify-content: space-between; align-items: flex-start; margin-bottom: 10px; }
  .pkg-name { font-size: 19px; font-weight: 700; letter-spacing: -0.02em; }
  .pkg-tag { font-size: 11px; font-weight: 700; padding: 4px 10px; border-radius: 999px; background: var(--accent-soft); color: var(--accent); }
  .pkg-price { font-size: 30px; font-weight: 800; font-variant-numeric: tabular-nums; margin: 4px 0 8px; }
  .pkg-desc { font-size: 13px; color: var(--sub); margin: 0 0 16px; }

  /* Buttons & Inputs */
  .btn-primary {
    width: 100%; min-height: 48px; border: none; border-radius: 999px;
    background: var(--accent); color: #fff; font-size: 16px; font-weight: 700;
    cursor: pointer; touch-action: manipulation; transition: transform 0.12s;
  }
  .btn-primary:active { transform: scale(0.98); }
  .btn-primary:disabled { opacity: 0.6; cursor: not-allowed; }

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

  /* Countdown Ring on Status Tab */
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

  /* Fixed Mobile Bottom Navigation (Hidden on Desktop >= 640px) */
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
  .bottom-nav button .pill {
    padding: 4px 14px; border-radius: 999px; transition: 0.15s;
  }
  .bottom-nav button.active { color: var(--accent); }
  .bottom-nav button.active .pill { background: var(--accent-soft); }

  /* Payment Modal (Strictly display:none when closed so touches never block!) */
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
  .modal-backdrop.open {
    display: flex; pointer-events: auto;
  }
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

  /* Waiting for Approval View inside Modal */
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
      <div class="brand-logo">M</div>
      <div>
        <div class="brand-title">Mahin Wi-Fi Zone</div>
        <div id="topStatusPill" class="status-pill"><span class="dot"></span><span id="topStatusText" data-en="Offline" data-bn="অফলাইন">Offline</span></div>
      </div>
    </div>
    <div class="controls">
      <button type="button" class="icon-btn" id="langBtn" onclick="toggleLang()">বাং</button>
      <button type="button" class="icon-btn" id="themeBtn" onclick="toggleTheme()">&#9790;</button>
    </div>
  </div>
</header>

<!-- Desktop Segmented Tab Bar -->
<nav class="desktop-nav" id="desktopNav">
  <button type="button" class="active" data-tab="packages" onclick="switchTab('packages')" data-en="Packages" data-bn="প্যাকেজ">Packages</button>
  <button type="button" data-tab="login" onclick="switchTab('login')" data-en="Login / Voucher" data-bn="লগইন / ভাউচার">Login / Voucher</button>
  <button type="button" data-tab="emergency" onclick="switchTab('emergency')" data-en="Emergency" data-bn="জরুরি নেট">Emergency</button>
  <button type="button" data-tab="relink" onclick="switchTab('relink')" data-en="Relink" data-bn="রিলিংক">Relink</button>
  <button type="button" data-tab="status" onclick="switchTab('status')" data-en="My Status" data-bn="স্ট্যাটাস">My Status</button>
</nav>

<main class="main">
  <!-- Dynamic Admin Notice Banner -->
  <div id="noticeBanner" class="notice-banner">
    <span>&#128227;</span>
    <span id="noticeText"></span>
  </div>

  <!-- TAB 1: PACKAGES -->
  <section id="view-packages" class="view active">
    <div class="pkg-grid">
      <div class="pkg-card">
        <div>
          <div class="pkg-top">
            <span class="pkg-name" data-en="1 Hour" data-bn="১ ঘণ্টা">1 Hour</span>
            <span class="pkg-tag" data-en="Quick Pass" data-bn="দ্রুত প্যাক">Quick Pass</span>
          </div>
          <div class="pkg-price">&#2547;15</div>
          <p class="pkg-desc" data-en="High-speed unlimited browsing &amp; streaming for 60 minutes." data-bn="৬০ মিনিটের জন্য আনলিমিটেড হাই-স্পিড ইন্টারনেট।">High-speed unlimited browsing &amp; streaming for 60 minutes.</p>
        </div>
        <button type="button" class="btn-primary" onclick="openBuyModal('1h', '1 Hour', 15)" data-en="Get Package" data-bn="প্যাকেজ কিনুন">Get Package</button>
      </div>

      <div class="pkg-card">
        <div>
          <div class="pkg-top">
            <span class="pkg-name" data-en="1 Day" data-bn="১ দিন (২৪ ঘণ্টা)">1 Day</span>
            <span class="pkg-tag" data-en="Popular" data-bn="জনপ্রিয়">Popular</span>
          </div>
          <div class="pkg-price">&#2547;40</div>
          <p class="pkg-desc" data-en="24 hours non-stop high-speed Wi-Fi with zero data cap." data-bn="২৪ ঘণ্টা বিরতিহীন হাই-স্পিড আনলিমিটেড ওয়াই-ফাই।">24 hours non-stop high-speed Wi-Fi with zero data cap.</p>
        </div>
        <button type="button" class="btn-primary" onclick="openBuyModal('1d', '1 Day', 40)" data-en="Get Package" data-bn="প্যাকেজ কিনুন">Get Package</button>
      </div>

      <div class="pkg-card">
        <div>
          <div class="pkg-top">
            <span class="pkg-name" data-en="Weekly Pro" data-bn="সাপ্তাহিক প্রো (৭ দিন)">Weekly Pro</span>
            <span class="pkg-tag" data-en="Best Value" data-bn="সেরা অফার">Best Value</span>
          </div>
          <div class="pkg-price">&#2547;150</div>
          <p class="pkg-desc" data-en="7 days full-speed unlimited internet for heavy gaming &amp; HD video." data-bn="৭ দিন ফুল-স্পিড আনলিমিটেড ইন্টারনেট ও গেমিং।">7 days full-speed unlimited internet for heavy gaming &amp; HD video.</p>
        </div>
        <button type="button" class="btn-primary" onclick="openBuyModal('7d', 'Weekly Pro', 150)" data-en="Get Package" data-bn="প্যাকেজ কিনুন">Get Package</button>
      </div>

      <div class="pkg-card">
        <div>
          <div class="pkg-top">
            <span class="pkg-name" data-en="Monthly Ultra" data-bn="মাসিক আল্ট্রা (৩০ দিন)">Monthly Ultra</span>
            <span class="pkg-tag" data-en="30 Days" data-bn="৩০ দিন">30 Days</span>
          </div>
          <div class="pkg-price">&#2547;450</div>
          <p class="pkg-desc" data-en="30 days ultra-fast priority bandwidth with instant device relink." data-bn="৩০ দিন আল্ট্রা-ফাস্ট আনলিমিটেড স্পিড ও রিলিংক সুবিধা।">30 days ultra-fast priority bandwidth with instant device relink.</p>
        </div>
        <button type="button" class="btn-primary" onclick="openBuyModal('30d', 'Monthly Ultra', 450)" data-en="Get Package" data-bn="প্যাকেজ কিনুন">Get Package</button>
      </div>
    </div>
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

<!-- Fixed Mobile Bottom Navigation Bar -->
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

<!-- Buy Package & Waiting for Approval Modal -->
<div class="modal-backdrop" id="buyModal" onclick="if(event.target===this)closeBuyModal()">
  <div class="modal-card">
    <div class="modal-hdr">
      <h3 id="modalTitle">Buy Package</h3>
      <button type="button" class="close-btn" onclick="closeBuyModal()">&times;</button>
    </div>

    <!-- Step A: Payment Form -->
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

    <!-- Step B: Payment Processing - Waiting for Approval -->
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
    pkgCode: '1d',
    pkgName: '1 Day',
    pkgPrice: 40,
    method: 'bKash',
    bkashNum: '01794302595',
    nagadNum: '01794302595',
    pollTimer: null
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
    safeSet('mahin_lang', l);
  }

  function toggleLang() {
    applyLang(state.lang === 'en' ? 'bn' : 'en');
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

  function openBuyModal(code, name, price) {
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

  function refreshStatus() {
    var xhr = new XMLHttpRequest();
    xhr.open('GET', '/cgi-bin/status_me.sh?t=' + Date.now(), true);
    xhr.onreadystatechange = function() {
      if (xhr.readyState === 4 && xhr.status === 200) {
        var d = null;
        try { d = JSON.parse(xhr.responseText); } catch (e) {}
        if (!d) return;
        if (d.bkash) state.bkashNum = d.bkash;
        if (d.nagad) state.nagadNum = d.nagad;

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

  // Initialize Theme, Language & Live Status
  (function init() {
    var sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(safeGet('mahin_theme', sysDark ? 'dark' : 'light'));
    applyLang(safeGet('mahin_lang', 'en'));
    refreshStatus();
  })();
</script>
</body>
</html>
EOF_INDEX
chmod 644 /www/index.html

# 14. Configure uhttpd (Port 80 ONLY - Remove any 8080/8081 conflicts)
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

# 15. Configure dnsmasq for Instant Captive Portal Popup on vaplan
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

# 16. Persist Firewall & Cron Cleanup across reboots
touch /etc/firewall.user /etc/rc.local
grep -q '/etc/mahin-wifi/firewall.sh' /etc/firewall.user || echo '/etc/mahin-wifi/firewall.sh' >> /etc/firewall.user
if ! grep -q '/etc/mahin-wifi/firewall.sh' /etc/rc.local; then
    sed -i 's|^exit 0|/etc/mahin-wifi/firewall.sh\nexit 0|' /etc/rc.local 2>/dev/null || echo '/etc/mahin-wifi/firewall.sh' >> /etc/rc.local
fi

mkdir -p /etc/crontabs
touch /etc/crontabs/root
grep -q '/etc/mahin-wifi/cleanup.sh' /etc/crontabs/root || echo '* * * * * /etc/mahin-wifi/cleanup.sh' >> /etc/crontabs/root

# 17. Validate Syntax of Every Shell Script
echo "Verifying POSIX shell syntax..."
for f in /etc/mahin-wifi/*.sh /www/cgi-bin/*.sh; do
    sh -n "$f" && echo "  [OK] $f"
done

# 18. Apply Firewall & Restart Services
/etc/mahin-wifi/firewall.sh
/etc/init.d/dnsmasq restart 2>/dev/null || true
/etc/init.d/uhttpd restart 2>/dev/null || true
/etc/init.d/cron restart 2>/dev/null || true

echo "======================================================"
echo "  Setup Complete!"
echo "  Portal URL : http://10.90.10.80/  (or http://172.28.1.7/)"
echo "  Admin URL  : http://10.90.10.80/cgi-bin/admin.sh"
echo "  Admin Pass : admin1234"
echo "======================================================"
