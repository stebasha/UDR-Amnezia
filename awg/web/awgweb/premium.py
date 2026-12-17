"""Amnezia Premium. Shared WAN-only dashboard sessions under PREMIUM_LOCK."""
import http.client
import datetime
from .security import *  # noqa: F401,F403
import json
import re
import urllib.request


PREMIUM_PRIMARY = "cp.amnezia.org"
PREMIUM_MIRROR = "m-1140ac3a59cf-3w5hsuiikq-ez.a.run.app"
PREMIUM_DIRECTORY = "https://storage.googleapis.com/amnezia/cp?m-path=/ru"


def premium_socket(address, timeout=20, source_address=None):
    iface = wan_if(env())
    if (not re.fullmatch(r"(?:eth|ppp|vlan|wan|en|bond)[A-Za-z0-9._-]*", iface or "")
            or iface in tunnels() or address[1] != 443
            or address[0] not in (PREMIUM_PRIMARY, PREMIUM_MIRROR, "storage.googleapis.com")):
        raise OSError("WAN unavailable")
    deadline = time.monotonic() + timeout
    for family, kind, proto, _, addr in socket.getaddrinfo(*address, family=socket.AF_INET, type=socket.SOCK_STREAM):
        if time.monotonic() >= deadline:
            break
        sock = socket.socket(family, kind, proto)
        try:
            sock.settimeout(max(0.1, deadline - time.monotonic()))
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, iface.encode() + b"\0")
            sock.connect(addr)
            return sock
        except OSError:
            sock.close()
    raise OSError("WAN unavailable")


class PremiumHTTPS(http.client.HTTPSConnection):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._create_connection = premium_socket


class PremiumHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(PremiumHTTPS, req, context=ssl.create_default_context())


class PremiumNoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def premium_base(client):
    # Probe before sending any credentials. Never replay a POST on failure.
    probe = PremiumHTTPS(PREMIUM_PRIMARY, timeout=5, context=ssl.create_default_context())
    try:
        probe.connect()
        return "https://" + PREMIUM_PRIMARY + "/api/"
    except ssl.SSLCertVerificationError:
        raise
    except OSError:
        pass
    finally:
        probe.close()
    with client.open(PREMIUM_DIRECTORY, timeout=12) as response:
        html_text = response.read(65536).decode("utf-8")
    targets = re.findall(r'<meta\s+name="mirror-to"\s+data-link="([^"]+)"', html_text)
    if targets != ["https://" + PREMIUM_MIRROR]:
        raise ValueError("Зеркало Amnezia изменилось")
    return targets[0] + "/api/"


def premium_login(key):
    if not re.fullmatch(r"vpn://[A-Za-z0-9_+=/-]+", key):
        raise ValueError
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), PremiumHandler(),
                                         PremiumNoRedirect(), urllib.request.HTTPCookieProcessor())
    client.premium_base = base = premium_base(client)
    body = json.dumps({"vpnKey": key, "remember": False}).encode()
    req = urllib.request.Request(base + "login", body, {"Content-Type": "text/plain;charset=UTF-8"})
    with client.open(req, timeout=20) as response:
        if response.status != 200:
            raise ValueError
    with client.open(base + "account-info?appLanguage=ru", timeout=20) as response:
        return client, json.load(response)["data"]["issued_configs"]


def premium_timestamp(value):
    value = re.sub(r"\.(\d+)", lambda m: "." + m[1][:6].ljust(6, "0"), value)
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))


def premium_check(rows, countries):
    files = {}
    for row in rows:
        if row["source_type"] != "country_config":
            continue
        code = row["server_country_code"].upper()
        if not re.fullmatch("[A-Z]{2}", code) or code in files:
            raise ValueError
        files[code] = row
    if not files:
        raise ValueError
    result = {}
    for code in countries or sorted(files):
        row = files[code.upper()]
        result[code.upper()] = premium_timestamp(row["worker_last_updated"]) > premium_timestamp(row["last_downloaded"])
    return result


PREMIUM_FILE = os.path.join(WEBD, "premium.json")
PREMIUM_LOCK = threading.Lock()


PREMIUM_SESSIONS = {}


