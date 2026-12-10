#!/bin/bash
set -euo pipefail

SRC=$(cd "${1:-$(dirname "$0")/../awg}" && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export DD=$T/data SYSD=$T/system AWG_RUN=$T/run BASHRC=$T/bashrc AWG_BINDIR=$T/commands
export FW_SETTLE=0 RESTORE_CALLS=$T/calls
mkdir -p "$DD" "$AWG_RUN" "$T/bin" "$AWG_BINDIR"
printf 'awg-failover\nawg-web\n' > "$DD/.units"
touch "$DD/awg-failover.service" "$DD/awg-web.service" "$RESTORE_CALLS"

cat > "$T/bin/ubnt-device-info" <<'STUB'
#!/bin/bash
printf '%s\n' "${FWVER:-1}"
STUB
cat > "$T/bin/dpkg-query" <<'STUB'
#!/bin/bash
printf '1\n'
STUB
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$RESTORE_CALLS"
[ "$*" != "${SYSTEMCTL_FAILURE:-}" ]
STUB
cat > "$DD/selftest.sh" <<'STUB'
#!/bin/bash
echo selftest >> "$RESTORE_CALLS"
printf '\033[1m%s\033[0m\n' "${REPORT:-Итог: OK: 2   WARN: 1   FAIL: 0}"
exit "${SELFTEST_RC:-0}"
STUB
chmod +x "$T/bin/"* "$DD/selftest.sh"
export PATH="$T/bin:$PATH"

restore(){ bash "$SRC/awg-restore.sh" "$@"; }
check(){
  local description=$1
  shift
  if "$@"; then printf '  OK   %s\n' "$description"; else printf '  FAIL %s\n' "$description"; exit 1; fi
}
fails(){ ! "$@"; }
version(){ grep -qx "os=$1 net=1" "$DD/.fwver"; }
has_call(){ grep -qxF "$1" "$RESTORE_CALLS"; }

check "сбой копирования на первом запуске" fails restore --if-needed
check "нет отметки версии после сбоя копирования" test ! -e "$DD/.fwver"
check "при сбое копирования нет операций systemctl" test ! -s "$RESTORE_CALLS"
mkdir -p "$SYSD"
export SYSTEMCTL_FAILURE=daemon-reload
check "первое восстановление прерывается после копирования при ошибке systemd" fails restore --if-needed
check "незавершённое восстановление сохраняет отметку для повторного запуска" test -e "$DD/.restore-pending"
unset SYSTEMCTL_FAILURE
check "первое восстановление с рабочим каталогом юнитов" restore --if-needed
check "после успешного восстановления отметка убрана" test ! -e "$DD/.restore-pending"
check "первая версия зафиксирована" version 1
check "первичная установка обходится без самопроверки прошивки" fails has_call selftest

export FWVER=2
: > "$RESTORE_CALLS"
export SYSTEMCTL_FAILURE=daemon-reload
check "ошибка daemon-reload" fails restore --fw-check
check "версии не обновлены после ошибки daemon-reload" version 1
check "запуск юнитов после ошибки daemon-reload не выполняется" fails has_call 'enable --now awg-failover'

export SYSTEMCTL_FAILURE='enable --now awg-failover'
check "ошибка запуска службы" fails restore --fw-check
check "другая служба получает попытку запуска" has_call 'enable --now awg-web'
check "нет самопроверки, пока ожидаемые службы не запущены" fails has_call selftest
check "версии не обновлены после ошибки запуска службы" version 1
unset SYSTEMCTL_FAILURE

export SELFTEST_RC=124
check "таймаут самопроверки даже при строке об успехе" fails restore --fw-check
check "версии не обновлены после таймаута" version 1
unset SELFTEST_RC
export REPORT='Итог: OK: 1   WARN: 0   FAIL: 1'
check "ненулевое число FAIL даже при нулевом коде самопроверки" fails restore --fw-check
export REPORT='самопроверка прервана'
check "нет итоговой строки при нулевом коде самопроверки" fails restore --fw-check
check "нет отметки события после неудачной самопроверки" test ! -s "$DD/events.log"
unset REPORT

check "повтор успешно восстанавливает прошивку" restore --fw-check
check "версия зафиксирована после успешной самопроверки" version 2
check "событие содержит итог успешной самопроверки" grep -q 'самопроверка: OK: 2   WARN: 1   FAIL: 0' "$DD/events.log"
: > "$RESTORE_CALLS"
check "повтор с той же версией проходит" restore --fw-check
check "повтор с той же версией не запускает юниты и самопроверку" test ! -s "$RESTORE_CALLS"
