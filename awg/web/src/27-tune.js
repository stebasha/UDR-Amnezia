  // автоподбор обфускации (#33): перебор наборов, проверка, оценка; «Применить» — только по кнопке
  function tuneCard() {
    const box = el('div', { class: 'stack' }, el('div', { class: 'muted small' }, T('Загрузка…')));
    let polling = false, confirming = false;
    async function tuneAction(trigger, title, details, submit, finished) {
      if (confirming || polling) return;
      confirming = true;
      const buttons = Array.from(box.querySelectorAll('button[data-tune-action]:enabled'));
      buttons.forEach((b) => { b.disabled = true; });
      try {
        const pw = await promptPw(title, details);
        if (pw === null || !box.isConnected) return;
        const result = await submit(pw);
        (result.ok ? ok : err)(TM(result.msg));
        if (box.isConnected) await finished(result);
      } catch (e) {
        err(e);
        if (e.status === 409 && box.isConnected) await load();
      } finally {
        confirming = false;
        if (!polling) buttons.forEach((b) => { b.disabled = false; });
        if (trigger.isConnected && !trigger.disabled) trigger.focus({ preventScroll: true });
      }
    }
    const load = async () => {
      let r;
      try { r = await api('/api/tune'); } catch (e) { replace(box, el('div', { class: 'alert crit' }, icon('alert'), el('div', null, String(e.message || e)))); return; }
      const lab = (t) => { const x = S.ov && S.ov.tunnels.find((y) => y.name === t.name); return (x && x.label ? x.label + ' (' + t.name + ')' : t.name) + (t.active ? T(' — активный') : ''); };
      const first = (r.tunnels.find((t) => !t.active) || {}).name;
      const sel = el('select', { class: 'input' }, r.tunnels.map((t) => el('option', { value: t.name, selected: t.name === first }, lab(t))));
      const mode = el('select', { class: 'input' });
      const cnt = el('input', { class: 'input mono', value: '7', inputmode: 'numeric' });
      const act = el('input', { type: 'checkbox' });
      const fillMode = () => {
        const t = r.tunnels.find((x) => x.name === sel.value) || {};
        replace(mode, el('option', { value: 'client', selected: true }, T('Только роутер (Jc, Jmin, Jmax) — любой туннель')),
          t.server ? el('option', { value: 'server' }, T('Роутер и свой VPS (Jc…H4) — согласованно')) : null,
          t.xui ? el('option', { value: 'xui' }, T('Роутер и сервер 3x-ui (Jc…H4) — если клиент в подключении один')) : null);
      };
      sel.addEventListener('change', fillMode); fillMode();
      const log = el('div', { class: 'out' + (r.log ? '' : ' hidden') });
      if (r.log) paint(log, r.log);
      const go = el('button', { class: 'btn primary', 'data-tune-action': '', disabled: r.running || !r.tunnels.length },
        icon('activity', 'sm'), r.running ? T('Подбор идёт…') : T('Подобрать'));
      go.addEventListener('click', () => {
        const payload = { tunnel: sel.value, mode: mode.value, count: cnt.value.trim(), active: act.checked };
        if (!payload.tunnel) return;
        tuneAction(go, T('Подобрать параметры для ') + payload.tunnel + '?',
          T('Туннель по очереди пробует наборы: на время подбора связь через него может прерываться, замер скорости — 5 МБ трафика. В конце возвращается исходный набор. Лучший ставится только по кнопке «Применить».'),
          (current) => api('/api/tune/run', { ...payload, current }), (result) => {
            if (result.ok) { replace(go, icon('activity', 'sm'), T('Подбор идёт…')); follow(); }
          });
      });
      const rows = r.rows.map((x) => el('tr', { class: x.n === r.best ? 'hl' : '' },
        el('td', { class: 'mono' }, x.n === 0 ? T('сейчас') : '№' + x.n),
        el('td', null, x.ok ? el('span', { class: 'badge ok' }, T('работает')) : el('span', { class: 'badge crit' }, T('нет связи'))),
        el('td', { class: 'mono small' }, x.ok ? x.loss + '% · ' + x.rtt + T(' мс · ') + x.mbps + T(' Мбит/с') : '—'),
        el('td', null, el('b', null, String(x.score)), x.n === r.best ? el('span', { class: 'badge ok' }, T('лучший')) : null),
        el('td', { class: 'mono small' }, x.params),
        el('td', { class: 'r' }, x.ok && x.n !== 0 ? el('button', { class: 'btn sm' + (x.n === r.best ? ' primary' : ''), 'data-tune-action': '', disabled: r.running, onclick: (e) => {
          tuneAction(e.currentTarget, T('Поставить набор №') + x.n + T(' на ') + r.head.tunnel + '?',
            r.head.mode === 'server' ? T('Параметры поменяются на VPS и роутере одновременно; не заработает — обе стороны вернутся.') : r.head.mode === 'xui' ? T('Параметры поменяются в 3x-ui и на роутере одновременно; не заработает — обе стороны вернутся.') : T('Меняется только конфиг роутера (прежний — в «Истории» туннеля).'),
            (current) => api('/api/tune/apply', { n: x.n, result: r.head.id, current }),
            (result) => { if (result.job) follow(); else return load(); });
        } }, T('Применить')) : null)));
      replace(box,
        el('p', { class: 'muted small' }, T('Если провайдер начал узнавать или замедлять AmneziaWG: роутер перебирает наборы параметров обфускации, проверяет каждый (handshake, интернет, потери, задержка, скорость) и ставит оценку. «Только роутер» меняет параметры мусорных пакетов, которые сервер не сверяет, — подходит и для туннеля провайдера, и для 3x-ui. «Роутер и свой VPS» меняет и S1, S2, H1–H4 на вашем сервере.')),
        el('div', { class: 'form-grid' },
          el('div', { class: 'field' }, el('label', null, T('Туннель')), sel),
          el('div', { class: 'field' }, el('label', null, T('Что менять')), mode),
          el('div', { class: 'field' }, el('label', null, T('Новых наборов')), cnt, el('span', { class: 'hint' }, T('1–12; первым меряется текущий')))),
        el('label', { class: 'row' }, act, T('Разрешить на активном канале (трафик устройств на время подбора пойдёт с перерывами)')),
        el('div', { class: 'row' }, go),
        autoRow(r), recoveryRow(r),
        r.rows.length ? el('div', null, el('div', { class: 'small muted' }, T('Последний подбор: ') + r.head.tunnel + ' · ' + (r.head.mode === 'server' ? T('роутер и VPS') : r.head.mode === 'xui' ? T('роутер и 3x-ui') : T('только роутер')) + ' · ' + fmtTime(r.head.ts, true)),
          el('div', { class: 'tbl-wrap' }, el('table', { class: 'tbl' }, el('thead', null, el('tr', null, el('th', null, T('Набор')), el('th', null, T('Связь')),
            el('th', null, T('Потери · задержка · скорость')), el('th', null, T('Оценка')), el('th', null, T('Параметры')), el('th', null, ''))), el('tbody', null, rows)))) : null,
        log);
      if (r.running && !polling) follow();
    };
    function autoRow(r) {   // #36: подбор сам при деградации неактивного канала, итог — в Telegram с кнопкой «Применить»
      const cb = el('input', { type: 'checkbox', checked: r.auto });
      cb.addEventListener('change', async () => {
        try { await api('/api/settings', { values: { AUTO_TUNE: cb.checked ? 'yes' : 'no' } }); ok(T('Сохранено')); } catch (e) { cb.checked = !cb.checked; err(e); }
      });
      return el('div', { class: 'setting' },
        el('div', { class: 'txt' }, el('b', null, T('Подбирать самому при деградации')),
          el('span', null, T('Неактивный канал 15 минут без handshake или с потерями выше порога — роутер сам подбирает «только роутер» (не чаще раза в сутки на канал) и присылает в Telegram лучший набор с кнопкой «Применить». Активный канал не трогается.')),
          r.auto && !r.bot ? el('span', { class: 'badge warn' }, T('нужен Telegram-бот (служба awg-bot)')) : null),
        el('div', { class: 'ctl auto' }, el('label', { class: 'switch' }, cb, el('span', { class: 'knob' }))));
    }
    function recoveryRow(r) {
      const cb = el('input', { type: 'checkbox', checked: r.recovery, 'aria-label': T('Автоматическое восстановление AmneziaWG') });
      cb.addEventListener('change', async () => {
        cb.disabled = true;
        try {
          const result = await api('/api/settings', { values: { AUTO_TUNE_RECOVERY: cb.checked ? 'yes' : 'no' } });
          if (!result.ok) throw new Error(result.msg);
          ok(T('Сохранено'));
        } catch (e) { cb.checked = !cb.checked; err(e); }
        finally { cb.disabled = false; }
      });
      return el('div', { class: 'setting' },
        el('div', { class: 'txt' }, el('b', null, T('Автоматическое восстановление AmneziaWG')),
          el('span', null, T('После 15 минут сбоя сначала переподключает неактивный туннель. Затем пробует до пяти наборов и сохраняет набор после двух проверок связи. На своём VPS или в 3x-ui меняет обе стороны, если подключение выделено роутеру и есть отдельный доступ к серверу.')),
          el('span', null, T('До одной попытки в сутки на туннель. Ход восстановления — в журнале подбора и в событиях.'))),
        el('div', { class: 'ctl auto' }, el('label', { class: 'switch' }, cb, el('span', { class: 'knob' }))));
    }
    async function follow() {
      if (polling) return;
      polling = true;
      for (let i = 0; i < 600 && box.isConnected; i++) {
        await new Promise((ok2) => setTimeout(ok2, 3000));
        if (!box.isConnected) break;
        let x;
        try { x = await api('/api/tune'); } catch (e) { continue; }
        if (!x.running) break;
        const lg = box.querySelector('.out');
        if (lg) { lg.classList.remove('hidden'); paint(lg, x.log); lg.scrollTop = lg.scrollHeight; }
      }
      polling = false;
      if (box.isConnected) load();
    }
    load();
    return card(T('Подбор параметров обфускации'), box, { icon: 'shield' });
  }
