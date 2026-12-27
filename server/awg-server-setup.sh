#!/bin/bash
# awg-server-setup.sh — сервер AmneziaWG на VPS (от root, после awg-server-build.sh).
# Создаёт ключи, параметры обфускации, /etc/amnezia/server.conf, конфиг клиента для роутера
# и службу awg-server (автозапуск, NAT, ip_forward).
#   VPS_IP=203.0.113.10 ./awg-server-setup.sh
# Необязательно: PORT=51823 SUBNET=10.0.1 MTU=1380
#   OBF_FILE=/root/obf.txt — взять Jc/Jmin/Jmax/S1/S2/H1-H4 из файла (например, из конфига,
#   который точно проходит через вашего провайдера); иначе параметры генерируются случайно.
set -e
PORT=${PORT:-51823}
SUBNET=${SUBNET:-10.0.1}
MTU=${MTU:-1380}
ETC=/etc/amnezia
OUT=/root/awgbuild
[ -d /data/unifi-core ] && { echo "Это роутер UniFi. Скрипт запускается на VPS."; exit 1; }
command -v awg >/dev/null && command -v amneziawg-go >/dev/null || { echo "Сначала awg-server-build.sh"; exit 1; }
umask 077; mkdir -p $ETC $OUT

if [ -e $ETC/server.conf ]; then
  echo "$ETC/server.conf уже есть: ключи не трогаю, переустанавливаю только автозапуск."
else
  VPS_IP=${VPS_IP:?задайте внешний IP сервера: VPS_IP=203.0.113.10 $0}
  if ss -ulpn | grep -q ":$PORT "; then echo "UDP-порт $PORT занят, выберите другой: PORT=... $0"; exit 1; fi
  if [ -n "$OBF_FILE" ]; then
    OBF=$(grep -E '^[[:space:]]*(Jc|Jmin|Jmax|S1|S2|H1|H2|H3|H4)[[:space:]]*=' "$OBF_FILE" | sed 's/^[[:space:]]*//')
    [ "$(echo "$OBF" | wc -l)" = 9 ] || { echo "В $OBF_FILE нужно ровно 9 строк Jc..H4"; exit 1; }
  else
    rnd(){ shuf -i "$1"-"$2" -n 1; }
    JC=$(rnd 4 8); JMIN=$(rnd 40 80); JMAX=$((JMIN + $(rnd 60 200)))
    S1=$(rnd 15 150); S2=$(rnd 15 150)
    while [ $((S1+56)) -eq $S2 ] || [ $S1 -eq $S2 ]; do S2=$(rnd 15 150); done
    mapfile -t HH < <(shuf -i 5-2147483647 -n 4)
    OBF=$(printf 'Jc = %s\nJmin = %s\nJmax = %s\nS1 = %s\nS2 = %s\nH1 = %s\nH2 = %s\nH3 = %s\nH4 = %s' \
      $JC $JMIN $JMAX $S1 $S2 ${HH[0]} ${HH[1]} ${HH[2]} ${HH[3]})
  fi
  SK=$(awg genkey); SP=$(echo "$SK" | awg pubkey)
  CK=$(awg genkey); CP=$(echo "$CK" | awg pubkey)
  cat > $ETC/server.conf <<CONF
[Interface]
PrivateKey = $SK
ListenPort = $PORT
$OBF

[Peer]
PublicKey = $CP
AllowedIPs = $SUBNET.2/32
CONF
  cat > $OUT/client.conf <<CONF
[Interface]
PrivateKey = $CK
Address = $SUBNET.2/32
MTU = $MTU
$OBF

[Peer]
PublicKey = $SP
AllowedIPs = 0.0.0.0/0
Endpoint = $VPS_IP:$PORT
PersistentKeepalive = 25
CONF
  chmod 600 $ETC/server.conf $OUT/client.conf
  echo "Созданы $ETC/server.conf и $OUT/client.conf"
fi

