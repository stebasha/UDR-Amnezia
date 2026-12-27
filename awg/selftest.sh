#!/bin/bash
# iptables с ожиданием блокировки xtables: без -w чтение правил при занятой блокировке падает и даёт ложные FAIL/WARN
iptables(){ command iptables -w 10 "$@"; }
ip6tables(){ command ip6tables -w 10 "$@"; }
# awg-selftest: самопроверка всей схемы «от и до». Только чтение, кроме флага --full.
#   selftest.sh          быстрая проверка (около 20–40 с)
#   selftest.sh --full   плюс динамическая проверка kill switch: на доли секунды убирает маршрут в туннель
#                        и проверяет, что трафик PBR не пойдёт в WAN (затем маршрут возвращается).
# Код возврата: 0 — FAIL нет, 1 — есть FAIL.
DD=${DD:-/data/awg}
AWG=$DD/awg
[ -r "$DD/awg.env" ] && . "$DD/awg.env"
TABLE=${TABLE:-0}; MARK=${MARK:-0x0/0x0}; MAIN=${MAIN:-awgmain}; BACKUP=${BACKUP:-}; WANIF=${WANIF:-}
TUNS="$MAIN${BACKUP:+ $BACKUP}${TUNNELS_EXTRA:+ $TUNNELS_EXTRA}"
FULL=0; [ "$1" = --full ] && FULL=1
ok=0; warn=0; bad=0
if [ -t 1 ] && [ -z "$NO_COLOR" ]; then G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else G=; R=; Y=; B=; N=; fi
P(){ echo "  ${G}OK${N}    $1"; ok=$((ok+1)); }
W(){ echo "  ${Y}WARN${N}  $1"; [ -n "$2" ] && echo "        что делать: $2"; warn=$((warn+1)); }
F(){ echo "  ${R}FAIL${N}  $1"; [ -n "$2" ] && echo "        что делать: $2"; bad=$((bad+1)); }
I(){ echo "  ${B}INFO${N}  $1"; }
sec(){ echo; echo "${B}== $1 ==${N}"; }
age_s(){ local ts; case " ${XRAY_TUNNELS:-} " in *" $1 "*) ts=$(cat "${AWG_RUN:-/run}/awg-chk-$1" 2>/dev/null); [[ $ts =~ ^[0-9]+$ ]] && echo $(( $(date +%s) - ts )) || echo -1; return;; esac; ts=$(timeout -k 1 4 $AWG show "$1" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}'); if [ -z "$ts" ] || [ "$ts" = 0 ]; then echo -1; else echo $(( $(date +%s) - ts )); fi; }
extip(){ local ip u; for u in https://api.ipify.org https://ifconfig.me; do ip=$(curl -4 -s -m 7 ${1:+--interface $1} "$u" 2>/dev/null); [[ $ip =~ ^[0-9.]+$ ]] && { echo "$ip"; return; }; done; }
# служба включена: юнит стоит в systemd или она в списке включённых ($DD/.units — после обновления прошивки
# юниты в /etc/systemd/system пропадают). Копии всех юнитов лежат в $DD всегда, по ним судить нельзя.
unit_present(){ [ -f "${SYSD:-/etc/systemd/system}/$1.service" ] || grep -qx "$1" "$DD/.units" 2>/dev/null; }
wan_if(){ [ -n "$WANIF" ] && { echo "$WANIF"; return; }; ip -4 route show table all 2>/dev/null | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | grep -v -E '^(awg|wg|lo|wgclt)' | head -n1; }
WAN=$(wan_if)

sec "Службы"
for u in awg-failover awg-subnets awg-self awg-guard awg-notify awg-bot awg-metrics awg-ha; do
  if [ "$u" = awg-failover ] || unit_present $u; then
    if systemctl is-active --quiet $u 2>/dev/null; then P "$u: active"; else
      if [ "$u" = awg-failover ]; then F "$u не запущен" "systemctl start $u; journalctl -u $u -n 20"; else W "$u установлен, но не запущен" "systemctl start $u; journalctl -u $u -n 20"; fi
    fi
    if [ "$u" = awg-failover ] || unit_present $u; then systemctl is-enabled --quiet $u 2>/dev/null || W "$u: нет автозапуска" "systemctl enable $u"; fi
  fi
done
[ -e /tmp/awg-sim-down ] && W "включён флаг имитации падения /tmp/awg-sim-down" "rm /tmp/awg-sim-down"
if [ -s /run/awg-force ]; then W "канал выбран вручную: $(cat /run/awg-force)" "awgctl auto"; fi

sec "Туннели"
declare -A TIP
for t in $TUNS; do
  if ! ip link show "$t" >/dev/null 2>&1; then F "$t: интерфейса нет" "$DD/up.sh $t"; continue; fi
  a=$(age_s "$t")
  if [ "$a" -ge 0 ] && [ "$a" -lt 180 ]; then P "$t: handshake ${a} с назад"; else W "$t: handshake давно или не было ($a)" "ping -I $t -c 3 1.1.1.1; timeout -k 1 4 $AWG show $t"; fi
  m=$(cat /sys/class/net/$t/mtu 2>/dev/null); [ -n "$m" ] && I "$t: MTU $m"
  TIP[$t]=$(extip "$t")
  [ -n "${TIP[$t]}" ] && P "$t: интернет работает, внешний IP ${TIP[$t]}" || F "$t: через туннель нет интернета" "$DD/install.sh → Диагностика"
done
DIRECT_IP=$(extip "$WAN")
[ -n "$DIRECT_IP" ] && I "напрямую через WAN${WAN:+ ($WAN)}: $DIRECT_IP"
for t in $TUNS; do
  [ -n "${TIP[$t]}" ] && [ -n "$DIRECT_IP" ] && [ "${TIP[$t]}" = "$DIRECT_IP" ] && F "$t: внешний IP туннеля совпадает с прямым ($DIRECT_IP): трафик идёт мимо туннеля" "проверьте curl --interface $t и маршруты: ip route get 1.1.1.1 oif $t"
done

sec "PBR и kill switch"
# UniFi мог пересоздать профиль-«рельсу» с другой меткой/таблицей; сторож тогда держит устаревшее правило
dr=$(ip -4 rule show | awk -v r="${RAIL_IF:-wgclt1}" -v want="$MARK ${TABLE}.${RAIL_IF:-wgclt1}" '/fwmark/ && $0 ~ ("lookup [0-9]+\\." r "[[:space:]]*$") {for(i=1;i<=NF;i++){ if($i=="fwmark") m=$(i+1); if($i=="lookup") t=$(i+1)} if (m" "t != want) {print m, t; exit}}')
[ -n "$dr" ] && F "правило PBR профиля ${RAIL_IF:-wgclt1} теперь «$dr», а в awg.env MARK=$MARK TABLE=$TABLE: устройства под PBR идут не туда" "$DD/install.sh → Компоненты → Туннели → Заново определить PBR"
n=$(ip rule show 2>/dev/null | awk -v mark="${MARK%%/*}" '
  /from all / {for (i=1;i<NF;i++) if ($i=="fwmark") {
    split($(i+1), parts, "/"); if (parts[1]==mark) n++
  }} END {print n+0}')
[ "$n" = 1 ] && P "правило PBR fwmark ${MARK%%/*}: одно" || W "общих правил fwmark ${MARK%%/*}: $n (ожидается 1)" "ip rule show; $DD/install.sh → Компоненты → PBR"
tb=$(ip route show table "$TABLE" 2>/dev/null)
ac=$(echo "$tb" | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1) ~ /^awg/){print $(i+1); exit}}')
[ -n "$ac" ] && P "в таблице $TABLE активный туннель: $ac" || F "в таблице $TABLE нет маршрута на туннель" "systemctl restart awg-failover"
echo "$tb" | grep -q -E "blackhole|dev wgclt" && P "kill switch: в таблице есть blackhole/рельса, при падении туннелей трафик не утечёт" || W "kill switch: нет blackhole в таблице $TABLE" "systemctl restart awg-failover"
if [ $FULL = 1 ] && [ -n "$ac" ]; then
  ip route del default dev "$ac" table "$TABLE" 2>/dev/null
  r=$(ip route get 1.1.1.1 mark "${MARK%%/*}" 2>&1 | head -n1)
  ip route replace default dev "$ac" metric 5 table "$TABLE" 2>/dev/null
  dv=$(echo "$r" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  case "$dv" in
    "$WAN"|ppp*|eth*) F "kill switch ПРОВАЛЕН: при падении туннеля трафик PBR ушёл бы в $dv" "ip route show table $TABLE; systemctl restart awg-failover";;
    *) P "kill switch работает: при падении туннеля маршрут для PBR → ${dv:-blackhole/ошибка}";;
  esac
