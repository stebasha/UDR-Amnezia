#!/bin/bash
# shellcheck disable=SC2034  # параметры читают функции из failover.sh
# Запускать через sudo unshare --net bash tests/t_netns.sh: маршруты меняются только в новом namespace.
set -euo pipefail
if [ "$(readlink /proc/self/ns/net)" = "$(readlink /proc/1/ns/net)" ]; then
  echo "Тест требует отдельный network namespace" >&2
  exit 1
fi

H=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1090
source <(sed -n '/^route_ok(){/,/^}/p; /^set_active(){/,/^}/p' "$H/../awg/failover.sh")
TABLE=178
METRIC=5
V6=0
TUNS=(awgmain awgbackup)
link_up(){ ip link show dev "$1" >/dev/null 2>&1; }
has_v6(){ ip -6 addr show dev "$1" scope global | grep -q inet6; }

ip link add awgmain type dummy
ip link add awgbackup type dummy
ip link set awgmain up
ip link set awgbackup up
ip -4 rule add priority 32504 fwmark 0x6a0000/0x7e0000 lookup "$TABLE"
ip -4 rule add priority 32505 fwmark 0x6c0000/0x7e0000 lookup 179
ip -4 route add blackhole default metric 201 table 179

selected(){ ip -4 route get 198.51.100.1 mark 0x6a0000 | grep -Fq "dev $1 "; }
set_active 0 || exit 1
selected awgmain
set_active 1 || exit 1
selected awgbackup
set_active 0 || exit 1
selected awgmain
ip link del awgmain
ip link del awgbackup
ip -4 route show table "$TABLE" | grep -Eq '^blackhole default .*metric 200'
if ip -4 route get 198.51.100.1 mark 0x6a0000 >/dev/null 2>&1; then
  echo "PBR разрешила маршрут без VPN" >&2
  exit 1
fi
ip -4 rule show | grep -Eq '^32505:.*lookup 179'
ip -4 route show table 179 | grep -Eq '^blackhole default .*metric 201'
echo "netns: Main → Backup → Main, оба VPN недоступны, соседняя таблица сохранена"