def premium_session(db, name):
    key = db["accounts"][name]
    stamp = now()
    cached = PREMIUM_SESSIONS.get(name)
    if cached and cached[0] == premium_digest(key) and 0 <= stamp - cached[1] < 3600:
        return cached[2]
    attempts = db.setdefault("attempts", {})
    if stamp < attempts.get(name, 0):
        raise ValueError("Повторная проверка отложена")
    attempts[name] = stamp + 21600
    premium_save(db)
    session = premium_login(key)
    attempts[name] = stamp + 3600
    premium_save(db)
    PREMIUM_SESSIONS[name] = (premium_digest(key), stamp, session)
    return session


def premium_db():
    try:
        with open(PREMIUM_FILE, encoding="utf-8") as stream:
            return json.load(stream)
    except FileNotFoundError:
        return {"accounts": {}, "links": {}}


def premium_save(db):
    write_secure(PREMIUM_FILE, json.dumps(db))


def premium_clean(text, old):
    sections = conf_sections(text)
    if [name for name, _ in sections] != ["", "Interface", "Peer"]:
        raise ValueError
    lines = []
    for section, group in sections:
        if section:
            lines.append("[" + section + "]")
        seen = set()
        for line in group[1 if section else 0:]:
            if not line.strip() or line.lstrip().startswith(("#", ";")):
                continue
            field, sep, value = line.partition("=")
            key = field.strip().lower()
            value = value.strip()
            if not sep or not value or key in seen or (section, key) not in FIELD_BY_KEY:
                raise ValueError
            seen.add(key)
            if key == "persistentkeepalive":
                prior = conf_get(old, "PersistentKeepalive")
                if re.fullmatch(r"[0-9]{1,5}", prior or "") and int(prior) <= 65535:
                    value = prior
                else:
                    value = static_keepalive(value)
            if "vpn://" in value.lower() or MASK in value:
                raise ValueError
            lines.append(FIELD_BY_KEY[section, key][1] + " = " + value)
    result = "\n".join(lines) + "\n"
    if not conf_get(result, "AllowedIPs") or conf_validate(result):
        raise ValueError
    return result


def premium_download(client, link):
    body = {"countryCode": link["country"].lower(), "declaredCountryCode": link["origin"].lower()}
    request = urllib.request.Request(client.premium_base + "download-config",
                                     json.dumps(body).encode(), {"Content-Type": "text/plain;charset=UTF-8"})
    with client.open(request, timeout=30) as response:
        data = response.read(65537)
        if response.status != 200 or len(data) > 65536:
            raise ValueError
        return data.decode("utf-8-sig")


def premium_online(t, max_age=60):
    for ip in ("1.1.1.1", "8.8.8.8"):
        rc, _ = run(["curl", "-q", "--noproxy", "*", "--interface", "if!" + t,
                     "--max-time", "8", "-s", "-o", "/dev/null", "https://" + ip], timeout=10)
        if not rc and 0 <= hs_age(t) < max_age:
            return True
    return False


def premium_digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


class PremiumWorker:
    def act(self, action, detail=""):
        audit("premium", "local", action, detail)


def premium_safe(t):
    st = state()
    active = st.get("ACTIVE")
    return (st.get("WAN_FALLBACK") != "1" and active in tunnels() and active != t
            and t not in active_tunnels() and premium_online(active, 180))


def premium_process(db, t, mode, h):
    link = db["links"][t]
    old = read_file(conf_path(wg_only(get_tunnel(t))))
    if not old or premium_digest(old) != link["digest"] or t in xui_map():
        return "Конфиг изменён, проверьте привязку"
    if now() - link.get("issued_at", 0) < 3600:
        return "После перевыпуска проверка доступна через час"
    client, rows = premium_session(db, link["account"])
    code = link["country"]
    warning = premium_check(rows, [code])[code]
    if mode != "refresh" and not warning:
        return "Нет предупреждений"
    if mode == "check" or (mode == "auto" and not link["auto"]):
        return "Доступно обновление"
    if now() - db.setdefault("downloads", {}).get(link["account"], 0) < 3600:
        return "Обновление отложено по лимиту подписки"
    if not premium_safe(t):
        return "Для замены переключитесь на резервный VPN"
    # Persist the interlock before the non-idempotent request, including on timeout.
    db.setdefault("downloads", {})[link["account"]] = now()
    link["blocked"] = True
    link["issued_at"] = now()
    premium_save(db)
    new = premium_clean(premium_download(client, link), old)
    if not premium_safe(t):
        raise ValueError
    result = apply_conf_text(h, t, new, "Amnezia Premium", verify=premium_online, expected=old)
    if not result["ok"]:
        return "Ошибка применения, проверьте туннель и историю"
    link["digest"] = premium_digest(new)
    link["blocked"] = False
    return "Без изменений" if result.get("unchanged") else "Обновлено, HTTPS и handshake проверены"


