#!/usr/bin/env python3
"""Защитные функции панели без сервера: запись в файлы, которые читает bash (source), и проверки настроек."""
import os, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from unittest.mock import patch
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = tempfile.mkdtemp(prefix="awgcore-")
os.environ.update(DD=T, AWG_WEBD=os.path.join(T, "web"), AWG_RUN=T)
sys.path.insert(0, os.path.join(R, "awg/web"))
import awgweb.core as C  # noqa: E402

FAILS = []


def check(name, cond, extra=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  " + str(extra)[:300]))
    if not cond:
        FAILS.append(name)


def raises(f, *a):
    try:
        f(*a)
        return False
    except ValueError:
        return True


# Два потока доходят до публикации независимо, каждый со своим полным файлом.
with tempfile.TemporaryDirectory(dir=T) as write_dir:
    config = os.path.join(write_dir, "settings")
    configs = ("ключ=первый\n", "ключ=второй\n" * 100)
    barrier = Barrier(2, timeout=5)
    replace = os.replace

    def publish(path, target):
        barrier.wait()
        replace(path, target)

    with patch.object(C.os, "replace", side_effect=publish), ThreadPoolExecutor(max_workers=2) as pool:
        writes = [pool.submit(C.write_secure, config, value) for value in configs]
        errors = [future.exception() for future in writes]
    saved = C.read_file(config)
    check("write_secure: обе записи завершены и опубликован полный файл",
          errors == [None, None] and saved in configs, errors)
    check("write_secure: конфигурация имеет права 600", os.stat(config).st_mode & 0o777 == 0o600)
    with patch.object(C.os, "replace", side_effect=OSError("ошибка публикации")):
        try:
            C.write_secure(config, "несохранённое значение")
        except OSError:
            pass
        else:
            check("write_secure: ошибка публикации передаётся вызывающему коду", False)
    check("write_secure: при отказе прежний файл цел, временных файлов нет",
          C.read_file(config) == saved and os.listdir(write_dir) == ["settings"])


# fmt_env: всё, что bash выполнил бы при source, не пишется; остальное читается bash буквально
for bad in ['a$(id)', 'a`id`', 'a"b', 'a\\b', 'a\nB=1', 'a\x00b']:
    check("fmt_env: отказ для %r" % bad, raises(C.fmt_env, "K", bad))
check("fmt_env: имя ключа проверяется", raises(C.fmt_env, "K;rm", "x"))
f = os.path.join(T, "e.env")
for v in ["x;reboot", "a|b&c", "(x)", "1.2.3.4/24", "", "a b", "https://h/p?x=1&y=2", "*"]:
    open(f, "w").write(C.fmt_env("K", v) + "\n")
    out = subprocess.run(["bash", "-c", '. "$1"; printf "%s" "$K"', "_", f], capture_output=True, text=True).stdout
    check("fmt_env: bash читает %r буквально" % v, out == v, out)

# проверки настроек
check("домены: команда в имени — отказ", raises(C.v_domains, "a.com;reboot"))
check("домены: из адреса берётся имя", C.v_domains("https://Example.COM/path") == "example.com")
check("подсети/адреса клиентов: мусор — отказ", raises(C.v_hosts, "1.2.3.4 $(id)"))
check("страны: только две буквы", C.v_countries("RU, cn;by") == "ru cn by" and raises(C.v_countries, "rus"))
check("источники списков: только https и без спецсимволов", raises(C.v_https_urls, "http://a.b/x") and raises(C.v_https_urls, "https://a.b/$(id)")
      and raises(C.v_https_urls, "https://a.b/x;y") and C.v_https_urls("https://a.b/x.lst") == "https://a.b/x.lst")
for k, (val, _svc, _lab) in C.SETTINGS.items():
    for bad in ['x$(id)', 'x`id`', 'x"y', 'x;reboot']:
        try:
            v = val(bad)
        except (ValueError, TypeError):
            continue
        check("настройка %s: «%s» не пропускается или безопасна" % (k, bad), not any(c in v for c in '$`";'), v)
# run(): по сроку завершаются и потомки команды, а не только она сама
import time  # noqa: E402
mark = os.path.join(T, "child-alive")
t0 = time.time()
rc, out = C.run(["bash", "-c", "(sleep 2; touch %s) & sleep 30" % mark], timeout=1)
check("run: срок соблюдён", rc == 124 and time.time() - t0 < 4, (rc, out))
time.sleep(2.5)
check("run: потомки завершены вместе с командой", not os.path.exists(mark))
tf = os.path.join(T, "trap-ran")
C.run(["bash", "-c", "trap 'touch %s; exit 1' TERM; sleep 30 & wait" % tf], timeout=1)
check("run: по сроку сначала TERM — обработчик скрипта успевает вернуть настройки", os.path.exists(tf))
check("run: ввод, код возврата, нет команды", C.run(["cat"], inp="abc") == (0, "abc") and C.run(["sh", "-c", "exit 3"])[0] == 3
      and C.run([os.path.join(T, "nope")])[0] == 127)

# фоновые задачи панели: зависшая без вывода команда снимается по сроку; одновременно не больше MAX_RUNNING
import awgweb.data as D  # noqa: E402
from unittest.mock import patch  # noqa: E402

# Один и тот же опрос не должен порождать по пулу процессов на каждую вкладку и фоновый поток.
barrier = Barrier(3, timeout=5)
with patch.object(C, "_HS_LAST", (0.0, {})), patch.object(C, "time") as clock, \
     patch.object(C, "_read_handshakes", return_value={"awgmain": -2, "awgbackup": 7}) as collect:
    def timestamp():
        if collect.call_count == 0:
            barrier.wait()
            return 10.0
        return 11.0

    clock.monotonic.side_effect = timestamp
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(lambda _: C.hs_all(), range(3)))
    results[0].clear()
    check("один опрос на три одновременных запроса, независимые результаты",
          collect.call_count == 1 and results[1] == results[2] == {"awgmain": -2, "awgbackup": 7})
    C.hs_all()
    check("следующая проверка получает свежие данные", collect.call_count == 2)

