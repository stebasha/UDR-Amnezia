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
load(){
  EXTRA_SUBNETS=""; EXTRA_SUBNETS_MODE=all; TABLE=""; MARK=""
  [ -r "$DD/awg.env" ] && . "$DD/awg.env"
  PBR_MATCH=()
  [ "$EXTRA_SUBNETS_MODE" != policy ] || PBR_MATCH=(fwmark "$MARK")
}
sub_iface(){ ip -4 route show table all to "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }
probe_host(){ local a b c d; IFS=. read -r a b c d <<< "${1%/*}"; d=$((d+2)); [ "$d" -gt 254 ] && d=$((d-3)); echo "$a.$b.$c.$d"; }
# Входной снимок ip rule. Для удаления используем точные селекторы, чтобы не снять новое правило при смене режима.
parse_rule(){
  local from field value
  read -r rule_prio from rule_src field value rule_tail <<< "$1"
  [ "$from" = from ] || return 1
  rule_mark=""
  if [ "$field" = fwmark ]; then
    rule_mark=$value
    read -r field value rule_tail <<< "$rule_tail"
  fi
  [ "$field" = lookup ] || return 1
  rule_table=${value%%.*}
  case "$rule_prio" in
    "$P_LOCAL:") [ "$rule_table" = main ] && [ -z "$rule_mark" ] && [ "$rule_tail" = "suppress_prefixlength 0" ];;
    "$P_PBR:") [[ $rule_table =~ ^[0-9]+$ ]] && [ -z "$rule_tail" ];;
    *) return 1;;
  esac
}
rule_in(){  # снимок, приоритет, подсеть, таблица
  local l rule_prio rule_src rule_mark rule_table rule_tail
  while IFS= read -r l; do
    parse_rule "$l" || continue
    [ "$rule_prio" = "$2:" ] && [ "$rule_src" = "$3" ] && [ "$rule_table" = "$4" ] || continue
    [ "$4" = main ] || [ "$rule_mark" = "${PBR_MATCH[1]:-}" ] || continue
    return 0
  done <<< "$1"
  return 1
}
cleanup_from(){
  local l rule_prio rule_src rule_mark rule_table rule_tail key configured
  local -a selector
  local -A kept=()
  while IFS= read -r l; do
    parse_rule "$l" || continue
    configured=no
    [[ " $EXTRA_SUBNETS " == *" $rule_src "* ]] && configured=yes
    key="$rule_prio $rule_src"
    if [ "$configured" = yes ] && [ -z "${kept[$key]:-}" ] &&
       { [ "$rule_prio" = "$P_LOCAL:" ] || { [ "$rule_table" = "$TABLE" ] && [ "$rule_mark" = "${PBR_MATCH[1]:-}" ]; }; }; then
      kept[$key]=1
      continue
    fi
    selector=()
    [ -z "$rule_mark" ] || selector=(fwmark "$rule_mark")
    [ "$rule_prio" != "$P_LOCAL:" ] || selector=(suppress_prefixlength 0)
    if [ "$rule_prio" = "$P_PBR:" ] && [ -z "$rule_mark" ]; then selector=(fwmark 0/0); fi
    ip -4 rule del from "$rule_src" "${selector[@]}" lookup "$rule_table" priority "${rule_prio%:}" 2>/dev/null
    if [ "$rule_prio" = "$P_PBR:" ] && [ "$configured" = no ]; then
      ip -4 route del "$rule_src" table "$rule_table" 2>/dev/null
    fi
  done <<< "$1"
}
apply_body(){
  load
  [ -n "$TABLE" ] && [ "$TABLE" != 0 ] || return 0
  [ "$EXTRA_SUBNETS_MODE" != policy ] || [ -n "$MARK" ] || return 1
  local R RT s i o mask
  R=$(ip -4 rule show 2>/dev/null) || return 0
  [ -z "$EXTRA_SUBNETS" ] || RT=$(ip -4 route show table "$TABLE" 2>/dev/null)
  for s in $EXTRA_SUBNETS; do
    rule_in "$R" "$P_LOCAL" "$s" main || ip -4 rule add from "$s" lookup main suppress_prefixlength 0 priority "$P_LOCAL" 2>/dev/null || return 1
    if ! rule_in "$R" "$P_PBR" "$s" "$TABLE"; then
      if [ "$EXTRA_SUBNETS_MODE" = policy ]; then
        mask=${MARK#*/}; [ "$mask" != "$MARK" ] || mask=0xffffffff
        iptables -t mangle -C PREROUTING -j AWG_DIRECT_POST 2>/dev/null || return 1
        iptables -t mangle -C AWG_DIRECT_POST -s "$s" -m mark --mark "0x0/$mask" -j MARK --set-xmark "$MARK" 2>/dev/null || return 1
      fi
      ip -4 rule add from "$s" "${PBR_MATCH[@]}" lookup "$TABLE" priority "$P_PBR" 2>/dev/null || return 1
    fi
    o=$(ip -4 route show table all to "$s" 2>/dev/null); i=""
    [[ $o =~ (^|[[:space:]])dev[[:space:]]+([^[:space:]]+) ]] && i=${BASH_REMATCH[2]}
    [ -n "$i" ] && [[ $'\n'$RT == *$'\n'"$s dev $i "* ]] && continue
    [ -n "$i" ] && ip -4 route replace "$s" dev "$i" table "$TABLE" 2>/dev/null
  done
  # Старый селектор удаляем только после установки нового, используя исходный снимок.
  cleanup_from "$R"
  return 0
}
apply(){  # один проход за раз (служба и ручной запуск не мешают друг другу)
  if command -v flock >/dev/null; then ( flock -w 30 9 || exit 0; apply_body ) 9>"${AWG_RUN:-/run}/awg-subnets.lock"; else apply_body; fi
  return 0
}
check(){
  load
  local s i h out dev rc=0 n R
  local -a probe_mark=()
  [ "$EXTRA_SUBNETS_MODE" != policy ] || probe_mark=(mark "${MARK%%/*}")
  R=$(ip -4 rule show)
  [ -n "$EXTRA_SUBNETS" ] || { echo "INFO   подсети не заданы"; return 0; }
  for s in $EXTRA_SUBNETS; do
    n=$(ip -4 rule show | grep -c -E "^$P_LOCAL:[[:space:]]+from $s lookup main")
    if [ "$n" -ge 1 ]; then echo "OK     $s: локальные адреса остаются локальными (правило $P_LOCAL)"
    else echo "FAIL   $s: нет правила $P_LOCAL (служба awg-subnets запущена?)"; rc=1; fi
    [ "$n" -gt 1 ] && echo "WARN   $s: правил $P_LOCAL — $n (служба уберёт лишние)"
    if rule_in "$R" "$P_PBR" "$s" "$TABLE"; then echo "OK     $s: таблица PBR $TABLE (правило $P_PBR, режим $EXTRA_SUBNETS_MODE)"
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
          while [ -z "$STOP" ]; do apply; [ -z "$STOP" ] && { sleep 5 & wait $!; }; done; exit 0;;
  apply)  apply;;
  remove) load; EXTRA_SUBNETS=""; cleanup_from "$(ip -4 rule show)";;
  check)  check;;
  status) load; ip -4 rule show | grep -E "^($P_LOCAL|$P_PBR):"; echo "-- таблица $TABLE:"; ip -4 route show table "$TABLE";;
  *)      echo "использование: $0 [run|apply|remove|check|status]"; exit 1;;
esac
