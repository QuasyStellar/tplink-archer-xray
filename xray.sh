#!/bin/sh
# xray.sh - Xray на роутере без Entware и без постоянного хранилища: всё в RAM (/tmp/xray).
# Один файл: скачать xray+конфиг, поднять TUN, маршрутизация, DNS, тюнинг сети, самовосстановление.
#
# Сам скрипт маленький - держите его на флеше прошивки (например /data/xray.sh) и зовите из cron
# каждую минуту: он идемпотентен и сам себя чинит (вместо watchdog).
#   * * * * * [ -f /data/xray.sh ] && sh /data/xray.sh >/dev/null 2>&1
#
# Вручную:
#   sh /data/xray.sh                    # настроить/починить сейчас
#   BASE_URL=http://srv/xray sh /data/xray.sh    # xray со своего сервера (xray-$ARCH.zip или сырой xray-$ARCH)
#   CONFIG_URL=http://srv/xray/config.json ROUTES_URL=http://srv/xray/nets.txt sh /data/xray.sh
#   sh /data/xray.sh refresh            # перекачать xray и конфиг
#   sh /data/xray.sh stop | status
#
# Без ROUTES_* в туннель уходит весь трафик (0.0.0.0/1 + 128.0.0.0/1), кроме приватных сетей
# и адресов ваших серверов из конфига.

set -u

# ==== настройки ====
TMP=${TMP:-/tmp/xray}
DNS_IP=${DNS_IP:-1.1.1.1}
XRAY_VERSION=${XRAY_VERSION:-26.11.9}
BASE_URL=${BASE_URL:-}
CONFIG_URL=${CONFIG_URL:-}
CONFIG_SRC=${CONFIG_SRC:-}
ROUTES_URL=${ROUTES_URL:-}
ROUTES_SRC=${ROUTES_SRC:-}
XRAY_ARCH=${XRAY_ARCH:-}
INSECURE=${INSECURE:-0}          # 1 - https без проверки сертификата (старый OpenSSL прошивки)
CAFILE=${CAFILE:-}              # свой CA-бандл (например /tp_data/ca.pem), если прошивка не знает сертификаты
GOMEMLIMIT=${GOMEMLIMIT:-256MiB}

BIN=$TMP/xray
ZIP=$TMP/xray.zip
CFG=$TMP/config.json
BATCH=$TMP/routes.batch
TUNED=$TMP/tuned                # разовые настройки за загрузку: /tmp очищается при ребуте
DNSF=$TMP/dnsfails
LASTFIX=$TMP/lastfix

say() { echo "xray: $*"; }
has() { command -v "$1" >/dev/null 2>&1; }

# архитектура: uname -m, а если неоднозначно (mips) - ELF-заголовок busybox через od
detect_arch() {
    [ -n "$XRAY_ARCH" ] && { echo "$XRAY_ARCH"; return; }
    a=$(case "$(uname -m)" in
        armv5*|armv6*) echo arm32-v5 ;;
        armv7*|armv8l) echo arm32-v7a ;;
        aarch64|arm64) echo arm64-v8a ;;
        x86_64|amd64) echo 64 ;;
        i[3-6]86) echo 32 ;;
        riscv64) echo riscv64 ;;
        mipsel) echo mips32le ;;
        mips64el) echo mips64le ;;
        mips64) echo mips64 ;;
    esac)
    [ -n "$a" ] && { echo "$a"; return; }
    has od || return 1
    bb=${BUSYBOX_SRC:-/bin/busybox}
    [ -r "$bb" ] || bb=$(command -v busybox)
    [ -r "$bb" ] || return 1
    cls=$(od -An -tu1 -j4 -N1 "$bb" | tr -d ' ')
    end=$(od -An -tu1 -j5 -N1 "$bb" | tr -d ' ')
    m1=$(od -An -tu1 -j18 -N1 "$bb" | tr -d ' ')
    m2=$(od -An -tu1 -j19 -N1 "$bb" | tr -d ' ')
    if [ "$end" = 2 ]; then m=$((m1 * 256 + m2)); else m=$((m2 * 256 + m1)); fi
    case "$m:$cls:$end" in
        8:1:1) echo mips32le ;;
        8:1:2) echo mips32 ;;
        8:2:1) echo mips64le ;;
        8:2:2) echo mips64 ;;
        40:1:1) echo arm32-v7a ;;
        183:2:1) echo arm64-v8a ;;
        3:1:1) echo 32 ;;
        62:2:1) echo 64 ;;
        243:2:1) echo riscv64 ;;
        *) return 1 ;;
    esac
}

