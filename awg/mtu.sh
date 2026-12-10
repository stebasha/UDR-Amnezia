#!/bin/bash
# awg-mtu: подбор MTU туннеля. Меряет максимальный размер пакета без фрагментации на пути роутер → сервер
# (DF-ping через WAN) и вычитает накладные расходы AmneziaWG (IPv4 20 + UDP 8 + WireGuard 32 = 60 байт, плюс S4 из конфига).
#   mtu.sh [туннель]            только показать рекомендацию
#   mtu.sh [туннель] --apply    записать MTU в конфиг и перезапустить туннель (с резервной копией конфига)
# ICMP на пути должен проходить. Если нет — скрипт скажет об этом и ничего не изменит.
DD=${DD:-/data/awg}
[ -r "$DD/awg.env" ] && . "$DD/awg.env"
MAIN=${MAIN:-awgmain}; BACKUP=${BACKUP:-}; WANIF=${WANIF:-}
TUNS="$MAIN${BACKUP:+ $BACKUP}${TUNNELS_EXTRA:+ $TUNNELS_EXTRA}"
APPLY=0; ONE=""
for a in "$@"; do case "$a" in --apply) APPLY=1;; -h|--help) sed -n '2,8p' "$0"; exit 0;; *) ONE=$a;; esac; done
if [ -n "$ONE" ]; then
  case " $TUNS " in *" $ONE "*) TUNS=$ONE;; *) echo "  неизвестный туннель: $ONE"; exit 1;; esac
fi

conf_for(){ case "$1" in "$MAIN") echo main.conf;; "${BACKUP:-awgbackup}") [ -f "$DD/backup.conf" ] && echo backup.conf || echo client.conf;; *) echo "$1.conf";; esac; }
wan_if(){ [ -n "$WANIF" ] && { echo "$WANIF"; return; }; ip -4 route show table all 2>/dev/null | awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | grep -v -E '^(awg|wg|lo|wgclt)' | head -n1; }
WAN=$(wan_if)
df_ping(){ ping -I "$WAN" -M "do" -c 1 -W 2 -s "$1" "$2" >/dev/null 2>&1; }   # 0 — пакет с payload $1 дошёл без фрагментации

tunnel_https(){
  local host code
  for host in 1.1.1.1 8.8.8.8; do
    code=$(curl -4 -ks --interface "$1" --connect-timeout 2 -m 4 -o /dev/null -w '%{http_code}' "https://$host/") &&
      [[ $code =~ ^[1-5][0-9]{2}$ ]] && return 0
  done
  return 1
}

tunnel_size(){
  local host output limited=0
  for host in 1.1.1.1 8.8.8.8 9.9.9.9; do
    output=$(LC_ALL=C ping -I "$1" -M "do" -c 1 -W 1 -s "$(($2 - 28))" "$host" 2>&1) && return 0
    if grep -qiE 'message too long|frag needed|packet too big' <<< "$output" ||
       ping -I "$1" -M "do" -c 1 -W 1 -s 56 "$host" >/dev/null 2>&1; then limited=1; fi
  done
  [ "$limited" = 1 ] && return 1
  return 2
}

apply_mtu(){  # тот же замок защищает правку, перезапуск, проверку и откат
  (
    local t=$1 cf=$2 rec=$3 before=$4 backup attempt size_status=0
    flock -w 30 9 || { echo "  туннель сейчас перезапускается"; exit 1; }
    if [ "$(sha256sum < "$cf")" != "$before" ]; then
      echo "  конфиг изменился во время замера — повторите подбор"
      exit 1
    fi
    backup=$(mktemp "$cf.pre-mtu.$(date +%s).XXXXXX") || exit 1
    cp -p "$cf" "$backup" || { rm -f "$backup"; exit 1; }
    rollback(){
      trap - EXIT INT TERM
      if cp -p "$backup" "$cf" && "$DD/up.sh" "$t" >/dev/null 2>&1; then
        echo "  прежний конфиг возвращён"
      else
        echo "  автоматический откат не завершён, копия: $backup"
      fi
    }
    trap rollback EXIT
    trap 'exit 1' INT TERM
    if grep -qiE '^[[:space:]]*MTU[[:space:]]*=' "$cf"; then
      sed -i -E "s/^[[:space:]]*[Mm][Tt][Uu][[:space:]]*=.*/MTU = $rec/" "$cf" || exit 1
    else
      sed -i -E "0,/^[[:space:]]*Address[[:space:]]*=.*/s//&\nMTU = $rec/" "$cf" || exit 1
    fi
    chmod 600 "$cf"
    "$DD/up.sh" "$t" >/dev/null 2>&1 || { echo "  туннель не поднялся"; exit 1; }
    for attempt in 1 2 3; do
      tunnel_https "$t" && break
      [ "$attempt" != 3 ] || { echo "  после изменения HTTPS через туннель не отвечает"; exit 1; }
      sleep 1
    done
    tunnel_size "$t" "$rec" || size_status=$?
    if [ "$size_status" = 1 ]; then
      echo "  новый размер не проходит по ICMP, возвращаю прежний MTU"
      exit 1
    fi
    trap - EXIT INT TERM
    echo "  записано MTU = $rec, HTTPS через туннель работает"
    [ "$size_status" != 2 ] || echo "  ICMP внутри туннеля не отвечает, полный размер не подтверждён"
    ls -t "$cf".pre-mtu.* 2>/dev/null | tail -n +4 | xargs -r rm -f
  ) 9>"${AWG_RUN:-/run}/awg-tun-$1.lock"
}