health = dict(checks=[], cores=4, temp_max=None, mem={"used_pct": 5}, level="ok", conntrack={})
order = ["awgalt1", "awgbackup", "awgmain", "awgalt2"]
cfg = {"MAIN": "awgmain", "BACKUP": "awgbackup", "TUNNELS_EXTRA": "awgalt1 awgalt2"}
with patch.object(D, "env", return_value=cfg), patch.object(D, "link_exists", return_value=True) as link, \
     patch.object(D, "tunnel_order", return_value=order) as priority, patch.object(C, "tunnel_order", side_effect=AssertionError), \
     patch.object(D, "svc_states", return_value=dict.fromkeys(D.SERVICES, True)), patch.object(D, "wan_if", return_value=""), \
     patch.object(D, "disk_free_mb", return_value=100), patch.object(D, "health_cached", return_value=health), patch.object(D, "labels", return_value={}) as labels, \
     patch.object(D, "events", return_value=[]) as events, patch.object(D, "hs_all", return_value={"awgmain": -2, "awgalt1": 10}):
    ov = D.overview()
    check("обзор: один снимок приоритетов, названий и событий, одна проверка каждого интерфейса",
          priority.call_count == labels.call_count == events.call_count == 1 and link.call_count == 4)
    check("обзор: совпадают порядок карточек, роли и список перестановки",
          ov["swap_order"] == [x["name"] for x in ov["tunnels"]] == order and
          [x["role"] for x in ov["tunnels"]] == ["main", "backup", "extra", "extra"])
    check("обзор: таймаут управления не скрывает исправные резервы",
          [x["status"] for x in ov["tunnels"]] == ["standby", "nohs", "stalled", "nohs"])

with patch.object(D, "run", return_value=(1, "100% packet loss")):
    check("MTU: молчание ICMP не считается превышением MTU", D.probe_tunnel_mtu("awgmain", 1420, ["1.1.1.1"]) == "unverified")
with patch.object(D, "run", side_effect=lambda cmd, timeout: (0, "") if cmd[-2] == "56" else (1, "")):
    check("MTU: малый пакет отвечает, большой не подтверждён", D.probe_tunnel_mtu("awgmain", 1420, ["1.1.1.1"]) == "limited")
with patch.object(D, "run", return_value=(1, "ping: local error: message too long, mtu=1380")):
    check("MTU: сообщение о фрагментации считается отказом", D.probe_tunnel_mtu("awgmain", 1420, ["1.1.1.1"]) == "fail")
with patch.object(D, "run", side_effect=lambda cmd, timeout: (0, "") if cmd[-1] == "8.8.8.8" else (1, "")):
    check("MTU: большой пакет прошёл через другой узел", D.probe_tunnel_mtu("awgmain", 1420, ["1.1.1.1", "8.8.8.8"]) == "ok")
