  // ===================================================================== КЛИЕНТЫ
  function clientsTable(list, compact) {
    if (!list.length) return el('div', { class: 'empty' }, T('Сейчас через туннель никто не ходит (или conntrack недоступен)'));
    return el('div', { class: 'tbl-wrap' }, el('table', { class: 'tbl' },
      el('thead', null, el('tr', null, el('th', null, T('Устройство')), el('th', null, 'IP'), compact ? null : el('th', null, 'MAC'), el('th', null, T('Туннель')),
        el('th', { class: 'r' }, T('Соединений')), compact ? null : el('th', { class: 'r' }, T('Трафик')), compact ? null : el('th', null, T('Куда чаще всего')))),
      el('tbody', null, list.map((c) => el('tr', null,
        el('td', null, el('span', { class: 'row' }, el('span', { class: 'cav' }, icon('laptop', 'sm')), el('b', null, c.name || T('без имени')))),
        el('td', null, el('span', { class: 'mono' }, c.ip)),
        compact ? null : el('td', null, el('span', { class: 'mono small muted' }, c.mac || '—')),
        el('td', null, el('span', { class: 'badge accent' }, c.tunnel)),
        el('td', { class: 'r' }, c.conns),
        compact ? null : el('td', { class: 'r nowrap' }, c.bytes ? fmtBytes(c.bytes) : '—'),
        compact ? null : el('td', { class: 'mono small muted' }, c.top.join(', ')))))));
  }
  function clientRoutesCard() {
    const box = el('div', { class: 'stack' }, T('Загрузка…'));
    api('/api/client-routes').then(({ devices }) => {
      const search = el('input', { class: 'input', type: 'search', placeholder: T('поиск по имени, IP, MAC'), 'aria-label': T('Устройство') });
      const filter = el('select', { class: 'input', 'aria-label': T('Фильтр маршрутов') },
        [['all', 'Все устройства'], ['custom', 'С ручным правилом'], ['vpn', 'Только через VPN'], ['direct', 'Напрямую']]
          .map(([value, name]) => el('option', { value }, T(name))));
      const entries = el('tbody');
      const rows = devices.map((d) => {
        const name = d.name || d.mac;
        const mode = el('select', { class: 'input', 'aria-label': name },
          [['', T('По правилам UniFi и GeoIP')], ['vpn', T('Только через VPN')], ['direct', T('Напрямую')]]
            .map(([value, label]) => el('option', { value, selected: value === d.mode }, label)));
        const line = el('tr', null,
          el('th', { scope: 'row' }, el('b', null, name), d.name ? el('span', { class: 'mono small muted device-mac' }, d.mac) : null,
            d.ip ? el('span', { class: 'mono small muted device-ip-narrow' }, d.ip) : null),
          el('td', { class: 'mono small device-ip' }, d.ip || '—'), el('td', null, mode));
        return { mac: d.mac, term: [d.name, d.ip, d.mac].join(' ').toLowerCase(), mode, line, saved: d.mode };
      });
      const save = el('button', { class: 'btn primary', disabled: true }, T('Применить'));
      const reset = el('button', { class: 'btn', disabled: true }, T('Отменить изменения'));
      const pending = el('span', { class: 'small muted', 'aria-live': 'polite' });
      const empty = el('div', { class: 'empty hidden' }, T('По фильтру ничего не найдено'));
      let saving = false;
      const update = () => {
        const term = search.value.trim().toLowerCase();
        let visible = 0, changed = 0;
        for (const r of rows) {
          const match = r.term.includes(term) && (filter.value === 'all' || (filter.value === 'custom' ? Boolean(r.mode.value) : r.mode.value === filter.value));
          const dirty = r.mode.value !== r.saved;
          r.line.classList.toggle('hidden', !match);
          r.line.classList.toggle('hl', dirty);
          r.mode.disabled = saving;
          visible += Number(match);
          changed += Number(dirty);
        }
        empty.classList.toggle('hidden', visible !== 0);
        pending.textContent = changed ? T('Изменено устройств: ') + changed : '';
        save.disabled = reset.disabled = saving || !changed;
      };
      save.addEventListener('click', () => busy(save, async () => {
        saving = true;
        update();
        try {
          const values = rows.filter((r) => r.mode.value).map((r) => r.mac + ',' + r.mode.value).join(' ');
          const result = await api('/api/settings', { values: { CLIENT_ROUTES: values } });
          if (result.ok) { for (const r of rows) r.saved = r.mode.value; ok(result.msg); } else err(result.msg);
        } catch (e) { err(e); }
        finally { saving = false; }
      }).finally(update));
      reset.addEventListener('click', () => { for (const r of rows) r.mode.value = r.saved; update(); });
      search.addEventListener('input', update);
      filter.addEventListener('change', update);
      entries.addEventListener('change', update);
      add(entries, rows.map((r) => r.line));
      const table = el('table', { class: 'tbl device-routes' }, el('thead', null, el('tr', null,
        el('th', { scope: 'col' }, T('Устройство')), el('th', { scope: 'col', class: 'device-ip' }, 'IP'), el('th', { scope: 'col' }, T('Маршрут')))), entries);
      replace(box, el('p', { class: 'small muted' }, T('Ручной режим важнее GeoIP и исключений. Правило привязано к MAC. При отказе всех туннелей действует настройка аварийного WAN.')),
        rows.length ? [el('div', { class: 'row wrap device-route-tools' }, search, filter), el('div', { class: 'tbl-wrap' }, table), empty,
          el('div', { class: 'row wrap' }, save, reset, pending)] : el('div', { class: 'empty' }, T('Подключите устройство к локальной сети, чтобы выбрать его.')));
      update();
    }).catch((e) => { box.textContent = e.message; });
    return card(T('Маршруты устройств'), box, { icon: 'users' });
  }

  PAGES.clients = function (main) {
    const box = el('div');
    const q = el('input', { class: 'input', placeholder: T('поиск по имени, IP, MAC'), spellcheck: 'false' });
    q.style.maxWidth = '260px'; q.style.height = '30px';
    const sum = el('span', { class: 'muted small' });
    let data = { clients: [] };
    const show = () => {
      const f = q.value.trim().toLowerCase();
      replace(box, clientsTable(data.clients.filter((c) => !f || (c.name + ' ' + c.ip + ' ' + c.mac).toLowerCase().includes(f)), false));
      replace(sum, data.clients.length + T(' устр. · ') + data.total + T(' соединений'));
    };
    q.addEventListener('input', show);
    add(main, [head(T('Клиенты в туннеле')),
      el('div', { class: 'alert info' }, icon('info'), el('div', null, T('Устройства LAN, чьи соединения сейчас идут через туннели (по таблице conntrack: метка PBR '), el('code', null, '—'), T(' или адрес туннеля). Кто попадает в туннель, задаётся правилами PBR в UniFi и доменами в «Маршрутизации».'))),
      clientRoutesCard(),
      el('div', { class: 'spacer' }),
      el('section', { class: 'card' }, el('div', { class: 'hd' }, icon('users'), el('h2', null, T('Сейчас')), sum, q), box)]);
    every(5000, async () => {
      data = await api('/api/clients');
      const c = main.querySelector('.alert.info code'); if (c) c.textContent = data.mark || '—';
      show();
    });
  };