# максимальный payload, проходящий до цели, бинарным поиском
maxpayload(){
  local tgt=$1 lo=56 hi=1472 mid
  df_ping $lo "$tgt" || return 1
  df_ping $hi "$tgt" && { echo $hi; return 0; }
  while [ $((hi - lo)) -gt 1 ]; do mid=$(( (lo + hi) / 2 )); if df_ping $mid "$tgt"; then lo=$mid; else hi=$mid; fi; done
  echo $lo
}

rc=0
for t in $TUNS; do
  echo "== $t =="
  case " ${XRAY_TUNNELS:-} " in *" $t "*) echo "  этот подбор MTU предназначен для AmneziaWG"; [ -z "$ONE" ] || rc=1; continue;; esac
  cf=$DD/$(conf_for "$t")
  [ -f "$cf" ] || { echo "  нет конфига $cf"; rc=1; continue; }
  ep=$(awk -F' *= *' 'tolower($1)=="endpoint"{print $2; exit}' "$cf" | tr -d ' \r'); ep=${ep%:*}; ep=${ep#[}; ep=${ep%]}
  case "$ep" in *[!0-9.]*) ep=$(getent ahostsv4 "$ep" 2>/dev/null | awk 'NR==1{print $1}');; esac
  before=$(sha256sum < "$cf") || { rc=1; continue; }
  saved=$(awk -F' *= *' 'tolower($1)=="mtu"{print $2; exit}' "$cf" | tr -d ' \r')
  cur=$(cat "${AWG_SYSNET:-/sys/class/net}/$t/mtu" 2>/dev/null)
  cur=${cur:-$saved}
  [[ $cur =~ ^[0-9]+$ ]] || cur=""
  s4=$(awk -F' *= *' '$1=="S4"{print $2; exit}' "$cf" | tr -d ' \r'); [[ $s4 =~ ^[0-9]+$ ]] || s4=0
  echo "  WAN: ${WAN:-?}, сервер: ${ep:-?}, текущий MTU: ${cur:-?}, S4: $s4"
  tgt=$ep; mp=""
  [ -n "$tgt" ] && mp=$(maxpayload "$tgt")
  if [ -z "$mp" ]; then
    echo "  сервер не отвечает на ICMP, меряю путь до 1.1.1.1 (приближение)"
    tgt=1.1.1.1; mp=$(maxpayload "$tgt")
  fi
  if [ -z "$mp" ]; then echo "  ICMP через WAN не проходит: подобрать MTU автоматически нельзя. Оставьте 1380 или задайте вручную (1280–1420)."; rc=1; continue; fi
  pm=$((mp + 28)); rec=$((pm - 60 - s4)); [ $rec -lt 1280 ] && rec=1280; [ $rec -gt 1420 ] && rec=1420
  if [ "$tgt" != "$ep" ] && [ -n "$cur" ] && [ "$rec" -gt "$cur" ]; then
    echo "  замер до другого узла недостаточен для повышения MTU; оставляю $cur"
    continue
  fi
  echo "  путь до $tgt без фрагментации: $pm байт → рекомендуемый MTU туннеля: $rec"
  if [ -n "$cur" ] && [ "$cur" -le "$rec" ] && [ $((rec - cur)) -le 8 ]; then
    echo "  текущий MTU ($cur) укладывается в расчёт по WAN."
    if [ "$APPLY" = 0 ] || [ "$saved" = "$cur" ]; then continue; fi
    rec=$cur
  fi
  [ -n "$cur" ] && [ "$cur" -gt "$rec" ] && echo "  ВНИМАНИЕ: текущий MTU ($cur) больше рекомендуемого: возможны зависания больших загрузок."
  if [ $APPLY = 1 ]; then
    apply_mtu "$t" "$cf" "$rec" "$before" || rc=1
  else echo "  применить: $0 $t --apply"; fi
done
exit $rc
