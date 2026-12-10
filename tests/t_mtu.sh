#!/bin/bash
SRC=$(cd "${1:-$(dirname "$0")/../awg}" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export DD=$T/dd STUB=$T/stub AWG_RUN=$T/run AWG_SYSNET=$T/net
mkdir -p "$DD" "$STUB" "$AWG_RUN" "$AWG_SYSNET/awgmain" "$T/bin"
export PATH="$T/bin:$PATH"
printf 'MAIN=awgmain\nWANIF=eth3\n' > "$DD/awg.env"
printf '[Interface]\nAddress = 10.8.1.2/32\nMTU = 1380\nS4 = 17\n[Peer]\nEndpoint = 198.51.100.10:443\n' > "$T/original"
cat > "$DD/up.sh" <<'STUB'
#!/bin/bash
awk '/^MTU = / {print $3}' "$DD/main.conf" > "$AWG_SYSNET/awgmain/mtu"
STUB
cat > "$T/bin/ping" <<'STUB'
#!/bin/bash
iface=""; size=0
while [ $# -gt 1 ]; do
  case "$1" in
    -I) iface=$2; shift;;
    -s) size=$2; shift;;
  esac
  shift
done
if [ "$iface" = eth3 ]; then
  [ "$1" != 198.51.100.10 ] || [ ! -e "$STUB/no_endpoint" ] || exit 1
  [ "$size" -le 1472 ]; exit $?
fi
[ -f "$STUB/size_limited" ] && [ "$size" -le 56 ]
STUB
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
[ ! -e "$STUB/no_https" ] || { printf 000; exit 28; }
printf 301
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
chmod 755 "$DD/up.sh" "$T"/bin/*
apply(){ bash "$SRC/mtu.sh" awgmain --apply > "$T/log"; }
reset(){ cp "$T/original" "$DD/main.conf"; "$DD/up.sh"; }
fails=0
check(){ if "$@"; then printf '  OK   %s\n' "$label"; else printf '  FAIL %s\n' "$label"; cat "$T/log"; fails=$((fails+1)); fi; }

reset
label='ICMP молчит, HTTPS работает: MTU сохранён с отметкой о неопределённом размере'
check bash -c 'bash "$1/mtu.sh" awgmain --apply > "$2/log" && grep -q "MTU = 1420" "$DD/main.conf" && grep -q "полный размер не подтверждён" "$2/log"' _ "$SRC" "$T"

reset; touch "$STUB/size_limited"
label='малый ICMP проходит, полный нет: откат конфига и интерфейса'
check bash -c '! bash "$1/mtu.sh" awgmain --apply > "$2/log" && cmp -s "$2/original" "$DD/main.conf" && grep -qx 1380 "$AWG_SYSNET/awgmain/mtu"' _ "$SRC" "$T"
rm -f "$STUB/size_limited"

reset; touch "$STUB/no_https"
label='после перезапуска HTTPS недоступен: откат'
check bash -c '! bash "$1/mtu.sh" awgmain --apply > "$2/log" && cmp -s "$2/original" "$DD/main.conf" && grep -q "прежний конфиг возвращён" "$2/log"' _ "$SRC" "$T"
rm -f "$STUB/no_https"

reset; touch "$STUB/no_endpoint"
label='запасная цель измерения сама по себе не повышает MTU'
check apply
label='приближённый замер оставил исходный конфиг'
check cmp -s "$T/original" "$DD/main.conf"
echo "== mtu: ошибок $fails"
[ "$fails" = 0 ]
