#!/bin/bash
# awg-backup: резервная копия настроек (конфиги с ключами, awg.env, telegram.env, юниты, скрипты) в один зашифрованный файл.
#   backup.sh create [-o ФАЙЛ] [--with-bins] [--plain] [--pass-file Ф]
#   backup.sh list
#   backup.sh restore ФАЙЛ [--pass-file Ф]
#   backup.sh verify  ФАЙЛ [--pass-file Ф]
#   backup.sh auto        копия по расписанию (#12): пароль из backup.pass, проверка расшифровкой, отправка на VPS и/или в Telegram
#   backup.sh ship ФАЙЛ   отправить готовую копию туда же, куда автокопию
#   backup.sh vps-test    проверить вход на VPS ключом роутера и запись в папку копий
#   backup.sh timer       включить/выключить расписание по BK_AUTO (no|daily|weekly) в backup.env
# Шифрование: openssl AES-256-CBC, PBKDF2 200000 итераций. Пароль: запрос в терминале, либо переменная AWG_BACKUP_PASS,
# либо файл (--pass-file). Без пароля копия не читается: храните пароль отдельно от файла.
# Копии лежат в /data/awg/backups (хранятся последние BK_KEEP, по умолчанию 7), скопируйте файл на компьютер:
#   scp root@РОУТЕР:/data/awg/backups/ФАЙЛ .
# Автокопия: настройки в backup.env (панель: «Резервные копии → Автокопия»), пароль в backup.pass (600).
DD=${DD:-/data/awg}
BK=$DD/backups
RKEY=${RKEY:-$DD/ssh/id_ed25519}
umask 077
cmd=${1:-help}; shift
OUT=""; PLAIN=0; BINS=0; PF=""; FILE=""
while [ $# -gt 0 ]; do case "$1" in
  -o) OUT=$2; shift;; --plain) PLAIN=1;; --with-bins) BINS=1;; --pass-file) PF=$2; shift;;
  *) FILE=$1;; esac; shift; done

# настройки автокопии
BK_AUTO=no; BK_KEEP=7; BK_VPS=no; BK_VPS_HOST=""; BK_VPS_PORT=22; BK_VPS_USER=root; BK_VPS_DIR=/root/udr-backups; BK_VPS_KEEP=14; BK_TG=no
# shellcheck disable=SC1091
[ -r "$DD/backup.env" ] && . "$DD/backup.env"
[ -n "$BK_VPS_HOST" ] || BK_VPS_HOST=$( { [ -r "$DD/awg.env" ] && . "$DD/awg.env"; } 2>/dev/null; echo "${VPS_IP:-}")
[[ $BK_KEEP =~ ^[0-9]+$ ]] && [ "$BK_KEEP" -ge 1 ] || BK_KEEP=7
[[ $BK_VPS_KEEP =~ ^[0-9]+$ ]] && [ "$BK_VPS_KEEP" -ge 1 ] || BK_VPS_KEEP=14

getpass(){  # getpass [повтор]
  if [ -n "$PF" ]; then AWG_BACKUP_PASS=$(head -n1 "$PF"); export AWG_BACKUP_PASS; [ -n "$AWG_BACKUP_PASS" ] && return 0; echo "пустой файл пароля $PF"; return 1; fi
  [ -n "$AWG_BACKUP_PASS" ] && return 0
  local a b
  [ -r /dev/tty ] || { echo "нужен пароль: задайте AWG_BACKUP_PASS или --pass-file"; return 1; }
  read -rsp "Пароль для копии: " a < /dev/tty; echo
  if [ "$1" = twice ]; then read -rsp "Повторите пароль: " b < /dev/tty; echo; [ "$a" = "$b" ] || { echo "пароли не совпадают"; return 1; }; fi
  [ -n "$a" ] || { echo "пустой пароль не допускается"; return 1; }
  AWG_BACKUP_PASS=$a; export AWG_BACKUP_PASS
}
have_ssl(){ command -v openssl >/dev/null; }
encrypt(){ openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -md sha256 -pass env:AWG_BACKUP_PASS -in "$1" -out "$2"; }
decrypt(){ openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -pass env:AWG_BACKUP_PASS -in "$1" -out "$2" 2>/dev/null; }

