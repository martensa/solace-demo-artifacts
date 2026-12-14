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
  // a count with its noun: "1 change", "2 changes"
  const counted = (v, one, many) => n(v) + ' ' + (v === 1 ? one : many || one + 's');
  const clear = (e) => { while (e.firstChild) e.removeChild(e.firstChild); };
  // (a live region reads out every rewrite, also of the same text)
  const setText = (e, t) => { if (e.textContent !== t) e.textContent = t; };
  const hhmmss = (iso) => (iso ? iso.slice(11, 19) : '');
  const day = (iso) => (iso ? iso.slice(0, 10) : '-');
  const DOT = ' \u00b7 ';
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)');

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

  // ---------- systems and topics ----------
  // (no system takes a colour of the flow: green published, amber kept,
  // sky into Nisshi, pale rings replays)
  const SYS_COLOR = {
    ecommerce: 'var(--violet)', procurement: 'var(--lime)', 'plant-de01': 'var(--blue)',
    americas: 'var(--orange)', analytics: 'var(--teal)', 'new-system': 'var(--pink)',
  };
  const NEW_SYS = 'new-system';
  const OWN = 'own';   // the row of the own subscription (step 2)
  const TOPIC_CLASSES = ['t-root', 't-ent', 't-act', 't-ver', 't-cls', 't-grp', 't-key'];
  const NISSHI_TOPICS = [['mdm.changes.v1', 'change log'], ['mdm.material.v1', 'compacted'],
    ['mdm.material-site.v1', 'compacted']];
  const LAKE_TOPIC = { material: 'mdm.material.v1', 'material-site': 'mdm.material-site.v1' };
  const DELTA_TABLE = { material: 'material', 'material-site': 'material_site' };
  const OWN_EXAMPLES = ['mdm/material/*/v1/*/ELEC/>', 'mdm/material/discontinued/>',
    'mdm/material-site/*/v1/EU/>', 'mdm/*/created/>'];

  function topicSpans(topic) {
    const frag = document.createDocumentFragment();
    // a line breaks after a slash, not inside a level (a material id)
    const sep = () => {
      frag.appendChild(el('span', 't-sep', '/'));
      frag.appendChild(document.createElement('wbr'));
    };
    let parts = topic.split('/');
    if (parts[0] === 'mdd-replay') {
      frag.appendChild(el('span', 't-rep', parts.slice(0, 2).join('/')));
      sep();
      parts = parts.slice(2);
    }
    parts.forEach((p, i) => {
      if (i) sep();
      frag.appendChild(el('span', TOPIC_CLASSES[Math.min(i, 6)], p));
    });
    return frag;
  }

  function subSpans(sub) {
    const d = el('span', 'sub');
    sub.split('/').forEach((p, i) => {
      if (i) d.appendChild(el('span', 't-sep', '/'));
      d.appendChild(el('span', p.includes('*') || p === '>' ? 'wild' : null, p));
    });
    return d;
  }

  function label(name) {
    if (meta.systems[name]) return meta.systems[name].label;
    return name === NEW_SYS ? 'New system' : name;
  }

  // ---------- state ----------
  let meta = { systems: {}, queries: {}, presets: [] };
  let state = null;
  let haveState = false;
  let bootId = null;
  let reloading = false;
  let skew = null;        // server clock minus this clock (ms), from the state
  let resetSeen = 0;      // the reset_seq this page has applied
  let resetting = false;  // "Reset demo" runs: the other commands wait
  let done = {};          // the steps done since the last reset (kept per app start)
  let active = null;      // the open step
  let lastChangesHigh = null;
  let pendingLast = null;
  let bridgeSeen = false;
  let bridgeStalled = false;   // Nisshi owes changes and took none for 30 s
  let bridgeBase = null;       // { pub, fail, high } when Nisshi last owed none
  let lastPub = null;          // the published count of the last state
  let owedSince = 0;           // since when Nisshi owes changes (0: none)
  let progressAt = 0;          // when the change log last grew
  let shownSeq = 0;            // the change the Solace box shows
  let viewGen = 0;             // a reset while open: answers from before it are dropped
  let queryReq = 0;
  let inspectReq = 0;
  let selRow = null;           // the stream row whose payload shows
  let sizeObs = null;          // (held: an observer nothing refers to is collected)
  let monthsAt = 0;
  let wireKey = '';
  let hovered = null;
  let liveKey = '';
  const wasOnline = {};
  const keptBefore = {};
  const opened = {};
  const deltaVersion = {};
  const override = {};     // system -> { online, until }: a click shows at once
  const drainUntil = {};   // system -> when its drain animation ends
  const drainEnd = {};     // system -> when the particles of its last drain end
  const trickleAt = {};    // system -> when its queue last trickled into its row
  const draining = {};     // system -> { kept, at }: its drain, and when it last fell
  const parked = {};       // system -> copies sent to its offline queue since its last state
  const heldUp = {};       // system -> copies that waited while it caught up, since its last state
  const heldUpAt = {};     // system -> when the last of them reached its queue
  const drainedIn = {};    // system -> the state whose count its last drain showed
  let rowsState = null;    // the state the rows show (a click renders it again)
  const scrollPos = {};    // step -> scroll offset of its panel
  const nextAt = { last: -1e9 };   // when a click on a "Next" last counted
  const nowMs = () => Date.now() + (skew || 0);   // the server's clock

  // ---------- demo script: step 1 in the sidebar, steps 2 to 8 as tabs ----------
  const STEPS = [
    { id: 'publish', no: 2, tab: 'Publish & filter', title: 'Publish once, filter at the broker',
      desc: 'The MDM hub publishes a burst of mixed changes. Each system gets only the slice its subscription selects.',
      key: 'No system receives what it does not need, and no system filters in its own code.' },
    { id: 'outage', no: 3, tab: 'Outage', title: 'Outage without loss',
      desc: 'Take a system offline, publish, bring it back: its durable queue kept everything, in order.',
      key: 'A maintenance window of one system needs no resend from the source and does not slow down the others.' },
    { id: 'onboard', no: 4, tab: 'Onboard', title: 'Onboard a new system',
      desc: 'Bootstrap from the compacted topics (one record per key), then go live on a subscription.',
      key: 'No extract file, no full reload from the MDM hub: the latest state comes from the compacted topic, the live changes from the broker.' },
    { id: 'replay', no: 5, tab: 'Replay', title: 'Replay into one system',
      desc: 'Recent changes come from the broker replay log, older ones from Nisshi. Only the chosen system receives them.',
      key: 'A system that lost data gets a replay on its own, from a date, without touching the source.' },
    { id: 'retention', no: 6, tab: 'Retention', title: 'Long retention',
      desc: '24 months of history in the change log, kept forever.',
      key: 'The change log never expires: the history imported at go-live and every change since.' },
    { id: 'analytics', no: 7, tab: 'Analytics', title: 'Analytics on Delta',
      desc: 'SQL on the tables Nisshi writes, without a connector.',
      key: 'Nisshi writes the Delta tables itself while it accepts the records: no connector, no second pipeline.' },
    { id: 'compaction', no: 8, tab: 'Compaction', title: 'Compaction',
      desc: 'The latest value per material; older versions go at the hourly sweep.',
      key: 'The compacted topic keeps the latest value per material, Delta keeps every version.' },
  ];
  const STEP_IDS = STEPS.map((s) => s.id);

  // The steps done survive a reload of the page (the page reloads itself
  // after an app restart: then they start over, as the demo does).
  function persist() {
    if (!bootId) return;
    try {
      sessionStorage.setItem('mdd-steps', JSON.stringify({ boot: bootId, reset: resetSeen, done }));
    } catch (e) { /* storage blocked: the marks stay for this page only */ }
  }

  function restore() {
    try {
      const s = JSON.parse(sessionStorage.getItem('mdd-steps') || 'null');
      if (s && s.boot === bootId) {
        done = s.done || {};
        resetSeen = Number(s.reset) || 0;
      }
    } catch (e) { /* nothing kept */ }
  }

  function markDone(id) {
    if (done[id]) return;
    done[id] = true;
    persist();
    markSteps();
  }

  function markSteps() {
    let nextSet = false;
    STEPS.forEach((st) => {
      const t = $('tab-' + st.id);
      if (!t) return;
      t.classList.toggle('done', !!done[st.id]);
      const isNext = !done[st.id] && !nextSet;
      t.classList.toggle('next', isNext);
      if (isNext) nextSet = true;
      const nb = $('next-' + st.id);   // a step done: its head offers the next one
      if (nb) nb.hidden = !done[st.id];
    });
  }

  function buildTabs() {
    const bar = $('tabs');
    clear(bar);
    STEPS.forEach((st, i) => {
      const b = el('button', 'tab');
      b.type = 'button';
      b.id = 'tab-' + st.id;
      b.setAttribute('role', 'tab');
      b.setAttribute('aria-controls', 'panel-' + st.id);
      b.setAttribute('aria-selected', 'false');
      b.tabIndex = -1;
      b.appendChild(el('span', 'no', st.no));
      b.appendChild(el('span', null, st.tab));
      // (not within 500 ms of a "Next" that counted: on a smaller screen
      // the focus of the tab it opened can scroll this bar under the
      // pointer, and the second click of a double click lands here)
      b.addEventListener('click', () => {
        if (performance.now() - nextAt.last < 500) return;
        selectTab(st.id);
      });
      b.addEventListener('keydown', (e) => {
        let j = null;
        const k = STEP_IDS.indexOf(active) < 0 ? i : STEP_IDS.indexOf(active);
        if (e.key === 'ArrowRight') j = (k + 1) % STEPS.length;
        else if (e.key === 'ArrowLeft') j = (k + STEPS.length - 1) % STEPS.length;
        else if (e.key === 'Home') j = 0;
        else if (e.key === 'End') j = STEPS.length - 1;
        if (j === null) return;
        e.preventDefault();
        selectTab(STEP_IDS[j], true);
      });
      bar.appendChild(b);
    });
    const keys = el('span', 'keys', 'keys 2-8 switch steps');
    keys.setAttribute('aria-hidden', 'true');
    bar.appendChild(keys);
  }

  function selectTab(id, focus) {
    if (!STEP_IDS.includes(id)) id = 'publish';
    // the panels share one scroller (the screen holds the page): each
    // tab keeps its own offset, a new one opens at its top
    const sc = document.querySelector('.panels');
    const changed = active !== id;
    if (active && changed) scrollPos[active] = sc.scrollTop;
    active = id;
    STEPS.forEach((st) => {
      const on = st.id === id;
      const t = $('tab-' + st.id);
      t.setAttribute('aria-selected', on ? 'true' : 'false');
      t.tabIndex = on ? 0 : -1;
      $('panel-' + st.id).hidden = !on;
    });
    if (changed) sc.scrollTop = scrollPos[id] || 0;
    if (focus) $('tab-' + id).focus();
    if (location.hash !== '#' + id) history.replaceState(null, '', '#' + id);
    onOpen(id);
  }

  function onOpen(id) {
    if (id === 'retention') {
      markDone('retention');
      loadMonths(true);
    }
    if (opened[id]) return;
    opened[id] = true;
    // the views of steps 7 and 8 show something at once
    if (id === 'analytics') runQuery('changes_per_month');
    if (id === 'compaction') inspect(($('inspectId').value || '').trim() || 'M-100001');
  }

  // busy: aria-disabled, not disabled, so a keyboard user keeps the focus
  function busy(b, on) {
    if (on) b.setAttribute('aria-disabled', 'true');
    else b.removeAttribute('aria-disabled');
  }

  // guard (button's last argument): the stamp of its last click that
  // counted, shared by buttons that take each other's place (step 4);
  // EVERY_CLICK for a publish, where each click counts (a second one
  // publishes again: it neither undoes the first nor fails as a repeat)
  const EVERY_CLICK = null;
  function button(label, cls, onClick, guard) {
    const b = el('button', 'btn ' + (cls || ''), label);
    b.type = 'button';
    const g = guard === undefined ? { last: -1e9 } : guard;
    b.addEventListener('click', async () => {
      if (b.getAttribute('aria-disabled') === 'true' || resetting) return;
      // the second click of a double click (the first command may have
      // answered already: a second one would undo it or fail as a repeat)
      const t = performance.now();
      if (g) {
        if (t - g.last < 500) return;
        g.last = t;
      }
      busy(b, true);
      try { await onClick(); } catch (e) { logLocal('Error: ' + e.message); }
      finally { busy(b, false); }
    });
    return b;
  }

  function select(options, value, aria) {
    const s = el('select');
    options.forEach(([v, text]) => {
      const o = el('option', null, text);
      o.value = v;
      if (v === value) o.selected = true;
      s.appendChild(o);
    });
    if (aria) s.setAttribute('aria-label', aria);
    return s;
  }

  function systemSelect(value) {
    return select(Object.keys(meta.systems).map((k) => [k, meta.systems[k].label]), value, 'System');
  }

  function buildHeads() {
    // a double click on "Next" moves one step on: its second click lands
    // on the "Next" of the step it opened (one stamp for all of them) or,
    // once the page scrolled to the tab of that step, on the tab bar
    // (buildTabs)
    STEPS.forEach((st, i) => {
      const h = $('head-' + st.id);
      clear(h);
      const pt = el('div', 'pt');
      const tt = el('div', 'tt');   // (the number keeps its title: the Next button wraps first)
      tt.appendChild(el('span', 'no', st.no));
      tt.appendChild(el('h3', null, st.title));
      pt.appendChild(tt);
      const nx = STEPS[i + 1];
      if (nx) {
        const nb = el('button', 'nextstep', 'Next: ' + nx.no + ' ' + nx.tab + ' \u2192');
        nb.type = 'button';
        nb.id = 'next-' + st.id;
        nb.hidden = true;
        nb.addEventListener('click', () => {
          const t = performance.now();
          if (t - nextAt.last < 500) return;
          nextAt.last = t;
          selectTab(nx.id, true);
        });
        pt.appendChild(nb);
      }
      h.appendChild(pt);
      const acts = el('div', 'acts');
      h.appendChild(acts);
      h.appendChild(el('p', 'sd', st.desc));
      h.appendChild(el('p', 'key', st.key));
      buildActs(st.id, acts);
    });
  }

  function buildActs(id, acts) {
    if (id === 'publish') {
      acts.appendChild(button('Publish 20 changes', '', () => burst(20, 'publish'), EVERY_CLICK));
      acts.appendChild(button('Publish 100', 'ghost', () => burst(100, 'publish'), EVERY_CLICK));
    } else if (id === 'outage') {
      const s = systemSelect('analytics');
      s.id = 'outageSys';
      acts.appendChild(s);
      const b = button('Take offline', 'warn', async () => {
        const sys = s.value;
        const online = !isOnline(sys);
        await post('/api/cmd/online', { system: sys, online });
        // shown at once (the next state comes within a second; one sent
        // before the command must not turn the row back meanwhile)
        override[sys] = { online, until: performance.now() + 1500 };
        if (online) markDone('outage');
        if (state) renderSystems();
      });
      b.id = 'outageBtn';
      acts.appendChild(b);
      acts.appendChild(button('Publish 20', 'ghost', () => burst(20), EVERY_CLICK));
      s.addEventListener('change', () => { renderOutageButton(); if (state) renderOutage(); });
    } else if (id === 'onboard') {
      const presets = (meta.presets || []).concat([['', 'Custom subscription']]);
      const s = select(presets, presets[0][0], 'Subscription of the new system');
      const custom = el('input');
      custom.type = 'text';
      custom.placeholder = 'mdm/material-site/*/v1/EU/>';
      custom.spellcheck = false;
      custom.setAttribute('aria-label', 'Custom subscription');
      custom.hidden = true;
      s.addEventListener('change', () => { custom.hidden = s.value !== ''; });
      acts.appendChild(s);
      acts.appendChild(custom);
      // (steps 4 and 5 count as done once their job is, see renderState;
      // one stamp for both: with "Remove new system" gone, the second
      // click of a double click lands on "Bootstrap and go live")
      const pair = { last: -1e9 };
      acts.appendChild(button('Bootstrap and go live', '', async () => {
        const sub = s.value || custom.value.trim();
        await post('/api/cmd/onboard', { subscriptions: [sub] });
      }, pair));
      const off = button('Remove new system', 'ghost danger', () => post('/api/cmd/offboard'), pair);
      off.id = 'offboardBtn';
      off.hidden = true;
      // how it was clicked, for the focus once it is gone (renderOnboard):
      // the keyboard clicks with detail 0, a mouse, a pen or a finger with
      // 1 and up; assistive technology mostly with 0 (in Firefox with 1,
      // so there it counts as the pointer)
      off.addEventListener('click', (e) => { off.dataset.by = e.detail === 0 ? 'key' : 'pointer'; });
      acts.appendChild(off);
    } else if (id === 'replay') {
      const sys = systemSelect('ecommerce');
      const from = select([
        ['10m', '10 minutes ago'], ['1h', '1 hour ago'], ['1d', 'Yesterday'],
        ['month', 'Start of this month (UTC)'], ['6mo', '6 months ago'], ['date', 'A date (UTC)...'],
      ], '10m', 'Replay from');
      from.id = 'replayFrom';
      const date = el('input');
      date.type = 'date';
      date.id = 'replayDate';
      date.hidden = true;
      date.setAttribute('aria-label', 'Replay from this date, 00:00 UTC');
      from.addEventListener('change', () => {
        date.hidden = from.value !== 'date';
        if (!date.hidden) date.max = new Date(nowMs()).toISOString().slice(0, 10);
        renderTimelineMark();
      });
      date.addEventListener('change', renderTimelineMark);
      const tier = select([['auto', 'Auto tier'], ['broker', 'Broker log'], ['nisshi', 'Nisshi']], 'auto', 'Replay tier');
      acts.appendChild(sys);
      acts.appendChild(from);
      acts.appendChild(date);
      acts.appendChild(tier);
      acts.appendChild(button('Replay', '', async () => {
        const start = replayStart(from.value, date.value);
        await post('/api/cmd/replay', { system: sys.value, start, tier: tier.value });
      }));
    } else if (id === 'retention') {
      acts.appendChild(button('Refresh', 'ghost', () => loadMonths(true)));
    } else if (id === 'analytics') {
      buildQueries(acts);
    } else if (id === 'compaction') {
      const i = el('input');
      i.type = 'text';
      i.id = 'inspectId';
      i.className = 'qparam';
      i.value = 'M-100001';
      i.spellcheck = false;
      i.setAttribute('aria-label', 'Material id');
      i.addEventListener('keydown', (e) => { if (e.key === 'Enter') inspect(i.value.trim()); });
      acts.appendChild(i);
      acts.appendChild(button('Inspect', '', () => inspect(i.value.trim())));
    }
  }

  // (the server's clock: a start in the future is refused)
  function replayStart(kind, date) {
    const now = new Date(nowMs());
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
    if (step) markDone(step);
  }

  function isOnline(sys) {
    const o = override[sys];
    if (o && performance.now() < o.until) return o.online;
    const s = state && state.systems.find((x) => x.name === sys);
    return s ? s.online : true;
  }

  function renderOutageButton() {
    const b = $('outageBtn');
    const s = $('outageSys');
    if (!b || !s) return;
    const on = isOnline(s.value);
    b.textContent = on ? 'Take offline' : 'Bring online';
    b.className = 'btn ' + (on ? 'warn' : '');
  }

  // ---------- environment: hub, Solace, Nisshi and the systems ----------
  function buildRows() {
    const box = $('consumers');
    clear(box);
    Object.keys(meta.systems).forEach((name) => box.appendChild(sysRow(name, meta.systems[name].label, 'mdd.' + name)));
    box.appendChild(sysRow(NEW_SYS, 'New system', 'mdd.' + NEW_SYS));
    box.appendChild(sysRow(OWN, 'Your subscription', 'direct'));
  }

  function sysRow(name, text, queue) {
    const row = el('div', 'node sysrow' + (name === NEW_SYS ? ' newsys' : ''));
    row.id = 'row-' + name;
    const left = el('div', 'rl');
    const head = el('div', 'rh');
    const dot = el('i', 'sysdot');
    if (name === OWN) dot.style.boxShadow = 'inset 0 0 0 1.5px var(--text)';
    else dot.style.background = SYS_COLOR[name] || 'var(--muted)';
    head.appendChild(dot);
    const rn = el('span', 'rname', text);
    // (cut short on narrow screens; the queue pill hides there, and beside
    // the "replayed" pill)
    rn.title = name === OWN ? text : text + ', queue ' + queue;
    head.appendChild(rn);
    const q = el('span', 'pill q' + (name === OWN ? ' d' : ''), queue);
    q.dataset.role = 'queue';
    head.appendChild(q);
    const st = el('span', 'pill');
    st.dataset.role = 'status';
    head.appendChild(st);
    const rep = el('span', 'pill rep');
    rep.dataset.role = 'rep';
    rep.hidden = true;
    head.appendChild(rep);
    left.appendChild(head);
    const subs = el('div', 'rs');
    subs.dataset.role = 'subs';
    left.appendChild(subs);
    row.appendChild(left);
    const right = el('div', 'rr');
    const got = el('div', 'got');
    got.appendChild(el('b', null, '-'));
    got.appendChild(el('span', null, 'received'));
    const skip = el('div', 'skip');
    skip.appendChild(el('b', null, '-'));
    skip.appendChild(el('span', null, ' filtered'));
    right.appendChild(got);
    right.appendChild(skip);
    const bar = el('div', 'bar');
    bar.appendChild(el('i'));
    right.appendChild(bar);
    row.appendChild(right);
    row.addEventListener('mouseenter', () => { hovered = row.id; hot(); });
    row.addEventListener('mouseleave', () => { hovered = null; hot(); });
    return row;
  }

  function setSubs(box, subs, last) {
    const key = 's|' + subs.join('|');
    if (box.dataset.k !== key) {
      clear(box);
      box.dataset.k = key;
      subs.forEach((x, i) => {
        if (i) box.appendChild(el('span', 'gap', '+'));
        box.appendChild(subSpans(x));
      });
    }
    box.title = subs.join('\n') + (last ? '\nlast received: ' + last : '');
  }

  function setNote(box, text) {
    const key = 'n|' + text;
    if (box.dataset.k === key) return;
    clear(box);
    box.dataset.k = key;
    box.title = '';
    box.appendChild(el('span', 'note', text));
  }

  function renderRows() {
    const again = state === rowsState;
    rowsState = state;
    const by = {};
    state.systems.forEach((s) => { by[s.name] = s; });
    Object.keys(meta.systems).concat([NEW_SYS]).forEach((name) => {
      const row = $('row-' + name);
      if (!row) return;
      const s = by[name];
      const st = row.querySelector('[data-role=status]');
      const q = row.querySelector('[data-role=queue]');
      const rep = row.querySelector('[data-role=rep]');
      const subs = row.querySelector('[data-role=subs]');
      const skip = row.querySelector('.skip');
      const bar = row.querySelector('.bar');
      row.classList.toggle('ghost', !s);
      const qm = $('qm-' + row.id);
      if (!s) {   // the new system before step 4
        row.classList.remove('offline', 'replayed');
        q.classList.remove('kept');
        if (qm) qm.hidden = true;
        st.textContent = 'not onboarded';
        st.className = 'pill d';
        rep.hidden = true;
        setNote(subs, 'onboard it in step 4: latest values first, then live');
        row.querySelector('.got b').textContent = '-';
        skip.hidden = true;
        bar.hidden = true;
        wasOnline[name] = undefined;
        delete draining[name];
        delete parked[name];
        delete heldUp[name];
        return;
      }
      skip.hidden = false;
      bar.hidden = false;
      const on = isOnline(name);
      const off = !on;
      row.classList.toggle('offline', off);
      const now = performance.now();
      const kept = s.backlog || 0;
      // A drain that carries over: right after "Bring online" (its queue
      // kept changes), or a backlog in two states in a row (a click that
      // renders the same state again is no second state). One state
      // alone is a change in flight (the tap counts it a moment before
      // its queue delivers it): no drain to show.
      // ("Bring online" again on a state whose count a drain showed: its
      // queue delivered those the first time)
      const shown = again && drainedIn[name] === state;
      if (off || !kept || (shown && wasOnline[name] === false)) {
        // a state that shows it caught up: the copies that waited in the
        // queue (since the state before, or since the drain began) go on
        // into the row, after the drain and once they are there
        // (not when this state also brings it back: that drain counts them)
        if (!again && on && heldUp[name] && wasOnline[name] !== false) {
          drainFlow(name, heldUp[name],
            Math.max(drainUntil[name] || 0, heldUpAt[name] || 0) - now);
        }
        delete draining[name];
      } else if (wasOnline[name] === false
               || (!again && wasOnline[name] && keptBefore[name])) {
        const d = draining[name];
        if (!d || kept < d.kept) draining[name] = { kept, at: now };
      }
      if (wasOnline[name] === false && on) {
        pulse(row.id, 1600, 'drain');
        // what its queue kept: the last state's count, or the copies sent
        // to it since if more, offline or waiting while it caught up
        // ("Bring online" right after a publish; a state may count some of
        // those already, so not their sum); on a state whose count a drain
        // showed already, only those copies
        drainFlow(name, Math.max(shown ? 0 : keptBefore[name] || 0,
          (parked[name] || 0) + (heldUp[name] || 0)));
        drainedIn[name] = state;
        parked[name] = heldUp[name] = 0;
      } else if (catchingUp(name) && now >= (drainUntil[name] || 0)
                 && now - (trickleAt[name] || 0) >= 900) {
        // still catching up: its queue goes on delivering what it kept
        trickleAt[name] = now;
        trickle(name, kept);
      }
      if (!again) {   // (a new state counts them)
        parked[name] = 0;
        // the copies that waited at the queue: from now on a trickle stands
        // for them; while the drain still runs (none yet), they wait for
        // the state that shows it caught up
        if (!catchingUp(name) || now >= (drainUntil[name] || 0)) heldUp[name] = 0;
      }
      wasOnline[name] = on;
      keptBefore[name] = kept;
      // what the queue keeps, on its wire: where the copies of an offline
      // system stop, and what it still delivers after "Bring online"
      if (qm) {
        const txt = short(kept);
        const refit = kept > 0 && (qm.hidden || qm.textContent !== txt);   // (its width changes)
        qm.hidden = !kept;
        setText(qm, txt);
        qm.title = n(kept) + (off ? ' kept in ' : ' still to deliver from ') + s.queue;
        if (refit) fitMark(qm, row.id);
      }
      if (off) {
        st.textContent = name === NEW_SYS ? 'offline: onboard it again' : 'offline';
        st.className = 'pill wait';
      } else {
        st.textContent = kept ? 'catching up' : 'online';
        st.className = 'pill live';
      }
      q.classList.toggle('kept', kept > 0);
      rep.hidden = !s.replayed;
      rep.textContent = n(s.replayed) + ' replayed';
      row.classList.toggle('replayed', !!s.replayed);   // (room for the name)
      setSubs(subs, s.subscriptions, s.last_topic);
      row.querySelector('.got b').textContent = n(s.received);
      // what it did not need; with a backlog, what its queue keeps for it
      skip.classList.toggle('kept', kept > 0);
      skip.firstChild.textContent = n(kept || Math.max(0, s.published - s.needed));
      skip.lastChild.textContent = kept ? (off ? ' kept' : ' to deliver') : ' filtered';
      skip.title = kept ? n(kept) + (off ? ' kept in ' : ' still to deliver from ') + s.queue
        : 'published, but not routed to ' + s.label + ': filtered at the broker';
      const share = s.published ? Math.min(100, (100 * s.needed) / s.published) : 0;
      bar.firstChild.style.width = share.toFixed(1) + '%';
    });
    // the own subscription of step 2: direct, no queue
    const row = $('row-' + OWN);
    const c = state.custom || { topic: '', count: 0 };
    row.classList.toggle('ghost', !c.topic);
    const st = row.querySelector('[data-role=status]');
    st.textContent = c.topic ? 'live' : 'not set';
    st.className = 'pill ' + (c.topic ? 'live' : 'd');
    const subs = row.querySelector('[data-role=subs]');
    if (c.topic) setSubs(subs, [c.topic]);
    else setNote(subs, 'set one in step 2: wildcards on any level');
    row.querySelector('.got b').textContent = c.topic ? n(c.count) : '-';
    row.querySelector('.skip').hidden = true;
    row.querySelector('.bar').hidden = true;
    const off = $('btnCustomOff');
    if (off) {
      // (hidden under the focus, the focus would fall to the page: it goes
      // to "Subscribe" beside the field, not into it, where the keys 2-8
      // would type; after a click by the pointer without scrolling, as in
      // renderOnboard)
      if (!c.topic && document.activeElement === off) {
        $('btnCustom').focus({ preventScroll: off.dataset.by === 'pointer' });
      }
      if (c.topic && off.hidden) delete off.dataset.by;   // (shown again: not clicked yet)
      off.hidden = !c.topic;
    }
  }

  function buildNisshi() {
    const box = $('nTopics');
    clear(box);
    NISSHI_TOPICS.forEach(([t, kind]) => {
      const row = el('div', 'ntopic');
      row.id = 'nt-' + t;
      const left = el('span');
      left.appendChild(el('code', null, t));
      left.appendChild(el('span', 'pill ' + (kind === 'change log' ? 'd' : 'live'), kind));
      row.appendChild(left);
      row.appendChild(el('b', null, '-'));
      box.appendChild(row);
    });
    const d = $('nDelta');
    clear(d);
    const head = el('div', 'dl');
    head.appendChild(el('b', null, '\u0394 '));
    head.appendChild(document.createTextNode('Delta tables, written by Nisshi'));
    d.appendChild(head);
    [['material', 'ssk.mdm.material.v1'], ['material_site', 'ssk.mdm.material-site.v1']].forEach(([name, text]) => {
      const row = el('div', 'ndrow');
      row.id = 'nd-' + name;
      row.appendChild(el('code', null, text));
      const v = el('span', 'nv');
      v.appendChild(el('b', null, '-'));
      v.appendChild(el('small', 'ver'));
      row.appendChild(v);
      d.appendChild(row);
    });
  }

  function renderNisshi() {
    const comp = state.compaction || {};
    NISSHI_TOPICS.forEach(([t, kind]) => {
      const row = $('nt-' + t);
      const k = state.kafka[t];
      let txt = '-';
      if (k) txt = kind === 'change log' ? counted(k.records, 'record') : (comp[t] ? counted(comp[t].keys, 'key') : 'offset ' + n(k.high));
      row.lastChild.textContent = txt;
    });
    const lake = state.lake || {};
    ['material', 'material_site'].forEach((name) => {
      const row = $('nd-' + name);
      const t = lake[name];
      if (t && t.uri) row.firstChild.textContent = t.uri.split('/').pop();
      row.lastChild.firstChild.textContent = !t ? '-' : !t.exists ? 'not created yet' : counted(t.rows, 'row');
      row.lastChild.lastChild.textContent = t && t.exists ? DOT + 'v' + n(t.version) : '';
      row.title = t && t.exists ? 'Delta table version ' + n(t.version) + ': one commit per batch Nisshi wrote' : '';
      // a new table version: Nisshi committed what the lake topic took
      if (t && t.exists) {
        if (deltaVersion[name] !== undefined && t.version > deltaVersion[name]) pulse(row.id, 900, 'flash');
        deltaVersion[name] = t.version;
      }
    });
  }

  function renderHub() {
    const k = state.kpi;
    $('cntPublished').textContent = n(k.published);
    const ci = $('catalogInfo');
    clear(ci);
    if (state.catalog) {
      ci.appendChild(el('b', null, n(state.catalog.materials)));
      ci.appendChild(document.createTextNode(' materials, '));
      ci.appendChild(el('b', null, n(state.catalog.sites)));
      ci.appendChild(document.createTextNode(' site records'));
    }
  }

  function renderLive() {
    const on = state.traffic > 0;
    const key = on + '|' + state.traffic;
    if (key === liveKey) return;
    liveKey = key;
    const b = $('btnLive');
    clear(b);
    b.appendChild(el('span', 'dot'));
    b.appendChild(document.createTextNode(on ? 'Stop live data' : 'Start live data'));
    b.className = 'btn' + (on ? ' on' : '');
    const rate = $('liveRate');
    if (on && document.activeElement !== rate) {
      const v = String(state.traffic);
      if (Array.from(rate.options).some((o) => o.value === v)) rate.value = v;
    }
    const p = $('hubLive');
    p.textContent = on ? 'live ' + state.traffic + '/s' : 'idle';
    p.className = 'pill ' + (on ? 'live beat' : 'd');
  }

  function renderBroker() {
    const s = state;
    const u = $('brokerUrl');
    u.textContent = 'VPN ' + s.broker.vpn + DOT + s.broker.host;
    u.title = s.broker.host + ' / VPN ' + s.broker.vpn;
    // every system queue with its replay subscription (the new system's
    // is bound from the start), and the three queues of the Kafka bridge
    const names = Object.keys(meta.systems);
    const ns = s.systems.find((x) => x.name === NEW_SYS);
    const subs = names.reduce((a, k) => a + (meta.systems[k].subscriptions || []).length + 1, 0)
      + 1 + (ns ? ns.subscriptions.length : 0) + 3;
    $('factSubs').textContent = n(subs);
    $('factQueues').textContent = n(names.length + 1 + 3);
    // The bridge works when the change log grows. Nisshi owes the changes
    // the broker took since it last owed none (a refused one reaches no
    // one), less what the change log took since then. Owed changes and no
    // growth for 30 s (it is polled every 5 s): stalled, the copies wait
    // in the bridge's queues.
    const t = performance.now();
    const ch = s.kafka['mdm.changes.v1'];
    const pub = s.kpi.published;
    const fail = s.kpi.failed || 0;
    // a reset sets the published count back to zero: the debt stays
    if (bridgeBase && lastPub !== null && pub < lastPub) bridgeBase.pub -= lastPub;
    lastPub = pub;
    if (ch) {
      if (lastChangesHigh !== null && ch.high > lastChangesHigh) {
        bridgeSeen = true;
        progressAt = t;
      }
      lastChangesHigh = ch.high;
      // (a change log made anew starts lower: a new base)
      if (!bridgeBase || ch.high < bridgeBase.high || fail < bridgeBase.fail) {
        bridgeBase = { pub, fail, high: ch.high };
      }
      if ((pub - bridgeBase.pub) - (fail - bridgeBase.fail) <= ch.high - bridgeBase.high) {
        bridgeBase = { pub, fail, high: ch.high };
        owedSince = 0;
      } else if (!owedSince) owedSince = t;
    }
    bridgeStalled = !!ch && !!owedSince && t - Math.max(owedSince, progressAt) > 30000;
    $('node-bridge').classList.toggle('ok', bridgeSeen && !bridgeStalled);
    $('node-bridge').classList.toggle('stalled', bridgeStalled);
  }

  // before the first change: the levels of a topic, one per business key
  function showAnatomy() {
    const last = $('lastTopic');
    clear(last);
    last.classList.add('tmpl');
    [['mdm', 't-root'], ['entity', 't-ent'], ['action', 't-act'], ['v1', 't-ver'],
      ['type | region', 't-cls'], ['group | site', 't-grp'], ['id', 't-key']].forEach(([t, c], i) => {
      if (i) last.appendChild(el('span', 't-sep', ' / '));
      last.appendChild(el('span', c, t));
    });
    $('lastLabel').textContent = 'Topic: one level per business key';
    clear($('fanOut'));
  }

  // the last change the broker routed, and which systems got it
  function showLast(item) {
    // (animations land out of order, and some only after a reset)
    if (item.seq <= Math.max(resetSeen, shownSeq)) return;
    shownSeq = item.seq;
    const last = $('lastTopic');
    clear(last);
    last.classList.remove('tmpl');
    $('lastLabel').textContent = 'Last published';
    last.appendChild(topicSpans(item.topic));
    const fan = $('fanOut');
    clear(fan);
    const who = item.who || [];
    // (the text gives way with an ellipsis, the dots keep their size)
    const text = (t) => {
      const e = el('span', 'ft', t);
      e.title = t;
      fan.appendChild(e);
    };
    if (item.replay) {
      text('replay into ' + label(who[0] || ''));
      return;
    }
    who.forEach((w) => {
      const i = el('i');
      i.style.background = SYS_COLOR[w] || 'var(--muted)';
      i.title = label(w);
      fan.appendChild(i);
    });
    const total = state ? state.systems.length : 0;
    // ("+ yours" in place of "systems": the dots say that, and it fits)
    text(who.length + ' of ' + total + (item.custom ? ' + yours' : ' systems'));
  }

  // ---------- wires and the flow of the changes ----------
  const geo = {};   // wire id -> { a, b, straight }: what the particles follow
  const flow = { parts: [], cur: [], raf: 0, inTick: false, quiet: false, dpr: 1, w: 0, h: 0, ctx: null };
  const COLORS = { sys: {} };
  const MAX_PARTS = 360;
  const KEPT_AT = 0.62;   // where on its wire the queue of a system sits

  function resolveColors() {
    const cs = getComputedStyle(document.documentElement);
    const v = (k) => cs.getPropertyValue(k).trim();
    ['green', 'sky', 'amber', 'replay', 'text'].forEach((k) => { COLORS[k] = v('--' + k); });
    Object.keys(SYS_COLOR).forEach((k) => {
      const m = /var\((--[a-z0-9-]+)\)/.exec(SYS_COLOR[k]);
      COLORS.sys[k] = m ? v(m[1]) : SYS_COLOR[k];
    });
  }

  function wireState() {
    return Array.from(document.querySelectorAll('#consumers .sysrow'))
      .map((r) => r.id + (r.classList.contains('ghost') ? 'g' : '') + (r.classList.contains('offline') ? 'o' : ''))
      .join(',');
  }

  function layout() {
    // the wires' own box (inside the card's border): the canvas has the same
    const svg = $('wires');
    const r = svg.getBoundingClientRect();
    if (!r.width || !r.height) return;
    svg.setAttribute('viewBox', '0 0 ' + r.width + ' ' + r.height);
    clear(svg);
    Object.keys(geo).forEach((k) => { delete geo[k]; });
    const ns = 'http://www.w3.org/2000/svg';
    const at = (node, side) => {
      const b = node.getBoundingClientRect();
      const x = side === 'left' ? b.left : side === 'right' ? b.right : b.left + b.width / 2;
      const y = side === 'top' ? b.top : side === 'bottom' ? b.bottom : b.top + b.height / 2;
      return [x - r.left, y - r.top];
    };
    const wire = (id, a, b, cls, straight) => {
      geo[id] = { a, b, straight: !!straight };
      const p = document.createElementNS(ns, 'path');
      const mx = (a[0] + b[0]) / 2;
      p.setAttribute('d', straight ? 'M' + a[0] + ',' + a[1] + ' L' + b[0] + ',' + b[1]
        : 'M' + a[0] + ',' + a[1] + ' C' + mx + ',' + a[1] + ' ' + mx + ',' + b[1] + ' ' + b[0] + ',' + b[1]);
      if (cls) p.setAttribute('class', cls);
      p.id = 'w-' + id;
      svg.appendChild(p);
    };
    const broker = $('node-broker');
    wire('hub', at($('node-hub'), 'right'), at(broker, 'left'), '');
    const bt = at(broker, 'bottom');
    const nt = at($('node-nisshi'), 'top');
    wire('bridge', bt, [bt[0], nt[1]], '', true);
    document.querySelectorAll('#consumers .sysrow').forEach((row) => {
      const own = row.id === 'row-' + OWN;
      const cls = own ? [] : ['q'];   // dashed: a durable queue (the own one is direct)
      if (row.classList.contains('ghost')) cls.push('ghost');
      if (row.classList.contains('offline')) cls.push('off');
      wire(row.id, at(broker, 'right'), at(row, 'left'), cls.join(' '));
      if (!own) placeMark(row.id);
    });
    hot();
    sizeCanvas(r);
  }

  function placeMark(id) {
    let m = $('qm-' + id);
    if (!m) {
      m = el('span', 'qmark');
      m.id = 'qm-' + id;
      m.hidden = true;
      m.setAttribute('aria-hidden', 'true');   // (the row says it: "N kept in queue")
      $('env').appendChild(m);
    }
    fitMark(m, id);
  }

  // where the copies stop, inside the gap between the broker and the row
  // (a count wider than the gap: in its middle)
  function fitMark(m, id) {
    const g = geo[id];
    if (!g) return;
    const [x, y] = point(g, KEPT_AT);
    const w = m.hidden ? 0 : m.offsetWidth;
    const lo = g.a[0] + w / 2;
    const hi = g.b[0] - w / 2;
    const cx = lo > hi ? (g.a[0] + g.b[0]) / 2 : Math.min(Math.max(x, lo), hi);
    m.style.left = cx.toFixed(1) + 'px';
    m.style.top = y.toFixed(1) + 'px';
  }

  // a count in at most four characters: 999, 1.2k, 12k
  function short(v) {
    if (v < 1000) return String(v);
    if (v < 10000) return (Math.floor(v / 100) / 10).toFixed(1) + 'k';
    return Math.floor(v / 1000) + 'k';
  }

  function syncWires() {
    const wk = wireState();
    if (wk !== wireKey) {
      wireKey = wk;
      layout();
    }
  }

  function hot() {
    document.querySelectorAll('#wires path.hot').forEach((p) => p.classList.remove('hot'));
    if (hovered) {
      const p = $('w-' + hovered);
      if (p) p.classList.add('hot');
    }
  }

  function sizeCanvas(r) {
    const cv = $('flow');
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const w = Math.max(1, Math.round(r.width));
    const h = Math.max(1, Math.round(r.height));
    const bw = Math.round(w * dpr);
    const bh = Math.round(h * dpr);
    if (cv.width !== bw || cv.height !== bh) {
      cv.width = bw;
      cv.height = bh;
    }
    flow.dpr = dpr;
    flow.w = w;
    flow.h = h;
    if (!flow.ctx) flow.ctx = cv.getContext('2d');
  }

  function animating() {
    return !flow.quiet && !reduced.matches && !document.hidden && !!flow.ctx;
  }

  function spawn(wire, o) {
    // (in a frame, the legs in flight are in flow.cur)
    const inFlight = flow.parts.length + (flow.inTick ? flow.cur.length : 0);
    if (!geo[wire] || inFlight >= MAX_PARTS) return false;
    flow.parts.push({
      wire, t0: performance.now() + (o.delay || 0), dur: o.dur || 500, color: o.color || COLORS.text,
      from: o.from || 0, to: o.to || 1, r: o.r || 3, ring: !!o.ring, reverse: !!o.reverse,
      onStart: o.onStart, onArrive: o.onArrive, started: false,
    });
    if (!flow.raf && !flow.inTick) flow.raf = requestAnimationFrame(tick);
    return true;
  }

  // One leg of a change's way. Without animation (reduced motion, a hidden
  // page, too many in flight) only its effects happen, at once.
  function hop(wire, o) {
    if (animating() && spawn(wire, o)) return;
    if (o.onStart) o.onStart();
    if (o.onArrive) o.onArrive();
  }

  function point(g, t) {
    const [ax, ay] = g.a;
    const [bx, by] = g.b;
    if (g.straight) return [ax + (bx - ax) * t, ay + (by - ay) * t];
    const mx = (ax + bx) / 2;
    const u = 1 - t;
    const b0 = u * u * u;
    const b1 = 3 * u * u * t;
    const b2 = 3 * u * t * t;
    const b3 = t * t * t;
    return [b0 * ax + (b1 + b2) * mx + b3 * bx, (b0 + b1) * ay + (b2 + b3) * by];
  }

  const ease = (t) => (t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2);

  function draw(ctx, g, p, t) {
    const k = p.from + ease(t) * (p.to - p.from);
    const at = (x) => point(g, p.reverse ? 1 - x : x);
    ctx.fillStyle = p.color;
    ctx.strokeStyle = p.color;
    for (let i = 3; i >= 1; i--) {   // a short tail
      const [x, y] = at(Math.max(0, k - i * 0.028));
      ctx.globalAlpha = 0.11 * (4 - i);
      ctx.beginPath();
      ctx.arc(x, y, p.r * (1 - i * 0.16), 0, 6.2832);
      ctx.fill();
    }
    const [x, y] = at(k);
    ctx.globalAlpha = 0.2;   // glow
    ctx.beginPath();
    ctx.arc(x, y, p.r * 2.5, 0, 6.2832);
    ctx.fill();
    ctx.globalAlpha = 1;
    if (p.ring) {
      ctx.lineWidth = 1.6;
      ctx.beginPath();
      ctx.arc(x, y, p.r + 0.8, 0, 6.2832);
      ctx.stroke();
      ctx.beginPath();
      ctx.arc(x, y, p.r * 0.45, 0, 6.2832);
      ctx.fill();
    } else {
      ctx.beginPath();
      ctx.arc(x, y, p.r, 0, 6.2832);
      ctx.fill();
    }
  }

  // An effect of a leg; quiet: its next legs only take effect (no
  // animation), for a leg that lands long after its time.
  function effect(fn, quiet) {
    if (!fn) return;
    flow.quiet = !!quiet;
    try { fn(); } catch (e) { console.error(e); } finally { flow.quiet = false; }
  }

  function tick(now) {
    flow.raf = 0;
    const ctx = flow.ctx;
    if (!ctx) return;
    flow.inTick = true;
    const keep = [];
    try {
      ctx.setTransform(flow.dpr, 0, 0, flow.dpr, 0, 0);
      ctx.clearRect(0, 0, flow.w, flow.h);
      const cur = flow.parts;
      flow.cur = cur;
      flow.parts = [];   // legs spawned on arrival go here
      cur.forEach((p) => {
        const g = geo[p.wire];
        if (!g) return;
        const e = now - p.t0;
        if (e < 0) { keep.push(p); return; }
        const stale = e - p.dur > 1500;   // no frames for a while (a background tab)
        if (!p.started) {
          p.started = true;
          effect(p.onStart, stale);
        }
        if (e >= p.dur) {
          effect(p.onArrive, stale);
          return;
        }
        draw(ctx, g, p, e / p.dur);
        keep.push(p);
      });
    } finally {
      flow.parts = keep.concat(flow.parts);
      flow.cur = [];
      flow.inTick = false;
      if (flow.parts.length) flow.raf = requestAnimationFrame(tick);
    }
  }

  // The page goes into the background: what is in flight lands at once.
  function flush() {
    const cur = flow.parts;
    flow.parts = [];
    if (flow.ctx) flow.ctx.clearRect(0, 0, flow.w * flow.dpr, flow.h * flow.dpr);
    cur.forEach((p) => {
      if (!p.started) effect(p.onStart, true);
      effect(p.onArrive, true);
    });
    // (what a drain still had to draw is in the row now: no copy waits)
    for (const k of Object.keys(drainUntil)) delete drainUntil[k];
    for (const k of Object.keys(drainEnd)) delete drainEnd[k];
  }

  function pulse(id, ms, cls) {
    const e = $(id);
    if (!e) return;
    const c = cls || 'hit';
    e.classList.add(c);
    clearTimeout(e['_t' + c]);
    e['_t' + c] = setTimeout(() => e.classList.remove(c), ms || 500);
  }

  function flashLake(entity) {
    pulse('nt-mdm.changes.v1', 700, 'flash');
    if (LAKE_TOPIC[entity]) pulse('nt-' + LAKE_TOPIC[entity], 700, 'flash');
    // the lake topic appends to its Delta table (about a second later here)
    if (DELTA_TABLE[entity]) setTimeout(() => pulse('nd-' + DELTA_TABLE[entity], 700, 'flash'), 1100);
  }

  // A live change: hub -> Solace, then one copy per system whose
  // subscription matches (amber into the queue of an offline system),
  // and one into Nisshi through the Kafka bridge. A Nisshi replay: read
  // from the change log, published into the one system's queue.
  // A copy into the queue of a system: an offline one keeps it (the copy
  // stops at its queue), and so does one still catching up: the copy
  // waits behind what the queue delivers (its trickle shows that); right
  // after "Bring online" it follows the drain animation.
  function toRow(w, o) {
    const off = !isOnline(w);
    const held = off || catchingUp(w);
    if (off) parked[w] = (parked[w] || 0) + 1;
    else if (held) {   // behind what its queue still delivers (see renderRows)
      heldUp[w] = (heldUp[w] || 0) + 1;
      heldUpAt[w] = Math.max(heldUpAt[w] || 0, performance.now() + (o.delay || 0) + 420);
    }
    const wait = held ? 0 : slot(w);
    hop('row-' + w, Object.assign({}, o, {
      delay: (o.delay || 0) + wait, dur: held ? 420 : 560, to: held ? KEPT_AT : 1, r: held ? 2.6 : (o.r || 3.1),
      color: held ? COLORS.amber : o.color,
      onArrive: () => { if (!held) pulse('row-' + w, 450); },
    }));
  }

  // online, and its queue still delivers what it kept: a drain that
  // carries over (renderRows; the state comes every second), whose
  // backlog fell within the last 30 s (a count that stops falling no
  // longer holds the copies at the queue)
  function catchingUp(sys) {
    const d = draining[sys];
    return !!(d && isOnline(sys) && performance.now() - d.at < 30000);
  }

  function flowChange(item, delay) {
    const who = item.who || [];
    if (item.replay) {
      const sys = who[0];
      hop('bridge', {
        delay, dur: 420, reverse: true, ring: true, color: COLORS.replay,
        onArrive: () => {
          pulse('node-broker', 300);
          showLast(item);
          if (sys) toRow(sys, { ring: true, color: COLORS.replay });
        },
      });
      return;
    }
    hop('hub', {
      delay, dur: 380, color: COLORS.green,
      onStart: () => pulse('node-hub', 300),
      onArrive: () => {
        pulse('node-broker', 300);
        showLast(item);
        who.forEach((w) => toRow(w, { color: COLORS.sys[w] || COLORS.text }));
        if (item.custom) hop('row-' + OWN, { dur: 560, ring: true, color: COLORS.text, onArrive: () => pulse('row-' + OWN, 450) });
        // a stalled bridge: the copy waits in the bridge's queue
        const stuck = bridgeStalled;
        hop('bridge', {
          dur: 420, to: stuck ? 0.5 : 1, color: stuck ? COLORS.amber : COLORS.sky,
          onArrive: () => { if (!stuck) flashLake(item.entity); },
        });
      },
    });
  }

  // The wait of a copy into the row of sys behind what a drain still
  // delivers there: until its end, and one after the other (40 ms apart,
  // not all as one dot); copies more than 2 s behind the end of the drain
  // (or behind now, once the drain is in the row) come in together (a
  // flood, a replay: it must not hold up what follows for long; a long
  // drain does not use up those 2 s)
  function slot(sys) {
    const t = performance.now();
    if ((drainUntil[sys] || 0) <= t) return 0;
    const wait = drainUntil[sys] - t;
    if (drainUntil[sys] - Math.max(t, drainEnd[sys] || 0) < 2000) drainUntil[sys] += 40;
    return wait;
  }

  // A system back online: its queue delivers what it kept, in order, and
  // the newer copies wait behind it.
  function drainFlow(sys, count, after) {
    if (!animating() || !count) return;
    const k = Math.min(count, 30);
    // (ms until the first one: what the queue delivers comes in order, so
    // not before an earlier drain is in the row)
    const at = Math.max(0, after || 0, (drainUntil[sys] || 0) - performance.now());
    drainUntil[sys] = performance.now() + at + (k - 1) * 70 + 520;
    drainEnd[sys] = drainUntil[sys];
    for (let i = 0; i < k; i++) {
      spawn('row-' + sys, { delay: at + i * 70, dur: 520, from: KEPT_AT, r: 2.6, color: COLORS.amber, onArrive: () => pulse('row-' + sys, 300) });
    }
  }

  // A system still catching up after that: a few of what its queue
  // delivers each second, until its row says online.
  function trickle(sys, count) {
    if (!animating() || !count) return;
    const k = Math.min(count, 6);
    for (let i = 0; i < k; i++) {
      spawn('row-' + sys, { delay: i * 150, dur: 520, from: KEPT_AT, r: 2.6, color: COLORS.amber, onArrive: () => pulse('row-' + sys, 300) });
    }
  }

  // A delivery of a broker replay: it reached the system (it never stops
  // at the queue), after what a drain still delivers.
  function flowReplayed(item, delay) {
    const w = item.system;
    const wait = slot(w);
    hop('row-' + w, {
      delay: (delay || 0) + wait, dur: 560, ring: true, color: COLORS.replay,
      onStart: () => pulse('node-broker', 250),
      onArrive: () => pulse('row-' + w, 450),
    });
  }

  // fresh: happened in the last seconds (not the backlog of a new connection)
  function fresh(item) {
    if (skew === null) return false;
    const t = Date.parse(item.t);
    return !isNaN(t) && Date.now() + skew - t < 3000;
  }

  function onItems(items) {
    const animate = [];
    // The step-2 stream shows the changes, tab 5 the replays; each keeps
    // its newest 200 rows, so a flood (a replay) renders only those.
    const isLive = (it) => it.kind === 'stream' && !it.replay;
    const isRep = (it) => it.kind === 'replayed' || (it.kind === 'stream' && it.replay);
    let liveLeft = items.filter((it) => it.seq > resetSeen && isLive(it)).length;
    let repLeft = items.filter((it) => it.seq > resetSeen && isRep(it)).length;
    items.forEach((it) => {
      if (it.seq <= resetSeen) return;   // from before the last reset
      if (it.kind === 'log') { addLog(it); return; }
      if (isLive(it)) {
        if (liveLeft-- <= 200) addStream(it);
      } else if (isRep(it)) {
        if (repLeft-- <= 200) addReplayRow(it, it.kind === 'replayed' ? 'broker' : 'nisshi');
      } else return;
      if (fresh(it)) animate.push(it);
      else if (it.kind === 'stream') {   // (showLast keeps the newest)
        // the first items come before the first state (no count of systems yet)
        if (state) showLast(it);
        else pendingLast = it;
      }
    });
    // nothing picked yet: the payload shows the newest change
    if (!selRow && streamRows.length && $('payload').textContent === '-') selectEv(streamRows[0], false);
    const gap = animate.length > 1 ? Math.min(70, 240 / animate.length) : 0;
    animate.forEach((it, i) => (it.kind === 'replayed' ? flowReplayed(it, i * gap) : flowChange(it, i * gap)));
  }

  // ---------- step 2: event stream and payload ----------
  const streamRows = [];
  function selectEv(row, focus) {
    // (one row is in the tab order: the picked one)
    $('stream').querySelectorAll('.ev[tabindex="0"]').forEach((x) => { if (x !== row) x.tabIndex = -1; });
    if (selRow && selRow !== row) {
      selRow.classList.remove('sel');
      selRow.setAttribute('aria-selected', 'false');
    }
    selRow = row;
    row.classList.add('sel');
    row.setAttribute('aria-selected', 'true');
    row.tabIndex = 0;
    if (focus) {
      row.focus();
      // a stuck step head may cover it: scroll the step down to the row
      const hb = $('head-publish').getBoundingClientRect().bottom;
      const rt = row.getBoundingClientRect().top;
      if (rt < hb) document.querySelector('.panels').scrollTop -= hb - rt;
      // and the page head, where the page scrolls (below 1180 x 700)
      const tb = document.querySelector('.top').getBoundingClientRect().bottom;
      const r2 = row.getBoundingClientRect().top;
      if (r2 < tb) window.scrollBy(0, r2 - tb);
    }
    const pre = $('payload');
    const p = row._payload;
    try { pre.textContent = JSON.stringify(JSON.parse(p), null, 2); } catch (e) { pre.textContent = p; }
  }

  function addStream(item) {
    const box = $('stream');
    if (box.querySelector('.empty')) clear(box);
    const row = el('div', 'ev');
    row.dataset.seq = item.seq;
    row.setAttribute('role', 'option');
    row.setAttribute('aria-selected', 'false');
    row.tabIndex = -1;
    row._payload = item.payload;
    row.appendChild(el('time', null, hhmmss(item.t)));
    const tp = el('div', 'tp');
    tp.appendChild(topicSpans(item.topic));
    row.appendChild(tp);
    const who = el('div', 'who');
    (item.who || []).forEach((w) => {
      const i = el('i');
      i.title = label(w) + (item.replay ? ' (replay)' : '');
      i.style.background = SYS_COLOR[w] || 'var(--muted)';
      who.appendChild(i);
    });
    if (item.custom) {
      const i = el('i', 'own');
      i.title = 'your subscription';
      who.appendChild(i);
    }
    row.appendChild(who);
    row.addEventListener('click', () => selectEv(row, true));
    box.insertBefore(row, box.firstChild);
    streamRows.unshift(row);
    while (streamRows.length > 200) {
      // the oldest goes, unless it has the focus (removed, the focus would
      // fall to the page and the arrow keys stop): then the one above it
      let k = streamRows.length - 1;
      if (streamRows[k] === document.activeElement) k--;
      const old = streamRows.splice(k, 1)[0];
      box.removeChild(old);
      if (old === selRow) selRow = null;
    }
    // the list always has one row to tab to
    if (!box.querySelector('.ev[tabindex="0"]')) row.tabIndex = 0;
  }

  function streamKeys(e) {
    const rows = streamRows;
    if (!rows.length) return;
    const i = Math.max(0, rows.indexOf(document.activeElement));
    let j = null;
    if (e.key === 'ArrowDown') j = Math.min(rows.length - 1, i + 1);
    else if (e.key === 'ArrowUp') j = Math.max(0, i - 1);
    else if (e.key === 'Home') j = 0;
    else if (e.key === 'End') j = rows.length - 1;
    else if (e.key === 'Enter' || e.key === ' ') j = i;
    if (j === null) return;
    e.preventDefault();
    selectEv(rows[j], true);
  }

  async function subscribeOwn(topic) {
    if (resetting) return;
    $('customErr').textContent = '';
    try { await post('/api/cmd/custom', { topic }); } catch (e) { $('customErr').textContent = e.message; }
  }

  function buildChips() {
    const box = $('customChips');
    clear(box);
    OWN_EXAMPLES.forEach((ex) => {
      const c = el('button', 'chip', ex);
      c.type = 'button';
      c.title = 'Subscribe to ' + ex;
      c.addEventListener('click', () => { $('customTopic').value = ex; subscribeOwn(ex); });
      box.appendChild(c);
    });
    const off = el('button', 'btn sm ghost', 'Remove');
    off.type = 'button';
    off.id = 'btnCustomOff';
    off.hidden = true;
    off.addEventListener('click', (e) => {
      off.dataset.by = e.detail === 0 ? 'key' : 'pointer';   // (as for offboardBtn)
      $('customTopic').value = '';
      subscribeOwn('');
    });
    // (after the examples, not beside the field: that keeps its width)
    box.appendChild(off);
  }

  // ---------- step 5: replay ----------
  const replayRows = [];
  function addReplayRow(item, tier) {
    const box = $('replayStream');
    if (box.querySelector('.empty')) clear(box);
    const sys = tier === 'broker' ? item.system : (item.who || [])[0];
    const topic = tier === 'broker' ? item.topic : item.topic.split('/').slice(2).join('/');
    const row = el('div', 'ev');
    row.dataset.seq = item.seq;
    row.appendChild(el('time', null, hhmmss(item.t)));
    const tp = el('div', 'tp');
    tp.appendChild(topicSpans(topic));
    row.appendChild(tp);
    const right = el('div', 'who');
    const i = el('i');
    i.style.background = SYS_COLOR[sys] || 'var(--muted)';
    i.title = label(sys || '');
    right.appendChild(i);
    right.appendChild(el('span', 'pill rep tier', tier === 'broker' ? 'broker log' : 'Nisshi'));
    row.appendChild(right);
    box.insertBefore(row, box.firstChild);
    replayRows.unshift(row);
    while (replayRows.length > 200) box.removeChild(replayRows.pop());
  }

  // the time line: log scale from 5 minutes to about two years back
  const TL_MIN = 300;
  const TL_MAX = 2.2 * 365 * 86400;
  function tlPos(ageS) {
    const a = Math.min(TL_MAX, Math.max(TL_MIN, ageS));
    return 100 * (1 - (Math.log(a) - Math.log(TL_MIN)) / (Math.log(TL_MAX) - Math.log(TL_MIN)));
  }

  function buildTimeline() {
    const ax = $('tlAxis');
    clear(ax);
    [[600, '10 min'], [3600, '1 h'], [86400, '1 day'], [7 * 86400, '1 week'], [30.4 * 86400, '1 month'],
      [182 * 86400, '6 months'], [730 * 86400, '2 years']].forEach(([s, l]) => {
      const pos = tlPos(s);
      const e = el('em', pos < 5 ? 'l' : null, l);   // (the leftmost tick: no overhang)
      e.style.left = pos.toFixed(2) + '%';
      ax.appendChild(e);
    });
    const now = el('em', 'now', 'now');
    now.style.left = '100%';
    ax.appendChild(now);
    // (fitted whenever its width changes, from hidden to shown included)
    new ResizeObserver(fitAxis).observe(ax);
  }

  // An axis label that would touch one of higher rank hides: "now" and
  // the days first, "10 min" (the marker names that start) and "2 years"
  // (the Nisshi band names its first day) last.
  const AXIS_RANK = ['now', '1 day', '1 h', '1 week', '1 month', '6 months', '10 min', '2 years'];
  function fitAxis() {
    const ax = $('tlAxis');
    if (!ax.offsetWidth) return;   // (step 5 not open)
    const ems = Array.from(ax.children);
    ems.forEach((e) => { e.hidden = false; });
    const shown = [];
    AXIS_RANK.forEach((t) => {
      const e = ems.find((x) => x.textContent === t);
      if (!e) return;
      const r = e.getBoundingClientRect();
      e.hidden = shown.some((o) => r.left < o.right + 6 && r.right > o.left - 6);
      if (!e.hidden) shown.push(r);
    });
  }

  function renderTimeline() {
    const k = state && state.kafka['mdm.changes.v1'];
    const band = $('tlNisshi');
    if (k && k.first_ts) {
      const age = (nowMs() - k.first_ts) / 1000;
      band.style.left = tlPos(age).toFixed(2) + '%';
      band.firstChild.textContent = 'Nisshi change log: every change since ' + day(new Date(k.first_ts).toISOString()) + ', kept forever';
    }
    renderTimelineMark();
  }

  function renderTimelineMark() {
    const from = $('replayFrom');
    const mark = $('tlMark');
    if (!from || !mark) return;
    let start = NaN;
    try { start = Date.parse(replayStart(from.value, $('replayDate').value)); } catch (e) { /* no date yet */ }
    if (isNaN(start)) { mark.hidden = true; return; }
    mark.hidden = false;
    const pos = tlPos(Math.max(1, (nowMs() - start) / 1000));
    mark.style.left = pos.toFixed(2) + '%';
    const lab = $('tlMarkLabel');
    const ot = from.options[from.selectedIndex].text;
    lab.textContent = 'start: ' + (from.value === 'date' ? $('replayDate').value : ot.charAt(0).toLowerCase() + ot.slice(1));
    lab.className = pos < 10 ? 'l' : pos > 90 ? 'r' : '';
  }

  function renderReplay() {
    const r = (state.jobs || {}).replay;
    const box = $('replayResult');
    const sys = r && state.systems.find((x) => x.name === r.system);
    const key = JSON.stringify([r || null, sys ? sys.replayed : null]);
    if (box.dataset.k !== key) {
      box.dataset.k = key;
      clear(box);
      if (!r) box.appendChild(el('div', 'empty', 'No replay yet.'));
      else if (r.state === 'failed') box.appendChild(el('div', 'err', r.error));
      else if (r.tier === 'broker') {
        box.appendChild(el('b', null, 'Broker replay log'));
        box.appendChild(document.createTextNode(' since ' + (r.start || '').slice(0, 16).replace('T', ' ') + ' UTC: the queue of ' + label(r.system) + ' re-delivers it.'));
      } else if (r.tier === 'nisshi') {
        box.appendChild(el('b', null, 'Nisshi'));
        box.appendChild(document.createTextNode(': ' + n(r.sent || 0) + ' of ' + n(r.scanned || 0) + (r.scanned === 1 ? ' change' : ' changes') + ' since ' + (r.start || '').slice(0, 10)
          + ' matched ' + label(r.system) + (r.state === 'running' ? ' so far' : '') + '.'));
        // "Auto tier": why not the broker (a start before its replay log,
        // or a system that is offline)
        if (r.broker) box.appendChild(el('p', 'hint', 'Auto tier: broker log not used (' + r.broker.slice(0, 90) + '); Nisshi took over.'));
        if (r.capped) {
          box.appendChild(el('p', 'hint', 'Stopped at ' + (r.resume || '').slice(0, 19).replace('T', ' ') + ' UTC: while the system is offline, a replay fills its queue only up to about '
            + counted(r.cap || 0, 'change') + '. Bring it online, then replay again from that day ("A date (UTC)...").'));
        }
      } else box.appendChild(el('div', 'empty', 'Starting...'));
      if (r && sys) box.appendChild(el('p', 'hint', label(r.system) + ': ' + n(sys.replayed) + ' replayed since the last reset.'));
    }
    renderTimeline();
  }

  // ---------- log ----------
  function addLog(item) {
    const ul = $('log');
    const li = el('li');
    if (item.seq) li.dataset.seq = item.seq;
    li.appendChild(el('time', null, hhmmss(item.t)));
    li.appendChild(document.createTextNode(item.text));
    ul.insertBefore(li, ul.firstChild);
    while (ul.children.length > 40) ul.removeChild(ul.lastChild);
  }
  function logLocal(text) { addLog({ t: new Date().toISOString(), text }); }

  // ---------- reset ----------
  // After "Reset demo" the page drops what it shows from before it. live:
  // the reset happened while the page was open, so it goes back to step 2.
  // A page opened after the reset (not live) has nothing from before it:
  // it only forgets the marks of an earlier visit, not what it just opened.
  function applyReset(seq, live) {
    resetSeen = seq;
    done = {};
    if (!live) {
      if (active === 'retention') done.retention = true;   // (its tab is open)
      persist();
      markSteps();
      return;
    }
    persist();
    viewGen++;
    const f = document.activeElement;   // (read before its row or panel goes)
    const inSteps = !!(f && f.closest && f.closest('[role=tab], .panel'));
    const drop = (box, rows) => {
      Array.from(box.children).forEach((c) => {
        const s = Number(c.dataset.seq || 0);
        if (!s || s <= seq) box.removeChild(c);
      });
      if (rows) for (let i = rows.length - 1; i >= 0; i--) if (!rows[i].parentNode) rows.splice(i, 1);
    };
    drop($('stream'), streamRows);
    drop($('replayStream'), replayRows);
    drop($('log'));
    if (selRow && !selRow.parentNode) selRow = null;
    if (!$('stream').children.length) $('stream').appendChild(el('div', 'empty', 'Nothing published yet.'));
    if (!$('replayStream').children.length) $('replayStream').appendChild(el('div', 'empty', 'Replayed changes appear here.'));
    // the payload: the picked row if it is from after the reset, else the
    // newest (a burst can come before the state of the reset), else none
    if (selRow) selectEv(selRow, false);
    else if (streamRows.length) selectEv(streamRows[0], false);
    else $('payload').textContent = '-';
    if (shownSeq <= seq) showAnatomy();   // (a change from after it stays)
    $('customTopic').value = '';
    $('customErr').textContent = '';
    opened.analytics = false;
    opened.compaction = false;
    resetQuery();
    clear($('inspect'));
    $('inspect').appendChild(el('div', 'empty', 'Inspect a material.'));
    markSteps();
    selectTab('publish');
    // the focus on another tab, or on what the reset hid or removed, goes
    // to tab 2
    if (inSteps && (!f.isConnected || f.closest('[hidden]') || f.getAttribute('role') === 'tab')) $('tab-publish').focus();
    // (selectTab keeps the offset of the tab it leaves: clear them after it)
    Object.keys(scrollPos).forEach((k) => { delete scrollPos[k]; });
    document.querySelector('.panels').scrollTop = 0;
  }

  // ---------- state rendering ----------
  function renderState() {
    const s = state;
    const t = Date.parse(s.now);
    if (!isNaN(t)) skew = t - Date.now();
    if (typeof s.reset_seq === 'number' && s.reset_seq > resetSeen) applyReset(s.reset_seq, haveState);
    const conn = $('conn');
    // connected but not ready: the app starts, its queues first deliver
    // what they kept (the commands that act on the broker answer 409 until
    // then). Ready but not connected: the session went down for good (a
    // reconnect counts as connected), only an app restart helps.
    const up = s.connected && s.ready;
    const lost = s.ready && !s.connected;
    conn.className = 'conn ' + (up ? 'ok' : s.connected ? 'wait' : '');
    // (#conn and the badge are live regions: a rewrite of the same text
    // would be read out again every second)
    setText(conn.querySelector('span'), up ? 'VPN ' + s.broker.vpn + ' connected'
      : s.connected ? 'starting: the queues deliver what they kept'
        : lost ? 'broker session lost: restart the app'
          : (s.error ? 'waiting: ' + s.error.slice(0, 60) : 'connecting'));
    const k = s.kpi;
    $('kpiPublished').textContent = n(k.published);
    $('kpiDeliveries').textContent = n(k.deliveries);
    const filtered = Math.max(0, k.naive - k.deliveries);
    $('kpiFiltered').textContent = n(filtered);
    $('kpiPct').textContent = k.naive ? '(' + Math.round((100 * filtered) / k.naive) + '%)' : '';
    const ch = s.kafka['mdm.changes.v1'];
    $('kpiRetained').textContent = ch ? n(ch.records) : '-';
    if (pendingLast) {
      if (pendingLast.seq > resetSeen) showLast(pendingLast);
      pendingLast = null;
    }
    renderHub();
    renderLive();
    renderBroker();
    renderNisshi();
    renderSystems();
    renderOnboard();
    renderReplay();
    renderRetention();
    renderCompaction();
    renderLake();
    renderValue();
    // steps 4 and 5: done once their job is (a failed one is not); the
    // jobs of the state are from after the last reset, unless the state
    // left before the reset this page applied from the answer to its click
    const jobs = s.jobs || {};
    const stale = typeof s.reset_seq === 'number' && s.reset_seq < resetSeen;
    if (!stale && jobs.onboard && jobs.onboard.state === 'done') markDone('onboard');
    if (!stale && jobs.replay && jobs.replay.state === 'done') markDone('replay');
    markSteps();
    if (active === 'retention' && Date.now() - monthsAt > 60e3) loadMonths(false);
    haveState = true;
  }

  // what follows the online state of the systems (also right after a click)
  function renderSystems() {
    renderRows();
    renderChecks();
    renderOutageButton();
    renderOutage();
    syncWires();
  }

  function renderChecks() {
    const c = $('checks');
    clear(c);
    const s = state;
    const lake = s.lake || {};
    const off = s.systems.filter((x) => !isOnline(x.name));
    const topics = Object.keys(s.kafka).length;
    // [state, text, badge]: true green; null amber, a start in progress or
    // a step of the demo (a system taken offline); false red
    const rows = [
      [s.connected && s.ready ? true : s.connected ? null : false,
        'Solace VPN ' + s.broker.vpn + (s.connected ? (s.ready ? ' connected' : ' connected, starting') : s.ready ? ': broker session lost' : ' not connected yet'),
        s.connected ? 'starting' : 'no broker'],
      [off.length ? null : true,
        off.length ? (s.systems.length - off.length) + ' of ' + s.systems.length + ' systems online; offline: ' + off.map((x) => x.label).join(', ')
          + (off.length === 1 ? ' (its queue keeps collecting)' : ' (their queues keep collecting)')
          : s.systems.length + ' system queues bound',
        off.length + ' offline'],
      [bridgeStalled ? false : bridgeSeen ? true : null,
        bridgeStalled ? 'Kafka bridge: Nisshi shows no new change for 30 s (the bridge queues keep them)'
          : bridgeSeen ? 'Kafka bridge writes to Nisshi' : 'Kafka bridge: waiting for the first change',
        bridgeStalled ? 'bridge stalled' : 'bridge waiting'],
      [topics === 3, 'Nisshi topics: ' + topics + ' of 3', 'topics missing'],
      [!!(lake.material && lake.material.exists && lake.material_site && lake.material_site.exists), 'Delta tables in s3://lake', 'no Delta tables'],
    ];
    rows.forEach(([ok, text]) => {
      const d = el('div', ok === true ? 'ok' : ok === null ? 'wait' : '');
      d.appendChild(el('i'));
      d.appendChild(document.createTextNode(text));
      c.appendChild(d);
    });
    const open = rows.filter((r) => r[0] !== true);
    const first = open.find((r) => r[0] === false) || open[0];
    const badge = $('readyBadge');
    setText(badge, !first ? 'all green' : first[2] + (open.length > 1 ? ' +' + (open.length - 1) : ''));
    badge.className = 'badge' + (!first ? '' : first[0] === false ? ' bad' : ' wait');
    c.closest('.card').classList.toggle('notyet', !!first);
  }

  // ---------- step 3: outage ----------
  function facts(box, list) {
    clear(box);
    list.forEach(([v, l, cls]) => {
      const f = el('div', 'fact' + (cls ? ' ' + cls : ''));
      f.appendChild(el('b', null, v));
      f.appendChild(el('span', null, l));
      box.appendChild(f);
    });
  }

  function renderOutage() {
    const sel = $('outageSys');
    if (!sel) return;
    const s = state.systems.find((x) => x.name === sel.value);
    if (!s) return;
    const on = isOnline(s.name);
    const title = $('outTitle');
    clear(title);
    title.appendChild(document.createTextNode(s.label + ' '));
    title.appendChild(el('small', null, 'queue ' + s.queue));
    facts($('outFacts'), [
      [on ? 'online' : 'offline', 'status', on ? 'good' : 'warn'],
      [n(s.backlog), on ? 'kept changes still to deliver' : 'kept in its queue', s.backlog ? 'warn' : ''],
      [n(s.received), 'received since the last reset'],
    ]);
    $('outHint').textContent = !on
      ? 'Publish a few changes: ' + s.queue + ' keeps them while ' + s.label + ' is offline. Then "Bring online".'
      : s.backlog ? 'Its queue delivers what it kept, in order, before the newer changes.'
        : '"Take offline", then publish: the backlog grows in ' + s.queue + '.';
  }

  // ---------- step 4: onboarding ----------
  function renderOnboard() {
    const j = (state.jobs || {}).onboard;
    const ns = state.systems.find((x) => x.name === NEW_SYS);
    const off = $('offboardBtn');
    if (off) {
      // (to the step's tab: an Enter held down on "Bootstrap and go live"
      // would onboard it again, and in a field the keys 2-8 do nothing;
      // after a click by the pointer without scrolling: on a smaller
      // screen the page would jump to the tab bar, which only the keyboard
      // needs in view. As it was clicked, not as :focus-visible reads when
      // the state comes: by then a key may have been pressed, or the
      // window left)
      if (!ns && document.activeElement === off) {
        $('tab-onboard').focus({ preventScroll: off.dataset.by === 'pointer' });
      }
      if (ns && off.hidden) delete off.dataset.by;   // (shown again: not clicked yet)
      off.hidden = !ns;
    }
    const box = $('onbCompare');
    const key = JSON.stringify([j || null, ns ? ns.subscriptions : null, ns ? ns.received : null]);
    if (box.dataset.k === key) return;
    box.dataset.k = key;
    clear(box);
    if (!j) {
      box.appendChild(el('div', 'empty', ns ? 'The new system is live.' : 'Pick a subscription, then "Bootstrap and go live".'));
    } else if (j.state === 'running') {
      box.appendChild(el('div', 'empty', 'Reading the compacted topics...'));
    } else if (j.state === 'failed') {
      box.appendChild(el('div', 'err', j.error));
    } else {
      const full = Math.max(1, j.changes || 0, j.read || 0);
      const cmp = el('div', 'cmp');
      [['full', 'The full change log: every change, the history included', j.changes, 'change'],
        ['read', 'Read for the bootstrap: the compacted topics, one record per key', j.read, 'record'],
        ['cur', 'Current records that match the subscription', j.current, 'record']].forEach(([cls, text, v, unit]) => {
        const r = el('div', 'cmprow ' + cls);
        r.appendChild(el('span', null, text));
        r.appendChild(el('b', null, counted(v, unit)));
        const tr = el('div', 'track');
        const i = el('i');
        i.style.width = ((100 * (v || 0)) / full).toFixed(2) + '%';
        tr.appendChild(i);
        r.appendChild(tr);
        cmp.appendChild(r);
      });
      box.appendChild(cmp);
      box.appendChild(el('p', 'hint', 'The bootstrap took ' + j.seconds + ' s.'));
    }
    if (ns) {
      const ls = el('div', 'livesubs');
      ls.appendChild(el('div', 'ph', 'Live on'));
      ns.subscriptions.forEach((x) => ls.appendChild(subSpans(x)));
      ls.appendChild(el('p', 'hint', counted(ns.received, 'live change') + ' received since the onboarding.'));
      box.appendChild(ls);
    }
  }

  // ---------- step 6: retention ----------
  function retentionText(cfg) {
    if (!cfg) return '-';
    const r = String(cfg['retention.ms'] || '');
    if (r.startsWith('-1')) return 'forever';
    return r ? r.replace(' (default)', '') + ' ms' : '-';
  }

  function renderRetention() {
    const k = state.kafka['mdm.changes.v1'];
    const first = k && k.first_ts ? new Date(k.first_ts).toISOString() : null;
    facts($('retentionFacts'), [
      [k ? n(k.records) : '-', 'changes in the log'],
      [first ? day(first) : '-', 'earliest change'],
      [retentionText(k && k.config), 'retention (retention.ms)'],
      [k && k.config ? String(k.config['cleanup.policy'] || '-').replace(' (default)', '') : '-', 'cleanup.policy'],
    ]);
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
        d.title = m + ': ' + counted(v, 'change');
        const bar = el('i', m === thisMonth ? 'live' : '');
        bar.style.height = ((100 * v) / max).toFixed(1) + '%';
        d.appendChild(bar);
        if (i % 3 === 0) d.appendChild(el('em', null, m));
        box.appendChild(d);
      });
    } catch (e) { /* the lake may not answer yet */ }
  }

  // ---------- step 8: compaction ----------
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
    const my = ++inspectReq;
    const gen = viewGen;
    const box = $('inspect');
    clear(box);
    box.appendChild(el('div', 'empty', 'Reading ' + id + '...'));
    try {
      const r = await fetch('/api/material/' + encodeURIComponent(id));
      const j = await r.json();
      if (my !== inspectReq || gen !== viewGen) return;   // a newer one, or a reset
      clear(box);
      if (j.error || j.detail) { box.appendChild(el('div', 'err', j.error || j.detail)); return; }
      markDone('compaction');
      if (!j.latest) { box.appendChild(el('div', 'empty', id + ' is not in the compacted topic.')); return; }
      box.appendChild(el('div', 'hint', 'Latest value from the compacted topic (' + counted(j.compacted.records, 'record') + ' read in ' + j.compacted.seconds + ' s):'));
      const dl = el('dl', 'kv');
      ['version', 'action', 'name', 'type', 'group', 'status', 'list_price', 'changed_at', 'changed_by'].forEach((f) => {
        dl.appendChild(el('dt', null, f));
        dl.appendChild(el('dd', null, j.latest[f]));
      });
      box.appendChild(dl);
      box.appendChild(el('div', 'hint', 'Every version, from the Delta table:'));
      box.appendChild(resultTable(j.history.columns, j.history.rows));
    } catch (e) {
      if (my !== inspectReq || gen !== viewGen) return;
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

  // ---------- step 7: Delta ----------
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

  function buildQueries(acts) {
    Object.entries(meta.queries).forEach(([id, q]) => {
      const inputs = {};
      (q.params || []).forEach((p) => {
        const i = el('input', 'qparam');
        i.type = p === 'as_of' ? 'date' : 'text';
        i.value = p === 'as_of' ? new Date(Date.now() - 365 * 86400e3).toISOString().slice(0, 10) : 'M-100001';
        const what = p === 'as_of' ? 'Catalog as of this date' : p === 'material_id' ? 'Material id' : p;
        i.setAttribute('aria-label', what);
        i.title = what;
        if (i.type === 'text') i.placeholder = 'M-100001';
        inputs[p] = i;
      });
      acts.appendChild(button(q.title, 'ghost', () => runQuery(id, Object.fromEntries(Object.entries(inputs).map(([k, i]) => [k, i.value])))));
      Object.values(inputs).forEach((i) => acts.appendChild(i));
    });
  }

  function resetQuery() {
    $('sql').hidden = true;
    clear($('result').querySelector('thead'));
    clear($('result').querySelector('tbody'));
    $('resultEmpty').hidden = false;
    $('resultEmpty').classList.remove('bad');
    $('resultEmpty').textContent = 'Pick a query.';
  }

  async function runQuery(id, params) {
    const my = ++queryReq;
    const gen = viewGen;
    const sql = $('sql');
    const t = $('result');
    const empty = $('resultEmpty');
    empty.hidden = false;
    empty.classList.remove('bad');
    empty.textContent = 'Running...';
    const t0 = performance.now();
    try {
      const res = await post('/api/query/' + id, params || {});
      if (my !== queryReq || gen !== viewGen) return;   // a newer one, or a reset
      if (res.error) throw new Error(res.error);
      markDone('analytics');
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
      empty.textContent = counted(res.rows.length, 'row') + ' in ' + Math.round(performance.now() - t0) + ' ms';
    } catch (e) {
      if (my !== queryReq || gen !== viewGen) return;
      resetQuery();   // (not the result of an earlier query under the error)
      empty.classList.add('bad');
      empty.textContent = 'Query failed: ' + e.message;
    }
  }

  // ---------- step 2: bandwidth ----------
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
    if (bootId === null) {
      bootId = boot;
      restore();
      markSteps();
    }
    if (boot === bootId) return true;
    if (!reloading) { reloading = true; location.reload(); }
    return false;
  }

  let logLive = false;
  function connect() {
    const es = new EventSource('/api/events');
    es.addEventListener('state', (e) => {
      if (!sameBoot(e)) return;
      state = JSON.parse(e.data);
      renderState();
      // the backlog of the log came before the first state: only what
      // follows is read out
      if (!logLive) {
        logLive = true;
        setTimeout(() => $('log').setAttribute('aria-live', 'polite'), 1000);
      }
    });
    es.addEventListener('items', (e) => {
      if (!sameBoot(e)) return;
      onItems(JSON.parse(e.data));
    });
    es.onerror = () => {
      const c = $('conn');
      c.className = 'conn';
      setText(c.querySelector('span'), 'reconnecting');
      // step 1 must not stay green while the app does not answer
      const first = $('checks').firstChild;
      if (first) { first.className = ''; first.lastChild.textContent = 'Solace VPN: no answer from the app, reconnecting'; }
      const badge = $('readyBadge');
      setText(badge, 'no answer');
      badge.className = 'badge bad';
      $('checks').closest('.card').classList.add('notyet');
      // A failed reconnect (the app restarted: 502/503 from the ingress)
      // closes the stream for good: load the page afresh once it answers.
      if (es.readyState === EventSource.CLOSED && !reloading) {
        reloading = true;
        setTimeout(() => loadMeta().then(() => location.reload()), 2000);
      }
    };
  }

  async function loadMeta() {
    for (;;) {
      try {
        const r = await fetch('/api/meta');
        if (r.ok) return await r.json();
      } catch (e) { /* the app is starting or restarting */ }
      await new Promise((res) => setTimeout(res, 2000));
    }
  }

  // "Reset demo" asks once more before it acts (within 4 s; a double
  // click is one click)
  let armTimer = 0;
  let armedAt = 0;
  function disarm(text) {
    const b = $('btnResetDemo');
    clearTimeout(armTimer);
    b.classList.remove('armed');
    b.textContent = text || 'Reset demo';
  }

  async function init() {
    meta = await loadMeta();
    resolveColors();
    buildTabs();
    buildHeads();
    buildRows();
    buildNisshi();
    buildChips();
    buildTimeline();
    // (used while tab 2 is open, these show step 2 as well)
    const step2 = () => { if (active === 'publish') markDone('publish'); };
    let liveClick = -1e9;
    $('btnLive').addEventListener('click', () => {
      if (resetting) return;
      const t = performance.now();
      if (t - liveClick < 500) return;   // the second click of a double click
      liveClick = t;
      const on = state && state.traffic > 0;
      post('/api/cmd/traffic', { rate: on ? 0 : Number($('liveRate').value) })
        .then(() => { if (!on) step2(); })
        .catch((e) => logLocal('Error: ' + e.message));
    });
    $('liveRate').addEventListener('change', () => {
      if (state && state.traffic > 0 && !resetting) post('/api/cmd/traffic', { rate: Number($('liveRate').value) }).catch((e) => logLocal('Error: ' + e.message));
    });
    // (each click publishes: a second one neither undoes the first nor
    // fails as a repeat)
    $('btnBurst').addEventListener('click', () => {
      if (resetting) return;
      burst(20).then(step2).catch((e) => logLocal('Error: ' + e.message));
    });
    $('btnResetDemo').addEventListener('click', async () => {
      const b = $('btnResetDemo');
      if (b.getAttribute('aria-disabled') === 'true') return;
      if (!b.classList.contains('armed')) {
        b.classList.add('armed');
        b.textContent = 'Confirm?';
        armedAt = performance.now();
        clearTimeout(armTimer);
        armTimer = setTimeout(() => disarm(), 4000);
        return;
      }
      if (performance.now() - armedAt < 500) return;   // the second click of a double click
      disarm('Resetting...');
      busy(b, true);
      // (the server refuses the other commands meanwhile: live data
      // started now would keep the reset from ever getting quiet)
      resetting = true;
      document.body.classList.add('resetting');
      let failed = false;
      let j = null;
      try { j = await post('/api/cmd/reset-demo'); } catch (e) { failed = true; logLocal('Reset failed: ' + e.message); }
      finally {
        resetting = false;
        document.body.classList.remove('resetting');
        busy(b, false);
        disarm(failed ? 'Refused' : '');
        if (failed) armTimer = setTimeout(() => disarm(), 2500);
      }
      // applied at once: what is clicked after this answer (a burst, a
      // step mark) must not be undone by the state that carries the reset
      if (j && typeof j.reset_seq === 'number' && j.reset_seq > resetSeen) applyReset(j.reset_seq, haveState);
    });
    $('btnCustom').addEventListener('click', () => subscribeOwn($('customTopic').value.trim()));
    $('customTopic').addEventListener('keydown', (e) => { if (e.key === 'Enter') subscribeOwn($('customTopic').value.trim()); });
    ['vChanges', 'vSize', 'vSystems'].forEach((id) => $(id).addEventListener('input', () => state && renderValue()));
    document.addEventListener('keydown', (e) => {
      if (e.altKey || e.ctrlKey || e.metaKey) return;
      const t = e.target;
      if (t && (t.tagName === 'INPUT' || t.tagName === 'SELECT' || t.tagName === 'TEXTAREA' || t.isContentEditable)) return;
      const i = '2345678'.indexOf(e.key);
      if (i >= 0 && e.key.length === 1 && STEP_IDS[i] !== active) {
        e.preventDefault();
        // the focus follows from a tab (the arrow keys go on from there)
        // and from a panel (it would vanish with it)
        selectTab(STEP_IDS[i], !!(t && t.closest && t.closest('[role=tab], .panel')));
      }
    });
    $('stream').addEventListener('keydown', streamKeys);
    window.addEventListener('hashchange', () => selectTab(location.hash.slice(1)));
    document.addEventListener('visibilitychange', () => { if (document.hidden) flush(); });
    window.addEventListener('resize', () => requestAnimationFrame(layout));
    // a card grows or shrinks (a wrapped line, a font that loads late): the
    // wires follow; the page head is sticky (and grows when it wraps): what
    // gets the focus scrolls clear of it
    const top = document.querySelector('.top');
    sizeObs = new ResizeObserver(() => {
      document.documentElement.style.scrollPaddingTop = (top.offsetHeight + 6) + 'px';
      layout();
    });
    [top].concat(['env', 'consumers', 'node-broker', 'node-nisshi', 'node-hub'].map($)).forEach((e) => sizeObs.observe(e));
    showAnatomy();
    selectTab(location.hash.slice(1));
    layout();
    connect();
  }

  init();
})();
