#!/bin/bash
# shellcheck disable=SC2034  # переменные используются в строках проверок (eval)
# subnets.sh (awg-subnets) на заглушке ip с состоянием: правила 6100/6101, маршрут подсети в таблице PBR, уборка лишнего,
# и что в обычном проходе ничего не переписывается. Запуск: bash tests/t_subnets.sh <папка awg>
SRC=$(cd "${1:-$(dirname "$0")/../awg}" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export DD=$T/dd STUB=$T/stub AWG_RUN=$T/run
mkdir -p "$DD" "$STUB" "$AWG_RUN" "$T/bin"
cat > "$T/bin/ip" <<'S'
#!/bin/bash
# заглушка ip: правила — $STUB/rules, таблицы — $STUB/rt-N, подсети VPN-сервера — $STUB/vpn («подсеть интерфейс»)
S=$STUB; echo "ip $*" >> $S/ip.log
[ "$1" = -4 ] && shift
numeric=no
if [ "$1" = -N ]; then numeric=yes; shift; fi
tname(){ [ "$1" = 254 ] && echo main || { [ "$1" = 178 ] && echo 178.wgclt1 || echo "$1"; }; }
case "$1 $2" in
  "rule show")
    if [ "$numeric" = yes ]; then sed -e 's/lookup main/lookup 254/g' -e 's/lookup 178.wgclt1/lookup 178/g' "$S/rules" 2>/dev/null
    else cat "$S/rules" 2>/dev/null; fi;;
  "rule add"|"rule del")
    op=$2; shift 3; src=$1; shift
    mark=""; tb=""; sp=""; pr=""; proto=""
    while [ $# -gt 1 ]; do
      case "$1" in
        fwmark) [ "$2" = 0/0 ] || mark=" fwmark $2";;
        lookup) tb=$(tname "$2");;
        suppress_prefixlength) sp=" suppress_prefixlength $2";;
        priority) pr=$2;;
        proto) proto=" proto $2";;
      esac
      shift 2
    done
    printf -v line '%s:\tfrom %s%s lookup %s%s%s' "$pr" "$src" "$mark" "$tb" "$sp" "$proto"
    if [ "$op" = add ]; then
      [ ! -e "$S/reject_mark" ] || [ -z "$mark" ] || exit 2
      echo "$line" >> "$S/rules"
    else
      [ ! -e "$S/reject_del" ] || exit 2
      [ -n "$proto" ] || exit 2
      n=$(grep -n -m1 -Fx "$line" "$S/rules" 2>/dev/null | cut -d: -f1)
      [ -n "$n" ] || exit 2
      sed -i "${n}d" "$S/rules"
    fi;;
  "route show")
    if [ "$4" != all ]; then cat "$S/rt-$4" 2>/dev/null
    elif [ "$5" = to ]; then awk -v s="$6" '$1==s {print s" dev "$2" proto 2 scope 253"}' "$S/vpn"
    elif [ "$5" = proto ]; then
      for f in "$S"/rt-*; do [ -f "$f" ] || continue
        awk -v p="$6" -v tb="${f##*-}" '$4=="proto" && $5==p {print $1, $2, $3, "table", tb, $4, $5, "scope 253"}' "$f"
      done
    fi;;
  "route add")
    f=$S/rt-${!#}
    [ ! -e "$S/reject-add-$5" ] || exit 2
    if grep -Fq "$3 " "$f" 2>/dev/null; then exit 2; fi
    echo "$3 dev $5 proto $7 scope link" >> "$f";;
  "route del")
    [ "$6 $7" = "proto 98" ] || exit 2
    f=$S/rt-${!#}; n=$(grep -n -m1 -Fx "$3 dev $5 proto $7 scope link" "$f" | cut -d: -f1)
    [ -n "$n" ] || exit 2
    sed -i "${n}d" "$f";;
esac
exit 0
S
printf '#!/bin/bash\n[ ! -e "$STUB/guard_pending" ]\n' > "$T/bin/iptables"
chmod 755 "$T"/bin/*; export PATH="$T/bin:$PATH"
printf 'TABLE=178\nEXTRA_SUBNETS="192.168.3.0/24"\n' > "$DD/awg.env"
echo "192.168.3.0/24 wgsrv1" > "$STUB/vpn"
: > "$STUB/rules"
G="bash $SRC/subnets.sh"; fails=0
ck(){ if eval "$2"; then echo "  OK   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi; }
nr(){ grep -c -E "^$1:[[:space:]]+from $2 lookup $3" "$STUB/rules" 2>/dev/null; }

$G apply
ck "подсеть: правило 6100 (локальное остаётся локальным) и 6101 в таблицу PBR" '[ "$(nr 6100 192.168.3.0/24 main)" = 1 ] && [ "$(nr 6101 192.168.3.0/24 178.wgclt1)" = 1 ]'
ck "подсеть: маршрут к клиентам VPN-сервера в таблице PBR" 'grep -qx "192.168.3.0/24 dev wgsrv1 proto 98 scope link" "$STUB/rt-178"'
: > "$STUB/ip.log"; $G apply
ck "обычный проход: ничего не добавляется и не переписывается (только чтение)" '! grep -qE "rule (add|del)|route (add|replace|del)" "$STUB/ip.log" && [ "$(grep -c . "$STUB/ip.log")" -le 4 ]'
printf '192.168.3.0/24 wgsrv2\n' > "$STUB/vpn"
touch "$STUB/reject-add-wgsrv2"
ck "при отказе публикации нового маршрута возвращается прежний" '! $G apply && grep -Fxq "192.168.3.0/24 dev wgsrv1 proto 98 scope link" "$STUB/rt-178"'
rm -f "$STUB/reject-add-wgsrv2"
ck "при смене интерфейса собственный маршрут переносится на новый dev" '$G apply && grep -Fxq "192.168.3.0/24 dev wgsrv2 proto 98 scope link" "$STUB/rt-178" && ! grep -q wgsrv1 "$STUB/rt-178"'
printf '192.168.3.0/24 wgsrv1\n' > "$STUB/vpn"
ck "собственный маршрут можно вернуть на первоначальный dev" '$G apply && grep -Fxq "192.168.3.0/24 dev wgsrv1 proto 98 scope link" "$STUB/rt-178" && ! grep -q wgsrv2 "$STUB/rt-178"'
printf '6100:\tfrom 192.168.3.0/24 lookup main suppress_prefixlength 0 proto 98\n' >> "$STUB/rules"
$G apply
ck "лишняя копия правила убрана" '[ "$(nr 6100 192.168.3.0/24 main)" = 1 ]'
printf '6101:\tfrom 10.99.0.0/24 lookup 178.wgclt1\n6101:\tfrom 10.99.0.0/24 lookup 178.wgclt1 proto 98\n' >> "$STUB/rules"
printf '10.99.0.0/24 dev admin0 proto 4 scope link\n' >> "$STUB/rt-178"
$G apply
ck "вне списка удаляется только правило с протоколом владельца" '[ "$(nr 6101 10.99.0.0/24 178)" = 1 ] && ! grep -q "10.99.0.0/24.*proto 98" "$STUB/rules" && grep -q "^10.99.0.0/24 dev admin0" "$STUB/rt-178"'
sed -i 's/^TABLE=178/TABLE=179/' "$DD/awg.env"; $G apply
ck "сменилась таблица PBR: правило 6101 ведёт в новую, старое убрано вместе с принадлежащим ему маршрутом" '[ "$(nr 6101 192.168.3.0/24 179)" = 1 ] && [ "$(nr 6101 192.168.3.0/24 178)" = 0 ] && ! grep -q "192.168.3.0/24" "$STUB/rt-178"'
printf 'EXTRA_SUBNETS_MODE=policy\nMARK=0x6a0000/0x7e0000\n' >> "$DD/awg.env"
touch "$STUB/guard_pending"; $G apply
ck "до готовности маркировки прежнее правило остаётся" '[ "$(nr 6101 192.168.3.0/24 179)" = 1 ] && ! grep -q fwmark "$STUB/rules"'
rm -f "$STUB/guard_pending"
touch "$STUB/reject_mark"; $G apply
ck "при ошибке ядра прежнее правило остаётся" '[ "$(nr 6101 192.168.3.0/24 179)" = 1 ] && ! grep -q fwmark "$STUB/rules"'
rm -f "$STUB/reject_mark"
$G apply
ck "общая политика: правило 6101 требует метку, локальное правило и обратный маршрут сохранены" 'grep -q "^6101:.*from 192.168.3.0/24 fwmark 0x6a0000/0x7e0000 lookup 179 proto 97$" "$STUB/rules" && [ "$(nr 6101 192.168.3.0/24 179)" = 0 ] && [ "$(nr 6100 192.168.3.0/24 main)" = 1 ] && grep -q "^192.168.3.0/24 dev wgsrv1" "$STUB/rt-179"'
printf 'EXTRA_SUBNETS_MODE=all\n' >> "$DD/awg.env"; $G apply
ck "обратное переключение не оставляет правила с меткой" '[ "$(nr 6101 192.168.3.0/24 179)" = 1 ] && ! grep -q fwmark "$STUB/rules"'
sed -i 's/^EXTRA_SUBNETS=.*/EXTRA_SUBNETS=""/' "$DD/awg.env"; $G apply
ck "подсети убраны из настроек: свои правила и маршрут сняты" '! grep -q "192.168.3.0/24" "$STUB/rules" && ! grep -q "192.168.3.0/24" "$STUB/rt-179"'

# Обновление с версии без протокола. Совпадающую конфигурацию используем до очистки ядра,
# а смену режима/таблицы блокируем при неоднозначном владельце.
sed -i 's/^EXTRA_SUBNETS=.*/EXTRA_SUBNETS="192.168.3.0\/24"/' "$DD/awg.env"
printf '6100:\tfrom 192.168.3.0/24 lookup main suppress_prefixlength 0\n6101:\tfrom 192.168.3.0/24 lookup 179\n' >> "$STUB/rules"
printf '192.168.3.0/24 dev wgsrv1 scope link\n' >> "$STUB/rt-179"
cp "$STUB/rules" "$T/legacy-rules"
: > "$STUB/ip.log"
ck "обновление со старой версией сохраняет совпадающие правила и маршруты без перезаписи" '$G apply && cmp -s "$T/legacy-rules" "$STUB/rules" && ! grep -qE "rule (add|del)|route (add|replace|del)" "$STUB/ip.log"'
printf 'EXTRA_SUBNETS_MODE=policy\n' >> "$DD/awg.env"
ck "старое правило all не удаляется автоматически при переходе в policy" '! $G apply && cmp -s "$T/legacy-rules" "$STUB/rules" && grep -qx "192.168.3.0/24 dev wgsrv1 scope link" "$STUB/rt-179"'
ck "проверка сообщает о конфликте старого правила с новой политикой" '$G check > "$T/check"; grep -q "без метки владельца конфликтует" "$T/check"'
ck "явное удаление сохраняет старые и чужие правила и маршруты" '$G remove && cmp -s "$T/legacy-rules" "$STUB/rules" && grep -qx "192.168.3.0/24 dev wgsrv1 scope link" "$STUB/rt-179"'
sed -i '/192\.168\.3\.0\/24/d' "$STUB/rules"
sed -i '/192\.168\.3\.0\/24/d' "$STUB/rt-179"
ck "после очистки записей ядра новая политика сходится" '$G apply && grep -q "fwmark .* lookup 179 proto 97" "$STUB/rules"'
touch "$STUB/reject_del"
ck "при ошибке удаления своего правила соответствующий маршрут сохранён" '! $G remove && grep -q "^192.168.3.0/24 dev wgsrv1 proto 98" "$STUB/rt-179"'
rm -f "$STUB/reject_del"
ck "повтор удаления убирает свои правила и маршрут" '$G remove && ! grep -q "192.168.3.0/24" "$STUB/rules" && ! grep -q "192.168.3.0/24" "$STUB/rt-179"'
printf '192.168.3.0/24 dev admin0 proto 4 scope link\n' >> "$STUB/rt-179"
: > "$STUB/ip.log"
ck "конфликтующий чужой маршрут не изменяется" '! $G apply && grep -q "^192.168.3.0/24 dev admin0 proto 4" "$STUB/rt-179" && ! grep -q "fwmark" "$STUB/rules" && ! grep -qE "route (add|replace|del)" "$STUB/ip.log"'
printf '192.168.3.0/24 dev wgsrv1 proto 98 scope link\n' > "$STUB/rt-180"
ck "осиротевший маршрут владельца убирается после повторного запуска" '$G remove && ! grep -q "192.168.3.0/24" "$STUB/rt-180" && grep -q "^192.168.3.0/24 dev admin0 proto 4" "$STUB/rt-179"'
echo "== subnets: ошибок $fails"; [ $fails = 0 ]
