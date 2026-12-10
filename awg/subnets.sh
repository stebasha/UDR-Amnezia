#!/bin/bash
# subnets.sh (служба awg-subnets): IPv4-подсети VPN-сервера роутера (WireGuard Server, Teleport и т.п.).
#   subnets.sh run      служба: каждые 5 с сверяет правила
#   subnets.sh apply    один проход
#   subnets.sh remove   убрать все правила и маршруты этой службы
#   subnets.sh check    проверка: OK / WARN / FAIL
#   subnets.sh status   правила и таблица PBR
# Для каждой подсети из EXTRA_SUBNETS (awg.env):
#   1) ip rule from <подсеть> lookup main suppress_prefixlength 0  (приоритет 6100): роутер, LAN и другие VPN-подсети остаются локальными;
#   2) ip rule from <подсеть> lookup <ТАБЛИЦА PBR> (6101); в режиме policy — только с меткой, оставленной awg-guard;
#   3) маршрут <подсеть> dev <интерфейс VPN-сервера> в таблице PBR: устройства LAN под PBR по-прежнему достают клиентов VPN-сервера.
# NAT на туннеле делает сторож. UniFi при перепровижнинге может стереть правила, поэтому служба сверяет их каждые 5 секунд.
iptables(){ command iptables -w 10 "$@"; }
DD=${DD:-/data/awg}
P_LOCAL=${SUBNET_PRIO_LOCAL:-6100}
P_PBR=${SUBNET_PRIO_PBR:-6101}
# Протоколы awg-subnets. Ядро считает fwmark 0/0 при удалении шаблоном, поэтому
# правило без марки и правило с маркой используют разные протоколы.
OWN_PROTO=98
OWN_POLICY_PROTO=97
load(){
  EXTRA_SUBNETS=""; EXTRA_SUBNETS_MODE=all; TABLE=""; MARK=""
  [ -r "$DD/awg.env" ] && . "$DD/awg.env"
  PBR_MATCH=(); MATCH_MARK=""
  [ "$EXTRA_SUBNETS_MODE" != policy ] || PBR_MATCH=(fwmark "$MARK")
  [ "$EXTRA_SUBNETS_MODE" != policy ] || MATCH_MARK=${MARK%/0xffffffff}
}
sub_iface(){  # собственный обратный маршрут не подтверждает наличие исходной VPN-подсети
  ip -4 -N route show table all to "$1" 2>/dev/null | awk -v own="$OWN_PROTO" -v src="$1" '
    $2 == "dev" && ($1 == src || $1 "/32" == src) {
      proto = ""; for (i=4; i<NF; i++) if ($i=="proto") {proto=$(i+1); break}
      if (proto == 2) {print $3; exit}
      if (proto != own && dev == "") dev=$3
    }
    END {if (proto != 2 && dev != "") print dev}'
}
probe_host(){ local a b c d; IFS=. read -r a b c d <<< "${1%/*}"; d=$((d+2)); [ "$d" -gt 254 ] && d=$((d-3)); echo "$a.$b.$c.$d"; }
# ip -N выводит числовые идентификаторы таблиц и протоколов, даже если UniFi меняет их имена.
parse_rule(){
  local from field value
  read -r rule_prio from rule_src field value rule_tail <<< "$1"
  [ "$from" = from ] && [[ $rule_src =~ ^[0-9.]+(/[0-9]+)?$ ]] || return 1
  [[ $rule_src == */* ]] || rule_src+=/32
  rule_mark=""
  if [ "$field" = fwmark ]; then
    rule_mark=${value%/0xffffffff}
    read -r field value rule_tail <<< "$rule_tail"
  fi
  [ "$field" = lookup ] || return 1
  rule_table=$value
  rule_proto=""
  if [[ " $rule_tail " =~ [[:space:]]proto[[:space:]]([0-9]+)[[:space:]] ]]; then
    rule_proto=${BASH_REMATCH[1]}
    rule_tail=${rule_tail%" proto $rule_proto"}
    [ "$rule_tail" != "proto $rule_proto" ] || rule_tail=""
  fi
  case "$rule_prio" in
    "$P_LOCAL:") [ "$rule_table" = 254 ] && [ -z "$rule_mark" ] && [ "$rule_tail" = "suppress_prefixlength 0" ];;
    "$P_PBR:") [[ $rule_table =~ ^[0-9]+$ ]] && [ -z "$rule_tail" ];;
    *) return 1;;
  esac
}
rule_in(){  # снимок, приоритет, подсеть, таблица
  local l rule_prio rule_src rule_mark rule_table rule_tail rule_proto
  while IFS= read -r l; do
    parse_rule "$l" || continue
    [ "$rule_prio" = "$2:" ] && [ "$rule_src" = "$3" ] && [ "$rule_table" = "$4" ] || continue
    [ "$4" = 254 ] || [ "$rule_mark" = "$MATCH_MARK" ] || continue
    return 0
  done <<< "$1"
  return 1
}
rule_owned(){
  if [ -n "$rule_mark" ]; then [ "$rule_proto" = "$OWN_POLICY_PROTO" ]
  else [ "$rule_proto" = "$OWN_PROTO" ]; fi
}
legacy_conflict(){
  local l rule_prio rule_src rule_mark rule_table rule_tail rule_proto
  while IFS= read -r l; do
    parse_rule "$l" || continue
    [ "$rule_prio" = "$P_PBR:" ] && [ "$rule_src" = "$2" ] || continue
    rule_owned && continue
    if [ "$rule_table" != "$TABLE" ] || [ "$rule_mark" != "$MATCH_MARK" ]; then return 0; fi
  done <<< "$1"
  return 1
}
cleanup_from(){
  local l rule_prio rule_src rule_mark rule_table rule_tail rule_proto key
  local -a selector
  local -A kept=()
  while IFS= read -r l; do
    parse_rule "$l" || continue
    rule_owned || continue
    key="$rule_prio $rule_src"
    if [[ " $EXTRA_SUBNETS " == *" $rule_src "* ]] && [ -z "${kept[$key]:-}" ] &&
       { [ "$rule_prio" = "$P_LOCAL:" ] || { [ "$rule_table" = "$TABLE" ] && [ "$rule_mark" = "$MATCH_MARK" ]; }; }; then
      kept[$key]=1
      continue
    fi
    selector=()
    [ -z "$rule_mark" ] || selector=(fwmark "$rule_mark")
    [ "$rule_prio" != "$P_LOCAL:" ] || selector=(suppress_prefixlength 0)
    ip -4 rule del from "$rule_src" "${selector[@]}" lookup "$rule_table" priority "${rule_prio%:}" proto "$rule_proto" 2>/dev/null || return 1
  done <<< "$1"
  return 0
}
cleanup_routes(){
  local routes s dev table l rule_prio rule_src rule_mark rule_table rule_tail rule_proto
  local -A legacy=()
  while IFS= read -r l; do
    parse_rule "$l" || continue
    [ "$rule_prio" != "$P_PBR:" ] || rule_owned || legacy["$rule_src:$rule_table"]=1
  done <<< "$1"
  routes=$(ip -4 -N route show table all proto "$OWN_PROTO") || return 1
  while read -r s dev table; do
    [ -n "$s" ] || continue
    [[ $s == */* ]] || s+=/32
    [[ " $EXTRA_SUBNETS " == *" $s "* && "$table" = "$TABLE" ]] && continue
    [ -z "${legacy[$s:$table]:-}" ] || continue
    ip -4 route del "$s" dev "$dev" proto "$OWN_PROTO" table "$table" 2>/dev/null || return 1
  done < <(awk '$1 ~ /^[0-9.]+(\/[0-9]+)?$/ && $2 == "dev" {
    for (i=4; i<NF; i++) if ($i=="table" && $(i+1) ~ /^[0-9]+$/ && $(i+1) != 253 && $(i+1) != 254 && $(i+1) != 255) {
      print $1, $3, $(i+1); break
    }
  }' <<< "$routes")
  return 0
}
ensure_return_route(){  # совпадающий маршрут годится, а при смене dev убираем только свой
  local s=$1 i=$2 snapshot=$3 dst field dev attributes old="" foreign=no
  while read -r dst field dev attributes; do
    [[ $dst == */* || -z "$dst" ]] || dst+=/32
    [ "$dst" = "$s" ] && [ "$field" = dev ] || continue
    [ "$dev" != "$i" ] || return 0
    if [[ " $attributes " == *" proto $OWN_PROTO "* ]]; then old=$dev
    else foreign=yes; fi
  done <<< "$snapshot"
  [ "$foreign" = no ] || return 1
  if [ -n "$old" ]; then
    ip -4 route del "$s" dev "$old" proto "$OWN_PROTO" table "$TABLE" 2>/dev/null || return 1
  fi
  ip -4 route add "$s" dev "$i" proto "$OWN_PROTO" table "$TABLE" 2>/dev/null && return 0
  if [ -n "$old" ]; then
    ip -4 route add "$s" dev "$old" proto "$OWN_PROTO" table "$TABLE" 2>/dev/null ||
      printf 'awg-subnets: не удалось восстановить маршрут %s через %s в таблице %s\n' "$s" "$old" "$TABLE" >&2
  fi
  return 1
}
apply_body(){
  load
  [ -n "$TABLE" ] && [ "$TABLE" != 0 ] || return 0
  local R RT s i mask proto=$OWN_PROTO
  if [ "$EXTRA_SUBNETS_MODE" = policy ]; then
    [ -n "$MARK" ] && [[ ! $MARK =~ ^(0x0+|0+)(/.*)?$ ]] || return 1
    proto=$OWN_POLICY_PROTO
  fi
  R=$(ip -4 -N rule show 2>/dev/null) || return 1
  for s in $EXTRA_SUBNETS; do
    # Старое немаркированное правило может быть чужим. Не меняем политику, пока оно конфликтует.
    legacy_conflict "$R" "$s" && return 1
  done
  [ -z "$EXTRA_SUBNETS" ] || RT=$(ip -4 -N route show table "$TABLE" 2>/dev/null)
  for s in $EXTRA_SUBNETS; do
    rule_in "$R" "$P_LOCAL" "$s" 254 || ip -4 rule add from "$s" lookup main suppress_prefixlength 0 priority "$P_LOCAL" proto "$OWN_PROTO" 2>/dev/null || return 1
    i=$(sub_iface "$s")
    [ -z "$i" ] || ensure_return_route "$s" "$i" "$RT" || return 1
    if ! rule_in "$R" "$P_PBR" "$s" "$TABLE"; then
      if [ "$EXTRA_SUBNETS_MODE" = policy ]; then
        mask=${MARK#*/}; [ "$mask" != "$MARK" ] || mask=0xffffffff
        iptables -t mangle -C PREROUTING -j AWG_DIRECT_POST 2>/dev/null || return 1
        iptables -t mangle -C AWG_DIRECT_POST -s "$s" -m mark --mark "0x0/$mask" -j MARK --set-xmark "$MARK" 2>/dev/null || return 1
      fi
      ip -4 rule add from "$s" "${PBR_MATCH[@]}" lookup "$TABLE" priority "$P_PBR" proto "$proto" 2>/dev/null || return 1
    fi
  done
  # Старый селектор удаляем только после установки нового, используя исходный снимок.
  cleanup_from "$R" && cleanup_routes "$R"
}
remove_body(){
  local R
  load
  EXTRA_SUBNETS=""
  R=$(ip -4 -N rule show) || return 1
  cleanup_from "$R" && cleanup_routes "$R"
}
locked(){  # сверка и явное удаление не меняют правила одновременно
  ( flock -w 30 9 && "$1" ) 9>"${AWG_RUN:-/run}/awg-subnets.lock"
}
check(){
  load
  local s i h out dev rc=0 R
  local -a probe_mark=()
  [ "$EXTRA_SUBNETS_MODE" != policy ] || probe_mark=(mark "${MARK%%/*}")
  R=$(ip -4 -N rule show) || return 1
  [ -n "$EXTRA_SUBNETS" ] || { echo "INFO   подсети не заданы"; return 0; }
  for s in $EXTRA_SUBNETS; do
    if rule_in "$R" "$P_LOCAL" "$s" 254; then echo "OK     $s: локальные адреса остаются локальными (правило $P_LOCAL)"
    else echo "FAIL   $s: нет правила $P_LOCAL (служба awg-subnets запущена?)"; rc=1; fi
    if legacy_conflict "$R" "$s"; then echo "FAIL   $s: правило $P_PBR без метки владельца конфликтует с настройками. Проверьте владельца через ip -4 rule show"; rc=1
    elif rule_in "$R" "$P_PBR" "$s" "$TABLE"; then echo "OK     $s: таблица PBR $TABLE (правило $P_PBR, режим $EXTRA_SUBNETS_MODE)"
    else echo "FAIL   $s: нет правила $P_PBR в таблицу $TABLE"; rc=1; fi
    i=$(sub_iface "$s")
    [ -n "$i" ] || echo "WARN   $s: сейчас нет интерфейса с этой подсетью (VPN-сервер выключен?)"
    h=$(probe_host "$s")
    out=$(ip -4 route get 1.1.1.1 from "$h" ${i:+iif $i} "${probe_mark[@]}" 2>&1 | head -n 1)
    dev=$(echo "$out" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    case "$dev" in
      awg*) echo "OK     $s: интернет через $dev"
            iptables -t nat -S POSTROUTING 2>/dev/null | grep -q -- "-o $dev -j MASQUERADE" || { echo "FAIL   нет NAT MASQUERADE на $dev (сторож не запущен?)"; rc=1; } ;;
      "")   if echo "$out" | grep -qiE 'unreachable|prohibit|blackhole'; then echo "OK     $s: туннели сейчас недоступны, трафик блокируется (без утечки в WAN)"
            else echo "WARN   $s: маршрут не определён (${out:-нет ответа})"; fi ;;
      *)    echo "FAIL   $s: интернет идёт через «$dev», а не через awg-туннель (сторож awg-failover ещё не положил маршрут?)"; rc=1 ;;
    esac
  done
  return $rc
}
case "${1:-run}" in
  run)    STOP=""; trap 'STOP=1' TERM INT       # сигнал — флажок (см. failover.sh)
          while [ -z "$STOP" ]; do locked apply_body; [ -z "$STOP" ] && { sleep 5 & wait $!; }; done; exit 0;;
  apply)  locked apply_body;;
  remove) locked remove_body;;
  check)  check;;
  status) load; ip -4 rule show | grep -E "^($P_LOCAL|$P_PBR):"; echo "-- таблица $TABLE:"; ip -4 route show table "$TABLE";;
  *)      echo "использование: $0 [run|apply|remove|check|status]"; exit 1;;
esac