J = D.Jobs()
jid = J.start("hang", ["bash", "-c", "sleep 30 & sleep 30"], timeout=1)
time.sleep(2.5)
x = J.get(jid)
check("задача без вывода снята по сроку", x["done"] and "превышено время" in x["out"], x)
ids = [J.start("s%d" % i, ["sleep", "3"], timeout=10) for i in range(D.Jobs.MAX_RUNNING)]
check("та же задача повторно не запускается", J.start("s0", ["sleep", "3"]) == ids[0])
try:
    J.start("extra", ["true"])
    over = False
except C.ApiError as ex:
    over = ex.code == 429
check("сверх MAX_RUNNING — отказ 429", over)
# up.sh из панели — под замком сторожа: пока туннель перезапускает другая служба, второй up.sh не идёт
import fcntl  # noqa: E402
up = os.path.join(T, "up.sh")
open(up, "w").write("#!/bin/sh\necho \"up $1\" >> %s/up.log\n" % T)
os.chmod(up, 0o755)
lk = open(os.path.join(T, "awg-tun-awgx.lock"), "w")
fcntl.flock(lk, fcntl.LOCK_EX)
rc, out = C.up_tunnel("awgx", wait=1)
check("up_tunnel: замок занят — up.sh не запускается", rc == 1 and not os.path.exists(os.path.join(T, "up.log")), (rc, out))
fcntl.flock(lk, fcntl.LOCK_UN)
rc, out = C.up_tunnel("awgx", wait=1)
check("up_tunnel: замок свободен — up.sh выполнен", rc == 0 and C.read_file(os.path.join(T, "up.log")) == "up awgx\n", (rc, out))
# замена конфига из панели: замок туннеля занят — конфиг не меняется, ответ называет настоящую причину (раньше: «не поднялся»)
import awgweb.configs as CF  # noqa: E402
cpx = os.path.join(T, "awgx.conf")
open(cpx, "w").write("OLD\n")
CF.wg_only = lambda t: t
CF.conf_path = lambda t, e=None: cpx
CF.conf_validate = lambda text: []
CF.rev_save = lambda *a, **k: None
CF.svc_active = lambda u: False
CF.hs_age = lambda t: 5


class _H:
    def act(self, *a):
        pass


os.remove(os.path.join(T, "up.log"))
fcntl.flock(lk, fcntl.LOCK_EX)
_w = CF.tunnel_lock.__init__.__defaults__
CF.tunnel_lock.__init__.__defaults__ = (1,)
r = CF.apply_conf_text(_H(), "awgx", "NEW\n", "тест")
check("конфиг: замок занят — конфиг не изменён, причина названа", not r["ok"] and "другая служба" in r["msg"] and "не изменён" in r["msg"]
      and C.read_file(cpx) == "OLD\n" and not os.path.exists(os.path.join(T, "up.log")), r)
fcntl.flock(lk, fcntl.LOCK_UN)
r = CF.apply_conf_text(_H(), "awgx", "NEW\n", "тест")
check("конфиг: замок свободен — записан и туннель перезапущен", r["ok"] and C.read_file(cpx) == "NEW\n"
      and C.read_file(os.path.join(T, "up.log")) == "up awgx\n", r)
open(up, "w").write("#!/bin/sh\necho \"up $1\" >> %s/up.log\ngrep -q BAD %s && { echo bad; exit 1; }\nexit 0\n" % (T, cpx))
os.remove(os.path.join(T, "up.log"))
r = CF.apply_conf_text(_H(), "awgx", "BAD\n", "тест")
check("конфиг: не поднялся — возвращён прежний, оба запуска под одним замком", not r["ok"] and "возвращён прежний" in r["msg"]
      and "но и с ним" not in r["msg"] and C.read_file(cpx) == "NEW\n" and C.read_file(os.path.join(T, "up.log")).count("up awgx") == 2, r)
CF.tunnel_lock.__init__.__defaults__ = _w
# импорт vpn://: сжатая «бомба» не разворачивается в память целиком
import base64, struct, zlib  # noqa: E401,E402
import awgweb.importer as IM  # noqa: E402
bomb = zlib.compress(b'{"a":"' + b"x" * (64 * 1024 * 1024) + b'"}', 9)
try:
    IM.decode_import("vpn://" + base64.urlsafe_b64encode(struct.pack(">I", 100) + bomb).decode())
    bomb_ok = False
except ValueError as ex:
    bomb_ok = "слишком большая" in str(ex)
