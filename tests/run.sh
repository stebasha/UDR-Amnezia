#!/bin/bash
# Все тесты на заглушках: без root и без роутера. Запуск из корня репозитория: bash tests/run.sh
H=$(cd "$(dirname "$0")" && pwd); ROOT=$(dirname "$H")
INST=${INST:-$ROOT/install.sh}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
rc=0
# ссылки awgctl и т. п. — во временную папку, а не в настоящий /usr/local/bin
export AWG_BINDIR=$T/bin; mkdir -p "$AWG_BINDIR"
# rt ИМЯ команда… — запустить набор; в GitHub Actions провал виден аннотацией с первыми строками FAIL
# (журналы прогонов не всегда доступны, аннотации — всегда)
rt(){
  local n=$1 r; shift
  "$@" 2>&1 | tee "$T/$n.out"; r=${PIPESTATUS[0]}
  if [ "$r" != 0 ] && [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error title=$n::$(grep -E 'FAIL|Traceback|Error' "$T/$n.out" | head -n 4 | tr '\n' ' ' | cut -c1-900)"
  fi
  return "$r"
}
echo "== синтаксис"; bash -n "$INST" && echo "  install.sh: ok" || rc=1
for f in "$ROOT"/awg/*.sh "$ROOT"/server/*.sh "$H"/*.sh; do bash -n "$f" || { echo "  синтаксическая ошибка: $f"; rc=1; }; done
for t in t_failover t_wan_fallback t_role_swap t_guard t_fw t_misc t_restore t_backup t_notify t_vps t_routes t_domain t_tune t_mtu t_lists t_sec t_subnets; do echo "== $t"; rt "$t" bash "$H/$t.sh" "$ROOT/awg" || rc=1; done
echo "== t_installer"; rt t_installer bash "$H/t_installer.sh" "$INST" || rc=1
echo "== t_go_download"; rt t_go_download bash "$H/t_go_download.sh" || rc=1
echo "== t_vps_setup"; rt t_vps_setup bash "$H/t_vps_setup.sh" "$ROOT/awg" || rc=1
echo "== t_vps_harden"; rt t_vps_harden bash "$H/t_vps_harden.sh" || rc=1
echo "== t_web (веб-панель)"
python3 "$ROOT/tools/check-modules.py" | sed 's/^/  /' || rc=1
for f in "$ROOT/awg/web/panel.py" "$ROOT"/awg/web/awgweb/*.py "$ROOT/awg/bot.py" "$ROOT/awg/ha.py"; do python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read(), feature_version=(3,7))" "$f" && echo "  $(basename "$f"): синтаксис Python 3.7 ok" || rc=1; done
python3 "$ROOT/tools/build-app.py" --check | sed 's/^/  /' || rc=1
command -v node >/dev/null && { node --check "$ROOT/awg/web/static/app.js" && echo "  app.js: ok" || rc=1; }
rt t_control python3 "$H/t_control.py" || rc=1
rt t_web python3 "$H/t_web.py" || rc=1
echo "== t_bot (Telegram-бот)"; rt t_bot python3 "$H/t_bot.py" || rc=1
echo "== t_ha (Home Assistant)"; rt t_ha python3 "$H/t_ha.py" || rc=1
echo "== t_report (отчёт и учёт трафика)"; rt t_report python3 "$H/t_report.py" || rc=1
echo "== t_autotune (автоподбор при деградации)"; rt t_autotune python3 "$H/t_autotune.py" || rc=1
echo "== t_core (защитные функции панели)"; rt t_core python3 "$H/t_core.py" || rc=1
echo "== t_vless (VLESS/Reality через Xray)"; rt t_vless python3 "$H/t_vless.py" || rc=1
echo "== t_security (анализ безопасности)"; rt t_security python3 "$H/t_security.py" || rc=1
echo "== панель в браузере (если есть playwright)"
out=$(AWG_UI_OPTIONAL=1 python3 "$H/t_ui.py" 2>&1); r=$?; echo "$out" | grep -E "^(FAIL|ui:)"; [ $r = 0 ] || rc=1
echo "== перевод панели"; command -v node >/dev/null && { python3 "$ROOT/tools/i18n-check.py" | tail -1 || rc=1; }
[ $rc = 0 ] && echo "ВСЕ ТЕСТЫ ПРОЙДЕНЫ" || echo "ЕСТЬ ПРОВАЛЫ"
exit $rc