def premium_run(db, t, mode, h):
    link = db["links"][t]
    try:
        msg = premium_process(db, t, mode, h)
    except Exception:
        msg = "Ошибка проверки или загрузки"
    if link.get("blocked"):
        msg += ". Автозамена приостановлена, проверьте кабинет"
    changed = link.get("status") != msg
    link.update(status=msg, last=now())
    premium_save(db)
    if mode == "refresh" or (mode == "auto" and changed and msg != "Нет предупреждений"):
        run([os.path.join(DD, "notify.sh"), "--only", "telegram", "Premium %s %s: %s" %
             (t, link["country"], msg)], timeout=45)
    return {"msg": msg}


def premium_view(h, q):
    db = premium_db()
    public = {t: {k: v for k, v in link.items() if k != "digest"} for t, link in db["links"].items()}
    return {"accounts": sorted(db["accounts"]), "links": public,
            "tunnels": [t for t in tunnels() if not is_xray(t) and t not in xui_map()]}


def premium_action(h, d):
    op = d.get("op")
    if op != "check":
        need_pw(h, d, "premium")
    with PREMIUM_LOCK:
        db = premium_db()
        accounts, links = db["accounts"], db["links"]
        a, t = d.get("account"), d.get("name")
        if op == "add":
            if not h.server.tls:
                raise ValueError("Для передачи ключа включите HTTPS панели")
            key = str(d.get("key", "")).strip()
            if not isinstance(a, str) or not re.fullmatch(r"[\w.-]{1,32}", a) or a in accounts or key in accounts.values():
                raise ValueError("Укажите уникальные имя и ключ")
            try:
                session = premium_login(key)
            except urllib.error.HTTPError as ex:
                raise ValueError("Кабинет Amnezia вернул HTTP %d" % ex.code) from None
            except OSError:
                raise ValueError("Кабинет Amnezia недоступен через WAN. Проверьте сеть и TLS.") from None
            except Exception:
                raise ValueError("Проверьте ключ vpn:// и доступность официального зеркала Amnezia") from None
            accounts[a] = key
            PREMIUM_SESSIONS[a] = (premium_digest(key), now(), session)
            db.setdefault("attempts", {})[a] = now() + 3600
        elif op == "delete" and a in accounts and not any(x["account"] == a for x in links.values()):
            del accounts[a]
            PREMIUM_SESSIONS.pop(a, None)
            db.get("attempts", {}).pop(a, None)
            db.get("downloads", {}).pop(a, None)
        elif op == "unlink" and t in links:
            del links[t]
        elif op == "bind" and a in accounts:
            country, origin = (str(d.get(k, "")).strip().upper() for k in ("country", "origin"))
            old = read_file(conf_path(wg_only(get_tunnel(t))))
            if not old or origin not in ("RU", "AG") or t in xui_map() or not all(re.fullmatch("[A-Z]{2}", c) for c in (country, origin)):
                raise ValueError("Проверьте туннель и коды стран")
            if any(k != t and x["account"] == a and x["country"] == country for k, x in links.items()):
                raise ValueError("Файл уже привязан")
            try:
                premium_check(premium_session(db, a)[1], [country])
            except Exception:
                raise ValueError("Не найден выданный файл страны") from None
            links[t] = dict(account=a, country=country, origin=origin, auto=d.get("auto") is True,
                            digest=premium_digest(old))
        elif op in ("check", "refresh") and t in links:
            return premium_run(db, t, op, h)
        else:
            raise ValueError("Проверьте подписку и привязки")
        premium_save(db)
        h.act("premium-" + op)
        return {"msg": "Сохранено"}


def premium_loop():
    while True:
        time.sleep(20)
        try:
            if not os.path.isfile(PREMIUM_FILE):
                continue
            with PREMIUM_LOCK:
                db = premium_db()
                for t, link in db["links"].items():
                    marker = os.path.join(RUN, "awg-premium-" + t)
                    last = link.get("last", 0)
                    failed = os.path.exists(marker) and os.path.getmtime(marker) > last
                    if not link.get("blocked") and now() - last >= (3600 if failed else 21600):
                        premium_run(db, t, "auto", PremiumWorker())
                        break
        except Exception:
            time.sleep(60)
