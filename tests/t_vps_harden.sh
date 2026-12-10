#!/bin/bash
# Изолированная проверка замены SSH drop-in без системных служб и сети.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# shellcheck disable=SC1090,SC2317
source <(sed -n '/^reload_ssh(){/,/^}/p; /^apply_ssh_dropin() (/,/^)/p' "$ROOT/server/vps-harden.sh")

DROP=$T/sshd_config.d/00-awg-hardening.conf
mkdir -p "$(dirname "$DROP")"
printf 'PasswordAuthentication yes\n# existing drop-in\n' >"$T/prior"

sshd(){
  case "$1" in
    -t) [ "$scenario" != syntax_error ] ;;
    -T)
      printf 'passwordauthentication no\n'
      if [ "$scenario" = effective_error ]; then
        printf 'kbdinteractiveauthentication yes\n'
      else
        printf 'kbdinteractiveauthentication no\n'
      fi ;;
    *) return 1 ;;
  esac
}

systemctl(){
  local state
  if grep -Fqx 'PasswordAuthentication no' "$DROP" 2>/dev/null; then state=new
  elif [ -e "$DROP" ]; then state=old
  else state=absent
  fi
  printf '%s %s\n' "$*" "$state" >>"$T/reloads"
  case "$scenario:$state:$2" in
    reload_error:new:*|fallback:new:ssh|rollback_error:*) return 1 ;;
    *) return 0 ;;
  esac
}

for scenario in syntax_error effective_error reload_error rollback_error; do
  cp -p "$T/prior" "$DROP"
  : >"$T/reloads"
  if apply_ssh_dropin "$DROP" >"$T/output" 2>&1; then
    echo "Ошибка: сценарий $scenario вернул успех" >&2
    exit 1
  fi
  if grep -q '^OK ' "$T/output"; then
    echo "Ошибка: сценарий $scenario сообщил об успехе" >&2
    exit 1
  fi
  cmp -s "$T/prior" "$DROP"
  case "$scenario" in
    syntax_error|effective_error) [ ! -s "$T/reloads" ] ;;
    reload_error|rollback_error)
      grep -Fxq 'reload ssh new' "$T/reloads"
      grep -Fxq 'reload sshd new' "$T/reloads"
      grep -Fxq 'reload ssh old' "$T/reloads" ;;
  esac
  if [ "$scenario" = rollback_error ]; then
    grep -Fq 'файл SSH возвращён, но повторный reload не удался' "$T/output"
  fi
done

rm -f -- "$DROP"
: >"$T/reloads"
scenario=reload_error
if apply_ssh_dropin "$DROP" >"$T/output" 2>&1; then
  echo "Ошибка: неуспешный reload с новым файлом вернул успех" >&2
  exit 1
fi
[ ! -e "$DROP" ]
grep -Fxq 'reload ssh absent' "$T/reloads"

: >"$T/reloads"
scenario=fallback
apply_ssh_dropin "$DROP" >"$T/output"
grep -q '^OK ' "$T/output"
grep -Fxq 'reload sshd new' "$T/reloads"
grep -Fxq 'PasswordAuthentication no' "$DROP"
[ -z "$(find "$(dirname "$DROP")" -maxdepth 1 -type d -name '.awg-hardening.*' -print)" ]
echo "vps-harden: проверка sshd, rollback файла и reload, fallback на sshd"
