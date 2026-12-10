#!/bin/bash
# shellcheck disable=SC2034,SC1090  # переменные используются в строках для eval (проверки t/ck), источники — заглушки
COMP=${1:-comp}; HERE=$(cd "$(dirname "$0")" && pwd); COMP=$(cd "$COMP" && pwd)
T=$(mktemp -d); export STUB=$T/stub DD=$T/dd; mkdir -p $STUB $DD
export AWG_RUN=$T/run; mkdir -p "$AWG_RUN"
mkdir -p "$T/bin"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/systemctl"
chmod 755 "$T/bin/systemctl"
export PATH=$T/bin:$HERE/stubs2:$PATH
fails=0
ck(){ if eval "$2"; then echo "  OK   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi; }
cat > $DD/awg.env <<ENV
TABLE=178
MARK=0x6a0000/0x7e0000
MAIN=awgmain
WANIF=
TUN_DOMAINS="openai.com"
DIRECT_DOMAINS="gosuslugi.ru"
DIRECT_SUBNETS="10.99.0.0/16"
EXTRA_SUBNETS="192.168.3.0/24"
ENV
G="bash $COMP/guard.sh"
ck "служба не включена — check: INFO, не FAIL" '$G check | grep -q "^INFO   awg-guard не включён" && ! $G check | grep -q "^FAIL"'
echo awg-guard > $DD/.units
# имитируем UniFi: в mangle PREROUTING уже есть её переход
iptables -t mangle -A PREROUTING -j UBIOS_PREROUTING_PBR
$G apply
ck "FORWARD: AWG_GUARD первой" 'iptables -S FORWARD | sed -n 2p | grep -q -- "-j AWG_GUARD"'
ck "DROP помеченного в eth3" 'iptables -S AWG_GUARD | grep -q -- "-o eth3 -m mark --mark 0x6a0000/0x7e0000 -j DROP"'
ck "ip6tables: REJECT помеченного" 'ip6tables -S AWG_GUARD | grep -q -- "-o eth3 -m mark --mark 0x6a0000/0x7e0000 -j REJECT"'
ck "ip6tables: REJECT клиентов VPN-сервера" 'ip6tables -S AWG_GUARD | grep -q -- "-i wgsrv1 -o eth3 -j REJECT"'
ck "домены: AWG_DOM_PRE первой в PREROUTING" 'iptables -t mangle -S PREROUTING | sed -n 2p | grep -q -- "-j AWG_DOM_PRE"'
ck "домены: маркировка из br+ по набору" 'iptables -t mangle -S AWG_DOM_PRE | grep -q -- "-i br+ -m set --match-set AWG_DOM dst -j MARK --set-xmark 0x6a0000/0x7e0000"'
ck "домены: и клиенты VPN-сервера роутера (wgsrv+)" 'iptables -t mangle -S AWG_DOM_PRE | grep -q -- "-i wgsrv+ -m set --match-set AWG_DOM dst -j MARK --set-xmark 0x6a0000/0x7e0000"'
ck "исключения: AWG_DIRECT_POST последней" 'iptables -t mangle -S PREROUTING | tail -n1 | grep -q -- "-j AWG_DIRECT_POST"'
ck "исключения: подсеть и набор снимают метку (и флаг kill switch 0x10000 — иначе blackhole UniFi)" 'iptables -t mangle -S AWG_DIRECT_POST | grep -q -- "-d 10.99.0.0/16 -j MARK --set-xmark 0x0/0x7f0000" && iptables -t mangle -S AWG_DIRECT_POST | grep -q -- "--match-set AWG_DIRECT dst -j MARK --set-xmark 0x0/0x7f0000"'
ck "наборы ipset созданы" 'grep -qx AWG_DOM $STUB/ipsets && grep -qx AWG_DIRECT $STUB/ipsets'
n1=$(iptables -S AWG_GUARD | wc -l); $G apply; $G apply
ck "идемпотентность (число правил не растёт)" '[ "$(iptables -S AWG_GUARD | wc -l)" = "$n1" ] && [ "$(iptables -t mangle -S PREROUTING | grep -c AWG_)" = 2 ]'
# UniFi добавила свой переход после нашего: исключения должны вернуться в конец
iptables -t mangle -A PREROUTING -j UBIOS_LATE
$G apply
ck "после перестановки UniFi исключения снова последние" 'iptables -t mangle -S PREROUTING | tail -n1 | grep -q -- "-j AWG_DIRECT_POST"'
# UniFi вставила своё правило в начало FORWARD
iptables -I FORWARD 1 -j UBIOS_FORWARD
$G apply
ck "после вставки UniFi AWG_GUARD снова первая" 'iptables -S FORWARD | sed -n 2p | grep -q -- "-j AWG_GUARD"'
out=$($G check); rc=$?
ck "check: без FAIL" '[ $rc = 0 ] && ! echo "$out" | grep -q "^FAIL"'
echo "$out" | sed 's/^/        /'
sed -i 's/^TUN_DOMAINS=.*/TUN_DOMAINS=""/; s/^DIRECT_DOMAINS=.*/DIRECT_DOMAINS=""/; s/^DIRECT_SUBNETS=.*/DIRECT_SUBNETS=""/' $DD/awg.env
$G apply
ck "домены выключены: правил маркировки нет" '! iptables -t mangle -S AWG_DOM_PRE | grep -q MARK'
# дополнительный маршрут (#22): его метка тоже не выпускается в WAN; IPv6 через туннель (#23) — защита IPv6 остаётся
mkdir -p $DD/route.d; printf 'RAIL_IF="wgclt2"\nMARK="0x6c0000/0x7e0000"\nTABLE="179"\nTUNNELS="awgmain"\n' > $DD/route.d/r2.env
printf 'LEAK_V6=route\n' >> $DD/awg.env
$G apply
ck "маршрут r2: DROP его метки в WAN (IPv4 и IPv6)" 'iptables -S AWG_GUARD | grep -q -- "-o eth3 -m mark --mark 0x6c0000/0x7e0000 -j DROP" && ip6tables -S AWG_GUARD | grep -q -- "-o eth3 -m mark --mark 0x6c0000/0x7e0000 -j REJECT"'
ck "IPv6 через туннель: REJECT помеченного IPv6 в WAN остаётся" 'ip6tables -S AWG_GUARD | grep -q -- "-o eth3 -m mark --mark 0x6a0000/0x7e0000 -j REJECT"'
# перехват DNS (#39): UniFi уже держит FORWARD и nat PREROUTING (её переход должен остаться первым в nat)
iptables -A FORWARD -j UBIOS_FORWARD_JUMP; iptables -t nat -A PREROUTING -j UBIOS_PREROUTING_JUMP
printf 'DNS_INTERCEPT=yes\n' >> $DD/awg.env; $G apply
ck "DNS: перехват последним в nat PREROUTING, после UniFi" 'iptables -t nat -S PREROUTING | sed -n 2p | grep -q UBIOS_PREROUTING_JUMP && iptables -t nat -S PREROUTING | tail -n1 | grep -q -- "-j AWG_DNS_PRE"'
ck "DNS: вся LAN, UDP и TCP, только к чужим адресам" 'iptables -t nat -S AWG_DNS_PRE | grep -q -- "-i br+ -p udp --dport 53 -m addrtype ! --dst-type LOCAL -j REDIRECT --to-ports 53" && iptables -t nat -S AWG_DNS_PRE | grep -q -- "-i br+ -p tcp --dport 53"'
ck "DNS: без DNS_BLOCK_DOT 853 не трогается" '! iptables -S FORWARD | grep -q AWG_DNS_FWD'
printf 'DNS_BLOCK_DOT=yes\n' >> $DD/awg.env; $G apply
ck "DoT: IPv6 DNS и DoT мимо роутера отклоняются (вся LAN)" 'ip6tables -S AWG_DNS_FWD | grep -q -- "-i br+ -p udp --dport 53 -j REJECT" && ip6tables -S AWG_DNS_FWD | grep -q -- "--dport 853" && iptables -S AWG_DNS_FWD | grep -q -- "-i br+ -p tcp --dport 853 -j REJECT"'
printf 'DNS_CLIENTS="192.168.1.50 192.168.1.64/28"\n' >> $DD/awg.env; $G apply
ck "DNS: только выбранные клиенты" 'iptables -t nat -S AWG_DNS_PRE | grep -q -- "-s 192.168.1.50 -p udp" && iptables -t nat -S AWG_DNS_PRE | grep -q -- "-s 192.168.1.64/28 -p tcp" && ! iptables -t nat -S AWG_DNS_PRE | grep -q "br+"'
ck "DoT: отказ 853 сразу после AWG_GUARD (защита остаётся первой)" 'iptables -S FORWARD | sed -n 2p | grep -q -- "-j AWG_GUARD" && iptables -S FORWARD | sed -n 3p | grep -q -- "-j AWG_DNS_FWD" && iptables -S AWG_DNS_FWD | grep -q -- "-s 192.168.1.50 -p tcp --dport 853 -j REJECT"'
ck "DoT: для выбранных клиентов правил IPv6 нет (их IPv6 неизвестны)" '! ip6tables -S FORWARD | grep -q AWG_DNS_FWD'
iptables -I FORWARD 1 -j UBIOS_X; $G apply >/dev/null
ck "DNS: порядок восстанавливается, переходы не двоятся" '[ "$(iptables -S FORWARD | grep -c -- "-j AWG_DNS_FWD")" = 1 ] && iptables -S FORWARD | sed -n 2p | grep -q AWG_GUARD && iptables -S FORWARD | sed -n 3p | grep -q AWG_DNS_FWD'
out=$($G check)
ck "check: DNS в отчёте" 'echo "$out" | grep -q "^OK     DNS устройств (192.168.1.50 192.168.1.64/28)" && echo "$out" | grep -q "^OK     DNS-over-TLS" && ! echo "$out" | grep -q "^FAIL"' || echo "$out"
sed -i 's/^DNS_INTERCEPT=.*/DNS_INTERCEPT=no/' $DD/awg.env; $G apply
ck "DNS выключен: цепочки убраны" '! iptables -t nat -S PREROUTING | grep -q AWG_ && ! iptables -S FORWARD | grep -q AWG_DNS_FWD && ! ip6tables -S FORWARD | grep -q AWG_DNS_FWD'
sed -i 's/^DNS_INTERCEPT=.*/DNS_INTERCEPT=yes/' $DD/awg.env; $G apply
# бюджет процессов (1.8): обычный проход службы (ничего не менялось) — не больше 5 внешних команд (в 1.7.0 — ~50)
SH=$T/shim; mkdir -p $SH; CNT=$T/execs.log
for c in date grep sed awk cat cut tr head tail sort wc mv rm mkdir stat sleep ip iptables ip6tables ipset md5sum flock logger; do
  printf '#!/bin/bash\necho %s >> "%s"\nIFS=: read -ra P <<< "$PATH"\nfor d in "${P[@]}"; do [ "$d" = "%s" ] && continue; [ -x "$d/%s" ] && exec "$d/%s" "$@"; done\nexit 127\n' \
    "$c" "$CNT" "$SH" "$c" "$c" > $SH/$c
done
chmod +x $SH/*
# WANS_TTL — пересмотр WAN раз в 30 с (не каждый проход) в окно замера не попадает: меряется обычный проход
WANS_TTL=3600 PATH=$SH:$PATH bash "$COMP/guard.sh" run > /dev/null 2>&1 &
# пауза между проходами (1.10.8) — один sleep на проход, считается отдельно от бюджета работы
GP=$!; sleep 2; : > $CNT; sleep 10; ng=$(grep -vcx sleep $CNT); gs=$(grep -cx sleep $CNT); np=$(grep -cx flock $CNT); kill -TERM $GP; wait $GP 2>/dev/null
ck "guard: обычный проход — не больше 5 внешних команд и одной паузы (проходов $np, команд $ng, sleep $gs; $(sort $CNT | uniq -c | sort -rn | head -4 | awk '{printf "%s×%s ", $2, $1}'))" '[ "$np" -ge 1 ] && [ "$ng" -le $((5 * np)) ] && [ "$gs" -le $((np + 1)) ]'
# защита входящих (1.10.1): сторож сам запускает сверку sec.sh, когда SEC_PROTECT=yes (раньше не видел настройку)
printf '#!/bin/bash\necho "$1" >> "%s/sec.calls"\n' "$T" > "$DD/sec.sh"; chmod +x "$DD/sec.sh"
printf 'SEC_PROTECT=yes\n' >> $DD/awg.env
bash "$COMP/guard.sh" run > /dev/null 2>&1 & GP=$!; sleep 13; kill -TERM $GP; wait $GP 2>/dev/null
ck "защита входящих: сторож запускает сверку sec.sh (SEC_PROTECT=yes)" 'grep -qx ensure "$T/sec.calls"'
rm -f "$DD/sec.sh"
printf '\nCLIENT_ROUTES="aa:bb:cc:dd:ee:20,vpn aa:bb:cc:dd:ee:41,direct"\nLEAK_GUARD=no\nLEAK_V6=block\n' >> "$DD/awg.env"
$G apply
ck "маршрут устройства: VPN ставит основную метку, прямой очищает её" 'iptables -t mangle -S AWG_DIRECT_POST | grep -q "ee:20 .*MARK --set-xmark 0x6a0000/0x7f0000" && iptables -t mangle -S AWG_DIRECT_POST | grep -q "ee:41 .*MARK --set-xmark 0x0/0x7f0000"'
ck "ручные маршруты завершают цепочку до исключений и GeoIP" 'iptables -t mangle -S AWG_DIRECT_POST | awk "/ee:20 .* -j RETURN$/{seen=1} /ee:20 .* -j MARK/{seen=0} /--match-set AWG_GEO dst/{exit !seen} END{if (!seen) exit 1}"'
ck "у клиента только VPN выход в WAN заблокирован даже без общего LEAK_GUARD" 'iptables -S AWG_GUARD | grep -q "ee:20 .*! -o awg+ -j DROP" && ip6tables -S AWG_GUARD | grep -q "ee:20 .*REJECT"'
ck "локальный IPv4 для VPN-клиента исключён из правила" 'iptables -S AWG_GUARD | grep -q "ee:20 .* -d 192.168.0.0/16 -j RETURN"'
printf 'LEAK_V6=route\n' >> "$DD/awg.env"
$G apply
printf 'WAN_FALLBACK=1\n' > "$AWG_RUN/awg-state"
printf 'LEAK_GUARD=yes\n' >> "$DD/awg.env"
$G apply
ck "аварийный WAN снимает блокировку только для основного маршрута" 'iptables -S AWG_GUARD | grep -q "ee:20 .* -j RETURN" && ! iptables -S AWG_GUARD | grep -q "ee:20 .*! -o awg+" && ! iptables -S AWG_GUARD | grep -q "0x6a0000/0x7e0000.*DROP" && iptables -S AWG_GUARD | grep -q "0x6c0000/0x7e0000.*DROP"'
rm -f "$AWG_RUN/awg-state"
printf 'LEAK_GUARD=no\n' >> "$DD/awg.env"
$G apply
ck "IPv6 помечается для VPN, при отсутствии маршрута WAN заблокирован" 'ip6tables -t mangle -S AWG_DIRECT_POST | grep -q "ee:20 .*MARK --set-xmark 0x6a0000/0x7f0000" && ip6tables -S AWG_GUARD | grep -q "ee:20 .*! -o awg+ -j DROP"'
printf 'CLIENT_ROUTES=""\n' >> "$DD/awg.env"
$G apply
ck "отмена ручной политики удаляет правила устройств" '! iptables -t mangle -S AWG_DIRECT_POST | grep -q mac-source && ! ip6tables -t mangle -S PREROUTING | grep -q AWG_DIRECT_POST'
printf 'EXTRA_SUBNETS_MODE=policy\nLISTS_MODE=geoip\nDIRECT_DOMAINS="gosuslugi.ru"\n' >> "$DD/awg.env"
printf '#!/bin/sh\nexit 0\n' > "$DD/lists.sh"
chmod 755 "$DD/lists.sh"
ipset create AWG_GEO hash:net
ipset add AWG_GEO 203.0.113.0/24
ipset create AWG_LIST hash:net
ipset add AWG_LIST 198.51.100.0/24
$G apply
ck "VPN-сеть: метка перед GeoIP и исключениями" 'iptables -t mangle -S AWG_DIRECT_POST | awk "index(\$0, \"-s 192.168.3.0/24 -m mark --mark 0x0/0x7e0000 -j MARK --set-xmark 0x6a0000/0x7e0000\"){seen=NR} /--match-set AWG_GEO dst/{geo=NR} /--match-set AWG_DIRECT dst/{direct=NR} END{exit !(seen && direct>seen && geo>seen)}"'
printf 'LISTS_MODE=blocked\n' >> "$DD/awg.env"
$G apply
ck "VPN-сеть: метка перед проверкой списка" 'iptables -t mangle -S AWG_DIRECT_POST | awk "/-s 192.168.3.0.*--set-xmark 0x6a0000/{seen=NR} /--match-set AWG_LIST dst/{list=NR} END{exit !(seen && list>seen)}"'
printf 'EXTRA_SUBNETS_MODE=all\n' >> "$DD/awg.env"
$G apply
ck "VPN-сеть: режим всего трафика убирает дополнительную маркировку" '! iptables -t mangle -S AWG_DIRECT_POST | grep -q -- "-s 192.168.3.0/24"'
$G remove
ck "remove: цепочек нет" '! iptables -S FORWARD | grep -q AWG_GUARD && ! iptables -t mangle -S PREROUTING | grep -q AWG_ && ! ip6tables -S FORWARD | grep -q AWG_GUARD && ! iptables -t nat -S PREROUTING | grep -q AWG_ && ! iptables -S FORWARD | grep -q AWG_DNS'
echo "guard: провалов $fails"; rm -rf $T; exit $fails