check("vpn://: распаковка ограничена 2 МБ", bomb_ok)
# 3x-ui: токен не уходит по переадресации на другой хост; на тот же хост — можно
import http.server, threading as _th  # noqa: E401,E402
import awgweb.xui as XU  # noqa: E402
SEEN = []


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        SEEN.append((self.headers.get("Host", ""), self.path, self.headers.get("Authorization", "")))
        if self.path == "/away":
            self.send_response(302)
            self.send_header("Location", "http://localhost:%d/steal" % self.server.server_port)
            self.end_headers()
        elif self.path == "/same":
            self.send_response(302)
            self.send_header("Location", "/ok")
            self.end_headers()
        else:
            b = b'{"success": true, "obj": 7}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
_th.Thread(target=srv.serve_forever, daemon=True).start()
pp = {"url": "http://127.0.0.1:%d" % srv.server_port, "token": "SECRET-T"}
try:
    XU.xui_req("GET", "/away", p=pp)
    away = False
except ValueError as ex:
    away = "переадресует" in str(ex)
check("3x-ui: переадресация на другой хост — отказ, токен не отправлен", away and not any(x[1] == "/steal" for x in SEEN), SEEN)
check("3x-ui: переадресация на тот же хост работает", XU.xui_req("GET", "/same", p=pp) == 7, SEEN)
srv.shutdown()
# сохранённый секрет (заголовок вебхука, токен ntfy, токен 3x-ui) не уходит на новый узел без повторного ввода
check("keep_secret: тот же узел, другой путь — можно", not raises(C.keep_secret, "https://h.example/a", "https://h.example/b", "x"))
check("keep_secret: другой узел, схема или порт — нельзя", raises(C.keep_secret, "https://h.example/a", "https://evil.example/a", "x")
      and raises(C.keep_secret, "https://h.example/a", "http://h.example/a", "x") and raises(C.keep_secret, "https://h.example/a", "https://h.example:8443/a", "x"))
import awgweb.server as S  # noqa: E402


class FakeH:
    user = "admin"

    def act(self, *a):
        pass


open(C.HOOKS_F, "w").write('HOOK_URL="https://hooks.example/abc"\nHOOK_HEADER="X-Key: s3cret"\nNTFY_URL="https://ntfy.example/t"\nNTFY_TOKEN="tk_1"\n')
check("вебхук: новый узел без заголовка — отказ, файл не тронут", raises(S.api_hooks_set, FakeH(), {"hook": "https://evil.example/x", "ntfy": "https://ntfy.example/t"})
      and "hooks.example" in C.read_file(C.HOOKS_F))
check("ntfy: новый узел без токена — отказ", raises(S.api_hooks_set, FakeH(), {"ntfy": "https://evil.example/t"}))
json_db = '{"panels": {"p1": {"label": "x", "url": "https://xui.example:2053/p", "token": "tokentoken1", "insecure": false, "host": ""}}, "tunnels": {}}'
open(S.XUI_DB_F, "w").write(json_db)
check("3x-ui: новый адрес без токена — отказ, токен не перенесён", raises(S.api_xui_set, FakeH(), {"id": "p1", "url": "https://evil.example:2053/p"})
      and S.xui_db()["panels"]["p1"]["url"] == "https://xui.example:2053/p")
check("3x-ui: тот же узел — прежний токен остаётся", S.api_xui_set(FakeH(), {"id": "p1", "url": "https://xui.example:2053/p2"})["ok"]
      and S.xui_db()["panels"]["p1"]["token"] == "tokentoken1")
open(S.HA_F, "w").write('MQTT_HOST="ha.lan"\nMQTT_PORT="8883"\nMQTT_USER="u"\nMQTT_PASS="p@ss"\nMQTT_TLS="yes"\n')
check("HA: другой брокер без пароля — отказ", raises(S.api_ha_set, FakeH(), {"host": "evil.lan", "port": "8883", "user": "u", "tls": "yes"}))
check("HA: тот же брокер, но без TLS — пароль ввести заново", raises(S.api_ha_set, FakeH(), {"host": "ha.lan", "port": "8883", "user": "u", "tls": "no"})
      and "MQTT_TLS=\"yes\"" in C.read_file(S.HA_F))