write_awg_up(){
  printf '#!/bin/bash\nCONF=%q\nSUBNET=%q\nMTU=%q\n' "$ETC/server.conf" "$SUBNET" "$MTU"
  cat <<'UP'
set -o pipefail

fail(){ printf 'awg0: %s\n' "$*" >&2; exit 1; }
rule(){
  local action=$1 table=$2
  shift 2
  iptables -w 10 -t "$table" "$action" "$@"
}
ensure_rule(){
  local added=$1 action=$2 rc
  shift 2
  rule -C "$@" 2>/dev/null && return 0
  rc=$?
  [ "$rc" = 1 ] || fail "не удалось проверить правило $*"
  rule "$action" "$@" || fail "не удалось установить правило $*"
  printf -v "$added" '%s' 1
}
cleanup(){
  local status=$?
  [ "$status" != 0 ] || return 0
  [ "$added_out" = 0 ] || rule -D "${forward_out[@]}" || echo "awg0: не удалось убрать правило FORWARD -o" >&2
  [ "$added_in" = 0 ] || rule -D "${forward_in[@]}" || echo "awg0: не удалось убрать правило FORWARD -i" >&2
  [ "$added_nat" = 0 ] || rule -D "${nat[@]}" || echo "awg0: не удалось убрать правило MASQUERADE" >&2
  if [ "$creating" = 1 ] && ip link show dev awg0 >/dev/null 2>&1; then
    ip link del dev awg0 || echo "awg0: не удалось удалить интерфейс" >&2
  fi
}

exec 9>"${AWG_RUN:-/run}/awg-server-up.lock" || fail "не удалось открыть блокировку запуска"
flock -w 10 9 || fail "другая операция запуска уже выполняется"
iface=$(ip -4 route show default | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}') ||
  fail "не удалось определить внешний интерфейс"
[ -n "$iface" ] && [ "$iface" != awg0 ] || fail "нет подходящего маршрута по умолчанию"
nat=(nat POSTROUTING -s "$SUBNET.0/24" -o "$iface" -j MASQUERADE)
forward_in=(filter FORWARD -i awg0 -j ACCEPT)
forward_out=(filter FORWARD -o awg0 -j ACCEPT)

links=$(ip -o link show) || fail "не удалось проверить существующие интерфейсы"
link=$(awk '$2 ~ /^awg0(@[^:]+)?:$/ {print; exit}' <<< "$links")
if [ -n "$link" ]; then
  flags=${link#*<}; flags=${flags%%>*}
  [[ ,$flags, == *,UP,* && " $link " == *" mtu $MTU "* ]] ||
    fail "существующий интерфейс выключен или имеет другой MTU"
  ip -4 -o addr show dev awg0 | awk -v address="$SUBNET.1/24" '$4 == address {found=1} END {exit !found}' ||
    fail "у существующего интерфейса нет ожидаемого IPv4-адреса"
  port=$(timeout -k 1 4 awg show awg0 listen-port) && [[ $port =~ ^[1-9][0-9]*$ ]] ||
    fail "существующий интерфейс AmneziaWG не слушает UDP"
  rule -C "${nat[@]}" && rule -C "${forward_in[@]}" && rule -C "${forward_out[@]}" ||
    fail "существующий интерфейс не имеет всех правил NAT/FORWARD"
  exit 0
fi

creating=1
added_nat=0; added_in=0; added_out=0
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
amneziawg-go awg0 9>&- || fail "не удалось запустить amneziawg-go"
for (( attempt=0; attempt<10; attempt++ )); do
  ip link show dev awg0 >/dev/null 2>&1 && break
  sleep 0.3
done
ip link show dev awg0 >/dev/null 2>&1 || fail "интерфейс не появился после запуска"
timeout -k 2 15 awg setconf awg0 "$CONF" || fail "не удалось применить конфигурацию"
ip addr add "$SUBNET.1/24" dev awg0 || fail "не удалось назначить IPv4-адрес"
ip link set dev awg0 up mtu "$MTU" || fail "не удалось поднять интерфейс и применить MTU"
ensure_rule added_nat -A "${nat[@]}"
ensure_rule added_in -I "${forward_in[@]}"
ensure_rule added_out -I "${forward_out[@]}"
UP
}
write_awg_up > /usr/local/bin/awg-up.sh
chmod 755 /usr/local/bin/awg-up.sh

cat > /etc/systemd/system/awg-server.service <<'UNIT'
[Unit]
Description=AmneziaWG server awg0
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/awg-up.sh
ExecStop=/sbin/ip link del awg0

[Install]
WantedBy=multi-user.target
UNIT

echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-awg.conf
sysctl -q -p /etc/sysctl.d/99-awg.conf
P=$(awk -F'=' '/^ListenPort/{gsub(/ /,"",$2); print $2}' $ETC/server.conf)
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then ufw allow "$P/udp"; fi
systemctl daemon-reload
systemctl enable awg-server >/dev/null 2>&1
systemctl restart awg-server        # restart, а не enable --now: у oneshot-службы с RemainAfterExit повторный --now ничего не делает
echo
timeout -k 1 4 awg show awg0 | head -4 || true
ss -ulpn | grep ":$P " || echo "ВНИМАНИЕ: UDP $P пока не слушается: journalctl -u awg-server -n 20"
echo
echo "Конфиг для роутера: $OUT/client.conf (перенесите на роутер как /data/awg/backup.conf или main.conf)"
echo "Не забудьте открыть UDP $P в файрволе хостера, если он есть."