# скачать url -> файл; при INSECURE=1 - без проверки сертификата
fetch() {
    if has curl; then
        if [ "$INSECURE" = 1 ]; then curl -fkL --connect-timeout 10 -o "$2" "$1"
        elif [ -n "$CAFILE" ] && [ -s "$CAFILE" ]; then curl --cacert "$CAFILE" -fL --connect-timeout 10 -o "$2" "$1"
        else curl -fL --connect-timeout 10 -o "$2" "$1"; fi
    elif has wget; then
        if [ "$INSECURE" = 1 ]; then wget --no-check-certificate -O "$2" "$1"
        else wget -O "$2" "$1"; fi
    else
        say "нет ни curl, ни wget"; return 1
    fi
}

digest() {
    if has sha256sum; then sha256sum "$1" | cut -d' ' -f1
    elif has md5sum; then md5sum "$1" | cut -d' ' -f1
    fi
}

ensure_tun() {
    [ -c /dev/net/tun ] && return 0
    mkdir -p /dev/net
    [ -e /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null
    # проверять надо модуль, а не узел: узел может быть, а драйвера в ядре нет -> ENODEV
    if ! grep -q '^tun ' /proc/modules 2>/dev/null; then
        modprobe tun 2>/dev/null
        m=$(find /lib/modules -name 'tun.ko*' 2>/dev/null | head -n1)
        [ -n "$m" ] && insmod "$m" 2>/dev/null
    fi
    [ -c /dev/net/tun ] || { say "нет /dev/net/tun: TUN не поднялся (нет tun.ko?)"; return 1; }
}

download_xray() {
    arch=$(detect_arch) || { say "не определил архитектуру: задайте XRAY_ARCH= (например mips32le)"; return 1; }
    say "архитектура: $arch"
    if [ -n "$BASE_URL" ]; then
        url="$BASE_URL/xray-$arch.zip"
    else
        url="https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/Xray-linux-$arch.zip"
    fi
    say "качаю $url"
    fetch "$url" "$ZIP" || {
        url=${url%.zip}
        say "zip не скачался, пробую сырой бинарь: $url"
        fetch "$url" "$ZIP" || { say "не скачалось"; rm -f "$ZIP"; return 1; }
    }

    # контрольная сумма: .dgst/.sha256 рядом с файлом, если сервер их отдаёт
    rm -f "$ZIP.dgst"
    if fetch "$url.dgst" "$ZIP.dgst" 2>/dev/null || fetch "$url.sha256" "$ZIP.dgst" 2>/dev/null; then
        want=$(sed -n 's/^SHA2-256= //p; s/^\([0-9a-f]\{32,\}\)$/\1/p; s/^\([0-9a-f]\{32,\}\) .*/\1/p' "$ZIP.dgst" | head -n1)
        got=$(digest "$ZIP")
        if [ -n "$want" ] && [ -n "$got" ] && [ "$want" != "$got" ]; then
            say "СУММА НЕ СОШЛАСЬ: want=$want got=$got"; rm -f "$ZIP" "$ZIP.dgst"; return 1
        elif [ -n "$want" ]; then
            say "sha ок"
        else
            say "ВНИМАНИЕ: в файле суммы нет sha256"
        fi
        rm -f "$ZIP.dgst"
    else
        say "ВНИМАНИЕ: контрольной суммы нет"
    fi

    if [ "$(head -c 2 "$ZIP")" = "PK" ]; then
        unzip -o -q "$ZIP" xray -d "$TMP" || { say "unzip не смог (нет applet?) - отдайте со своего сервера сырой бинарь"; return 1; }
        rm -f "$ZIP"
    else
        mv "$ZIP" "$BIN"
    fi
    chmod 755 "$BIN"
    "$BIN" version >/dev/null 2>&1 || { say "бинарь не запускается (чужая архитектура?)"; rm -f "$BIN"; return 1; }
}

fetch_config() {
    if [ -n "$CONFIG_URL" ]; then
        fetch "$CONFIG_URL" "$CFG" || { say "конфиг не скачался: $CONFIG_URL"; return 1; }
    elif [ -n "$CONFIG_SRC" ]; then
        cp "$CONFIG_SRC" "$CFG" || { say "нет конфига: $CONFIG_SRC"; return 1; }
    fi
    [ -s "$CFG" ] || { say "нет конфига: CONFIG_URL= / CONFIG_SRC= или положите $CFG"; return 1; }
    "$BIN" run -test -c "$CFG" >/dev/null 2>&1 || { say "конфиг не прошёл xray -test: $CFG"; return 1; }
}

build_routes() {
    : > "$BATCH"
    TMPX=$TMP/routes.txt
    if [ -n "$ROUTES_URL" ]; then fetch "$ROUTES_URL" "$TMPX" || say "список сетей не скачался"
    elif [ -n "$ROUTES_SRC" ]; then cp "$ROUTES_SRC" "$TMPX" 2>/dev/null
    elif [ -s "$CFG" ]; then
        # без списка: сети из ip-правил конфига + диапазон Fake-IP DNS
        awk '/"ip": *\[/ { if ($0 ~ /\]/) next; inlist = 1; next } inlist && /\]/ { inlist = 0; next } inlist { line = $0; gsub(/[", ]/, "", line); if (line ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) print line }' "$CFG" > "$TMPX"
        echo "198.18.0.0/15" >> "$TMPX"
    fi
    if [ -s "$TMPX" ]; then
        grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$' "$TMPX" | sed 's#^#route replace #; s#$# dev xray0 table 100#' >> "$BATCH"
    fi
    # пусто - весь интернет через туннель (default в table 100 скрипты удаляют)
    [ -s "$BATCH" ] || printf 'route replace 0.0.0.0/1 dev xray0 table 100\nroute replace 128.0.0.0/1 dev xray0 table 100\n' > "$BATCH"
    # исключения: приватные сети и адреса серверов из конфига (логин к серверу не должен уйти в туннель)
    {
        for n in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do echo "route replace throw $n table 100"; done
        grep -oE '"address" *: *"[0-9]+(\.[0-9]+){3}"' "$CFG" | grep -oE '[0-9]+(\.[0-9]+){3}' | grep -v "^$DNS_IP\$" | sort -u | sed "s#.*#route replace throw &/32 table 100#"
    } >> "$BATCH"
}

start_xray() {
    # Go проверяет сертификат сервера по SSL_CERT_FILE, если в прошивке нет ca-certificates
    [ -n "$CAFILE" ] && [ -s "$CAFILE" ] && export SSL_CERT_FILE="$CAFILE"
    killall xray 2>/dev/null; sleep 1
    GOMEMLIMIT=$GOMEMLIMIT "$BIN" run -c "$CFG" >/dev/null 2>&1 &
    n=0
    while [ ! -d /sys/class/net/xray0 ] && [ $n -lt 20 ]; do sleep 1; n=$((n + 1)); done
    [ -d /sys/class/net/xray0 ] || { say "xray0 не появился"; return 1; }
}

# маршруты: сети из $BATCH и DNS - в xray0 (table 100)
apply_table() {
    if ! ip rule show | grep -q "1000:.*lookup 100"; then
        ip rule add lookup 100 pref 1000 2>/dev/null || ip rule add from all lookup 100 pref 1000 2>/dev/null
    fi
    ip route replace "$DNS_IP/32" dev xray0 2>/dev/null
    want=$(grep -oE '[0-9]+(\.[0-9]+){3}/[0-9]+' "$BATCH" | sort -u | wc -l)
    if [ "$(ip route show table 100 2>/dev/null | wc -l)" -lt "$want" ]; then
        if ip -V 2>&1 | grep -q iproute2; then
            ip -batch "$BATCH" 2>/dev/null
        else
            while read -r l; do ip $l 2>/dev/null; done < "$BATCH"
        fi
    fi
    ip route del default dev xray0 table 100 2>/dev/null
    ip route replace "$DNS_IP/32" dev xray0 2>/dev/null
}

# iptables: пересылка LAN<->xray0, DNS в туннель, MSS под MTU туннеля
apply_iptables() {
    iptables -D FORWARD -i br-lan -o xray0 -j ACCEPT 2>/dev/null; iptables -I FORWARD -i br-lan -o xray0 -j ACCEPT
    iptables -D FORWARD -i xray0 -o br-lan -j ACCEPT 2>/dev/null; iptables -I FORWARD -i xray0 -o br-lan -j ACCEPT
    iptables -t nat -D PREROUTING -i br-lan -p udp --dport 53 -j DNAT --to-destination "$DNS_IP:53" 2>/dev/null
    iptables -t nat -I PREROUTING -i br-lan -p udp --dport 53 -j DNAT --to-destination "$DNS_IP:53"
    iptables -t nat -D PREROUTING -i br-lan -p tcp --dport 53 -j DNAT --to-destination "$DNS_IP:53" 2>/dev/null
    iptables -t nat -I PREROUTING -i br-lan -p tcp --dport 53 -j DNAT --to-destination "$DNS_IP:53"
    iptables -t nat -D OUTPUT -p udp --dport 53 -d 127.0.0.0/8 -j RETURN 2>/dev/null
    iptables -t nat -I OUTPUT 1 -p udp --dport 53 -d 127.0.0.0/8 -j RETURN
    iptables -t nat -D OUTPUT -p udp --dport 53 -d 192.168.0.0/16 -j RETURN 2>/dev/null
    iptables -t nat -I OUTPUT 1 -p udp --dport 53 -d 192.168.0.0/16 -j RETURN
    iptables -t nat -D OUTPUT -p udp --dport 53 -j DNAT --to-destination "$DNS_IP:53" 2>/dev/null
    iptables -t nat -I OUTPUT 3 -p udp --dport 53 -j DNAT --to-destination "$DNS_IP:53"
    iptables -t nat -D OUTPUT -p tcp --dport 53 -d 127.0.0.0/8 -j RETURN 2>/dev/null
    iptables -t nat -I OUTPUT 1 -p tcp --dport 53 -d 127.0.0.0/8 -j RETURN
    iptables -t nat -D OUTPUT -p tcp --dport 53 -d 192.168.0.0/16 -j RETURN 2>/dev/null
    iptables -t nat -I OUTPUT 1 -p tcp --dport 53 -d 192.168.0.0/16 -j RETURN
    iptables -t nat -D OUTPUT -p tcp --dport 53 -j DNAT --to-destination "$DNS_IP:53" 2>/dev/null
    iptables -t nat -I OUTPUT 3 -p tcp --dport 53 -j DNAT --to-destination "$DNS_IP:53"
    iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
    iptables -t mangle -I FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
}

# тюнинг сети/ядра и настройки прошивки - один раз за загрузку (без Wi-Fi)
tune_once() {
    # IPv6 выключен, ULA снята, radvd погашен - иначе часть трафика уходит мимо туннеля
    sysctl -w net.ipv6.conf.all.disable_ipv6=1 >/dev/null 2>&1
    sysctl -w net.ipv6.conf.default.disable_ipv6=1 >/dev/null 2>&1
    killall -9 radvd 2>/dev/null
    rm -f /var/run/radvd.pid /tmp/radvd.pid 2>/dev/null
    for a in $(ip -6 addr show dev br-lan 2>/dev/null | awk '/inet6 fd/{print $2}'); do ip -6 addr del $a dev br-lan 2>/dev/null || true; done

    # ядро/сеть
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
    sysctl -w net.netfilter.nf_conntrack_max=65536 >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_syncookies=1 >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_max_syn_backlog=2048 >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_synack_retries=2 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.all.accept_redirects=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.default.accept_redirects=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.all.send_redirects=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.default.send_redirects=0 >/dev/null 2>&1
    sysctl -w net.ipv4.icmp_echo_ignore_broadcasts=1 >/dev/null 2>&1
    sysctl -w net.ipv4.icmp_ignore_bogus_error_responses=1 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.br-lan.rp_filter=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.xray0.rp_filter=0 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.eth0.rp_filter=1 >/dev/null 2>&1
    sysctl -w net.core.rps_sock_flow_entries=32768 >/dev/null 2>&1
    echo 7 > /sys/class/net/eth0/queues/rx-0/rps_cpus 2>/dev/null
    echo 7 > /sys/class/net/br-lan/queues/rx-0/rps_cpus 2>/dev/null
    echo 4096 > /sys/class/net/eth0/queues/rx-0/rps_flow_cnt 2>/dev/null
    echo 4096 > /sys/class/net/br-lan/queues/rx-0/rps_flow_cnt 2>/dev/null
    ifconfig br-lan txqueuelen 1000 2>/dev/null
    ifconfig eth0 txqueuelen 2000 2>/dev/null
    ifconfig xray0 txqueuelen 10000 2>/dev/null
    sysctl -w vm.dirty_background_ratio=5 >/dev/null 2>&1
    sysctl -w vm.dirty_ratio=10 >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1
    sysctl -w net.core.netdev_max_backlog=5000 >/dev/null 2>&1
    sysctl -w net.core.rmem_max=8388608 >/dev/null 2>&1
    sysctl -w net.core.wmem_max=8388608 >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_rmem='4096 87380 8388608' >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_wmem='4096 65536 8388608' >/dev/null 2>&1
    sysctl -w net.ipv4.tcp_fin_timeout=15 >/dev/null 2>&1
    sysctl -w net.netfilter.nf_conntrack_helper=0 >/dev/null 2>&1

    # firewall прошивки (если есть WAN-цепочка): анти-скан и DoS
    if iptables -n zone_wan >/dev/null 2>&1; then
        iptables -D zone_wan -m conntrack --ctstate INVALID -j DROP 2>/dev/null
        iptables -I zone_wan 1 -m conntrack --ctstate INVALID -j DROP
        iptables -D zone_wan -p tcp --tcp-flags ALL NONE -j DROP 2>/dev/null
        iptables -I zone_wan 2 -p tcp --tcp-flags ALL NONE -j DROP
        iptables -D zone_wan -p tcp --tcp-flags ALL ALL -j DROP 2>/dev/null
        iptables -I zone_wan 3 -p tcp --tcp-flags ALL ALL -j DROP
        iptables -D zone_wan -p tcp --tcp-flags SYN,FIN SYN,FIN -j DROP 2>/dev/null
        iptables -I zone_wan 4 -p tcp --tcp-flags SYN,FIN SYN,FIN -j DROP
        iptables -N syn_flood 2>/dev/null || iptables -F syn_flood
        iptables -A syn_flood -m limit --limit 25/s --limit-burst 50 -j RETURN
        iptables -A syn_flood -j DROP
        iptables -D zone_wan -p tcp --syn -j syn_flood 2>/dev/null
        iptables -I zone_wan 5 -p tcp --syn -j syn_flood
        iptables -D zone_wan -p tcp --dport 20002 -j DROP 2>/dev/null
        iptables -I zone_wan 6 -p tcp --dport 20002 -j DROP
        iptables -D zone_wan -p tcp --dport 2222 -j DROP 2>/dev/null
        iptables -I zone_wan 7 -p tcp --dport 2222 -j DROP
        for p in 80 443 22; do
            iptables -D zone_wan -p tcp --dport $p -j DROP 2>/dev/null
            iptables -I zone_wan 8 -p tcp --dport $p -j DROP
        done
    fi
    # утечки SMB/NetBIOS/SSDP в интернет
    iptables -D FORWARD -o eth0 -p tcp -m multiport --dports 135,137,138,139,445 -j DROP 2>/dev/null
    iptables -I FORWARD 1 -o eth0 -p tcp -m multiport --dports 135,137,138,139,445 -j DROP
    iptables -D FORWARD -o eth0 -p udp -m multiport --dports 135,137,138,139,445 -j DROP 2>/dev/null
    iptables -I FORWARD 2 -o eth0 -p udp -m multiport --dports 135,137,138,139,445 -j DROP
    iptables -D FORWARD -o eth0 -p udp -m multiport --dports 1900,5355 -j DROP 2>/dev/null
    iptables -I FORWARD 3 -o eth0 -p udp -m multiport --dports 1900,5355 -j DROP

    # настройки прошивки (uci): кэш dnsmasq, UPnP, https веб-панели, аналитика
    uci set dhcp.@dnsmasq[0].cachesize=4096 2>/dev/null
    uci set dhcp.@dnsmasq[0].rebind_protection=1 2>/dev/null
    uci commit dhcp 2>/dev/null
    uci set upnpd.config.enable_upnp=0 2>/dev/null
    uci set upnpd.config.enable_natpmp=0 2>/dev/null
    uci commit upnpd 2>/dev/null
    uci set basic_security.settings.wan_ping=off 2>/dev/null
    uci commit basic_security 2>/dev/null
    uci set dropbear.dropbear.PasswordAuth=off 2>/dev/null
    uci set dropbear.dropbear.RootPasswordAuth=off 2>/dev/null
    uci commit dropbear 2>/dev/null
    for kv in dos_protection.settings.enable=on nat.alg.rtsp=off nat.alg.pptp=off nat.alg.l2tp=off nat.alg.tftp=off \
              administration.local.https_enable=off minidlna.config.enabled=0 appflow.policy.enable=0 \
              appflow.bigdata.enable=0 onemesh.onemesh.autodiscovery_disable=1; do
        uci set "$kv" 2>/dev/null
    done
    for s in dos_protection nat uhttpd administration minidlna appflow onemesh; do
        uci commit $s 2>/dev/null
    done
    uci delete uhttpd.main.listen_https 2>/dev/null; uci commit uhttpd 2>/dev/null
    /etc/init.d/uhttpd restart >/dev/null 2>&1
    # vendor /etc/dnsmasq.conf carries cache-size, UCI adds it again -> dnsmasq dies -> LAN без DHCP+DNS
    sed -i "s/^cache-size=.*/#cache-size=disabled: collides with UCI cachesize/" /etc/dnsmasq.conf 2>/dev/null
    pidof dnsmasq >/dev/null 2>&1 || /etc/init.d/dnsmasq restart 2>/dev/null
}

# проба туннеля: DNS через прокси; 3 провала подряд - рестарт xray, не чаще раза в 20 минут
health() {
    if nslookup google.com "$DNS_IP" >/dev/null 2>&1; then
        rm -f "$DNSF"
        return 0
    fi
    n=$(cat "$DNSF" 2>/dev/null || echo 0); n=$((n + 1))
    if [ "$n" -ge 3 ]; then
        if [ $(( $(date +%s) - $(cat "$LASTFIX" 2>/dev/null || echo 0) )) -ge 1200 ]; then
            say "DNS через туннель не отвечает - рестарт xray"
            killall -9 xray 2>/dev/null
            date +%s > "$LASTFIX"
        fi
        rm -f "$DNSF"
    else
        echo "$n" > "$DNSF"
    fi
}

start() {
    mkdir -p "$TMP" || exit 1
    ensure_tun || exit 1
    # в минуту запускается заново: неудачное скачивание не повторяем чаще раза в 5 минут
    if [ ! -x "$BIN" ]; then
        DLFAIL=$TMP/dlfail
        if [ -f "$DLFAIL" ] && [ $(( $(date +%s) - $(cat "$DLFAIL") )) -lt 300 ]; then
            say "прошлое скачивание xray не удалось - жду 5 минут"
        elif download_xray; then
            rm -f "$DLFAIL"
        else
            date +%s > "$DLFAIL"
        fi
    fi
    if [ -n "$CONFIG_SRC" ]; then
        cmp -s "$CONFIG_SRC" "$CFG" || fetch_config || say "нет конфига"
    elif [ -x "$BIN" ] && [ ! -s "$CFG" ]; then
        fetch_config || say "нет конфига"
    fi
    [ -s "$BATCH" ] || build_routes
    if [ -x "$BIN" ] && [ -s "$CFG" ] && ! pidof xray >/dev/null; then
        start_xray || exit 0     # не вышло - повторит следующая минута
    fi
    [ -d /sys/class/net/xray0 ] || exit 0
    apply_table
    apply_iptables
    if [ ! -f "$TUNED" ]; then tune_once; touch "$TUNED"; fi
    health
}

case "${1:-start}" in
refresh) rm -f "$BIN" "$CFG" "$BATCH"; start ;;
start) start ;;
status)
    echo "xray: $(pidof xray || echo нет)"
    [ -d /sys/class/net/xray0 ] && echo "xray0: есть, table 100 = $(ip route show table 100 | wc -l) маршрутов" || echo "xray0: нет"
    ;;
stop)
    killall xray 2>/dev/null
    while ip rule del lookup 100 pref 1000 2>/dev/null; do :; done
    rm -f "$DNSF"
    ;;
*)
    echo "usage: xray.sh [start|stop|status|refresh]"; exit 1 ;;
esac
