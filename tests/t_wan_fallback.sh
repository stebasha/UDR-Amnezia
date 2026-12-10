#!/bin/bash
# Падение всех каналов, восстановление, отсутствие WAN и отказ от аварийного режима.
SRC=$(cd "$1" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
export DD=$T/dd STUB=$T/stub AWG_RUN=$T/run AWG_SYSNET=$T/stub/links
export FORCEF=$AWG_RUN/awg-force STATEF=$AWG_RUN/awg-state
export PATH=$HERE/stubs:$PATH BOOT_WAIT=0 AWG_NO_FWCHECK=1 INTERVAL=1 SIM=$T/sim
mkdir -p "$DD" "$AWG_RUN" "$STUB"/{links,up,v6}
cat > "$DD/awg.env" <<'ENV'
TABLE=178
MARK=0x6a0000/0x7e0000
MAIN=awgmain
BACKUP=awgbackup
FAIL_MAX=2
QUALITY=no
LEAK_V6=route
ENV
for t in awgmain awgbackup; do touch "$STUB/links/$t" "$STUB/up/$t" "$STUB/v6/$t"; done
touch "$STUB/wan"
pid=""
stop(){ [ -z "$pid" ] || { kill -TERM "$pid"; wait "$pid"; pid=""; }; }
finish(){ stop; rm -rf "$T"; }
trap finish EXIT
start(){ bash "$SRC/failover.sh" > "$T/daemon" 2>&1 & pid=$!; }
await_value(){
  for ((i=0;i<100;i++)); do
    grep -Fxq "$1" "$STATEF" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
require(){
  local label=$1; shift
  if "$@"; then echo "  OK   $label"; else echo "  FAIL $label"; cat "$T/daemon" "$STATEF" "$STUB/rt-178" 2>/dev/null; exit 1; fi
}
reject(){ ! "$@"; }
start
require 'старт через основной VPN' await_value ACTIVE=awgmain
rm -f "$STUB/up/awgmain" "$AWG_RUN/awg-chk-awgmain"
require 'пока резервный VPN работает, WAN не включается' await_value ACTIVE=awgbackup
require 'нет аварийного WAN при работающем резерве' grep -Fxq WAN_FALLBACK=0 "$STATEF"
rm -f "$STUB/up/awgbackup" "$AWG_RUN/awg-chk-awgbackup"
require 'после отказа обоих каналов активен WAN' await_value WAN_FALLBACK=1
require 'IPv4 использует WAN из отдельной таблицы UniFi' grep -Fxq 'default via 192.0.2.1 dev eth3 proto 99 metric 190' "$STUB/rt-178"
require 'IPv6 использует WAN из отдельной таблицы UniFi' grep -Fxq 'default via fe80::1 dev eth3 proto 99 metric 190' "$STUB/rt6-178"
require 'резервный blackhole остаётся' grep -Fxq 'blackhole default metric 200' "$STUB/rt-178"
require 'мёртвые туннели не перехватывают WAN' reject grep -q '^default dev awg' "$STUB/rt-178"
require 'в журнале есть аварийный выход' grep -q '|wan|' "$DD/events.log"
touch "$STUB/up/awgmain"
require 'автоматический возврат на восстановленный VPN' await_value ACTIVE=awgmain
require 'правило WAN удалено' reject grep -q 'metric 190' "$STUB/rt-178"
require 'правило WAN IPv6 удалено' reject grep -q 'metric 190' "$STUB/rt6-178"
require 'в журнале есть возврат' grep -q '|wan-return|' "$DD/events.log"
rm -f "$STUB/up/awgmain" "$STUB/wan" "$AWG_RUN/awg-chk-awgmain"
stop; start
require 'при отсутствии WAN регистрируется отказ туннелей' await_value WAN_FALLBACK=0
for ((i=0;i<80;i++)); do grep -q 'все туннели не отвечают' "$T/daemon" && break; sleep 0.1; done
require 'без обычного WAN не объявляем аварийный режим' grep -Fxq WAN_FALLBACK=0 "$STATEF"
touch "$STUB/wan"
require 'при возвращении WAN без VPN запускается аварийный режим' await_value WAN_FALLBACK=1
stop
require 'после остановки аварийный маршрут удалён' reject grep -q 'metric 190' "$STUB/rt-178"
printf 'WAN_FALLBACK=1\n' > "$STATEF"
bash "$SRC/failover.sh" cleanup
require 'ExecStopPost очищает устаревший признак аварии' test ! -f "$STATEF"
printf 'FAILOVER_WAN=no\n' >> "$DD/awg.env"
start
for ((i=0;i<80;i++)); do grep -q 'все туннели не отвечают' "$T/daemon" && break; sleep 0.1; done
require 'при выключенной опции остаётся блокировка' grep -Fxq WAN_FALLBACK=0 "$STATEF"
require 'при выключенной опции нет WAN-маршрута' reject grep -q 'metric 190' "$STUB/rt-178"
