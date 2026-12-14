#!/bin/bash
set -euo pipefail

SRC=$(cd "${1:-$(dirname "$0")/../awg}" && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export STATE=$T/state AWG_RUN=$T/run
mkdir -p "$STATE" "$AWG_RUN" "$T/bin"
# shellcheck disable=SC2034  # параметры читаются в генераторе
ETC=$T/config SUBNET=10.10.1 MTU=1380
# Рендерим только генератор. Сам установщик с системными путями не запускается.
# shellcheck disable=SC1090,SC2034
source <(sed -n '/^write_awg_up(){/,/^write_awg_up > /{ /^write_awg_up > /d; p; }' "$SRC/../server/awg-server-setup.sh")
write_awg_up > "$T/awg-up.sh"
bash -n "$T/awg-up.sh"

cat > "$T/bin/ip" <<'STUB'
#!/bin/bash
case "$*" in
  '-4 route show default')
    [ "${FAIL:-}" != wan ] || exit 1
    echo 'default dev eth0 scope link';;
  '-o link show')
    [ "${FAIL:-}" != inspect ] || exit 2
    if [ -f "$STATE/up" ]; then
      echo '10: awg0: <POINTOPOINT,UP,LOWER_UP> mtu 1380'
    elif [ -f "$STATE/link" ]; then
      echo '10: awg0: <POINTOPOINT> mtu 1380'
    fi;;
  'link show dev awg0')
    [ -f "$STATE/link" ] || exit 1
    if [ -f "$STATE/up" ]; then echo '10: awg0: <POINTOPOINT,UP,LOWER_UP> mtu 1380'; fi;;
  '-4 -o addr show dev awg0') [ ! -f "$STATE/addr" ] || echo '10: awg0 inet 10.10.1.1/24 scope global awg0';;
  'addr add 10.10.1.1/24 dev awg0') [ "${FAIL:-}" != addr ] && touch "$STATE/addr";;
  'link set dev awg0 up mtu 1380') [ "${FAIL:-}" != mtu ] && touch "$STATE/up";;
  'link del dev awg0') rm -f -- "$STATE/link" "$STATE/addr" "$STATE/up" "$STATE/config";;
  *) exit 2;;
esac
STUB
cat > "$T/bin/awg" <<'STUB'
#!/bin/bash
case "$1" in
  setconf) [ "${FAIL:-}" != setconf ] && touch "$STATE/config";;
  show) [ -f "$STATE/config" ] && echo 51823;;
  *) exit 2;;
esac
STUB
cat > "$T/bin/amneziawg-go" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$STATE/starts"
case "${FAIL:-}" in
  no_link) exit 0;;
  launch) touch "$STATE/link"; exit 1;;
  *) touch "$STATE/link";;
esac
STUB
cat > "$T/bin/iptables" <<'STUB'
#!/bin/bash
case "${*:6}" in
  'POSTROUTING -s 10.10.1.0/24 -o eth0 -j MASQUERADE') id=nat;;
  'FORWARD -i awg0 -j ACCEPT') id=in;;
  'FORWARD -o awg0 -j ACCEPT') id=out;;
  *) exit 2;;
esac
printf '%s %s\n' "$5" "$id" >> "$STATE/iptables"
case "$5" in
  -C) [ "${FAIL:-}" != check ] || exit 2; [ -f "$STATE/$id" ];;
  -A|-I) [ "${FAIL:-}" != "$id" ] && touch "$STATE/$id";;
  -D) rm -f -- "$STATE/$id";;
  *) exit 2;;
esac
STUB
printf '#!/bin/bash\nexit 0\n' > "$T/bin/sleep"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

reset(){ rm -f -- "${STATE:?}/"*; }
run(){ bash "$T/awg-up.sh" > "$T/out.log" 2>&1; }
fails(){ ! run; }
check(){
  local description=$1
  shift
  if "$@"; then printf '  OK   %s\n' "$description"; else
    printf '  FAIL %s\n' "$description"
    cat "$T/out.log"
    exit 1
  fi
}
clean_link(){ [ ! -e "$STATE/link" ]; }
no_firewall(){ [ ! -e "$STATE/iptables" ]; }
no_nat_delete(){ ! grep -Fxq -- '-D nat' "$STATE/iptables"; }

for step in launch no_link setconf addr mtu; do
  reset
  FAIL=$step check "ошибка $step останавливает запуск" fails
  check "после $step нет своего интерфейса" clean_link
  check "после $step правила не менялись" no_firewall
done

reset
FAIL=wan check "без WAN-маршрута сервис не стартует" fails
check "без WAN-маршрута amneziawg-go не вызван" test ! -e "$STATE/starts"

reset
touch "$STATE/nat"
FAIL=out check "сбой последнего правила возвращает ошибку" fails
check "прежний NAT сохранён" test -e "$STATE/nat"
check "новое входящее правило откачено" test ! -e "$STATE/in"
check "NAT не удалялся" no_nat_delete
check "новый интерфейс откачен" clean_link

reset
FAIL=in check "сбой первого FORWARD возвращает ошибку" fails
check "NAT, установленный этой попыткой, удалён" test ! -e "$STATE/nat"
check "откат удаления нового NAT выполнен" grep -Fxq -- '-D nat' "$STATE/iptables"
check "новый интерфейс откачен вместе с NAT" clean_link

reset
FAIL=check check "ошибка проверки правила возвращает ненулевой статус" fails
check "при ошибке проверки нет попытки вставки" test "$(cat "$STATE/iptables")" = '-C nat'
check "новый интерфейс удалён при ошибке проверки" clean_link

reset
touch "$STATE/link"
check "предсуществующий неготовый интерфейс не засчитывается как успех" fails
check "предсуществующий интерфейс оставлен" test -e "$STATE/link"
check "предсуществующий интерфейс не переоткрыт" test ! -e "$STATE/starts"
check "правила предсуществующего интерфейса не менялись" no_firewall
FAIL=inspect check "ошибка чтения списка интерфейсов останавливает запуск" fails
check "после ошибки чтения предсуществующий интерфейс оставлен" test -e "$STATE/link"
check "после ошибки чтения amneziawg-go не вызван" test ! -e "$STATE/starts"

reset
check "полная настройка завершилась успешно" run
check "повторный запуск в рабочем состоянии идемпотентен" run
check "процесс amneziawg-go запущен один раз" test "$(wc -l < "$STATE/starts")" -eq 1
check "вставлены ровно три правила" test "$(grep -cE '^-[AI] ' "$STATE/iptables")" -eq 3