list_files(){  # относительные пути, входящие в копию (пароль автокопии backup.pass не входит)
  ( cd "$DD" || exit 1
    ls -1 awg.env awg-roles *.conf telegram.env hooks.env ha.env backup.env vps.env vps.d/*.env route.d/*.env xray/vless.json xray/awg*.json xray/awg*.info xray/awg*.server xui.json *.service *.sh VERSION motd.orig events.log .panel .audit .installer .manifest .units 2>/dev/null
    ls -1 web/users.json web/web.conf web/labels.json web/cert.pem web/key.pem web/tokens.json 2>/dev/null
    [ $BINS = 1 ] && ls -1 awg amneziawg-go 2>/dev/null )
}
prune(){ ls -1t "$BK"/awg-*.tgz* 2>/dev/null | tail -n +$((BK_KEEP + 1)) | while read -r o; do rm -f "$o"; done; }

make_copy(){  # make_copy ПОВТОР_ПАРОЛЯ(twice|"") — собрать копию, путь в $f
  local ts directory listing
  mkdir -p "$BK" && chmod 700 "$BK" || return 1
  ts=$(date +%Y%m%d-%H%M%S)
  if [ "$PLAIN" = 1 ]; then
    f=${OUT:-$BK/awg-$ts.tgz}
  else
    have_ssl || { echo "нет openssl: зашифровать нельзя. Используйте --plain (небезопасно) или установите openssl."; return 1; }
    getpass "$1" || return 1
    f=${OUT:-$BK/awg-${PREFIX:-}$ts.tgz.enc}
  fi
  directory=$(dirname -- "$f")
  copy_raw=$(mktemp "$DD/.bk.XXXXXX") || return 1
  copy_output=""
  trap 'rm -f -- "$copy_raw" "${copy_output:-}"' EXIT
  copy_output=$(mktemp "$directory/.bk.XXXXXX") || return 1
  pack_copy "$copy_raw" || { echo "не удалось собрать архив"; return 1; }
  if [ "$PLAIN" = 1 ]; then
    cp -- "$copy_raw" "$copy_output" || return 1
  else
    encrypt "$copy_raw" "$copy_output" || { echo "ошибка шифрования"; return 1; }
    decrypt "$copy_output" "$copy_raw" || { echo "проверка копии не прошла: ошибка расшифровки"; return 1; }
  fi
  listing=$(tar tzf "$copy_raw" 2>/dev/null) || { echo "проверка копии не прошла: архив не читается"; return 1; }
  if [ "$cmd" = auto ] && ! grep -Fxq awg.env <<< "$listing"; then
    echo "проверка копии не прошла: в архиве нет awg.env"
    return 1
  fi
  mv -fT -- "$copy_output" "$f" || return 1
  if [ "$PLAIN" = 1 ]; then
    echo "ВНИМАНИЕ: копия НЕ зашифрована и содержит ключи: $f"
  else
    echo "копия создана и зашифрована: $f ($(du -h "$f" | cut -f1))"
  fi
  if [ "$cmd" = auto ]; then
    n=$(wc -l <<< "$listing")
    echo "проверка: копия расшифровывается, файлов: $n"
  fi
  rm -f -- "$copy_raw"
  prune
}

pack_copy(){
  local archive=$1
  local -a files
  shift
  local member
  for member in web vps.d route.d xray; do
    [ ! -L "$DD/$member" ] || return 1
  done
  mapfile -t files < <(list_files)
  for member in "${files[@]}"; do
    [ -f "$DD/$member" ] && [ ! -L "$DD/$member" ] || return 1
  done
  ( cd "$DD" && tar czf "$archive" "$@" -- "${files[@]}" )
}

open_copy(){  # open_copy ФАЙЛ ВЫХОД — расшифровать (если .enc) и проверить, что это архив tar.gz
  case "$1" in
    *.enc) have_ssl || { echo "нет openssl"; return 1; }
           getpass || return 1
           decrypt "$1" "$2" || { echo "не удалось расшифровать (неверный пароль или файл повреждён)"; return 1; };;
    *) cp -- "$1" "$2" || return 1;;
  esac
  tar tzf "$2" >/dev/null 2>&1 || { echo "архив повреждён или пароль неверный"; return 1; }
}

# ---- отправка вне роутера (#12)
valid_vps(){
  [[ $BK_VPS_HOST =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})$ ]] || { echo "VPS: не задан или неверный адрес (BK_VPS_HOST)"; return 1; }
  [[ $BK_VPS_PORT =~ ^[0-9]{1,5}$ ]] || { echo "VPS: неверный порт"; return 1; }
  [[ $BK_VPS_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "VPS: неверное имя пользователя"; return 1; }
  [[ $BK_VPS_DIR =~ ^/[A-Za-z0-9._/-]{1,200}$ ]] && [[ $BK_VPS_DIR != *..* ]] || { echo "VPS: папка — абсолютный путь из букв, цифр, . _ - /"; return 1; }
  [ -f "$RKEY" ] || { echo "VPS: нет ключа роутера $RKEY (создаётся установщиком при настройке VPS: install.sh → VPS)"; return 1; }
  mkdir -p "$DD/ssh"; chmod 700 "$DD/ssh"
  SSHO=(-p "$BK_VPS_PORT" -i "$RKEY" -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$DD/ssh/known_hosts")
  SCPO=(-q -P "$BK_VPS_PORT" -i "$RKEY" -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$DD/ssh/known_hosts")
}
vrun(){ ssh "${SSHO[@]}" "$BK_VPS_USER@$BK_VPS_HOST" "$@" < /dev/null; }
ship_vps(){  # ship_vps ФАЙЛ
  local n sum r
  valid_vps || return 1
  n=$(basename "$1"); sum=$(sha256sum "$1" | cut -d' ' -f1)
  r=$(vrun "mkdir -p '$BK_VPS_DIR' && chmod 700 '$BK_VPS_DIR'" 2>&1) || { echo "VPS: не удалось войти или создать папку: $(echo "$r" | tail -n 1)"; return 1; }
  r=$(scp "${SCPO[@]}" "$1" "$BK_VPS_USER@$BK_VPS_HOST:$BK_VPS_DIR/$n.part" 2>&1) || { echo "VPS: передача не удалась: $(echo "$r" | tail -n 1)"; return 1; }
  # сверка суммы на той стороне, затем атомарное переименование и хранение последних N
  r=$(vrun "cd '$BK_VPS_DIR' && [ \"\$(sha256sum '$n.part' | cut -d' ' -f1)\" = '$sum' ] && mv -f '$n.part' '$n' && chmod 600 '$n' && echo SAVED; ls -1t awg-*.tgz* 2>/dev/null | grep -v '\\.part\$' | tail -n +$((BK_VPS_KEEP + 1)) | while read -r o; do rm -f \"\$o\"; done; ls -1 awg-*.tgz* 2>/dev/null | grep -vc '\\.part\$'" 2>&1)
  echo "$r" | grep -qx SAVED || { echo "VPS: контрольная сумма на сервере не совпала"; vrun "rm -f '$BK_VPS_DIR/$n.part'" >/dev/null 2>&1; return 1; }
  echo "VPS: $BK_VPS_USER@$BK_VPS_HOST:$BK_VPS_DIR/$n (сумма совпала, копий там: $(echo "$r" | tail -n1))"
}
ship_tg(){  # ship_tg ФАЙЛ — документом администраторам (TG_CHAT); TG_VIEWERS копии не получают
  local c chats=() code i ok=1 ifs=() b
  [ -r "$DD/telegram.env" ] || { echo "Telegram: не настроен (telegram.env)"; return 1; }
  # shellcheck disable=SC1091
  . "$DD/telegram.env"
  for c in $(printf '%s' "${TG_CHAT:-}" | tr ',;' '  '); do c=$(printf '%s' "$c" | tr -cd '0-9-'); [ -n "$c" ] && chats+=("$c"); done
  [ ${#chats[@]} -gt 0 ] && [ -n "${TG_TOKEN:-}" ] || { echo "Telegram: нет токена или администраторов (TG_CHAT)"; return 1; }
  # тем же путём, что и уведомления: основной туннель → запасной → WAN
  ifs=("$( { . "$DD/awg.env"; } 2>/dev/null; echo "${MAIN:-awgmain}")")
  b=$( { . "$DD/awg.env"; } 2>/dev/null; echo "${BACKUP:-}"); [ -n "$b" ] && ifs+=("$b")
  [ "${TG_NO_WAN:-0}" = 1 ] || ifs+=("")
  for c in "${chats[@]}"; do
    for i in "${ifs[@]}"; do
      code=$(printf 'url = "https://api.telegram.org/bot%s/sendDocument"\n' "$TG_TOKEN" | curl -4 -s -m 60 ${i:+--interface "$i"} -o /dev/null -w '%{http_code}' -K - \
        --form-string "chat_id=$c" -F "document=@$1" --form-string "caption=💾 Резервная копия UDR-Amnezia · $(hostname) · $(date '+%F %H:%M'). Пароль — ваш пароль автокопии." 2>/dev/null)
      [ "$code" = 200 ] && { ok=0; break; }
    done
    [ "$code" = 200 ] || echo "Telegram: чат $c — HTTP ${code:-000}"
  done
  [ $ok = 0 ] && echo "Telegram: отправлено (${#chats[@]} адм.)" || echo "Telegram: не доставлено"
  return $ok
}
ship(){  # ship ФАЙЛ — куда включено; код 1, если хоть одна отправка не удалась
  local rc=0 any=0
  if [ "$BK_VPS" = yes ]; then any=1; ship_vps "$1" || rc=1; fi
  if [ "$BK_TG" = yes ]; then any=1; ship_tg "$1" || rc=1; fi
  [ $any = 1 ] || echo "отправка вне роутера выключена: копия только в $BK"
  return $rc
}
status(){  # status OK|FAIL ФАЙЛ ТЕКСТ — для панели (последние 30), событие в журнал, при сбое — Telegram
  local st=$1 file=$2 msg; msg=$(printf '%s' "$3" | tr '\n|' '; ' | cut -c1-400)
  mkdir -p "$BK"; printf '%s|%s|%s|%s\n' "$(date +%s)" "$st" "$(basename "${file:-}")" "$msg" >> "$BK/auto.status"
  tail -n 30 "$BK/auto.status" > "$BK/auto.status.t" && mv "$BK/auto.status.t" "$BK/auto.status"
  echo "$(date +%s)|backup|$( [ "$st" = OK ] && echo "автокопия: $msg" || echo "автокопия НЕ удалась: $msg")" >> "$DD/events.log"
  if [ "$st" != OK ] && { [ -r "$DD/telegram.env" ] || [ -r "$DD/hooks.env" ]; } && [ -x "$DD/notify.sh" ]; then
    "$DD/notify.sh" "⚠️ Резервная копия UDR-Amnezia не удалась · $(hostname)
$msg" >/dev/null 2>&1
  fi
}

case "$cmd" in
  create)
    make_copy twice || exit 1
    echo "скопируйте на компьютер: scp root@$(hostname):$f ."
    ;;
  auto)
    exec 8>/tmp/awg-backup.lock; command -v flock >/dev/null && { flock -n 8 || { echo "автокопия уже выполняется"; exit 1; }; }
    [ -s "$DD/backup.pass" ] || { status FAIL "" "не задан пароль автокопии (панель: Резервные копии → Автокопия)"; echo "нет $DD/backup.pass"; exit 1; }
    PF=$DD/backup.pass; PREFIX=auto-; PLAIN=0; OUT=""
    lf=$(mktemp "$DD/.bk.XXXXXX") || exit 1
    if ! make_copy > "$lf" 2>&1; then log=$(cat "$lf"); rm -f "$lf"; status FAIL "" "$log"; echo "$log"; exit 1; fi
    cat "$lf"; rm -f "$lf"
    out=$(ship "$f" 2>&1); rc=$?
    echo "$out"
    msg="$(basename "$f"), $(du -h "$f" | cut -f1), файлов $n; $(echo "$out" | tr '\n' ';' | sed 's/;$//')"
    if [ $rc = 0 ]; then status OK "$f" "$msg"; else status FAIL "$f" "$msg"; fi
    exit $rc
    ;;
  ship)
    [ -f "$FILE" ] || { [ -f "$BK/$FILE" ] && FILE=$BK/$FILE; }
    [ -f "$FILE" ] || { echo "нет файла копии: укажите путь"; exit 1; }
    ship "$FILE"
    ;;
  vps-test)
    valid_vps || exit 1
    r=$(vrun "mkdir -p '$BK_VPS_DIR' && chmod 700 '$BK_VPS_DIR' && t=\$(mktemp '$BK_VPS_DIR/.t.XXXXXX') && rm -f \"\$t\" && echo WRITABLE && df -h '$BK_VPS_DIR' | awk 'NR==2{print \$4}' && ls -1 '$BK_VPS_DIR'/awg-*.tgz* 2>/dev/null | wc -l" 2>&1)
    if echo "$r" | grep -qx WRITABLE; then
      echo "VPS: вход ключом роутера работает, папка $BK_VPS_DIR доступна для записи (свободно $(echo "$r" | sed -n '/^WRITABLE$/{n;p}'), копий: $(echo "$r" | tail -n1))"
    else
      echo "VPS: не удалось: $(echo "$r" | tail -n 2 | tr '\n' ' ')"
      echo "$r" | grep -qi 'permission denied' && echo "подсказка: ключа роутера нет на VPS — запустите install.sh → VPS один раз или добавьте $RKEY.pub в ~/.ssh/authorized_keys на VPS"
      exit 1
    fi
    ;;
  timer)   # расписание строится из backup.env: так оно переживает обновление набора и прошивки (awg-restore вызывает timer)
    SYSD=${SYSD:-/etc/systemd/system}
    case "$BK_AUTO" in daily) cal='*-*-* 04:20:00';; weekly) cal='Sun *-*-* 04:20:00';; no) cal="";; *) echo "неизвестное расписание"; exit 1;; esac
    if [ -z "$cal" ]; then
      if [ -e "$SYSD/awg-backup.timer" ]; then
        systemctl disable --now awg-backup.timer >/dev/null 2>&1 || { echo "не удалось отключить таймер"; exit 1; }
      fi
      rm -f "$SYSD/awg-backup.timer" "$SYSD/awg-backup.service" || exit 1
      systemctl daemon-reload || exit 1
      echo "автокопия по расписанию выключена"; exit 0
    fi
    [ -f "$DD/awg-backup.service" ] || { echo "нет $DD/awg-backup.service"; exit 1; }
    unit_tmp=$(mktemp -d "$SYSD/.awg-backup.XXXXXX") || exit 1
    trap 'rm -rf -- "$unit_tmp"' EXIT
    cp "$DD/awg-backup.service" "$unit_tmp/awg-backup.service" || exit 1
    printf '[Unit]\nDescription=AWG: резервная копия по расписанию (%s)\n\n[Timer]\nOnCalendar=%s\nRandomizedDelaySec=40min\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n' "$BK_AUTO" "$cal" > "$unit_tmp/awg-backup.timer" || exit 1
    chmod 644 "$unit_tmp/awg-backup.timer" "$unit_tmp/awg-backup.service" || exit 1
    for unit in awg-backup.service awg-backup.timer; do
      mv -fT -- "$unit_tmp/$unit" "$SYSD/$unit" || exit 1
    done
    systemctl daemon-reload && systemctl enable --now awg-backup.timer >/dev/null 2>&1 || {
      echo "не удалось применить расписание systemd"; exit 1
    }
    echo "автокопия по расписанию: $([ "$BK_AUTO" = daily ] && echo ежедневно || echo еженедельно, в воскресенье) около 04:20–05:00"
    ;;
  list)
    ls -lh "$BK" 2>/dev/null | sed 1d || echo "копий нет"
    ;;
  verify|restore)
    [ -f "$FILE" ] || { [ -f "$BK/$FILE" ] && FILE=$BK/$FILE; }
    [ -f "$FILE" ] || { echo "нет файла копии: укажите путь"; exit 1; }
    work=$(mktemp -d "$DD/.bk-restore.XXXXXX") || exit 1
    pre_tmp=""
    trap 'rm -rf -- "$work"; rm -f -- "${pre_tmp:-}"' EXIT
    tmp=$work/input.tgz
    open_copy "$FILE" "$tmp" || exit 1
    listing=$(tar tzf "$tmp") && details=$(tar tvzf "$tmp") || exit 1
    echo "содержимое копии:"; printf '%s\n' "$listing" | sed 's/^/  /'
    # в копии только обычные файлы с именами из набора: ссылка или путь «../» записали бы файл вне $DD
    bad=$( { awk 'substr($1,1,1) != "-"' <<< "$details"; grep -vE '^(((web|vps\.d)/)?[A-Za-z0-9._][A-Za-z0-9._-]*|route\.d/[A-Za-z0-9_-]+\.env|xray/(vless\.json|awg[a-z0-9]{1,10}\.(json|info|server)))$' <<< "$listing"; grep -E '(^|/)\.\.?(/|$)' <<< "$listing"; } | head -n3)
    if [ -z "$listing" ] || [ -n "$bad" ]; then echo "копия отклонена: в ней не только файлы настроек"; exit 1; fi
    if [ "$cmd" = verify ]; then echo "копия читается, пароль верный"; exit 0; fi
    stage=$work/files
    mkdir "$stage" && tar xzf "$tmp" -C "$stage" || { echo "ошибка распаковки: настройки не изменены"; exit 1; }
    mapfile -t members < <(sort -u <<< "$listing")
    for member in "${members[@]}"; do
      parent=$(dirname -- "$DD/$member")
      if [ -L "$parent" ] || [ -L "$DD/$member" ] ||
         { [ -e "$DD/$member" ] && [ ! -f "$DD/$member" ]; }; then
        echo "неподходящий путь назначения: $member"
        exit 1
      fi
      case "$member" in
        *.conf|*.env|xray/*|web/*.json|web/key.pem|xui.json|awg-roles)
          chmod 600 -- "$stage/$member" || exit 1;;
        awg|amneziawg-go) BINS=1;;
      esac
    done
    # Сначала проверенная копия текущих настроек; до этого файлы установки не меняются.
    mkdir -p "$BK" && chmod 700 "$BK" || exit 1
    pre_tmp=$(mktemp "$BK/.pre-restore.XXXXXX") || exit 1
    pre=$BK/pre-restore-$(date +%Y%m%d-%H%M%S)-${pre_tmp##*.}.tgz
    if ! pack_copy "$pre_tmp" --files-from /dev/null || ! tar tzf "$pre_tmp" >/dev/null || ! mv -fT -- "$pre_tmp" "$pre"; then
      echo "не удалось сохранить проверенную копию текущих настроек: восстановление отменено"
      exit 1
    fi
    echo "текущие настройки сохранены: $pre"
    for member in "${members[@]}"; do
      if ! mkdir -p -- "$(dirname -- "$DD/$member")" || ! mv -fT -- "$stage/$member" "$DD/$member"; then
        echo "ошибка применения $member: восстановление могло выполниться частично; копия прежних настроек: $pre"
        exit 1
      fi
    done
    # Старые копии не содержат перестановки ролей.
    if ! grep -Fxq awg-roles <<< "$listing" && ! rm -f -- "$DD/awg-roles"; then
      echo "не удалось убрать прежние роли туннелей; копия прежних настроек: $pre"
      exit 1
    fi
    echo "восстановлено в $DD. Дальше: $DD/install.sh --restore (вернёт службы и правила)"
    ;;
  *) sed -n '2,16p' "$0";;
esac
