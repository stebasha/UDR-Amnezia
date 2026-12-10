  // ===================================================================== формы настроек
  const SPEC = {
    FAILOVER_WAN: { t: 'bool', hint: T('Если все VPN-каналы недоступны, интернет временно идёт напрямую, даже у устройств в режиме «Только через VPN».') },
    RECOVER_SEC: { t: 'num', unit: T('с'), hint: T('Сколько основной канал должен проработать стабильно, прежде чем сторож вернётся на него.') },
    QUALITY: { t: 'bool', hint: T('Уходить с канала, если потери или задержка выше порога, а другой канал лучше.') },
    QUALITY_LOSS: { t: 'num', unit: '%', hint: T('Потери пакетов, при которых канал считается плохим.') },
    QUALITY_RTT: { t: 'num', unit: T('мс'), hint: T('Порог задержки; 0 — не учитывать.') },
    MIN_DWELL: { t: 'num', unit: T('с'), hint: T('Пауза после переключения, чтобы каналы не «прыгали».') },
    CHECK_RX_MIN: { t: 'num', unit: T('байт'), hint: T('Если из туннеля за проход (5 с) пришло столько данных, канал жив без отдельного запроса HTTPS. 0 — проверять всегда.') },
    CHECK_MAX_AGE: { t: 'num', unit: T('с'), hint: T('Даже при живом трафике настоящая проверка HTTPS — не реже этого.') },
    RECHECK_AFTER: { t: 'num', unit: T('с'), hint: T('Приоритетный канал, который не отвечает дольше этого, проверяется реже: проверка мёртвого туннеля не тормозит слежение за рабочим.') },
    RECHECK_SLOW: { t: 'num', unit: T('с'), hint: T('Как часто тогда проверять недоступный канал. Возврат на него запаздывает не больше чем на это время.') },
    RECHECK_MAX: { t: 'num', unit: T('с'), hint: T('Как часто проверять канал, недоступный дольше 10 минут.') },
    EXTRA_SUBNETS: { t: 'list', ph: '192.168.3.0/24', hint: T('IPv4-подсети клиентов VPN-сервера на роутере (WireGuard, L2TP, OpenVPN).') },
    EXTRA_SUBNETS_MODE: { t: 'choice', opts: [['all', T('Весь интернет через туннель')], ['policy', T('По настройке «Что идёт через туннель»')]],
      hint: T('Общий режим применяет к этим подсетям GeoIP, списки и исключения. Доступ к локальной сети сохраняется.') },
    TUN_DOMAINS: { t: 'list', ph: 'youtube.com\nkinopoisk.ru', hint: T('Сайты через туннель — даже из выбранных стран в режиме «Всё, кроме стран». Без маршрута PBR действуют для всей LAN и клиентов VPN-сервера роутера (или только для клиентов ниже). Поддомены включаются. Устройства должны спрашивать DNS у роутера.') },
    TUN_CLIENTS: { t: 'list', ph: '192.168.1.50\n192.168.1.0/28', hint: T('Для кого «Сайты через туннель» действуют без маршрута PBR. Пусто — вся LAN и клиенты VPN-сервера роутера.') },
    DIRECT_DOMAINS: { t: 'list', ph: 'gosuslugi.ru\nexample.com', hint: T('Сайты напрямую, мимо туннеля, — даже иностранные. Действует для всего, что идёт в туннель по маршрутам UniFi (домашняя сеть и клиенты VPN-сервера). Поддомены включаются. Устройства должны спрашивать DNS у роутера. Если сайт указан и здесь, и в «через туннель» — идёт напрямую.') },
    DIRECT_SUBNETS: { t: 'list', ph: '95.173.128.0/19', hint: T('Адреса и подсети, куда устройства под PBR ходят напрямую.') },
    LEAK_GUARD: { t: 'bool', hint: T('Запрет выхода трафика PBR-устройств в WAN мимо туннеля — вторая линия защиты после blackhole.') },
    LEAK_V6: { t: 'choice', opts: [['block', T('Блокировать')], ['route', T('Через туннель')], ['off', T('Не трогать')]], hint: T('IPv6 устройств под PBR: «Блокировать» (по умолчанию) — устройства идут по IPv4 через туннель; «Через туннель» — IPv6 тоже идёт через туннель, если сервер выдал туннелю IPv6-адрес (иначе отклоняется); «Не трогать» — IPv6 идёт мимо туннеля.') },
    LISTS_MODE: { t: 'choice', opts: [['off', T('Всё (как настроено в UniFi)')], ['blocked', T('Только заблокированное')], ['geoip', T('Всё, кроме выбранных стран')]], hint: T('Для устройств под PBR (и дополнительных маршрутов). «Только заблокированное» — через туннель идут только адреса из списков заблокированного, остальное напрямую. «Всё, кроме стран» — напрямую идут только адреса выбранных стран (умный дом с серверами в Китае, местные сервисы), остальное через туннель. Сужает то, что UniFi уже отправила в туннель: для «Всё, кроме стран» правило PBR устройства должно вести весь его трафик (назначение — Internet).') },
    GEO_COUNTRIES: { t: 'countries', hint: T('IPv4-адреса выбранных стран идут напрямую.') },
    LIST_URLS: { t: 'list', ph: 'https://antifilter.download/list/allyouneed.lst', hint: T('Списки заблокированного (по сети IPv4 на строку). Пусто — antifilter.download. Обновляются раз в сутки; не скачались — остаются прежние.') },
    DNS_INTERCEPT: { t: 'bool', hint: T('Устройства с «зашитым» DNS (8.8.8.8, 114.114.114.114 — телевизоры, умный дом) спрашивают DNS у роутера: домены через туннель, исключения и правила UniFi по доменам работают и для них. Чтобы сам роутер спрашивал DNS через туннель — включите «Весь DNS роутера через туннель». Фильтр контента UniFi не обходится.') },
    DNS_CLIENTS: { t: 'list', ph: '192.168.1.50\n192.168.1.64/28', hint: T('Чей DNS перехватывать. Пусто — вся LAN.') },
    DNS_BLOCK_DOT: { t: 'bool', hint: T('Отказ DNS-over-TLS (порт 853, «Частный DNS» Android) и DNS по IPv6 к чужим серверам — устройства переходят на обычный DNS через роутер. DNS-over-HTTPS в браузерах так не перехватить: его отключают в настройках браузера.') },
    UI_FIX: { t: 'bool', hint: T('Соединения самого роутера с облаком UniFi (unifi.ui.com) — через туннель. Нужно, если ui.com недоступен напрямую.') },
    UI_DOMAINS: { t: 'list', hint: T('Домены облака UniFi.') },
    UI_DNS: { t: 'text', hint: T('DNS-сервер для доменов UniFi (запрос уходит через туннель).') },
    DNS_ALL_TUNNEL: { t: 'bool', hint: T('Все DNS-запросы самого роутера — через туннель (защита от подмены DNS провайдером).') },
    METRICS_PORT: { t: 'num', hint: T('Порт /metrics для Prometheus. Пусто — выключено.') },
  };
  let SETTINGS_CACHE = null;
  async function settings(force) {
    if (!SETTINGS_CACHE || force) SETTINGS_CACHE = await api('/api/settings');
    return SETTINGS_CACHE;
  }
  function countryPicker(value) {
    const chosen = new Set(value.toLowerCase().split(/[\s,]+/).filter(Boolean));
    const display = typeof Intl.DisplayNames === 'function' ? new Intl.DisplayNames([LANG], { type: 'region' }) : null;
    const codes = ('ad ae af ag ai al am ao aq ar as at au aw ax az ba bb bd be bf bg bh bi bj bl bm bn bo bq br bs bt bv bw by bz ca cc cd cf cg ch ci ck cl cm cn co cr cu cv cw cx cy cz de dj dk dm do dz ec ee eg eh er es et fi fj fk fm fo fr ga gb gd ge gf gg gh gi gl gm gn gp gq gr gs gt gu gw gy hk hm hn hr ht hu id ie il im in io iq ir is it je jm jo jp ke kg kh ki km kn kp kr kw ky kz la lb lc li lk lr ls lt lu lv ly ma mc md me mf mg mh mk ml mm mn mo mp mq mr ms mt mu mv mw mx my mz na nc ne nf ng ni nl no np nr nu nz om pa pe pf pg ph pk pl pm pn pr ps pt pw py qa re ro rs ru rw sa sb sc sd se sg sh si sj sk sl sm sn so sr ss st sv sx sy sz tc td tf tg th tj tk tl tm tn to tr tt tv tw tz ua ug um us uy uz va vc ve vg vi vn vu wf ws xk ye yt za zm zw').split(' ');
    const name = (code) => (display ? display.of(code.toUpperCase()) : code.toUpperCase());
    const all = [...new Set([...codes, ...chosen])].sort((a, b) => name(a).localeCompare(name(b), LANG));
    const search = el('input', { class: 'input', type: 'search', placeholder: T('Название страны или код'), 'aria-label': T('Название страны или код') });
    const list = el('div', { class: 'stack country-list' });
    const selected = el('summary');
    function updateSummary() {
      selected.textContent = chosen.size ? [...chosen].map(name).sort((a, b) => a.localeCompare(b, LANG)).join(', ') : T('Выбрать страны');
    }
    const items = all.map((code) => {
      const cb = el('input', { type: 'checkbox', checked: chosen.has(code), value: code });
      cb.addEventListener('change', () => { if (cb.checked) chosen.add(code); else chosen.delete(code); updateSummary(); });
      return [el('label', { class: 'row' }, cb, name(code) + ' (' + code.toUpperCase() + ')'), name(code).toLowerCase() + ' ' + code];
    });
    add(list, items.map(([node]) => node));
    search.addEventListener('input', () => {
      const q = search.value.trim().toLowerCase();
      for (const [node, label] of items) node.classList.toggle('hidden', !label.includes(q));
    });
    updateSummary();
    return { node: el('details', null, selected, search, list), value: () => [...chosen].sort().join(' ') };
  }
  function settingsForm(title, ic, keys, data, note, compact = false) {
    const ctl = {}, fields = {};
    const rows = keys.map((k) => {
      const sp = SPEC[k], v = data.values[k] || '';
      let c;
      if (sp.t === 'bool') {
        const inp = el('input', { type: 'checkbox', checked: v === 'yes' });
        c = el('label', { class: 'switch' }, inp, el('span', { class: 'knob' }));
        ctl[k] = () => (inp.checked ? 'yes' : 'no');
      } else if (sp.t === 'choice') {
        const s = el('select', { class: 'input' }, sp.opts.map(([val, name]) => el('option', { value: val, selected: v === val }, name)));
        c = s; ctl[k] = () => s.value;
      } else if (sp.t === 'countries') {
        const picker = countryPicker(v);
        c = picker.node; ctl[k] = picker.value;
      } else if (sp.t === 'list') {
        const ta = el('textarea', { class: 'input', placeholder: sp.ph || '', spellcheck: 'false', rows: 3 });
        ta.value = v.split(/\s+/).filter(Boolean).join('\n');
        c = ta; ctl[k] = () => ta.value.split(/[\s,]+/).filter(Boolean).join(' ');
      } else {
        const inp = el('input', { class: 'input', value: v, inputmode: sp.t === 'num' ? 'numeric' : 'text', placeholder: sp.unit || sp.ph || '' });
        c = sp.unit ? el('div', { class: 'input-group' }, inp, el('span', { class: 'muted row' }, sp.unit)) : inp;
        ctl[k] = () => inp.value.trim();
      }
      fields[k] = c;
      return el('div', { class: 'setting' }, el('div', { class: 'txt' }, el('b', null, TM(data.labels[k] || k)), el('span', null, sp.hint), compact ? null : el('div', { class: 'small muted mono' }, k)),
        el('div', { class: 'ctl' + (sp.t === 'bool' ? ' auto' : '') }, c));
    });
    if (fields.LISTS_MODE) {
      const setVisibility = () => {
        for (const [key, mode] of [['GEO_COUNTRIES', 'geoip'], ['LIST_URLS', 'blocked']]) {
          if (fields[key]) fields[key].closest('.setting').classList.toggle('hidden', ctl.LISTS_MODE() !== mode);
        }
      };
      fields.LISTS_MODE.addEventListener('change', setVisibility);
      setVisibility();
    }
    const save = el('button', { class: 'btn primary' }, icon('check', 'sm'), T('Применить'));
    const res = el('div', { class: 'res hidden' });
    save.addEventListener('click', () => busy(save, async () => {
      const ch = {};
      for (const k of keys) if (ctl[k]() !== (data.values[k] || '')) ch[k] = ctl[k]();
      if (!Object.keys(ch).length) { toast(T('Изменений нет')); return; }
      try {
        const x = await api('/api/settings', { values: ch });
        Object.assign(data.values, ch);
        res.textContent = x.msg; res.classList.remove('hidden');
        ok(T('Сохранено'));
      } catch (e) { err(e); }
    }));
    return card(title, el('div', null, note || null, rows, res), { icon: ic, foot: save });
  }

  // ===================================================================== МАРШРУТИЗАЦИЯ
  PAGES.routing = async function (main) {
    add(main, head(T('Маршрутизация')));
    const body = el('div', { class: 'stack' }, el('div', { class: 'row' }, el('span', { class: 'spinner sm' }), T('загрузка…')));
    main.appendChild(body);
    let d, ov;
    try { [d, ov] = await Promise.all([settings(true), api('/api/overview')]); } catch (e) { replace(body, el('div', { class: 'alert crit' }, icon('alert'), el('div', null, e.message))); return; }
    updateChrome(ov);
    const p = d.pbr;
    const pbr = card('Policy-Based Routing UniFi', el('div', { class: 'grid g-2e' },
      el('dl', { class: 'kv' },
        el('dt', null, T('Профиль (интерфейс)')), el('dd', null, el('span', { class: 'mono' }, p.RAIL_IF || '—')),
        el('dt', null, T('Таблица')), el('dd', null, el('span', { class: 'mono' }, p.TABLE || '—')),
        el('dt', null, T('Метка (fwmark/mask)')), el('dd', null, el('span', { class: 'mono' }, p.MARK || '—')),
        el('dt', null, T('Приоритет ip rule')), el('dd', null, el('span', { class: 'mono' }, p.PRIO || '—')),
        el('dt', null, 'Kill switch (blackhole)'), el('dd', null, ov.pbr.killswitch ? el('span', { class: 'badge ok' }, T('на месте')) : el('span', { class: 'badge crit' }, T('нет'))),
        el('dt', null, T('Каналы по приоритету')), el('dd', null, [p.MAIN, p.BACKUP].concat((p.TUNNELS_EXTRA || '').split(' ')).filter(Boolean).join(' → '))),
      el('div', null, el('div', { class: 'small muted' }, T('Маршруты в таблице ') + (p.TABLE || '')),
        el('pre', { class: 'res' }, ov.pbr.routes.join('\n') || T('(пусто)')))),
    { icon: 'route', right: el('a', { class: 'btn sm', href: '#/tools' }, T('Проверить')) });
    const { outCard, runTool } = toolOutput();
    outCard.classList.add('hidden');
    const domain = domainTool((payload, title) => { outCard.classList.remove('hidden'); return runTool(payload, title); });
    replace(body,
      el('div', { class: 'alert info' }, icon('info'), el('div', null, T('Какие устройства идут через туннель, задаётся в UniFi Network: Settings → Routing → Policy-Based Routes (профиль '), el('b', null, p.RAIL_IF || '—'), T('). Здесь — то, что работает поверх: домены, исключения, защита от утечек.'))),
      domain.node,
      outCard,
      el('a', { class: 'btn', href: '#/clients' }, icon('users'), T('Маршруты устройств')),
      // всё, что решает «туннель или напрямую», — в одной форме: режим, страны и исключения в обе стороны
      settingsForm(T('Списки, GeoIP и исключения'), 'layers', ['LISTS_MODE', 'GEO_COUNTRIES', 'DIRECT_DOMAINS', 'TUN_DOMAINS', 'DIRECT_SUBNETS', 'TUN_CLIENTS', 'LIST_URLS'], d, listsStatus(), true),
      el('details', { class: 'advanced-routing' }, el('summary', null, T('Дополнительные настройки')),
      el('div', { class: 'advanced-routing-body stack' },
      pbr,
      settingsForm(T('Защита от утечек'), 'shield', ['LEAK_GUARD', 'LEAK_V6'], d),
      settingsForm(T('DNS устройств'), 'search', ['DNS_INTERCEPT', 'DNS_CLIENTS', 'DNS_BLOCK_DOT', 'DNS_ALL_TUNNEL'], d),
      settingsForm(T('VPN-сервер роутера'), 'users', ['EXTRA_SUBNETS', 'EXTRA_SUBNETS_MODE'], d),
      settingsForm(T('Облако UniFi'), 'globe', ['UI_FIX', 'UI_DOMAINS', 'UI_DNS'], d))));
  };

