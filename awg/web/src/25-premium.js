  async function setPremium(body) {
    let d;
    try { d = await api('/api/premium'); } catch (e) { err(e); return; }
    const input = (placeholder, type = 'text') => el('input', { class: 'input', placeholder, type, autocomplete: 'off' });
    const field = (label, node) => el('label', { class: 'field' }, label, node);
    const select = (items, value) => el('select', { class: 'input' }, items.map(([id, label]) =>
      el('option', { value: id, selected: id === value }, label)));
    const button = (label, op, data) => el('button', { class: 'btn sm', onclick: (e) => busy(e.currentTarget, async () => {
      const payload = data();
      if (op !== 'check') {
        const warning = op === 'refresh' || payload.auto;
        payload.current = await promptPw(label + ' · ' + (payload.name || payload.account),
          warning ? T('Перевыпуск может отключить прежний файл в течение суток. Проверьте страну и резервный VPN.') : T('Подтвердите действие паролем панели.'));
        if (payload.current == null) return;
      }
      try {
        const result = await api('/api/premium', { op, ...payload });
        ok(TM(result.msg));
        clear(body);
        await setPremium(body);
      } catch (ex) { err(ex); }
    }) }, label);
    const account = input('Premium-1'), key = input('vpn://', 'password');
    add(body, [card('Amnezia Premium', el('div', { class: 'stack' },
      el('p', { class: 'hint' }, T('Кабинет доступен только через WAN. Плановая проверка каждые 6 часов. При сбое используется общий кэш подписки на час.')),
      el('div', { class: 'form-grid' }, field(T('Название'), account), field(T('Ключ подписки'), key)),
      button(T('Добавить подписку'), 'add', () => ({ account: account.value.trim(), key: key.value.trim() })),
      d.accounts.map(a => el('div', { class: 'row' }, a,
        button(T('Удалить'), 'delete', () => ({ account: a }))))))]);
    if (!d.accounts.length) return;
    for (const name of new Set([...d.tunnels, ...Object.keys(d.links)])) {
      const link = d.links[name];
      const pick = select(d.accounts.map(a => [a, a]), link && link.account);
      const country = input('EE');
      country.value = link ? link.country : '';
      const origin = select([['', '—'], ['RU', T('Россия')], ['AG', T('Другие страны и регионы')]], link && link.origin);
      const auto = el('input', { type: 'checkbox', checked: link && link.auto });
      const target = () => ({ name });
      body.appendChild(card(name + (link ? ' · ' + link.account + ' / ' + link.country : ''), el('div', { class: 'stack' },
        link && link.status ? el('p', { class: 'hint' }, new Date(link.last * 1000).toLocaleString() + ' · ' + TM(link.status)) : null,
        el('div', { class: 'form-grid' }, field(T('Подписка'), pick), field(T('Код страны сервера'), country), field(T('Подключение из'), origin)),
        el('label', null, auto, ' ', T('Автообновление при предупреждении Amnezia')),
        el('div', { class: 'row' },
          button(T('Сохранить привязку'), 'bind', () => ({ name, account: pick.value, country: country.value, origin: origin.value, auto: auto.checked })),
          link ? [button(T('Проверить'), 'check', target), button(T('Перевыпустить и применить'), 'refresh', target),
            button(T('Отвязать'), 'unlink', target)] : null))));
    }
  }
