#!/bin/bash
# Изолированная проверка резервной установки Go. apt, snap и сеть не вызываются.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
GO_FALLBACK=1.25.14
fixture_archive=go$GO_FALLBACK.linux-amd64.tar.gz
mkdir -p "$T/fixture/go/bin"
printf '#!/bin/sh\nexit 0\n' >"$T/fixture/go/bin/go"
chmod 755 "$T/fixture/go/bin/go"
tar -C "$T/fixture" -czf "$T/$fixture_archive" go
fixture_sha=$(sha256sum "$T/$fixture_archive")
fixture_sha=${fixture_sha%% *}

curl(){
  local url="" out=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      https://*) url=$1 ;;
      -o) shift; out=$1 ;;
    esac
    shift
  done
  case "$url" in
    "https://dl.google.com/go/$fixture_archive.sha256") printf '%s\n' "$fixture_sha" ;;
    "https://go.dev/dl/$fixture_archive")
      if [ "$scenario" = corrupt ]; then
        printf 'corrupt archive\n' >"$out"
      else
        cp "$T/$fixture_archive" "$out"
      fi ;;
    *) return 1 ;;
  esac
}

mv(){
  if [ "$scenario" = move_error ] && [[ ${3:-} == */.awg-go.*/go ]]; then
    return 1
  fi
  command mv "$@"
}

for script in awg-build-router.sh awg-server-build.sh; do
  # shellcheck disable=SC1090
  source <(sed -n '/^install_fallback_go() (/,/^) 9>/p' "$ROOT/server/$script")
  prefix="$T/$script"
  mkdir -p "$prefix/go"
  touch "$prefix/go/old"
  for scenario in corrupt move_error; do
    if install_fallback_go amd64 "$prefix"; then
      echo "Ошибка: $script принял сценарий $scenario" >&2
      exit 1
    fi
    [ -f "$prefix/go/old" ]
    [ -z "$(find "$prefix" -maxdepth 1 -name '.awg-go.*' ! -name '.awg-go.lock' -print)" ]
  done
  scenario=ok
  install_fallback_go amd64 "$prefix"
  [ -x "$prefix/go/bin/go" ]
  [ ! -e "$prefix/go/old" ]
  [ -z "$(find "$prefix" -maxdepth 1 -name '.awg-go.*' ! -name '.awg-go.lock' -print)" ]
  echo "$script: SHA-256, откат при отказе публикации и успешная установка подтверждены"
done
