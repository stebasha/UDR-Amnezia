#!/usr/bin/env python3
"""Панель в настоящем браузере (#15): Playwright + Chromium на стенде web_lab, без роутера.
Сценарии: вход, обзор, все страницы и вкладки настроек без ошибок JS, редактор туннеля (ошибки видны, предпросмотр,
Esc закрывает только верхнее окно, история растёт), перезагрузка (диалог, неверный пароль), EN/RU.
Ловит регрессии 1.4.2: Esc закрывал редактор вместе с окном подтверждения, ошибка проверки оставалась вне экрана.
Запуск: python3 tests/t_ui.py   (нужен пакет playwright и Chromium: pip install playwright && playwright install chromium)"""
import os
import re
import subprocess
import sys
import tempfile

try:
    from playwright.sync_api import sync_playwright, expect
except ImportError:
    print("ui: пропущено — нет пакета playwright (pip install playwright && playwright install chromium)")
    sys.exit(0 if os.environ.get("AWG_UI_OPTIONAL") else 1)

R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LAB = tempfile.mkdtemp(prefix="awgui-")
PORT = int(os.environ.get("AWG_UI_PORT", "18493"))
URL = "http://127.0.0.1:%d/" % PORT
PW = "Test-pass-123"
FAILS = []


def check(name, cond, extra=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  " + str(extra)[:300]))
    if not cond:
        FAILS.append(name)


def step(name, fn):
    """Сценарий: исключение (таймаут ожидания и т. п.) — провал этого сценария, остальные продолжаются."""
    try:
        fn()
    except Exception as ex:  # noqa: BLE001 — любой сбой сценария считается провалом
        check(name, False, repr(ex)[:300])


def launch(p):
    exe = os.environ.get("AWG_CHROMIUM")
    if not exe and os.path.exists("/opt/pw-browsers/chromium"):
        exe = "/opt/pw-browsers/chromium"
    try:
        return p.chromium.launch(**({"executable_path": exe} if exe and os.path.isfile(exe) else {}))
    except Exception:
        return p.chromium.launch()


def main():
    pid = subprocess.check_output([os.path.join(R, "tests/web_lab.sh"), LAB, str(PORT)]).decode().strip().splitlines()[-1]
    errors = []
    try:
        with sync_playwright() as p:
            br = launch(p)
            ctx = br.new_context(viewport={"width": 1280, "height": 800}, locale="ru-RU")
            page = ctx.new_page()
            page.on("pageerror", lambda e: errors.append(str(e)))
            page.on("console", lambda m: m.type == "error" and not re.search(r"status of 4\d\d", m.text) and errors.append(m.text))
            page.set_default_timeout(15000)

            def login():
                page.goto(URL)
                page.fill("#lu", "admin")
                page.fill("#lp", "wrong-password")
                page.click("button[type=submit]")
                expect(page.locator(".login .alert.crit")).to_be_visible()
                check("вход: неверный пароль — сообщение на форме", True)
                page.fill("#lp", PW)
                page.click("button[type=submit]")
                expect(page.get_by_text("Канал", exact=True).first).to_be_visible()
                check("вход: после верного пароля — обзор", "#/overview" in page.url, page.url)
            step("вход", login)

            def pages():
                for h in ("#/overview", "#/tunnels", "#/routing", "#/security", "#/tools", "#/system", "#/logs/events"):
                    page.goto(URL + h)
                    page.wait_for_timeout(700)
                    check("страница %s открывается" % h, page.locator("#app main, #app .main, main").count() > 0 and not errors, errors[-3:])
                tabs = ("failover", "services", "telegram", "ha", "users", "web", "backups", "routes", "vps", "xui", "system")
                for t in tabs:
                    page.goto(URL + "#/settings/" + t)
                    page.wait_for_timeout(700)
                    check("настройки → %s без ошибок JS" % t, not errors, errors[-3:])
            step("страницы", pages)

            def narrow_screen():
                page.set_viewport_size({"width": 320, "height": 720})
                try:
                    page.goto(URL + "#/overview")
                    menu = page.get_by_role("button", name="Разделы", exact=True)
                    nav = page.get_by_role("navigation", name="Разделы", exact=True)
                    expect(menu).to_be_visible()
                    expect(page.locator(".topo-compact")).to_be_visible()
                    expect(nav).not_to_be_visible()
                    menu.click()
                    expect(menu).to_have_attribute("aria-expanded", "true")
                    expect(nav.get_by_role("link", name="Обзор", exact=True)).to_be_focused()
                    page.keyboard.press("Escape")
                    expect(menu).to_be_focused()
                    menu.click()
                    nav.get_by_role("link", name="Клиенты", exact=True).click()
                    expect(menu).to_have_attribute("aria-expanded", "false")
                    expect(page.get_by_role("heading", name="Клиенты в туннеле", exact=True)).to_be_visible()
                    for path in ("overview", "tunnels", "clients", "routing", "security", "tools", "system", "logs/events",
                                 "settings/failover", "settings/vps", "settings/xui", "settings/backups"):
                        page.goto(URL + "#/" + path)
                        expect(page.locator("main h1").first).to_be_visible()
                        page.wait_for_timeout(350)
                        width = page.evaluate("document.documentElement.scrollWidth")
                        overflow = [] if width <= 321 else page.evaluate("""() => [...document.querySelectorAll('header *, main *')]
                            .filter(el => el.getBoundingClientRect().right > 321 && !el.closest('.tbl-wrap, .tabs'))
                            .map(el => [el.tagName, el.getAttribute('class'), Math.round(el.getBoundingClientRect().right)])
                            .sort((a, b) => b[2] - a[2]).slice(0, 5)""")
                        check("320 px: %s помещается по ширине" % path, width <= 321, (width, overflow))
                finally:
                    page.set_viewport_size({"width": 1280, "height": 800})
            step("мобильная навигация", narrow_screen)

            def lists_form():
                page.goto(URL + "#/routing")
                card = page.locator(".card", has=page.get_by_text("Списки, GeoIP и исключения", exact=True))
                expect(card.first).to_be_visible()
                mode = card.locator("select").first
                mode.select_option("geoip")
                expect(card.get_by_text("IPv4-адреса выбранных стран идут напрямую.")).to_be_visible()
                card.locator("summary").click()
                search = card.get_by_role("searchbox")
                search.fill("Китай")
                china = card.get_by_role("checkbox", name="Китай (CN)", exact=True)
                expect(china).to_be_visible()
                china.check()
                expect(card.locator("summary")).to_contain_text("Китай")
                mode.select_option("blocked")
                expect(search).not_to_be_visible()
                check("маршрутизация: общий экран содержит проверку домена",
                      page.get_by_role("textbox", name="Домен", exact=True).count() == 1)
                expect(page.get_by_role("heading", name="Маршруты устройств")).to_have_count(0)
                page.get_by_role("link", name="Маршруты устройств").click()
                client_card = page.locator(".card", has=page.get_by_role("heading", name="Маршруты устройств"))
                device = client_card.get_by_role("combobox", name="iPhone-Aleks")
                expect(device).to_be_visible()
                expect(client_card.get_by_role("button", name="Применить")).to_be_disabled()
                srch = client_card.get_by_role("searchbox")
                srch.fill("nonexistent")
                expect(device).not_to_be_visible()
                srch.fill("192.168.1.20")
                expect(device).to_be_visible()
                device.select_option("vpn")
                expect(device).to_have_value("vpn")
                device.select_option("direct")
                expect(device).to_have_value("direct")
                expect(client_card.get_by_role("button", name="Применить")).to_be_enabled()
                client_card.get_by_role("button", name="Отменить изменения").click()
                expect(device).to_have_value("")
                page.goto(URL + "#/overview")
                expect(page.get_by_role("heading", name="Качество за 24 часа")).to_be_visible()
            step("форма списков", lists_form)

            def tuning_confirmation():
                held = []
                page.route("**/api/tune/run", lambda route: held.append(route))
                try:
                    page.goto(URL + "#/tools")
                    go = page.get_by_role("button", name="Подобрать", exact=True)
                    go.evaluate("(b) => { b.dispatchEvent(new Event('click')); b.dispatchEvent(new Event('click')); }")
                    expect(page.get_by_role("dialog")).to_have_count(1)
                    dlg = page.get_by_role("dialog")
                    dlg.locator("input[type=password]").fill(PW)
                    with page.expect_request("**/api/tune/run"):
                        dlg.get_by_role("button", name="Подтвердить").click()
                    expect(dlg).to_have_count(0)
                    expect(go).to_be_disabled()
                    go.evaluate("(b) => b.dispatchEvent(new Event('click'))")
                    expect(page.get_by_role("dialog")).to_have_count(0)
                    check("подбор: одно подтверждение отправляет один запрос", len(held) == 1, len(held))
                    held[0].fulfill(status=403, json={"error": "текущий пароль неверен"})
                    expect(page.locator(".toast").last).to_contain_text("пароль неверен")
                    expect(go).to_be_enabled()
                    go.click()
                    expect(page.get_by_role("dialog")).to_have_count(1)
                    page.keyboard.press("Escape")
                    expect(go).to_be_focused()
                finally:
                    if page.get_by_role("dialog").count():
                        page.keyboard.press("Escape")
                    page.unroute("**/api/tune/run")
            step("однократное подтверждение подбора", tuning_confirmation)

            def tunnel_mtu():
                page.goto(URL + "#/tunnels")
                page.route("**/api/tunnel/test", lambda route: route.fulfill(json={
                    "ok": True, "handshake": 2, "https": [], "dns": False, "ip": "", "mtu": "unverified", "mtu_value": 1420,
                }))
                try:
                    page.get_by_role("button", name="Тест", exact=True).first.click()
                    dlg = page.get_by_role("dialog")
                    expect(dlg.get_by_text("MTU 1420", exact=True)).to_be_visible()
                    expect(dlg.get_by_text("нет ответов ICMP, MTU проверить не удалось")).to_be_visible()
                finally:
                    if page.get_by_role("dialog").count():
                        page.keyboard.press("Escape")
                    page.unroute("**/api/tunnel/test")
            step("диагностика MTU при фильтрации ICMP", tunnel_mtu)

            def editor():
                page.goto(URL + "#/tunnels")
                page.get_by_role("button", name="Настроить").first.click()
                ed = page.locator(".modal-bg").nth(0)        # редактор — первое окно; окно подтверждения ляжет поверх
                expect(ed.get_by_text("Параметры", exact=True)).to_be_visible()
                hist0 = int(re.search(r"История \((\d+)\)", ed.inner_text()).group(1))
                mtu = ed.locator(".field", has=page.locator("label", has_text=re.compile(r"^MTU"))).locator("input")
                mtu.fill("abc")
                ed.get_by_role("button", name="Проверить и применить").click()
                bad = ed.locator(".res.bad")
                expect(bad).to_be_visible()
                check("редактор: ошибка проверки показана", "Не принято" in bad.inner_text(), bad.inner_text())
                page.wait_for_timeout(600)
                box, vh = bad.bounding_box(), page.viewport_size["height"]
                check("редактор: ошибка прокручена в видимую область (регрессия 1.4.2)", box and 0 <= box["y"] < vh, box)
                expect(page.locator(".toast").last).to_contain_text("Не принято")
                mtu.fill("1400")
                ed.get_by_role("button", name="Проверить и применить").click()
                expect(page.get_by_text("Проверьте изменения", exact=False)).to_be_visible()
                n = page.locator(".modal-bg").count()
                page.keyboard.press("Escape")
                page.wait_for_timeout(300)
                check("Esc закрывает только верхнее окно (регрессия 1.4.2)", page.locator(".modal-bg").count() == n - 1 and ed.is_visible(),
                      page.locator(".modal-bg").count())
                ed.get_by_role("button", name="Проверить и применить").click()
                cm = page.locator(".modal-bg").nth(1)
                cm.get_by_role("button", name="Применить").click()
                expect(page.locator(".toast").last).to_contain_text("Конфиг применён")
                expect(ed.get_by_text(re.compile(r"История \((?!%d\))\d+\)" % hist0))).to_be_visible()
                hist1 = int(re.search(r"История \((\d+)\)", ed.inner_text()).group(1))
                check("редактор: после применения «История» выросла (%d → %d)" % (hist0, hist1), hist1 > hist0)
                page.keyboard.press("Escape")
                page.wait_for_timeout(300)
                check("Esc закрывает редактор", page.locator(".modal-bg").count() == 0, page.locator(".modal-bg").count())
            step("редактор туннеля", editor)

            def role_swap():
                page.goto(URL + "#/tunnels")
                swap = page.get_by_role("button", name="Поменять роли", exact=True).first
                page.route("**/api/tunnel/swap", lambda route: route.fulfill(json={"ok": True, "msg": "Роли изменены"}))
                try:
                    swap.click()
                    dlg = page.locator(".modal-bg").last
                    expect(dlg.get_by_text("Новый порядок", exact=True)).to_be_visible()
                    first, second = dlg.locator("select").all()
                    first.select_option(index=1)
                    expect(dlg.get_by_role("button", name="Поменять роли", exact=True)).to_be_disabled()
                    second.select_option(index=2)
                    expect(dlg.get_by_text("Активный канал и ручной выбор сохранятся.")).to_be_visible()
                    with page.expect_request("**/api/tunnel/swap") as req:
                        dlg.get_by_role("button", name="Поменять роли", exact=True).click()
                    data = req.value.post_data_json
                    check("смена ролей: подтверждение отправляет POST", req.value.method == "POST"
                          and [data["left"], data["right"]] == data["order"][1:3])
                    expect(page.locator(".toast").last).to_contain_text("Роли изменены")
                finally:
                    page.unroute("**/api/tunnel/swap")
            step("смена ролей", role_swap)

            def vless():
                page.goto(URL + "#/tunnels")
                page.get_by_role("button", name="VLESS", exact=True).click()
                dlg = page.locator(".modal-bg").last
                expect(dlg.get_by_text("Подписки", exact=True)).to_be_visible()
                txt = dlg.inner_text()
                check("VLESS: окно — Xray, подписки, туннели", "Xray" in txt and "Добавить подписку" in txt and "Туннели VLESS" in txt, txt[:300])
                check("VLESS: без Xray — кнопка «Установить Xray»", dlg.get_by_role("button", name="Установить Xray").count() == 1)
                page.keyboard.press("Escape")
                page.wait_for_timeout(300)
                check("VLESS: окно закрывается", page.locator(".modal-bg").count() == 0)
            step("VLESS", vless)

            def security():
                page.goto(URL + "#/security")
                expect(page.get_by_text("Что найдено и что делать", exact=True)).to_be_visible(timeout=30000)
                txt = page.locator(".main").inner_text()
                check("безопасность: итог, находки, проброс, защита входящих", all(k in txt for k in ("Итог", "Проброс портов", "Защита входящих", "SEC_GEO_PORTS")), txt[:300])
                check("безопасность: в меню", page.locator('a.nav[data-page="security"]').count() == 1)
            step("безопасность", security)

            def reboot():
                page.goto(URL + "#/overview")
                opener = page.get_by_role("button", name="Перезагрузить").first
                opener.click()
                dlg = page.locator(".modal-bg").nth(0)
                expect(dlg.get_by_role("dialog", name="Перезагрузить роутер?")).to_be_visible()
                expect(dlg.locator("input[type=password]")).to_be_focused()
                dlg.locator("input[type=password]").fill("wrong")
                dlg.get_by_role("button", name="Перезагрузить").click()
                expect(page.locator(".toast").last).to_contain_text("пароль")
                check("перезагрузка: неверный пароль — отказ, диалог открыт", dlg.is_visible())
                srl = os.path.join(LAB, "systemd-run.log")
                check("перезагрузка не запущена", not os.path.exists(srl) or "awg-reboot" not in open(srl).read())
                page.keyboard.press("Escape")
                page.wait_for_timeout(300)
                check("перезагрузка: Esc закрывает диалог", page.locator(".modal-bg").count() == 0)
                expect(opener).to_be_focused()
            step("перезагрузка", reboot)

            def lang():
                page.evaluate("localStorage.setItem('awg-lang', 'en')")
                page.goto(URL + "#/overview")
                page.reload()
                expect(page.get_by_text("Channel", exact=True).first).to_be_visible()
                check("EN: обзор на английском", page.get_by_role("button", name="Reboot").count() > 0)
                page.goto(URL + "#/settings/vps")
                page.wait_for_timeout(700)
                body = page.locator("#app").inner_text()
                cyr = [w for w in re.findall(r"[А-Яа-яЁё]{4,}", body)][:5]
                check("EN: на странице «Свой VPS» нет русских слов", not cyr, cyr)
                page.evaluate("localStorage.setItem('awg-lang', 'ru')")
                page.reload()
                expect(page.get_by_text("Свой VPS", exact=False).first).to_be_visible()
                check("RU: язык возвращается", True)
            step("язык", lang)

            check("в консоли нет ошибок JS", not errors, errors[:5])
            br.close()
    finally:
        subprocess.call(["kill", pid])
    print("\nui: %d ошибок" % len(FAILS))
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