# OOM: одно завершение — одно событие; лимит службы (memcg, как у UniFi Network) — не нехватка памяти роутера (job28)
KLOG = """localhost:27117 invoked oom-killer: gfp_mask=0x100cca(GFP_HIGHUSER_MOVABLE), order=0, oom_score_adj=0
oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=app.slice,mems_allowed=0,oom_memcg=/app.slice/app-unifi.slice/unifi.service
Memory cgroup out of memory: Killed process 13302 (unifi) total-vm:36052632kB, anon-rss:772960kB, file-rss:0kB
python3 invoked oom-killer: gfp_mask=0x140cca(GFP_HIGHUSER_MOVABLE|__GFP_COMP), order=0
oom-kill:constraint=CONSTRAINT_NONE,nodemask=(null),cpuset=/,mems_allowed=0,global_oom,task_memcg=/system.slice/awg-web.service
Out of memory: Killed process 777 (python3) total-vm:100000kB, anon-rss:90000kB
oom_reaper: reaped process 777 (python3), now anon-rss:0kB"""
_run = C.run
C.run = lambda *a, **k: (0, KLOG)
ke = C._kernel_events()
C.run = _run
check("OOM: два завершения, а не семь строк; одно — лимит службы unifi", ke["oom"] == 2 and ke["oom_sys"] == 1 and dict(ke["oom_cg"]) == {"unifi": 1}
      and dict(ke["oom_sys_names"]) == {"python3": 1}, ke)
# сеансы: смена пароля или удаление пользователя мимо панели (panel.py passwd/deluser) завершает его сеансы
C.save_users({"u1": C.hash_pw("pass-one-1"), "u2": C.hash_pw("pass-two-2")})
SS = C.Sessions(None)
t1, t2 = SS.new("u1", "1.1.1.1"), SS.new("u2", "1.1.1.1")
check("сеанс: обычный вход работает", SS.get(t1) and SS.get(t2))
uu = C.load_users(); uu["u1"].update(C.hash_pw("pass-new-1")); uu.pop("u2"); C.save_users(uu)
check("сеанс: пароль сменён или пользователь удалён в командной строке — сеансы недействительны", SS.get(t1) is None and SS.get(t2) is None)
with patch.object(C, "state", return_value={"ACTIVE": "awgbackup", "WAN_FALLBACK": "0"}), \
     patch.object(C.socket, "getaddrinfo", return_value=[(C.socket.AF_INET, C.socket.SOCK_STREAM, 0, "", ("203.0.113.5", 22))]), \
     patch.object(C.socket, "socket") as socket_factory:
    sock = C.management_socket(("vps.example.com", 22))
    check("управление: TCP-сокет привязан к активному туннелю",
          sock.setsockopt.call_args[0] == (C.socket.SOL_SOCKET, C.socket.SO_BINDTODEVICE, b"awgbackup\0")
          and sock.connect.call_args[0] == (("203.0.113.5", 22),))
with patch.object(C, "state", return_value={"ACTIVE": "awgbackup", "WAN_FALLBACK": "1"}), \
     patch.object(C.socket, "socket") as socket_factory:
    try:
        C.management_socket(("vps.example.com", 22))
        failed = False
    except OSError:
        failed = True
    check("управление через VPN: при аварийном WAN запрос отклонён до подключения", failed and not socket_factory.called)
rate = C.Rate()
with patch.object(C.time, "monotonic", return_value=100):
    check("лимит API: ведёт отдельный учёт до предела памяти",
          all(rate.allow(str(i), False) == 0 for i in range(rate.MAX_IPS)))
    check("лимит API: отказывает новому адресу при заполнении, сохраняя известные адреса",
          rate.allow("new", True) == 61 and rate.allow("0", False) == 0 and len(rate.q) == rate.MAX_IPS)
with patch.object(C.time, "monotonic", return_value=161):
    check("лимит API: окно истекло, неактивные адреса удалены",
          rate.allow("new", True) == 0 and list(rate.q) == ["new"])
import awgweb.settings as settings
C.write_secure(settings.BK_F, 'BK_AUTO="weekly"\n')
C.write_secure(settings.BK_PASS_F, "previous-test-value\n")
with patch.object(settings, "run", side_effect=[(1, ""), (0, "")]) as apply_timer:
    result = settings.api_backup_auto_set(None, {"auto": "daily", "pass": "new-test-value"})
    check("сбой таймера возвращает прежнее расписание и пароль",
          not result["ok"] and apply_timer.call_count == 2 and
          C.read_file(settings.BK_F) == 'BK_AUTO="weekly"\n' and
          C.read_file(settings.BK_PASS_F) == "previous-test-value\n")
print("core: %d ошибок" % len(FAILS))
sys.exit(1 if FAILS else 0)
