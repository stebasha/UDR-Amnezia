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
source <(sed -n '/^route_ok(){/,/^}/p; /^set_active(){/,/^}/p; /^pbr_rule_status(){/,/^}/p' "$H/../awg/failover.sh")
TABLE=178
METRIC=5
V6=0
TUNS=(awgmain awgbackup)
link_up(){ ip link show dev "$1" >/dev/null 2>&1; }
has_v6(){ ip -6 addr show dev "$1" scope global | grep inet6 >/dev/null; }

ip link add awgmain type dummy
ip link add awgbackup type dummy
ip link set awgmain up
ip link set awgbackup up
ip -4 rule add priority 32504 fwmark 0x6a0000/0x7e0000 lookup "$TABLE"
ip -4 rule add priority 32505 fwmark 0x6c0000/0x7e0000 lookup 179
ip -4 route add blackhole default metric 201 table 179
MARK=0x6a0000/0x7e0000
PRIO=32504
pbr_rule_status "$(ip -4 rule show)"
ip -4 rule add priority 32503 fwmark 0x600000/0x700000 lookup 179
rule_status=0
pbr_rule_status "$(ip -4 rule show)" || rule_status=$?
[ "$rule_status" = 2 ]
ip -4 rule del priority 32503 fwmark 0x600000/0x700000 lookup 179

selected(){ ip -4 route get 198.51.100.1 mark 0x6a0000 | grep -F "dev $1 " >/dev/null; }
set_active 0 || exit 1
selected awgmain
set_active 1 || exit 1
selected awgbackup
set_active 0 || exit 1
selected awgmain
ip link del awgmain
ip link del awgbackup
ip -4 route show table "$TABLE" | grep -E '^blackhole default .*metric 200' >/dev/null
if ip -4 route get 198.51.100.1 mark 0x6a0000 >/dev/null 2>&1; then
  echo "PBR разрешила маршрут без VPN" >&2
  exit 1
fi
ip -4 rule show | grep -E '^32505:.*lookup 179' >/dev/null
ip -4 route show table 179 | grep -E '^blackhole default .*metric 201' >/dev/null
echo "netns: Main → Backup → Main, оба VPN недоступны, соседняя таблица сохранена"

temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
export DD=$temp AWG_RUN=$temp
printf 'TABLE=178\nEXTRA_SUBNETS="192.0.2.0/24"\n' > "$DD/awg.env"
ip link add wgsrv1 type dummy
ip link set wgsrv1 up
ip -4 addr add 192.0.2.1/24 dev wgsrv1
ip -4 rule add from 203.0.113.0/24 lookup 179 priority 6101
bash "$H/../awg/subnets.sh" apply
ip -4 -N rule show | grep -E '^6101:.*from 192\.0\.2\.0/24 lookup 178 proto 98' >/dev/null
ip -4 -N route show table 178 | grep -E '^192\.0\.2\.0/24 dev wgsrv1 .*proto 98' >/dev/null
ip link add wgsrv2 type dummy
ip link set wgsrv2 up
ip -4 addr del 192.0.2.1/24 dev wgsrv1
ip -4 addr add 192.0.2.1/24 dev wgsrv2
bash "$H/../awg/subnets.sh" apply
ip -4 -N route show table 178 | grep -E '^192\.0\.2\.0/24 dev wgsrv2 .*proto 98' >/dev/null
bash "$H/../awg/subnets.sh" remove
if ip -4 -N rule show | grep -E '^6101:.*from 192\.0\.2\.0/24' >/dev/null; then exit 1; fi
if ip -4 -N route show table 178 | grep -E '^192\.0\.2\.0/24 ' >/dev/null; then exit 1; fi
ip -4 rule show | grep -E '^6101:.*from 203\.0\.113\.0/24 lookup 179' >/dev/null
echo "netns: subnets переносит свой маршрут, удаляет своё правило и сохраняет чужой приоритет 6101"
