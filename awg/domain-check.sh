#!/bin/bash
# awg-domain-check: куда пойдёт домен и открывается ли он через туннель и напрямую.
#   domain-check.sh example.com [route|compare]
# Показывает: адреса домена (через DNS роутера и через DoH в туннеле), правила набора (TUN_DOMAINS / DIRECT_DOMAINS /
# UI_DOMAINS), попали ли адреса в ipset, ответ HTTPS через активный туннель и через WAN, итог: «блокируется напрямую»,
# «работает везде», «не работает и через туннель» и т.п. Ничего не меняет.
iptables(){ command iptables -w 10 "$@"; }
DD=${DD:-/data/awg}
[ -r "$DD/awg.env" ] && . "$DD/awg.env"
STATEF=${STATEF:-${AWG_RUN:-/run}/awg-state}
d=$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z' | sed -E 's#^[a-z]+://##; s#[/:].*$##; s/\.$//')
if ! printf '%s' "$d" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}$'; then
  echo "использование: domain-check.sh ДОМЕН (например youtube.com)"; exit 2
fi
mode=${2:-compare}; client=${3:-}; client=${client,,}
case "$mode" in route|compare) ;; *) echo "режим проверки: route или compare"; exit 2;; esac
if [ -n "$client" ] && [[ ! $client =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; then
  echo "неверный MAC устройства"; exit 2
fi
c_ok(){ echo "OK     $*"; }; c_warn(){ echo "WARN   $*"; }; c_fail(){ echo "FAIL   $*"; }; c_info(){ echo "       $*"; }

# домен попадает под правило, если совпадает с элементом списка или является его поддоменом
match(){ local x; for x in $2; do x=${x#.}; [ "$1" = "$x" ] && return 0; case "$1" in *."$x") return 0;; esac; done; return 1; }

active=""
[ -n "${TABLE:-}" ] && active=$(ip -4 route show table "$TABLE" 2>/dev/null | awk '/^default dev awg/{print $3; exit}')
[ -n "${TABLE:-}" ] || active=$(sed -n 's/^ACTIVE=//p' "$STATEF" 2>/dev/null)
wan=${WANIF:-$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')}

echo "Домен: $d"
echo "Активный туннель: ${active:-нет}, WAN: ${wan:-?}"
echo

loc=$(getent ahostsv4 "$d" 2>/dev/null | awk '{print $1}' | sort -u)
rules=$(iptables -t mangle -S AWG_DIRECT_POST 2>/dev/null)
in_set(){ ipset test "$1" "$2" >/dev/null 2>&1; }
# AWG_KEEP — list:set. В userspace ipset test для него проверяет имя набора, а не адрес.
keep_sets=$(ipset save AWG_KEEP 2>/dev/null | awk '$1=="add" && $2=="AWG_KEEP" {print $3}')
in_keep(){
  local set
  for set in $keep_sets; do in_set "$set" "$1" && return 0; done
  return 1
}
in_direct_subnet(){
  awk -v ip="$1" -v client="${2:-}" '
    function number(ip, a) {split(ip,a,"."); return ((a[1]*256+a[2])*256+a[3])*256+a[4]}
    $1=="-A" {
      dest=""; mac=""
      for (i=3; i<NF; i++) {
        if ($i=="-d") dest=$(i+1)
        if ($i=="--mac-source") mac=tolower($(i+1))
      }
      if (dest=="" || mac!=client) next
      split(dest, cidr, "/"); size=2^(32-(cidr[2]==""?32:cidr[2]))
      if (int(number(ip)/size)==int(number(cidr[1])/size)) { matched=1; exit }
    }
    END {exit !matched}' <<< "$rules"
}
path_for_pbr(){
  local a=$1 mark=${MARK%%/*} why="маршрут PBR" iface
  if [ -n "$client_mode" ]; then
    if in_direct_subnet "$a" "$client"; then
      mark=0; why="локальный адрес устройства"
    elif [ "$client_mode" = direct ]; then
      mark=0; why="маршрут устройства напрямую"
    else
      why="весь интернет-трафик устройства через VPN"
    fi
  elif in_direct_subnet "$a"; then
    mark=0; why="подсеть напрямую"
  elif [[ $rules == *"--match-set AWG_DIRECT dst"* ]] && in_set AWG_DIRECT "$a"; then
    mark=0; why="домен напрямую"
  elif in_keep "$a"; then
    why="явный маршрут через туннель"
  elif [[ $rules == *"--match-set AWG_GEO dst"* ]] && in_set AWG_GEO "$a"; then
    mark=0; why="страна из GeoIP-исключений"
  elif [[ $rules == *"! --match-set AWG_LIST dst"* ]] && ! in_set AWG_LIST "$a"; then
    mark=0; why="адрес вне списка заблокированного"
  fi
  iface=$(ip -4 route get "$a" mark "$mark" 2>/dev/null | awk 'NR==1{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
  case "$iface" in
    awg*) c_ok "$a → через туннель $iface ($why)";;
    "") c_warn "$a → маршрут недоступен ($why)";;
    "$wan")
      if [ "$mark" = 0 ]; then
        c_info "$a → напрямую через $iface ($why)"
      elif grep -qx WAN_FALLBACK=1 "$STATEF" 2>/dev/null; then
        c_warn "$a → напрямую через $iface (аварийный выход через WAN)"
      else
        c_warn "$a → ядро выбрало WAN для метки PBR; проверьте правила PBR и Kill Switch"
      fi;;
    *) c_info "$a → интерфейс $iface ($why)";;
  esac
}
client_mode=""
if [ -n "$client" ]; then
  client_mode=$(awk -v mac="$client" '$0 ~ / -j MARK --set-xmark / {
    for(i=3;i<NF;i++) if($i=="--mac-source" && tolower($(i+1))==mac)
      {print ($NF ~ /^0x0\// ? "direct" : "vpn"); exit}
  }' <<< "$rules")
fi
if [ -n "$client_mode" ]; then
  echo "== Маршрут IPv4 для устройства $client"
else
  [ -z "$client" ] || c_warn "для этого устройства ручной маршрут в ядре не найден"
  echo "== Маршрут IPv4 для устройства под основным PBR"
fi
if [ -z "$loc" ]; then
  c_warn "DNS роутера не вернул IPv4-адресов"
elif [[ ${MARK:-} =~ ^0x[0-9a-fA-F]+(/[0-9a-fA-Fx]+)?$ ]]; then
  for a in $loc; do path_for_pbr "$a"; done
else
  c_warn "основная метка PBR не настроена"
fi
c_info "Оценка по DNS и текущим правилам роутера. Для устройства с другим профилем UniFi или DNS маршрут может отличаться."
[ "$mode" = route ] && exit 0
echo

echo "== Правила набора"
rule=none
if match "$d" "${DIRECT_DOMAINS:-}"; then rule=direct; c_info "в DIRECT_DOMAINS: клиенты под PBR ходят на него напрямую, мимо туннеля"; fi
if match "$d" "${TUN_DOMAINS:-}"; then [ $rule = none ] && rule=tun; c_info "в TUN_DOMAINS: клиенты ${TUN_CLIENTS:-всей LAN} ходят на него через туннель даже без PBR"; fi
if [ "${UI_FIX:-no}" = yes ] && match "$d" "${UI_DOMAINS:-ui.com}"; then c_info "в UI_DOMAINS: соединения самого роутера (облако UniFi) идут через туннель"; fi
[ $rule = none ] && c_info "в списках набора нет: устройства под PBR — через туннель, остальные — напрямую"
echo

echo "== Адреса"
loc=$(printf '%s' "$loc" | tr '\n' ' ')
if [ -n "$loc" ]; then c_ok "DNS роутера: $loc"; else c_warn "DNS роутера не вернул IPv4-адресов"; fi
tun_ips=""
if [ -n "$active" ]; then
  j=$(curl -s -4 -m 8 --interface "$active" -H 'accept: application/dns-json' "https://1.1.1.1/dns-query?name=$d&type=A" 2>/dev/null)
  tun_ips=$(printf '%s' "$j" | grep -oE '"data":"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' | cut -d'"' -f4 | sort -u | tr '\n' ' ')
  if [ -n "$tun_ips" ]; then c_ok "DoH через $active: $tun_ips"; else c_warn "DoH через $active не ответил"; fi
  if [ -n "$loc" ] && [ -n "$tun_ips" ]; then
    common=0; for a in $loc; do case " $tun_ips " in *" $a "*) common=1;; esac; done
    [ $common = 0 ] && c_warn "адреса через DNS роутера и через туннель не пересекаются: возможна подмена DNS у провайдера или геобалансировка (CDN)"
  fi
fi
for a in $loc; do
  for s in AWG_DOM AWG_DIRECT AWG_UI; do
    ipset test "$s" "$a" >/dev/null 2>&1 && c_info "$a в наборе $s"
  done
done
if [ $rule = tun ] && [ -n "$loc" ]; then
  hit=0; for a in $loc; do ipset test AWG_DOM "$a" >/dev/null 2>&1 && hit=1; done
  [ $hit = 0 ] && c_warn "адресов нет в AWG_DOM: набор наполняется, когда клиент спрашивает имя у DNS роутера (у клиента не должен стоять свой DNS/DoH)"
fi
echo

echo "== Доступность (HTTPS, код ответа и время)"
probe(){ # $1 — интерфейс; печатает «код время»
  curl -s -4 -o /dev/null -m 10 --connect-timeout 5 ${1:+--interface "$1"} -w '%{http_code} %{time_total}' "https://$d/" 2>/dev/null
}
t_res=""; w_res=""
if [ -n "$active" ]; then
  t_res=$(probe "$active"); t_code=${t_res%% *}
  if [ -n "$t_code" ] && [ "$t_code" != 000 ]; then c_ok "через туннель $active: HTTP $t_code за ${t_res#* } с"; else c_fail "через туннель $active: нет ответа"; fi
fi
if [ -n "$wan" ]; then
  w_res=$(probe "$wan"); w_code=${w_res%% *}
  if [ -n "$w_code" ] && [ "$w_code" != 000 ]; then c_ok "напрямую через $wan: HTTP $w_code за ${w_res#* } с"; else c_fail "напрямую через $wan: нет ответа"; fi
fi
echo

t_ok=0; w_ok=0
[ -n "${t_code:-}" ] && [ "${t_code:-000}" != 000 ] && t_ok=1
[ -n "${w_code:-}" ] && [ "${w_code:-000}" != 000 ] && w_ok=1
echo "== Итог"
if [ $t_ok = 1 ] && [ $w_ok = 0 ]; then
  echo "HTTPS ответил через туннель. Через WAN ответа нет."
  exit 0
elif [ $t_ok = 1 ] && [ $w_ok = 1 ]; then
  echo "Открывается и через туннель, и напрямую."
  exit 0
elif [ $t_ok = 0 ] && [ $w_ok = 1 ]; then
  echo "HTTPS ответил через WAN. Через туннель ответа нет."
  exit 1
else
  if [ -z "$loc$tun_ips" ]; then echo "Домен не резолвится: проверьте имя."; else echo "Не открывается ни через туннель, ни напрямую: сайт недоступен или не отвечает по HTTPS."; fi
  exit 1
fi
