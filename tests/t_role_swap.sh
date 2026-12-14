#!/bin/bash
# Сторож и CLI на заглушках ip/curl/ping. Настройки и /run разнесены, как на роутере.
COMP=$(cd "$1" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
export DD=$T/dd STUB=$T/stub AWG_RUN=$T/run AWG_SYSNET=$T/stub/links
export FORCEF=$AWG_RUN/awg-force STATEF=$AWG_RUN/awg-state
export SIM=$T/sim BOOT_WAIT=0 AWG_NO_FWCHECK=1 INTERVAL=1 RECOVER_SEC=2
export PATH=$HERE/stubs:$PATH
mkdir -p "$DD/route.d" "$AWG_RUN" "$STUB"/{links,up,reject-route,reject-route6,v6}
cat > "$DD/awg.env" <<'ENV'
TABLE=178
MARK=0x6a0000/0x7e0000
MAIN=awgmain
BACKUP=awgbackup
TUNNELS_EXTRA=awgalt1
XRAY_TUNNELS=awgbackup
LEAK_V6=route
QUALITY=no
ENV
cat > "$DD/route.d/us.env" <<'ENV'
TABLE=179
MARK=0x6c0000/0x7e0000
TUNNELS="awgalt1 awgbackup"
ENV
for t in awgmain awgbackup awgalt1; do touch "$STUB/links/$t" "$STUB/up/$t"; done
touch "$STUB/v6/awgmain" "$STUB/v6/awgbackup"
printf 'test main AWG config\n' > "$DD/main.conf"
mkdir "$DD/xray"
printf 'test Xray config\n' > "$DD/xray/awgbackup.json"

fp=""; rp=""
stop_main(){ [ -z "$fp" ] || { kill -TERM "$fp"; wait "$fp"; fp=""; }; }
finish(){
  stop_main
  [ -z "$rp" ] || { kill -TERM "$rp"; wait "$rp"; }
  rm -rf "$T"
}
trap finish EXIT
start_main(){ bash "$COMP/failover.sh" > "$T/daemon" 2>&1 & fp=$!; }
await_state(){
  local i
  for ((i=0;i<80;i++)); do
    grep -Fxq "$1" "${2:-$STATEF}" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
ctl(){ bash "$COMP/awgctl.sh" "$@"; }
require(){
  local label=$1; shift
  if "$@"; then echo "  OK   $label"; else
    echo "  FAIL $label"
    cat "$T/daemon" "$STATEF" "$STUB/rt-178" 2>/dev/null
    exit 1
  fi
}
reject(){ ! "$@"; }

start_main
bash "$COMP/failover.sh" --route us > "$T/route" 2>&1 & rp=$!
require "старт на MAIN" await_state ACTIVE=awgmain
require "ручной выбор BACKUP" ctl switch backup
require "ручной выбор подтверждён" await_state FORCED=awgbackup
require "ручной выбор не меняет постоянные роли" test ! -e "$DD/awg-roles"
require "смена ролей при уже активном BACKUP" ctl swap
require "сохранён порядок новой пары" grep -Fxq "awgbackup awgmain" "$DD/awg-roles"
require "ручной выбор снят" await_state FORCED=
require "цепочка основного маршрута" await_state 'TUNNELS="awgbackup awgmain awgalt1"'
require "Kill Switch остался" grep -Fxq 'blackhole default metric 200' "$STUB/rt-178"
require "новый IPv6-маршрут" grep -Fxq 'default dev awgbackup metric 5' "$STUB/rt6-178"
require "защитный IPv6-маршрут остался" grep -Fxq 'unreachable default metric 200' "$STUB/rt6-178"
require "своя цепочка дополнительного маршрута" await_state 'TUNNELS="awgalt1 awgbackup"' "$STATEF-us"
require "отдельная таблица дополнительного маршрута" grep -Fxq 'default dev awgalt1 scope link metric 5' "$STUB/rt-179"
require "AWG сохранил конфиг" grep -Fxq 'test main AWG config' "$DD/main.conf"
require "Xray сохранил конфиг" grep -Fxq 'test Xray config' "$DD/xray/awgbackup.json"

stop_main
start_main
require "новый MAIN после рестарта без ручного выбора" await_state ACTIVE=awgbackup
require "псевдоним backup следует ролям" ctl switch backup
require "старый MAIN выбран вручную" await_state FORCED=awgmain
require "повторное включение авто" ctl auto
require "автовозврат на новый MAIN" await_state ACTIVE=awgbackup
require "псевдоним main следует ролям" ctl switch main
require "выбор активного канала подтверждает pin" await_state FORCED=awgbackup

rm -f "$STUB/up/awgmain" "$AWG_RUN/awg-chk-awgmain"
require "недоступный будущий MAIN отклонён" reject ctl swap
require "отказ оставляет активный канал и pin" await_state FORCED=awgbackup
touch "$STUB/up/awgmain" "$STUB/reject-route/awgmain"
require "ошибка ядра при установке маршрута" reject ctl swap
require "возвращён прежний IPv4-маршрут" grep -Fxq 'default dev awgbackup scope link metric 5' "$STUB/rt-178"
rm "$STUB/reject-route/awgmain"
touch "$STUB/reject-route6/awgmain"
require "ошибка ядра при установке IPv6-маршрута" reject ctl swap
require "возвращён прежний IPv6-маршрут" grep -Fxq 'default dev awgbackup metric 5' "$STUB/rt6-178"
rm "$STUB/reject-route6/awgmain"
mv "$DD/awg-roles" "$DD/saved-roles"
mkdir "$DD/awg-roles"
require "ошибка записи ролей" reject ctl swap
require "ошибка записи возвращает ручной выбор" grep -Fxq awgbackup "$FORCEF"
require "ошибка записи возвращает прежний маршрут" grep -Fxq 'default dev awgbackup scope link metric 5' "$STUB/rt-178"
rmdir "$DD/awg-roles"
mv "$DD/saved-roles" "$DD/awg-roles"
require "журнал успешной смены ролей" grep -q '|role-swap|' "$DD/events.log"
require "журнал отказа" grep -q '|operation-failed|' "$DD/events.log"

(
  flock -n 9 || exit 1
  require "переключения сериализованы" reject ctl swap
) 9>"$FORCEF.operation.lock" || exit 1
require "исключён shell-ввод" reject ctl switch 'awgmain;false'
printf 'OldReq %s swap\n' "$(( $(date +%s) - 1 ))" > "$FORCEF.operation"
for ((i=0;i<80;i++)); do
  # Сторож удаляет входной файл сразу, а ответ пишет после освобождения замка.
  grep -q '^OldReq 1 ' "$FORCEF.operation.result" 2>/dev/null && break
  sleep 0.1
done
require "устаревший запрос обработан" grep -q '^OldReq 1 ' "$FORCEF.operation.result"
require "просроченная команда не меняет роли" grep -Fxq 'awgbackup awgmain' "$DD/awg-roles"
require "повторная смена возвращает исходные роли" ctl swap
require "исходная пара снова приоритетна" await_state 'TUNNELS="awgmain awgbackup awgalt1"'

require "ручной выбор перед перестановкой резервов" ctl switch backup
require "BACKUP ↔ ALT с проверкой исходного порядка" ctl swap awgbackup awgalt1 awgmain awgbackup awgalt1
require "порядок резервов сохранён" grep -Fxq "awgmain awgalt1 awgbackup" "$DD/awg-roles"
require "активный канал сохранился после смены его позиции" await_state ACTIVE=awgbackup
require "ручной выбор сохранился" await_state FORCED=awgbackup
require "перестановка резервов не меняет маршрут" grep -Fxq 'default dev awgbackup scope link metric 5' "$STUB/rt-178"
require "устаревшая перестановка отклонена" reject ctl swap awgbackup awgalt1 awgmain awgbackup awgalt1
require "одинаковые интерфейсы отклонены" reject ctl swap awgmain awgmain
require "неизвестный интерфейс отклонён" reject ctl swap awgmain awgalt9
stop_main
touch "$STUB/links/awgalt2" "$STUB/up/awgalt2"
printf 'TUNNELS_EXTRA="awgalt1 awgalt2"\n' >> "$DD/awg.env"
start_main
require "после рестарта новый ALT добавлен в конец" await_state 'TUNNELS="awgmain awgalt1 awgbackup awgalt2"'
require "сортировка ALT" ctl reorder awgmain awgalt1 awgalt2 awgbackup awgmain awgalt1 awgbackup awgalt2
require "сортировка сохранила pin" await_state FORCED=awgbackup
require "сортировка не меняет состав" reject ctl reorder awgmain awgalt1 awgalt2 awgalt2 awgmain awgalt1 awgalt2 awgbackup
require "сортировка не меняет MAIN" reject ctl reorder awgalt1 awgmain awgalt2 awgbackup awgmain awgalt1 awgalt2 awgbackup
require "ALT ↔ MAIN" ctl swap awgalt2 awgmain
require "порядок с новым MAIN" await_state 'TUNNELS="awgalt2 awgalt1 awgmain awgbackup"'
require "активен новый MAIN" await_state ACTIVE=awgalt2
require "смена MAIN сняла pin" await_state FORCED=
require "дополнительный маршрут не изменился" await_state 'TUNNELS="awgalt1 awgbackup"' "$STATEF-us"
stop_main
printf 'TUNNELS_EXTRA=awgalt1\n' >> "$DD/awg.env"
start_main
require "после удаления ALT сохраняется относительный порядок" await_state 'TUNNELS="awgalt1 awgmain awgbackup"'
stop_main
printf 'ROUTE_ONLY=awgbackup\n' >> "$DD/awg.env"
start_main
require "основная цепочка без ROUTE_ONLY" await_state 'TUNNELS="awgmain awgalt1"'
require "BACKUP, выделенный отдельному маршруту, отклонён" reject ctl swap
require "явная перестановка с ROUTE_ONLY отклонена" reject ctl swap awgmain awgbackup