elif [ $FULL = 0 ]; then I "динамическая проверка kill switch: selftest.sh --full"; fi
[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" = 1 ] && P "ip_forward = 1" || F "ip_forward не 1" "sysctl -w net.ipv4.ip_forward=1"
# дополнительные маршруты (#22): свой сторож, туннель маршрута в его таблице, kill switch
for rf in "$DD"/route.d/*.env; do
  [ -r "$rf" ] || continue
  rid=$(basename "$rf" .env); rt=$(sed -n 's/^TABLE="\{0,1\}\([0-9]*\)"\{0,1\}$/\1/p' "$rf"); rr=$(sed -n 's/^RAIL_IF="\{0,1\}\([a-z0-9]*\)"\{0,1\}$/\1/p' "$rf")
  rtun=$(sed -n 's/^TUNNELS="\{0,1\}\([a-z0-9 ]*\)"\{0,1\}$/\1/p' "$rf")
  systemctl is-active --quiet "awg-failover-$rid" 2>/dev/null && P "маршрут $rid ($rr): сторож awg-failover-$rid работает" || F "маршрут $rid ($rr): сторож не запущен" "systemctl restart awg-failover-$rid; journalctl -u awg-failover-$rid -n 20"
  rtb=$(ip route show table "$rt" 2>/dev/null)
  ra=$(echo "$rtb" | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1) ~ /^awg/){print $(i+1); exit}}')
  if [ -n "$ra" ] && [[ " $rtun " == *" $ra "* ]]; then P "маршрут $rid: в таблице $rt туннель $ra"; else F "маршрут $rid: в таблице $rt нет маршрута на туннели маршрута ($rtun)" "systemctl restart awg-failover-$rid"; fi
  echo "$rtb" | grep -q blackhole && P "маршрут $rid: kill switch (blackhole в таблице $rt)" || W "маршрут $rid: нет blackhole в таблице $rt" "systemctl restart awg-failover-$rid"
done
if [ "${LEAK_V6:-block}" = route ]; then   # IPv6 через туннель (#23)
  ip -6 rule show 2>/dev/null | grep -q "fwmark $MARK" && P "IPv6 через туннель: правило IPv6 для метки PBR есть" || W "IPv6 через туннель включён, а правила IPv6 для метки PBR нет" "systemctl restart awg-failover"
  v6t=$(ip -6 route show table "$TABLE" 2>/dev/null | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [ -n "$v6t" ] && P "IPv6 через туннель: активный туннель $v6t" || I "IPv6 через туннель: у активного туннеля нет IPv6 — IPv6 под PBR отклоняется, устройства идут по IPv4"
fi

sec "Дубликаты правил"
dup=0
for tb in nat mangle filter; do
  d=$(iptables -t $tb -S 2>/dev/null | grep '^-A ' | grep -E -- '(-[io] awg[a-z0-9]*( |$))|AWG_' | sort | uniq -d | wc -l)
  dup=$((dup + d))
done
[ "$dup" = 0 ] && P "дубликатов правил iptables для туннелей нет" || W "повторяющихся правил iptables: $dup (каждый пакет проходит их все — со временем падают скорость и запас CPU)" "$DD/failover.sh dedup (или awgctl dedup)"
r=$(ip -4 rule show 2>/dev/null | sort | uniq -d | wc -l)
[ "$r" = 0 ] && P "дубликатов ip rule нет" || W "повторяющихся ip rule: $r" "ip rule show | sort | uniq -d; лишние: ip rule del priority <N> from <подсеть>"

sec "NAT и MTU"
for t in $TUNS; do
  c=$(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-o $t -j MASQUERADE")
  [ "$c" = 1 ] && P "NAT MASQUERADE на $t: 1 правило" || W "NAT MASQUERADE на $t: $c (ожидается 1)" "systemctl restart awg-failover (сторож расставит правила)"
  m=$(cat /sys/class/net/$t/mtu 2>/dev/null)
  if [ -n "$m" ] && ip link show "$t" >/dev/null 2>&1; then
    if ping -I "$t" -M "do" -c 2 -W 2 -s $((m-28)) 1.1.1.1 >/dev/null 2>&1; then P "$t: пакет размером MTU ($m) проходит без фрагментации"
    elif ping -I "$t" -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; then W "$t: пакеты размером MTU $m не проходят, а маленькие проходят" "$DD/mtu.sh $t (подбор MTU)"
    else I "$t: ICMP через туннель не отвечает, проверка MTU пропущена"; fi
  fi
done

sec "Утечки"
guard_on=0
if [ "${LEAK_GUARD:-no}" = yes ]; then
  if ! unit_present awg-guard; then W "LEAK_GUARD=yes, но служба awg-guard не включена — вторая линия защиты не работает" "$DD/install.sh → Компоненты → Маршрутизация и защита (или LEAK_GUARD=no, если защита не нужна)"
  elif [ -x "$DD/guard.sh" ]; then
    guard_on=1
    out=$("$DD/guard.sh" check 2>&1); echo "$out" | grep -q '^FAIL' && F "защита от утечек (awg-guard) не применена" "systemctl restart awg-guard; $DD/guard.sh check" || P "защита от утечек (awg-guard) применена"
    while IFS= read -r l; do W "${l#WARN   }"; done < <(echo "$out" | grep '^WARN')
  else W "защита от утечек не установлена" "$DD/install.sh → Компоненты → Маршрутизация и защита"; fi
else I "защита от утечек (awg-guard) выключена: от утечек защищает blackhole в таблице PBR"; fi
if ip -6 route show default 2>/dev/null | grep -q . && ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
  if [ $guard_on = 1 ] && { [ "${LEAK_V6:-block}" = block ] || [ "${LEAK_V6:-block}" = route ]; }; then P "у роутера есть IPv6 в интернет; помеченный PBR-трафик и IPv6 клиентов VPN-сервера в WAN не выпускаются"
  else W "у роутера есть IPv6 в интернет, а блокировки IPv6 для трафика под PBR нет: сайты с IPv6 могут открываться мимо туннеля" "включите awg-guard с LEAK_V6=block или отключите IPv6 в сетях с такими устройствами"; fi
else I "IPv6 в интернет у роутера нет — утечки по IPv6 исключены"; fi
# DNS: чей адрес видит внешний резолвер
r=""
if command -v dig >/dev/null; then r=$(dig +short +time=4 +tries=1 TXT o-o.myaddr.l.google.com 2>/dev/null | tr -d '"' | head -n1)
elif command -v nslookup >/dev/null; then r=$(nslookup -type=TXT o-o.myaddr.l.google.com 2>/dev/null | sed -n 's/.*text = "\(.*\)"/\1/p' | head -n1); fi
if [ -n "$r" ]; then
  if [ -n "$DIRECT_IP" ] && [ "$r" = "$DIRECT_IP" ]; then
    [ "${DNS_ALL_TUNNEL:-no}" = yes ] && W "DNS роутера уходит напрямую ($r), хотя DNS_ALL_TUNNEL=yes" "systemctl restart awg-self; $DD/self.sh check" || I "DNS-запросы роутера (имена сайтов) видит провайдер: резолвер приходит с адреса $r. Чтобы скрыть: DNS_ALL_TUNNEL=yes в awg.env"
  else I "внешний DNS-резолвер видит роутер как $r"; fi
else I "внешний адрес DNS-резолвера определить не удалось (нет dig/nslookup или нет ответа)"; fi

if [ -n "${EXTRA_SUBNETS// /}" ]; then
  sec "Клиенты VPN-сервера"
  if [ -x "$DD/subnets.sh" ]; then while IFS= read -r l; do case "$l" in OK*) P "${l#OK    }";; WARN*) W "${l#WARN   }";; FAIL*) F "${l#FAIL   }";; esac; done < <("$DD/subnets.sh" check 2>&1); fi
fi
if [ -x "$DD/self.sh" ] && systemctl is-active --quiet awg-self 2>/dev/null; then
  sec "Трафик роутера (awg-self)"
  while IFS= read -r l; do case "$l" in OK*) P "${l#OK    }";; WARN*) W "${l#WARN   }";; FAIL*) F "${l#FAIL   }";; esac; done < <("$DD/self.sh" check 2>&1)
fi
if [ -x "$DD/guard.sh" ] && { [ -n "$TUN_DOMAINS" ] || [ -n "$DIRECT_DOMAINS$DIRECT_SUBNETS" ] || [ "${LISTS_MODE:-off}" != off ] || [ "${DNS_INTERCEPT:-no}" = yes ]; }; then
  sec "Домены, исключения, списки, DNS"
  if [ "${DNS_INTERCEPT:-no}" = yes ] && ! systemctl is-active --quiet awg-guard 2>/dev/null; then
    W "DNS_INTERCEPT=yes, но служба awg-guard не запущена — DNS устройств не перехватывается" "панель → Маршрутизация → DNS устройств → Применить"
  fi
  if [ "${LISTS_MODE:-off}" != off ] && ! systemctl is-active --quiet awg-guard 2>/dev/null; then
    W "LISTS_MODE=$LISTS_MODE, но служба awg-guard не запущена — списки и GeoIP не действуют, всё под PBR идёт через туннель" "панель → Маршрутизация → Списки и GeoIP → Применить (или $DD/install.sh → Компоненты → Маршрутизация и защита)"
  fi
  while IFS= read -r l; do case "$l" in OK*) P "${l#OK    }";; WARN*) W "${l#WARN   }";; FAIL*) F "${l#FAIL   }";; esac; done < <("$DD/guard.sh" check 2>&1 | grep -E '^(OK|WARN|FAIL)')
  case "${LISTS_MODE:-off}" in blocked) k=blocked;; geoip) k=geo;; *) k="";; esac
  if [ -n "$k" ]; then
    t=$(cat "$DD/lists/$k.ts" 2>/dev/null); a=-1; [[ $t =~ ^[0-9]+$ ]] && a=$(( $(date +%s) - t ))
    if [ "$a" -lt 0 ]; then W "списки ещё ни разу не скачивались" "awgctl lists update; журнал — $DD/lists.log"
    elif [ "$a" -gt 259200 ]; then W "списки не обновлялись $((a/86400)) дн (источник недоступен?)" "awgctl lists update; журнал — $DD/lists.log"
    else P "списки обновлены $((a/3600)) ч назад"; fi
  fi
fi

sec "Система"
fr=$(df -Pm "$DD" 2>/dev/null | awk 'NR==2{print $4}')
[ -n "$fr" ] && { [ "$fr" -ge 100 ] && P "на /data свободно $fr МБ" || W "на /data свободно только $fr МБ" "почистите $DD/backups и логи"; }
[ "$(date +%Y)" -ge 2025 ] && P "время роутера: $(date '+%F %T')" || W "часы роутера показывают $(date): handshake может не проходить" "проверьте NTP"
for f in main.conf backup.conf client.conf telegram.env hooks.env awg.env ha.env backup.env backup.pass vps.env; do
  [ -e "$DD/$f" ] && { [ "$(stat -c %a "$DD/$f")" = 600 ] && P "$f: права 600" || W "$f: права $(stat -c %a "$DD/$f")" "chmod 600 $DD/$f"; }
done
# автокопия вне роутера (#12): расписание стоит, последний запуск успешный и не старее периода
bka=$(sed -n 's/^BK_AUTO="\{0,1\}\([a-z]*\)"\{0,1\}$/\1/p' "$DD/backup.env" 2>/dev/null)
if [ "$bka" = daily ] || [ "$bka" = weekly ]; then
  per=$([ "$bka" = daily ] && echo 2 || echo 8)
  [ -f "${SYSD:-/etc/systemd/system}/awg-backup.timer" ] && P "автокопия по расписанию включена ($bka)" || W "автокопия включена в backup.env, но таймера нет" "$DD/backup.sh timer"
  la=$(tail -n1 "$DD/backups/auto.status" 2>/dev/null)
  if [ -z "$la" ]; then I "автокопия ещё не запускалась"
  elif [ "$(echo "$la" | cut -d'|' -f2)" != OK ]; then W "последняя автокопия не удалась: $(echo "$la" | cut -d'|' -f4 | cut -c1-120)" "панель: Резервные копии → Автокопия"
  elif [ $(( $(date +%s) - $(echo "$la" | cut -d'|' -f1) )) -gt $((per * 86400)) ]; then W "последняя успешная автокопия старше $per дн." "проверьте таймер: systemctl list-timers awg-backup"
  else P "последняя автокопия успешна: $(date -d "@$(echo "$la" | cut -d'|' -f1)" '+%F %H:%M')"; fi
fi
if [ -x "$DD/install.sh" ] && [ -f "$DD/.manifest" ]; then
  v=$("$DD/install.sh" --verify 2>&1 | grep -c -E '^  (изменён|нет файла)')
  [ "${v:-0}" = 0 ] && P "файлы установки совпадают с манифестом" || W "файлов, изменённых или пропавших относительно манифеста: $v" "$DD/install.sh --verify"
fi

echo; echo "${B}Итог:${N} ${G}OK: $ok${N}   ${Y}WARN: $warn${N}   ${R}FAIL: $bad${N}"
[ $bad -eq 0 ]
