#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""awg-web — веб-панель управления AmneziaWG на UniFi Dream Router.

Только стандартная библиотека Python (3.7+): работает на роутере без pip и без интернета.

    panel.py serve                 запустить панель (служба awg-web)
    panel.py passwd ИМЯ            создать пользователя или сменить пароль (спросит дважды; --stdin — из потока)
    panel.py users                 список пользователей
    panel.py deluser ИМЯ           удалить пользователя
    panel.py totp-off ИМЯ          выключить второй фактор (если потерян телефон)
    panel.py cert                  создать самоподписанный сертификат HTTPS
    panel.py check                 проверить настройки и выйти
    panel.py tunnel-add ИМЯ ФАЙЛ [НАЗВАНИЕ]   добавить дополнительный туннель из файла конфига
    panel.py xui [ПАНЕЛЬ]          подключения AmneziaWG в панелях 3x-ui и их связь с туннелями роутера (только чтение)
    panel.py xui-obfs ТУННЕЛЬ "Jc=… H4=…" [--trial]   параметры обфускации на сервере 3x-ui и роутере (подбор, #37)
    panel.py vless-refresh [--due]                  обновить подписки VLESS (--due — только старше суток; для сторожа, #42)

Безопасность: слушает только адрес LAN роутера (WEB_BIND), принимает запросы только из частных сетей (WEB_ALLOW),
HTTPS с самоподписанным сертификатом, пароли — PBKDF2-SHA256, сессии в памяти (HttpOnly, SameSite=Strict),
защита от CSRF (заголовок X-CSRF + проверка Origin), ограничение попыток входа, журнал действий, команды
выполняются только из списка разрешённых с проверкой параметров, ключи из конфигов в браузер не отдаются.

Код — в пакете awgweb (модули по разделам), этот файл — точка входа и общий интерфейс
(import panel as P в bot.py и ha.py видит все функции панели).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from awgweb.server import *  # noqa: E402,F401,F403


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "management-ssh":
        # OpenSSH ProxyUseFdpass: stdout здесь Unix-сокет для передачи готового TCP fd.
        import socket
        import struct
        try:
            with management_socket((sys.argv[2], int(sys.argv[3]))) as tcp, socket.socket(fileno=1) as channel:
                tcp.setblocking(True)
                channel.sendmsg([b"x"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", tcp.fileno()))])
        except (OSError, ValueError, IndexError) as ex:
            print("SSH через VPN: %s" % ex, file=sys.stderr)
            sys.exit(1)
    else:
        cli()
