(() => {
  'use strict';

  // ---------- helpers ----------
  const $ = (id) => document.getElementById(id);
  const el = (tag, cls, text) => {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = String(text);
    return e;
  };
  const nf = new Intl.NumberFormat('en-US');
  const n = (v) => (v === undefined || v === null ? '-' : nf.format(v));
  const clear = (e) => { while (e.firstChild) e.removeChild(e.firstChild); };
  const hhmmss = (iso) => (iso ? iso.slice(11, 19) : '');
  const day = (iso) => (iso ? iso.slice(0, 10) : '-');

  async function post(path, body) {
    const r = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body || {}),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j.detail || j.error || r.statusText);
    return j;
  }

  const SYS_COLOR = {
    ecommerce: 'var(--violet)', procurement: 'var(--amber)', 'plant-de01': 'var(--sky)',
    americas: 'var(--orange)', analytics: 'var(--teal)', 'new-system': 'var(--pink)',
  };
  const TOPIC_CLASSES = ['t-root', 't-ent', 't-act', 't-ver', 't-cls', 't-grp', 't-key'];

  function topicSpans(topic) {
    const frag = document.createDocumentFragment();
    let parts = topic.split('/');
    if (parts[0] === 'mdd-replay') {
      frag.appendChild(el('span', 't-rep', parts.slice(0, 2).join('/')));
      frag.appendChild(el('span', 't-sep', '/'));
      parts = parts.slice(2);
    }
    parts.forEach((p, i) => {
      if (i) frag.appendChild(el('span', 't-sep', '/'));
      frag.appendChild(el('span', TOPIC_CLASSES[Math.min(i, 6)], p));
    });
    return frag;
  }

  function subSpans(sub) {
    const d = el('div', 'sub');
    sub.split('/').forEach((p, i) => {
      if (i) d.appendChild(el('span', 't-sep', '/'));
      d.appendChild(el('span', p.includes('*') || p === '>' ? 'wild' : '', p));
    });
    return d;
  }

  // ---------- state ----------
  let meta = { systems: {}, queries: {} };
  let state = null;
  const done = {};
  let lastChangesHigh = null;
  let bridgeSeen = false;
  let monthsAt = 0;
  const stepResult = {};

  // ---------- demo script ----------
  const STEPS = [
    { id: 'ready', title: 'Ready', desc: 'Broker, system queues, Kafka bridge, Nisshi topics and Delta tables.' },
    { id: 'publish', title: 'Publish once, filter at the broker', desc: 'The MDM hub publishes a burst of mixed changes. Each system gets only the slice its subscription selects.' },
    { id: 'outage', title: 'Outage without loss', desc: 'Take a system offline, publish, bring it back: its durable queue kept everything, in order.' },
    { id: 'onboard', title: 'Onboard a new system', desc: 'Bootstrap from the compacted topics (one record per key), then go live on a subscription.' },
    { id: 'replay', title: 'Replay into one system', desc: 'Recent changes come from the broker replay log, older ones from Nisshi. Only the chosen system receives them.' },
    { id: 'retention', title: 'Long retention', desc: '24 months of history in the change log, kept forever.' },
    { id: 'analytics', title: 'Analytics on Delta', desc: 'SQL on the tables Nisshi writes, without a connector.' },
    { id: 'compaction', title: 'Compaction', desc: 'The latest value per material; older versions go at the hourly sweep.' },
  ];

  function button(label, cls, onClick) {
    const b = el('button', 'btn sm ' + (cls || ''), label);
    b.type = 'button';
    b.addEventListener('click', async () => {
      b.disabled = true;
      try { await onClick(); } catch (e) { logLocal('Error: ' + e.message); }
      finally { b.disabled = false; }
    });
    return b;
  }

  function select(options, value) {
    const s = el('select');
    options.forEach(([v, label]) => {
      const o = el('option', null, label);
      o.value = v;
      if (v === value) o.selected = true;
      s.appendChild(o);
    });
    return s;
  }

  // below the sticky header (one to three rows high), not under it. CSS
  // zoom (a zoom extension, a user style sheet) gives getBoundingClientRect,
  // offsetHeight and scrollY different units: then the engine places it.
  function scrollTo(id) {
    const e = $(id);
    const pad = document.querySelector('.top').offsetHeight + 14;
    if (getComputedStyle(document.documentElement).zoom !== '1' || getComputedStyle(document.body).zoom !== '1') {
      e.style.scrollMarginTop = pad + 'px';
      e.scrollIntoView({ behavior: 'smooth', block: 'start' });
      return;
    }
    window.scrollTo({ top: e.getBoundingClientRect().top + window.scrollY - pad, behavior: 'smooth' });
  }

  function buildSteps() {
    const ol = $('steps');
    clear(ol);
    STEPS.forEach((st, i) => {
      const li = el('li');
      li.id = 'step-' + st.id;
      li.appendChild(el('div', 'num', i + 1));
      const body = el('div');
      body.appendChild(el('div', 'st', st.title));
      body.appendChild(el('div', 'sd', st.desc));
      const acts = el('div', 'acts');
      body.appendChild(acts);
      const res = el('div', 'res');
      res.id = 'res-' + st.id;
      body.appendChild(res);
      li.appendChild(body);
      ol.appendChild(li);
      buildActs(st.id, acts);
    });
    markSteps();
  }

  function buildActs(id, acts) {
    if (id === 'ready') {
      const c = el('div', 'checks');
      c.id = 'checks';
      acts.appendChild(c);
    } else if (id === 'publish') {
      acts.appendChild(button('Publish 20 changes', '', () => burst(20, 'publish')));
      acts.appendChild(button('Publish 100', 'ghost', () => burst(100, 'publish')));
    } else if (id === 'outage') {
      const s = select(Object.keys(meta.systems).map((k) => [k, meta.systems[k].label]), 'analytics');
      s.id = 'outageSys';
      acts.appendChild(s);
      const b = button('Take offline', 'warn', async () => {
        const sys = s.value;
        const online = !isOnline(sys);
        await post('/api/cmd/online', { system: sys, online });
        if (online) done.outage = true;
      });
      b.id = 'outageBtn';
      acts.appendChild(b);
      acts.appendChild(button('Publish 20', 'ghost', () => burst(20)));
      s.addEventListener('change', renderOutageButton);
    } else if (id === 'onboard') {
      const presets = (meta.presets || []).concat([['', 'Custom subscription']]);
      const s = select(presets, presets[0][0]);
      const custom = el('input');
      custom.type = 'text';
      custom.placeholder = 'mdm/material-site/*/v1/EU/>';
      custom.hidden = true;
      s.addEventListener('change', () => { custom.hidden = s.value !== ''; });
      acts.appendChild(s);
      acts.appendChild(custom);
      acts.appendChild(button('Bootstrap and go live', '', async () => {
        const sub = s.value || custom.value.trim();
        await post('/api/cmd/onboard', { subscriptions: [sub] });
        done.onboard = true;
      }));
    } else if (id === 'replay') {
      const sys = select(Object.keys(meta.systems).map((k) => [k, meta.systems[k].label]), 'ecommerce');
      const from = select([
        ['10m', '10 minutes ago'], ['1h', '1 hour ago'], ['1d', 'Yesterday'],
        ['month', 'Start of this month'], ['6mo', '6 months ago'], ['date', 'A date...'],
      ], '10m');
      const date = el('input');
      date.type = 'date';
      date.hidden = true;
      from.addEventListener('change', () => { date.hidden = from.value !== 'date'; });
      const tier = select([['auto', 'Auto tier'], ['broker', 'Broker log'], ['nisshi', 'Nisshi']], 'auto');
      acts.appendChild(sys);
      acts.appendChild(from);
      acts.appendChild(date);
      acts.appendChild(tier);
      acts.appendChild(button('Replay', '', async () => {
        const start = replayStart(from.value, date.value);
        await post('/api/cmd/replay', { system: sys.value, start, tier: tier.value });
        done.replay = true;
      }));
    } else if (id === 'retention') {
      acts.appendChild(button('Show', 'ghost', () => { done.retention = true; scrollTo('retentionCard'); loadMonths(true); }));
    } else if (id === 'analytics') {
      acts.appendChild(button('Run a query', 'ghost', () => { done.analytics = true; scrollTo('lakeCard'); runQuery('changes_per_month'); }));
    } else if (id === 'compaction') {
      acts.appendChild(button('Inspect M-100001', 'ghost', () => { done.compaction = true; scrollTo('compactionCard'); inspect('M-100001'); }));
    }
  }

  function replayStart(kind, date) {
    const now = new Date();
    if (kind === '10m') return new Date(now - 10 * 60e3).toISOString();
    if (kind === '1h') return new Date(now - 3600e3).toISOString();
    if (kind === '1d') return new Date(now - 86400e3).toISOString();
    if (kind === 'month') return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1)).toISOString();
    if (kind === '6mo') return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 6, now.getUTCDate())).toISOString();
    if (!date) throw new Error('pick a date');
    return date + 'T00:00:00Z';
  }

  async function burst(count, step) {
    await post('/api/cmd/burst', { count });
    if (step) done[step] = true;
  }

  function isOnline(sys) {
    const s = state && state.systems.find((x) => x.name === sys);
    return s ? s.online : true;
  }

  function renderOutageButton() {
    const b = $('outageBtn');
    const s = $('outageSys');
    if (!b || !s) return;
    const on = isOnline(s.value);
    b.textContent = on ? 'Take offline' : 'Bring online';
    b.className = 'btn sm ' + (on ? 'warn' : '');
  }

  function markSteps() {
    let nextSet = false;
    STEPS.forEach((st) => {
      const li = $('step-' + st.id);
      if (!li) return;
      li.classList.toggle('done', !!done[st.id]);
      const isNext = !done[st.id] && !nextSet;
      li.classList.toggle('next', isNext);
      if (isNext) nextSet = true;
    });
  }

  // ---------- stage ----------
  function renderConsumers() {
    const box = $('consumers');
    const want = state.systems.map((s) => s.name).join(',');
    if (box.dataset.names !== want) {
      clear(box);
      box.dataset.names = want;
      state.systems.forEach((s) => {
        const card = el('div', 'node consumer' + (s.name === 'new-system' ? ' newsys' : ''));
        card.id = 'sys-' + s.name;
        const left = el('div');
        const head = el('div', 'chead');
        const dot = el('i', 'sysdot');
        dot.style.background = SYS_COLOR[s.name] || 'var(--muted)';
        head.appendChild(dot);
        head.appendChild(el('span', 'ntitle', s.label));
        head.appendChild(el('span', 'pill q', s.queue));
        const st = el('span', 'pill');
        st.dataset.role = 'status';
        head.appendChild(st);
        left.appendChild(head);
        const subs = el('div', 'subs');
        subs.dataset.role = 'subs';
        left.appendChild(subs);
        const last = el('div', 'clast');
        last.dataset.role = 'last';
        left.appendChild(last);
        card.appendChild(left);
        const right = el('div', 'cright');
        const nums = el('div', 'cnums');
        const got = el('div', 'got');
        got.appendChild(el('b', null, '0'));
        got.appendChild(el('span', null, 'received'));
        const skip = el('div', 'skip');
        skip.appendChild(el('b', null, '0'));
        skip.appendChild(el('span', null, 'filtered'));
        nums.appendChild(got);
        nums.appendChild(skip);
        right.appendChild(nums);
        const bar = el('div', 'bar');
        bar.appendChild(el('i'));
        right.appendChild(bar);
        const extra = el('div', 'cextra');
        extra.dataset.role = 'extra';
        right.appendChild(extra);
        card.appendChild(right);
        box.appendChild(card);
      });
      requestAnimationFrame(drawWires);
    }
    state.systems.forEach((s) => {
      const card = $('sys-' + s.name);
      if (!card) return;
      card.classList.toggle('offline', !s.online);
      const st = card.querySelector('[data-role=status]');
      st.textContent = s.online ? 'online' : 'offline';
      st.className = 'pill ' + (s.online ? 'live' : 'off');
      const subs = card.querySelector('[data-role=subs]');
      const subKey = s.subscriptions.join('|');
      if (subs.dataset.k !== subKey) {
        clear(subs);
        subs.dataset.k = subKey;
        s.subscriptions.forEach((x) => subs.appendChild(subSpans(x)));
      }
      card.querySelector('[data-role=last]').textContent = s.last_topic || 'nothing received yet';
      const nums = card.querySelectorAll('.cnums b');
      nums[0].textContent = n(s.received);
      nums[1].textContent = n(Math.max(0, s.published - s.needed));
      const share = s.published ? Math.min(100, (100 * s.needed) / s.published) : 0;
      card.querySelector('.bar i').style.width = share.toFixed(1) + '%';
      const extra = card.querySelector('[data-role=extra]');
      clear(extra);
      // the new system has no "Bring online": onboarding binds it again
      if (!s.online) extra.appendChild(el('span', 'pill wait', s.name === 'new-system' ? 're-onboard in step 4' : n(s.backlog) + ' in the queue'));
      if (s.replayed) extra.appendChild(el('span', 'pill rep', n(s.replayed) + ' replayed'));
    });
  }

  function center(node, side, stageRect) {
    const r = node.getBoundingClientRect();
    const x = side === 'left' ? r.left : side === 'right' ? r.right : r.left + r.width / 2;
    const y = side === 'top' ? r.top : side === 'bottom' ? r.bottom : r.top + r.height / 2;
    return [x - stageRect.left, y - stageRect.top];
  }

  function drawWires() {
    const svg = $('wires');
    const stage = $('stage');
    const sr = stage.getBoundingClientRect();
    svg.setAttribute('viewBox', '0 0 ' + sr.width + ' ' + sr.height);
    clear(svg);
    const ns = 'http://www.w3.org/2000/svg';
    const path = (a, b, cls, id) => {
      const p = document.createElementNS(ns, 'path');
      const mx = (a[0] + b[0]) / 2;
      p.setAttribute('d', 'M' + a[0] + ',' + a[1] + ' C' + mx + ',' + a[1] + ' ' + mx + ',' + b[1] + ' ' + b[0] + ',' + b[1]);
      if (cls) p.setAttribute('class', cls);
      if (id) p.id = id;
      svg.appendChild(p);
    };
    const hub = $('node-hub');
    const broker = $('node-broker');
    path(center(hub, 'right', sr), center(broker, 'left', sr), '', 'w-hub');
    document.querySelectorAll('#consumers .consumer').forEach((c) => {
      path(center(broker, 'right', sr), center(c, 'left', sr), 'q', 'w-' + c.id);
    });
  }

  function pulse(id, ms) {
    const e = $(id);
    if (!e) return;
    e.classList.add('hit');
    clearTimeout(e._t);
    e._t = setTimeout(() => e.classList.remove('hit'), ms || 500);
  }

  // ---------- stream ----------
  const streamRows = [];
  function addStream(item) {
    const box = $('stream');
    if (box.querySelector('.empty')) clear(box);
    const row = el('div', 'ev');
    row.appendChild(el('time', null, hhmmss(item.t)));
    const tp = el('div', 'tp');
    tp.appendChild(topicSpans(item.topic));
    row.appendChild(tp);
    const who = el('div', 'who');
    item.who.forEach((w) => {
      const i = el('i');
      i.title = w;
      i.style.background = SYS_COLOR[w] || 'var(--muted)';
      who.appendChild(i);
    });
    row.appendChild(who);
    row.addEventListener('click', () => {
      document.querySelectorAll('.ev.sel').forEach((x) => x.classList.remove('sel'));
      row.classList.add('sel');
      const pre = $('payload');
      pre.hidden = false;
      try { pre.textContent = JSON.stringify(JSON.parse(item.payload), null, 2); } catch (e) { pre.textContent = item.payload; }
    });
    box.insertBefore(row, box.firstChild);
    streamRows.unshift(row);
    while (streamRows.length > 200) box.removeChild(streamRows.pop());
    const last = $('lastTopic');
    clear(last);
    last.appendChild(topicSpans(item.topic));
    pulse('node-broker');
    if (!item.replay) pulse('node-hub');
    item.who.forEach((w) => pulse('sys-' + w, 600));
  }

  function buildLegend() {
    const lg = $('legend');
    clear(lg);
    Object.keys(SYS_COLOR).forEach((k) => {
      const s = el('span');
      const i = el('i');
      i.style.background = SYS_COLOR[k];
      s.appendChild(i);
      s.appendChild(document.createTextNode(meta.systems[k] ? meta.systems[k].label : 'New system'));
      lg.appendChild(s);
    });
  }

  // ---------- log ----------
  function addLog(item) {
    const ul = $('log');
    const li = el('li');
    li.appendChild(el('time', null, hhmmss(item.t)));
    li.appendChild(document.createTextNode(item.text));
    ul.insertBefore(li, ul.firstChild);
    while (ul.children.length > 40) ul.removeChild(ul.lastChild);
  }
  function logLocal(text) { addLog({ t: new Date().toISOString(), text }); }

  // ---------- state rendering ----------
  function renderState() {
    const s = state;
    const conn = $('conn');
    // connected but not ready: the app starts, its queues first deliver
    // what they kept (the commands that act on the broker answer 409 until
    // then). Ready but not connected: the session went down for good (a
    // reconnect counts as connected), only an app restart helps.
    const up = s.connected && s.ready;
    const lost = s.ready && !s.connected;
    conn.className = 'conn ' + (up ? 'ok' : s.connected ? 'wait' : '');
    conn.querySelector('span').textContent = up ? 'VPN ' + s.broker.vpn + ' connected'
      : s.connected ? 'starting: the queues deliver what they kept'
        : lost ? 'broker session lost: restart the app'
          : (s.error ? 'waiting: ' + s.error.slice(0, 60) : 'connecting');
    $('brokerUrl').textContent = s.broker.host + ' / VPN ' + s.broker.vpn;
    const k = s.kpi;
    $('kpiPublished').textContent = n(k.published);
    $('cntPublished').textContent = n(k.published);
    $('kpiDeliveries').textContent = n(k.deliveries);
    const filtered = Math.max(0, k.naive - k.deliveries);
    $('kpiFiltered').textContent = n(filtered);
    $('kpiPct').textContent = k.naive ? '(' + Math.round((100 * filtered) / k.naive) + '%)' : '';
    const ch = s.kafka['mdm.changes.v1'];
    $('kpiRetained').textContent = ch ? n(ch.records) : '-';
    const ci = $('catalogInfo');
    clear(ci);
    if (s.catalog) {
      ci.appendChild(el('b', null, n(s.catalog.materials)));
      ci.appendChild(document.createTextNode(' materials, '));
      ci.appendChild(el('b', null, n(s.catalog.sites)));
      ci.appendChild(document.createTextNode(' site records'));
    }
    const subs = s.systems.reduce((a, x) => a + x.subscriptions.length + 1, 0) + 3;
    $('factSubs').textContent = n(subs);
    $('factQueues').textContent = n(s.systems.length + 3);
    $('btnTraffic').classList.toggle('on', s.traffic > 0);
    $('btnTraffic').textContent = s.traffic > 0 ? 'Live traffic: ' + s.traffic + '/s' : 'Live traffic';
    $('customCount').textContent = n(s.custom.count);
    // bridge: the change log grows while the hub publishes
    if (ch) {
      if (lastChangesHigh !== null && ch.high > lastChangesHigh) bridgeSeen = true;
      lastChangesHigh = ch.high;
    }
    $('node-bridge').classList.toggle('ok', bridgeSeen);
    renderConsumers();
    renderOutageButton();
    renderChecks();
    renderNisshi();
    renderRetention();
    renderCompaction();
    renderLake();
    renderJobs();
    renderValue();
    if (s.kpi.published > 0 && s.kpi.deliveries > 0) done.ready = true;
    markSteps();
    if (Date.now() - monthsAt > 60e3) loadMonths(false);
  }

  function renderChecks() {
    const c = $('checks');
    if (!c) return;
    clear(c);
    const s = state;
    const lake = s.lake || {};
    const rows = [
      [s.connected && s.ready ? true : s.connected ? null : false, 'Solace VPN ' + s.broker.vpn + (s.connected ? (s.ready ? ' connected' : ' connected, starting') : s.ready ? ': broker session lost' : ' not connected yet')],
      [s.systems.filter((x) => x.online).length === s.systems.length, s.systems.filter((x) => x.online).length + ' system queues bound'],
      [bridgeSeen ? true : null, bridgeSeen ? 'Kafka bridge writes to Nisshi' : 'Kafka bridge: waiting for the first change'],
      [Object.keys(s.kafka).length === 3, 'Nisshi topics: ' + Object.keys(s.kafka).length + ' of 3'],
      [lake.material && lake.material.exists && lake.material_site && lake.material_site.exists, 'Delta tables in s3://lake'],
    ];
    rows.forEach(([ok, text]) => {
      const d = el('div', ok === true ? 'ok' : ok === null ? 'wait' : '');
      d.appendChild(el('i'));
      d.appendChild(document.createTextNode(text));
      c.appendChild(d);
    });
  }

  function renderNisshi() {
    const box = $('nTopics');
    clear(box);
    const comp = state.compaction || {};
    [['mdm.changes.v1', 'change log'], ['mdm.material.v1', 'compacted'], ['mdm.material-site.v1', 'compacted']].forEach(([t, kind]) => {
      const k = state.kafka[t];
      const row = el('div', 'ntopic');
      const left = el('span');
      left.appendChild(el('code', null, t));
      left.appendChild(el('span', 'pill ' + (kind === 'change log' ? 'd' : 'live'), kind));
      row.appendChild(left);
      let txt = '-';
      if (k) txt = kind === 'change log' ? n(k.records) + ' records' : (comp[t] ? n(comp[t].keys) + ' keys' : 'offset ' + n(k.high));
      row.appendChild(el('b', null, txt));
      box.appendChild(row);
    });
  }

  function retentionText(cfg) {
    if (!cfg) return '-';
    const r = String(cfg['retention.ms'] || '');
    if (r.startsWith('-1')) return 'forever';
    return r ? r.replace(' (default)', '') + ' ms' : '-';
  }

  function renderRetention() {
    const box = $('retentionFacts');
    clear(box);
    const k = state.kafka['mdm.changes.v1'];
    const first = k && k.first_ts ? new Date(k.first_ts).toISOString() : null;
    [[k ? n(k.records) : '-', 'changes in the log'], [first ? day(first) : '-', 'earliest change'],
      [retentionText(k && k.config), 'retention (retention.ms)'], [k && k.config ? String(k.config['cleanup.policy'] || '-').replace(' (default)', '') : '-', 'cleanup.policy']]
      .forEach(([v, l]) => {
        const f = el('div', 'fact');
        f.appendChild(el('b', null, v));
        f.appendChild(el('span', null, l));
        box.appendChild(f);
      });
  }

  async function loadMonths(force) {
    monthsAt = Date.now();
    if (!force && !(state && state.lake && state.lake.material && state.lake.material.exists)) return;
    try {
      const res = await post('/api/query/changes_per_month', {});
      if (res.error) return;
      const box = $('months');
      clear(box);
      const rows = res.rows.map((r) => [r[0], (r[1] || 0) + (r[2] || 0)]);
      const max = Math.max(1, ...rows.map((r) => r[1]));
      const thisMonth = new Date().toISOString().slice(0, 7);
      rows.forEach(([m, v], i) => {
        const d = el('div', 'm');
        d.title = m + ': ' + n(v) + ' changes';
        const bar = el('i', m === thisMonth ? 'live' : '');
        bar.style.height = ((100 * v) / max).toFixed(1) + '%';
        d.appendChild(bar);
        if (i % 3 === 0) d.appendChild(el('em', null, m));
        box.appendChild(d);
      });
    } catch (e) { /* the lake may not answer yet */ }
  }

  function renderCompaction() {
    const box = $('compaction');
    const comp = state.compaction || {};
    clear(box);
    const topics = Object.keys(comp);
    if (!topics.length) {
      box.appendChild(el('div', 'empty', 'Reading the compacted topics...'));
      return;
    }
    topics.forEach((t) => {
      const c = comp[t];
      const d = el('div', 'ctopic');
      const head = el('div', 'head');
      head.appendChild(el('code', null, t));
      head.appendChild(el('span', 'pill live', 'cleanup.policy=compact'));
      d.appendChild(head);
      const nums = el('div', 'nums');
      const older = Math.max(0, c.records - c.keys);
      [[n(c.records), 'records in the log'], [n(c.keys), 'keys = latest values'], [n(older), 'older versions, gone at the next sweep']]
        .forEach(([v, l]) => { const x = el('div'); x.appendChild(el('b', null, v)); x.appendChild(el('span', null, l)); nums.appendChild(x); });
      d.appendChild(nums);
      const bar = el('div', 'bar');
      const kb = el('i', 'k');
      kb.style.width = (c.records ? (100 * c.keys) / c.records : 0).toFixed(1) + '%';
      const ob = el('i', 'o');
      ob.style.width = (c.records ? (100 * older) / c.records : 0).toFixed(1) + '%';
      bar.appendChild(kb);
      bar.appendChild(ob);
      d.appendChild(bar);
      const sw = el('div', 'sweep');
      if (c.last_sweep) {
        const next = new Date(new Date(c.last_sweep).getTime() + state.sweep_interval_s * 1000);
        sw.textContent = 'Last sweep seen ' + hhmmss(c.last_sweep) + ' UTC, next about ' + next.toISOString().slice(11, 16) + ' UTC.';
      } else {
        sw.textContent = 'Nisshi compacts at its hourly maintenance sweep; offsets keep their gaps (first offset ' + n(c.first_offset) + ', end ' + n(c.high) + ').';
      }
      d.appendChild(sw);
      box.appendChild(d);
    });
  }

  async function inspect(id) {
    const box = $('inspect');
    clear(box);
    box.appendChild(el('div', 'empty', 'Reading ' + id + '...'));
    try {
      const r = await fetch('/api/material/' + encodeURIComponent(id));
      const j = await r.json();
      clear(box);
      if (j.error || j.detail) { box.appendChild(el('div', 'err', j.error || j.detail)); return; }
      if (!j.latest) { box.appendChild(el('div', 'empty', id + ' is not in the compacted topic.')); return; }
      box.appendChild(el('div', 'hint', 'Latest value from the compacted topic (' + n(j.compacted.records) + ' records read in ' + j.compacted.seconds + ' s):'));
      const dl = el('dl', 'kv');
      ['version', 'action', 'name', 'type', 'group', 'status', 'list_price', 'changed_at', 'changed_by'].forEach((f) => {
        dl.appendChild(el('dt', null, f));
        dl.appendChild(el('dd', null, j.latest[f]));
      });
      box.appendChild(dl);
      box.appendChild(el('div', 'hint', 'Every version, from the Delta table:'));
      box.appendChild(resultTable(j.history.columns, j.history.rows));
    } catch (e) {
      clear(box);
      box.appendChild(el('div', 'err', e.message));
    }
  }

  function resultTable(cols, rows) {
    const wrap = el('div', 'tablewrap');
    const t = el('table');
    const thead = el('thead');
    const tr = el('tr');
    cols.forEach((c) => tr.appendChild(el('th', null, c)));
    thead.appendChild(tr);
    t.appendChild(thead);
    const tb = el('tbody');
    rows.forEach((r) => {
      const row = el('tr');
      r.forEach((v) => row.appendChild(el('td', null, typeof v === 'number' ? n(v) : v)));
      tb.appendChild(row);
    });
    t.appendChild(tb);
    wrap.appendChild(t);
    return wrap;
  }

  // ---------- lake ----------
  function renderLake() {
    const box = $('lakeTables');
    clear(box);
    const lake = state.lake || {};
    ['material', 'material_site'].forEach((name) => {
      const t = lake[name];
      const d = el('div', 'ltable');
      d.appendChild(el('code', null, t ? t.uri : name));
      if (!t || !t.exists) {
        d.appendChild(el('div', 'empty', t ? 'not created yet: Nisshi creates it with the first lake write' : 'reading...'));
      } else {
        const nums = el('div', 'nums');
        [[n(t.rows), 'rows'], [n(t.distinct_events), 'distinct changes'], [n(t.version), 'table version'], [n(t.files), 'files']]
          .forEach(([v, l]) => { const x = el('div'); x.appendChild(el('b', null, v)); x.appendChild(el('span', null, l)); nums.appendChild(x); });
        d.appendChild(nums);
        d.appendChild(el('div', 'hint', 'last commit ' + (t.last_commit ? t.last_commit.slice(0, 19).replace('T', ' ') : '-') + ' UTC (' + (t.last_operation || '-') + ')'));
      }
      box.appendChild(d);
    });
  }

  function buildQueries() {
    const box = $('queries');
    clear(box);
    Object.entries(meta.queries).forEach(([id, q]) => {
      const inputs = {};
      (q.params || []).forEach((p) => {
        const i = el('input');
        i.type = p === 'as_of' ? 'date' : 'text';
        i.value = p === 'as_of' ? new Date(Date.now() - 365 * 86400e3).toISOString().slice(0, 10) : 'M-100001';
        i.setAttribute('aria-label', p);
        inputs[p] = i;
      });
      box.appendChild(button(q.title, 'ghost', () => runQuery(id, Object.fromEntries(Object.entries(inputs).map(([k, i]) => [k, i.value])))));
      Object.values(inputs).forEach((i) => box.appendChild(i));
    });
  }

  async function runQuery(id, params) {
    const sql = $('sql');
    const t = $('result');
    const empty = $('resultEmpty');
    empty.hidden = false;
    empty.textContent = 'Running...';
    const t0 = performance.now();
    try {
      const res = await post('/api/query/' + id, params || {});
      if (res.error) throw new Error(res.error);
      sql.hidden = false;
      sql.textContent = res.sql;
      const thead = t.querySelector('thead');
      const tbody = t.querySelector('tbody');
      clear(thead);
      clear(tbody);
      const tr = el('tr');
      res.columns.forEach((c) => tr.appendChild(el('th', null, c)));
      thead.appendChild(tr);
      res.rows.forEach((r) => {
        const row = el('tr');
        r.forEach((v) => row.appendChild(el('td', null, typeof v === 'number' ? n(v) : v)));
        tbody.appendChild(row);
      });
      empty.textContent = res.rows.length + ' rows in ' + Math.round(performance.now() - t0) + ' ms';
    } catch (e) {
      empty.textContent = 'Query failed: ' + e.message;
    }
  }

  // ---------- jobs ----------
  function renderJobs() {
    const j = state.jobs || {};
    const ob = $('res-onboard');
    if (ob && j.onboard) {
      clear(ob);
      if (j.onboard.state === 'running') ob.textContent = 'Reading the compacted topics...';
      else if (j.onboard.state === 'failed') ob.textContent = j.onboard.error;
      else {
        ob.appendChild(el('b', null, n(j.onboard.current)));
        ob.appendChild(document.createTextNode(' current records from ' + n(j.onboard.read) + ' compacted records in ' + j.onboard.seconds + ' s (the full log holds ' + n(j.onboard.changes) + ' changes).'));
      }
    }
    const rp = $('res-replay');
    if (rp && j.replay) {
      clear(rp);
      const r = j.replay;
      if (r.state === 'failed') rp.textContent = r.error;
      else if (r.tier === 'broker') { rp.appendChild(el('b', null, 'Broker replay log')); rp.appendChild(document.createTextNode(' since ' + (r.start || '').slice(0, 16) + ': the queue re-delivers it.')); }
      else if (r.tier === 'nisshi') {
        rp.appendChild(el('b', null, 'Nisshi'));
        rp.appendChild(document.createTextNode(': ' + n(r.sent || 0) + ' of ' + n(r.scanned || 0) + ' changes since ' + (r.start || '').slice(0, 10) + (r.state === 'running' ? ' so far' : '') + (r.broker ? ' (replay log: ' + r.broker.slice(0, 60) + ')' : '')));
        if (r.capped) rp.appendChild(document.createTextNode(' Stopped at ' + (r.resume || '').slice(0, 19).replace('T', ' ') + ' UTC: while the system is offline, a replay fills its queue only up to about ' + n(r.cap || 0) + ' changes. Bring it online, then replay again from that day ("A date...").'));
      } else rp.textContent = 'Starting...';
    }
  }

  // ---------- bandwidth ----------
  function renderValue() {
    const k = state.kpi;
    const measured = k.naive > 0;
    const share = measured ? k.deliveries / k.naive : 0.25;
    const changes = Number($('vChanges').value) || 0;
    const kb = Number($('vSize').value) || 0;
    const systems = Number($('vSystems').value) || 1;
    const naiveGb = (changes * kb * systems * 30) / 1048576;
    $('vNaive').textContent = naiveGb.toFixed(1) + ' GB/mo';
    $('vWith').textContent = (naiveGb * share).toFixed(1) + ' GB/mo';
    $('vWithBar').style.width = (share * 100).toFixed(1) + '%';
    $('vWithLabel').textContent = measured ? 'With topic filtering (share measured here)' : 'With topic filtering (25% assumed)';
    $('vHint').textContent = measured
      ? 'Measured here: the systems need ' + (share * 100).toFixed(0) + '% of what they could receive (' + n(k.deliveries) + ' of ' + n(k.naive) + ' possible deliveries: every change once per system, counted since the last reset or the system\'s onboarding).'
      : 'Not measured yet: publish a few changes (25% assumed until then).';
  }

  // ---------- events ----------
  // The stream's ids are <boot>-<seq>: another boot means the app
  // restarted, and this page still shows the old process.
  function sameBoot(e) {
    const boot = (e.lastEventId || '').split('-')[0];
    if (!boot) return true;
    if (bootId === null) bootId = boot;
    if (boot === bootId) return true;
    if (!reloading) { reloading = true; location.reload(); }
    return false;
  }

  function connect() {
    const es = new EventSource('/api/events');
    es.addEventListener('state', (e) => { if (!sameBoot(e)) return; state = JSON.parse(e.data); renderState(); });
    es.addEventListener('items', (e) => {
      if (!sameBoot(e)) return;
      JSON.parse(e.data).forEach((it) => {
        if (it.kind === 'stream') addStream(it);
        else if (it.kind === 'log') addLog(it);
      });
    });
    es.onerror = () => {
      const c = $('conn');
      c.className = 'conn';
      c.querySelector('span').textContent = 'reconnecting';
      // step 1 must not stay green while the app does not answer
      const first = $('checks') && $('checks').firstChild;
      if (first) { first.className = ''; first.lastChild.textContent = 'Solace VPN: no answer from the app, reconnecting'; }
      // A failed reconnect (the app restarted: 502/503 from the ingress)
      // closes the stream for good: load the page afresh once it answers.
      if (es.readyState === EventSource.CLOSED && !reloading) {
        reloading = true;
        setTimeout(() => loadMeta().then(() => location.reload()), 2000);
      }
    };
  }

  let reloading = false;
  let bootId = null;

  async function loadMeta() {
    for (;;) {
      try {
        const r = await fetch('/api/meta');
        if (r.ok) return await r.json();
      } catch (e) { /* the app is starting or restarting */ }
      await new Promise((res) => setTimeout(res, 2000));
    }
  }

  async function init() {
    meta = await loadMeta();
    buildSteps();
    buildLegend();
    buildQueries();
    $('btnTraffic').addEventListener('click', () => post('/api/cmd/traffic', { rate: state && state.traffic > 0 ? 0 : 2 }).catch((e) => logLocal(e.message)));
    $('btnReset').addEventListener('click', () => post('/api/cmd/reset').catch((e) => logLocal(e.message)));
    $('btnCustom').addEventListener('click', async () => {
      $('customErr').textContent = '';
      try { await post('/api/cmd/custom', { topic: $('customTopic').value }); } catch (e) { $('customErr').textContent = e.message; }
    });
    $('btnInspect').addEventListener('click', () => inspect($('inspectId').value.trim()));
    ['vChanges', 'vSize', 'vSystems'].forEach((id) => $(id).addEventListener('input', () => state && renderValue()));
    window.addEventListener('resize', () => requestAnimationFrame(drawWires));
    // a card grows or shrinks (a wrapped pill, a second pill): the wires follow
    const ro = new ResizeObserver(() => drawWires());
    ro.observe($('consumers'));
    ro.observe($('stage'));   // the stage grows outside the cards too (a subscription error)
    ro.observe($('node-broker'));   // a third line of 'Last published' moves the broker's middle
    connect();
  }

  init();
})();
