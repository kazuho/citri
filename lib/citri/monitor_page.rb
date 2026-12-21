module Citri
  # Self-contained HTML monitor page (inline CSS, vanilla JS, no external assets).
  # Served verbatim at GET /monitor; polls the JSON /metrics?all_requests=true.
  # Mirrors the Svelte monitor page in deps/llama.cpp ui/apps/chat.
  module MonitorPage
    def self.monitor_page
      <<~HTML
        <!DOCTYPE html>
        <html lang="en" data-theme="dark">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Citri Monitor</title>
        <style>
          :root, html[data-theme="dark"] {
            --bg: #0f1115; --fg: #e6e6e6; --muted: #9aa0a6; --card: #181b21;
            --border: #2a2e36; --info: #4f8cff; --success: #4caf7d; --danger: #e5534b;
            --warning: #ffb347; --juice: oklch(0.82 0.17 95);
          }
          html[data-theme="light"] {
            --bg: #f7f8fa; --fg: #1a1d23; --muted: #5f6670; --card: #ffffff;
            --border: #d8dce3; --info: #2461d9; --success: #1e7e4d; --danger: #c0392b;
            --warning: #b06e00;
          }
          * { box-sizing: border-box; }
          body { margin: 0; background: var(--bg); color: var(--fg);
                 font: 14px/1.5 system-ui, -apple-system, sans-serif; }
          main { max-width: 1200px; margin: 0 auto; padding: 24px 20px; display: flex;
                 flex-direction: column; gap: 20px; }
          .head { display: flex; align-items: flex-start; gap: 12px; }
          .head h1 { font-size: 20px; margin: 0; }
          .head p { margin: 2px 0 0; color: var(--muted); font-size: 12px; }
          .badge { margin-left: auto; padding: 2px 10px; border-radius: 999px;
                   font-size: 12px; font-weight: 600; }
          .badge.warning { background: var(--warning); color: #000; }
          .badge.success { background: var(--success); color: #fff; }
          .badge.danger { background: var(--danger); color: #fff; }
          .badge.secondary { background: var(--border); color: var(--fg); }
          .grid { display: grid; gap: 12px; }
          .cards { grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); }
          .pair { grid-template-columns: 1fr; }
          @media (min-width: 900px) { .pair { grid-template-columns: 1fr 1fr; } }
          .card { background: var(--card); border: 1px solid var(--border);
                  border-radius: 12px; padding: 14px; }
          .card h2 { font-size: 13px; margin: 0 0 10px; }
          .card .label { color: var(--muted); font-size: 12px; }
          .card .value { font-weight: 600; margin-top: 2px; overflow: hidden;
                         text-overflow: ellipsis; white-space: nowrap; }
          .card .value.wrap { white-space: normal; }
          .wip-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; }
          .wip-head h2 { margin: 0; }
          .wip-head label { display: flex; align-items: center; gap: 6px;
                            color: var(--muted); font-size: 12px; cursor: pointer; }
          .wip-body { display: flex; gap: 16px; align-items: center; }
          .citri-col { display: flex; flex-direction: column; align-items: center; gap: 4px; flex-shrink: 0; }
          .tok { font-weight: 600; font-variant-numeric: tabular-nums; min-width: 7ch; text-align: center; }
          .tok small { color: var(--muted); font-weight: 400; }
          .wip-stats { flex: 1; min-width: 0; display: flex; flex-direction: column;
                       gap: 8px; text-align: right; font-size: 13px; }
          .wip-row { display: flex; align-items: center; gap: 8px; justify-content: flex-end; }
          .wip-row.muted { color: var(--muted); }
          .dot { width: 8px; height: 8px; border-radius: 999px; background: var(--muted);
                 transition: background 400ms; }
          .phase { font-weight: 600; }
          .num { font-variant-numeric: tabular-nums; }
          .fg-info { color: var(--info); font-weight: 600; }
          .fg-success { color: var(--success); font-weight: 600; }
          .fg-danger { color: var(--danger); }
          .cum-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; font-size: 13px; }
          .cum-grid div { display: flex; flex-direction: column; }
          .cum-grid .label { font-size: 12px; }
          .cum-total { font-size: 22px; font-weight: 700; font-variant-numeric: tabular-nums; margin-bottom: 10px; }
          .citri-juice { transition: transform 300ms; }
          .citri-leaf { transition: fill 400ms; }
          .citri-drop { animation: citri-fall var(--drop-dur, 1.5s) ease-in infinite;
                         animation-play-state: var(--drop-state, running); }
          @keyframes citri-fall {
            0% { transform: translateY(0); opacity: 0; }
            15% { opacity: 1; }
            80% { opacity: 1; }
            100% { transform: translateY(20px); opacity: 0; }
          }
          @media (prefers-reduced-motion: reduce) {
            .citri-juice, .citri-leaf { transition: none; }
            .citri-drop { animation: none; opacity: 0.6; }
          }
          .logs h2 { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
          .logs select, .logs input { font: inherit; font-size: 12px; background: var(--bg);
                  color: var(--fg); border: 1px solid var(--border); border-radius: 6px; padding: 3px 6px; }
          .log-counts { color: var(--muted); font-size: 12px; margin: 0 0 8px; }
          .log-row { display: flex; gap: 12px; padding: 4px 0; font-size: 12px; align-items: baseline; }
          .log-row .muted { color: var(--muted); }
          .log-row .warn { color: var(--danger); word-break: break-word; min-width: 0; }
          table { width: 100%; border-collapse: collapse; }
          th, td { text-align: left; padding: 8px 12px; border-bottom: 1px solid var(--border); }
          th { color: var(--muted); font-size: 12px; }
          td.right, th.right { text-align: right; font-variant-numeric: tabular-nums; }
          td code { background: var(--border); border-radius: 4px; padding: 1px 5px; font-size: 12px; }
          .cause { display: block; color: var(--muted); font-size: 11px; }
          .foot { display: flex; justify-content: space-between; color: var(--muted); font-size: 12px; }
          button#theme { background: var(--card); color: var(--fg);
                         border: 1px solid var(--border); border-radius: 6px;
                         padding: 6px 12px; cursor: pointer; }
        </style>
        </head>
        <body>
        <main>
          <div class="head">
            <div>
              <h1>Monitor</h1>
              <p>Live engine state and recent requests, polled every 2 seconds.</p>
            </div>
            <button id="theme" type="button">Theme</button>
            <span class="badge success" id="state">unknown</span>
          </div>
          <section class="grid cards" id="cards">
            <div class="card"><div class="label">Model</div><div class="value" id="model">&mdash;</div></div>
            <div class="card"><div class="label">Requests kept</div><div class="value" id="requests-kept">&mdash;</div></div>
            <div class="card"><div class="label">Wall time</div><div class="value wrap" id="wall">&mdash;</div></div>
            <div class="card"><div class="label">Cold cache</div><div class="value" id="cold">&mdash;</div></div>
            <div class="card"><div class="label">Decode mean</div><div class="value" id="decode-mean">&mdash;</div></div>
            <div class="card"><div class="label">Decode p95</div><div class="value" id="decode-p95">&mdash;</div></div>
            <div class="card"><div class="label">Prompt tok/s</div><div class="value wrap" id="prompt">&mdash;</div></div>
          </section>
          <section class="grid pair" id="panels" hidden>
            <div class="card">
              <div class="wip-head">
                <h2>Work in progress</h2>
                <label><input type="checkbox" id="drops" checked> Juice drops</label>
              </div>
              <div class="wip-body">
                <div class="citri-col">
                  <svg viewBox="0 0 133 126" width="130" height="123" fill="none" role="img" aria-label="idle" id="citri-svg">
                    <defs>
                      <clipPath id="citri-juice-clip">
                        <path d="M 6 54 C 3.5 46 10.9 38 20.8 35 C 25.7 27 38.1 22 50.4 22 C 56.6 17 71.4 17 77.5 22 C 89.9 20 102.2 25 109.7 32 C 120.7 37 125.7 47 122 55 C 126.9 62 119.5 72 110.9 77 C 103.5 84 91.1 89 77.5 88 C 68.9 94 52.9 92 45.5 86 C 33.1 86 19.6 79 17.1 71 C 7.2 67 4.8 60 6 54 Z" />
                      </clipPath>
                    </defs>
                    <!-- static clip: the juice rect translates inside it, it never spills out -->
                    <g clip-path="url(#citri-juice-clip)">
                      <rect x="0" y="17" width="133" height="77" fill="var(--juice)" class="citri-juice" id="juice" />
                    </g>
                    <path d="M 6 54 C 3.5 46 10.9 38 20.8 35 C 25.7 27 38.1 22 50.4 22 C 56.6 17 71.4 17 77.5 22 C 89.9 20 102.2 25 109.7 32 C 120.7 37 125.7 47 122 55 C 126.9 62 119.5 72 110.9 77 C 103.5 84 91.1 89 77.5 88 C 68.9 94 52.9 92 45.5 86 C 33.1 86 19.6 79 17.1 71 C 7.2 67 4.8 60 6 54 Z"
                          stroke="currentColor" stroke-opacity="0.25" stroke-width="2" />
                    <path d="M 62 20 C 56 9 44 4 33 6 C 37 16 49 21 62 20 Z" fill="var(--muted)" class="citri-leaf" id="leaf" />
                    <g id="drops-group" style="--drop-dur: 1.5s; --drop-state: paused;">
                      <circle class="citri-drop" cx="25" cy="98" r="3" fill="var(--juice)" style="animation-delay: 0s;" />
                      <circle class="citri-drop" cx="48" cy="98" r="2.5" fill="var(--juice)" style="animation-delay: 0.45s;" />
                      <circle class="citri-drop" cx="70" cy="98" r="3" fill="var(--juice)" style="animation-delay: 0.9s;" />
                      <circle class="citri-drop" cx="92" cy="98" r="2.5" fill="var(--juice)" style="animation-delay: 1.3s;" />
                      <circle class="citri-drop" cx="110" cy="98" r="3" fill="var(--juice)" style="animation-delay: 1.7s;" />
                    </g>
                  </svg>
                  <div class="tok"><span id="live-tok">0.0</span> <small>tok/s</small></div>
                </div>
                <div class="wip-stats">
                  <div class="wip-row">
                    <span class="dot" id="dot-read"></span>
                    <span class="dot" id="dot-gen"></span>
                    <span aria-live="polite"><span class="badge success" id="badge">idle</span></span>
                    <span class="phase" id="phase">idle</span>
                  </div>
                  <div class="wip-row">
                    <span class="num" id="prefill-tokens">0 / 0 tokens</span>
                    <span class="muted" id="prefill-pct">0%</span>
                    <span class="fg-info">prefill</span>
                  </div>
                  <div class="wip-row">
                    <span class="num" id="decode-tokens">0 / &mdash; tokens</span>
                    <span class="muted" id="decode-pct">0%</span>
                    <span class="fg-success">decode</span>
                  </div>
                  <div class="wip-row muted">
                    <span class="num" id="context-tokens">0 / 0 context</span>
                  </div>
                </div>
              </div>
            </div>
            <div class="card">
              <h2>Cumulative tokens</h2>
              <div class="cum-total" id="cum-total">&mdash;</div>
              <div class="cum-grid">
                <div><span class="label">Prefilled</span><span class="value num" id="cum-prefilled">&mdash;</span></div>
                <div><span class="label">Cached</span><span class="value num" id="cum-cached">&mdash;</span></div>
                <div><span class="label">Decoded</span><span class="value num" id="cum-decoded">&mdash;</span></div>
                <div><span class="label">Cache usage</span><span class="value num" id="cum-usage">&mdash;</span></div>
              </div>
            </div>
          </section>
          <section class="card logs">
            <h2>Recent activity
              <select id="log-filter">
                <option value="">All</option>
                <option value="error">Errors</option>
                <option value="disconnect">Disconnects</option>
                <option value="rejected">Rejected</option>
              </select>
              <input id="log-search" type="search" placeholder="id or message...">
              <span class="log-counts" id="log-counts" style="margin-left: auto;"></span>
            </h2>
            <div id="logs-list"><p>No log entries.</p></div>
          </section>
          <section class="card" style="padding: 0; overflow-x: auto;">
            <table>
              <thead><tr><th>id</th><th>conv</th><th>key</th><th>time</th><th>finish</th><th class="right">prompt</th><th class="right">cached</th><th class="right">output</th><th class="right">prefill tok/s</th><th class="right">tok/s</th><th class="right">wall s</th></tr></thead>
              <tbody id="requests"></tbody>
            </table>
          </section>
          <div class="foot">
            <span>Updated <span id="updated">&mdash;</span></span>
            <span>Auto-refresh every 2 s</span>
          </div>
        </main>
        <script>
        const $ = (id) => document.getElementById(id);
        const NOTEWORTHY = ['error', 'disconnect', 'rejected'];
        const DROPS_KEY = 'citri-monitor.drops.enabled';
        let lastData = null;
        let lastUpdated = '';
        let dropDur = 1.5;
        let dropTargetDur = 1.5;

        function applyTheme(theme) {
          document.documentElement.dataset.theme = theme;
          localStorage.setItem('citri-monitor-theme', theme);
        }
        $('theme').addEventListener('click', () => {
          const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
          applyTheme(next);
        });
        applyTheme(localStorage.getItem('citri-monitor-theme') === 'light' ? 'light' : 'dark');

        let dropsEnabled = localStorage.getItem(DROPS_KEY) !== 'false';
        $('drops').checked = dropsEnabled;
        $('drops').addEventListener('change', (e) => {
          dropsEnabled = e.target.checked;
          localStorage.setItem(DROPS_KEY, dropsEnabled ? 'true' : 'false');
          renderProgress(lastData);
        });

        // Lerp the displayed drop duration toward the target so poll jumps stay smooth.
        (function tick() {
          dropDur += (dropTargetDur - dropDur) * 0.2;
          $('drops-group').style.setProperty('--drop-dur', dropDur.toFixed(3) + 's');
          requestAnimationFrame(tick);
        })();

        const fmt = (n, digits = 1) => (n === null || n === undefined || !isFinite(n))
          ? '\u2014' : Number(n).toFixed(digits);
        const fmtCount = (n) => {
          if (!isFinite(n)) return '\u2014';
          if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
          if (n >= 1000) return (n / 1000).toFixed(1) + 'K';
          return String(n);
        };
        const timeLabel = (epoch) => epoch ? new Date(epoch * 1000).toLocaleTimeString() : '\u2014';
        const agg = (a, key) => (a && a.n > 0) ? fmt(a[key]) : '\u2014';
        const trunc = (s, n = 16) => (s === null || s === undefined || s === '') ? '\u2014'
          : (s.length > n ? s.slice(0, n) + '\u2026' : s);

        // requests are newest-first; idx is the position in that list.
        // Keyless clients (no prompt_cache_key, no conversation id) reuse the live session via
        // pure prefix matching, so compare against the time-previous request that used the
        // same cache session (cache_session is the PromptCache slot id).
        // A cached=0 with a warm predecessor means the prompt prefix diverged; otherwise cold start.
        function coldCause(r, requests, idx) {
          if (r.cached_tokens > 0) return '';
          if (r.cache_key === null) {
            const prev = requests.slice(idx + 1).find((p) => p.cache_session === r.cache_session);
            return (prev && prev.cached_tokens > 0) ? 'prefix diverged' : 'cold start';
          }
          const prev = requests.find((p) => p.id !== r.id && p.cache_key === r.cache_key);
          if (prev && prev.cached_tokens > 0) return 'prefix diverged';
          return 'key changed';
        }

        const finishVariant = (finish) =>
          finish === 'error' || finish === 'rejected' ? 'danger' :
          finish === 'disconnect' ? 'warning' :
          finish === 'stop' ? 'success' : 'secondary';

        function badge(el, variant, text) {
          el.className = 'badge ' + variant;
          el.textContent = text;
        }

        function progressOf(data) {
          if (!data) return null;
          const live = data.live;
          const isReading = live.state === 'reading';
          const isGenerating = live.state === 'generating';
          const readPct = isReading && live.prompt_total > 0
            ? Math.round((live.prompt_processed / live.prompt_total) * 100)
            : isGenerating ? 100 : 0;
          const genPct = isGenerating && live.max_output_tokens
            ? Math.round((live.generated / live.max_output_tokens) * 100)
            : 0;
          return {isReading, isGenerating, readPct, genPct, live};
        }

        function renderProgress(data) {
          const p = progressOf(data);
          $('panels').hidden = !p;
          if (!p) return;
          const live = p.live;
          const juicePct = p.isReading ? p.readPct : p.isGenerating ? p.genPct : 0;
          $('juice').style.transform = 'translateY(' + (77 * (1 - juicePct / 100)) + 'px)';
          $('leaf').setAttribute('fill', p.isReading ? 'var(--info)' : p.isGenerating ? 'var(--success)' : 'var(--muted)');
          $('dot-read').style.background = p.isReading ? 'var(--info)' : 'var(--muted)';
          $('dot-gen').style.background = p.isGenerating ? 'var(--success)' : 'var(--muted)';
          badge($('badge'), live.busy ? 'warning' : 'success', live.busy ? 'busy' : 'idle');
          $('phase').textContent = live.phase ?? live.state;
          $('citri-svg').setAttribute('aria-label',
            (p.isReading ? 'prefill' : p.isGenerating ? 'decode' : 'idle') + ' ' + juicePct + '%, ' + fmt(live.tok_s, 1) + ' tok/s');
          $('live-tok').textContent = fmt(live.tok_s, 1);
          $('prefill-tokens').textContent = (live.prompt_processed ?? 0).toLocaleString() + ' / ' +
            (live.prompt_total ?? live.prompt_tokens ?? 0).toLocaleString() + ' tokens';
          $('prefill-pct').textContent = p.readPct + '%';
          $('decode-tokens').textContent = (live.generated ?? 0).toLocaleString() + ' / ' +
            (live.max_output_tokens ? live.max_output_tokens.toLocaleString() : '\u2014') + ' tokens';
          $('decode-pct').textContent = p.genPct + '%';
          $('context-tokens').textContent = (live.prompt_tokens ?? 0).toLocaleString() + ' / ' +
            ((data.engine && data.engine.max_context) || 0).toLocaleString() + ' context';
          // Drop speed follows the phase mean (stable), not the live tok/s (jumps).
          const stats = data.stats || {};
          const mean = p.isReading ? (stats.prompt_tok_s && stats.prompt_tok_s.mean) || 0
            : p.isGenerating ? (stats.decode_tok_s && stats.decode_tok_s.mean) || 0 : 0;
          dropTargetDur = mean > 0 ? Math.min(2.5, Math.max(1.0, 300 / mean)) : 1.5;
          const active = dropsEnabled && (p.isReading || p.isGenerating);
          $('drops-group').style.setProperty('--drop-state', active ? 'running' : 'paused');
          $('drops-group').style.visibility = dropsEnabled && (p.isReading || p.isGenerating) ? 'visible' : 'hidden';
        }

        function renderTotals(data) {
          const t = data.totals || {};
          $('cum-total').textContent = fmtCount((t.prompt_tokens || 0) + (t.output_tokens || 0));
          $('cum-prefilled').textContent = fmtCount((t.prompt_tokens || 0) - (t.cached_tokens || 0));
          $('cum-cached').textContent = fmtCount(t.cached_tokens || 0);
          $('cum-decoded').textContent = fmtCount(t.output_tokens || 0);
          $('cum-usage').textContent = (t.prompt_tokens || 0) > 0
            ? (((t.cached_tokens || 0) / t.prompt_tokens) * 100).toFixed(1) + '%'
            : '\u2014';
        }

        function renderLogs(data) {
          const counts = data.finish_counts || {};
          $('log-counts').textContent = NOTEWORTHY
            .map((k) => `${k} ${counts[k] || 0}`).join(' \u00b7 ');
          const kind = $('log-filter').value;
          const q = $('log-search').value.trim().toLowerCase();
          const all = (data.requests || []).filter((r) => NOTEWORTHY.includes(r.finish));
          const entries = all.filter((r) =>
            (!kind || r.finish === kind) &&
            (!q || (r.id || '').toLowerCase().includes(q) ||
             (r.error_message || '').toLowerCase().includes(q))).slice(0, 20);
          const box = $('logs-list');
          box.textContent = '';
          if (!entries.length) {
            const p = document.createElement('p');
            p.textContent = 'No log entries.';
            box.append(p);
          } else {
            entries.forEach((r) => {
              const row = document.createElement('div');
              row.className = 'log-row';
              const time = document.createElement('span');
              time.className = 'muted num';
              time.textContent = timeLabel(r.time);
              const kindSpan = document.createElement('span');
              badge(kindSpan, finishVariant(r.finish), r.finish);
              const id = document.createElement('span');
              id.className = 'muted';
              id.title = r.id;
              id.textContent = r.id;
              const msg = document.createElement('span');
              msg.className = 'warn';
              msg.textContent = r.error_message || '(no message)';
              row.append(time, kindSpan, id, msg);
              box.append(row);
            });
          }
        }

        function renderRequests(data) {
          const requests = (data.requests || []).slice(0, 100);
          const tbody = $('requests');
          tbody.textContent = '';
            requests.forEach((r, idx) => {
            const row = document.createElement('tr');
            const cells = [];
            for (let i = 0; i < 11; i += 1) {
              const td = document.createElement('td');
              if (i >= 5) td.className = 'right';
              cells.push(td);
            }
            const code = document.createElement('code');
            code.title = r.id;
            code.textContent = (r.id || '').replace(/^chatcmpl-/, '').slice(0, 12);
            cells[0].append(code);
            const conv = document.createElement('code');
            conv.title = r.conversation_id || '';
            conv.textContent = trunc(r.conversation_id);
            cells[1].append(conv);
            const key = document.createElement('code');
            key.title = r.cache_key || (r.cache_session != null ? 'slot #' + r.cache_session : '');
            key.textContent = r.cache_key === null && r.cache_session != null
              ? 'slot #' + r.cache_session : trunc(r.cache_key);
            cells[2].append(key);
            cells[3].textContent = timeLabel(r.time);
            badge(cells[4], finishVariant(r.finish), r.finish);
            cells[5].textContent = r.prompt_tokens;
            if (r.cached_tokens === 0) {
              const zero = document.createElement('span');
              zero.className = 'fg-danger';
              zero.setAttribute('aria-label', '0 tokens cached, full re-read');
              zero.textContent = r.cached_tokens;
              const cause = document.createElement('span');
              cause.className = 'cause';
              cause.textContent = coldCause(r, requests, idx);
              cells[6].append(zero, cause);
            } else {
              cells[6].textContent = r.cached_tokens;
            }
            cells[7].textContent = r.output_tokens;
            cells[8].textContent = fmt(r.prefill_tok_s, 1);
            cells[8].className = 'right fg-info';
            cells[9].textContent = fmt(r.decode_tok_s, 1);
            cells[9].className = 'right fg-success';
            cells[10].textContent = fmt(r.duration_s, 2);
            row.append(...cells);
            tbody.append(row);
          });
        }

        async function poll() {
          try {
            const res = await fetch('/metrics?all_requests=true');
            const data = await res.json();
            lastData = data;
            lastUpdated = new Date().toLocaleTimeString();
            $('updated').textContent = lastUpdated;
            $('model').textContent = data.engine ? data.engine.model : '\u2014';
            const state = $('state');
            state.textContent = data.live ? data.live.state : 'unknown';
            badge(state, data.live && data.live.busy ? 'warning' : 'success', data.live ? data.live.state : 'unknown');
            $('requests-kept').textContent = data.requests_kept ?? '\u2014';
            const requests = data.requests || [];
            const newest = requests[0];
            const stats = data.stats || {};
            $('wall').textContent = 'mean ' + agg(stats.wall_s, 'mean') + ' s \u00b7 last ' +
              (newest ? fmt(newest.duration_s, 2) : '\u2014') + ' s';
            $('cold').textContent = String(requests.filter((r) => !r.cached_tokens).length);
            $('decode-mean').textContent = agg(stats.decode_tok_s, 'mean') + ' tok/s';
            $('decode-p95').textContent = agg(stats.decode_tok_s, 'p95') + ' tok/s';
            $('prompt').textContent = 'mean ' + agg(stats.prompt_tok_s, 'mean') + ' \u00b7 last ' +
              (newest ? fmt(newest.prefill_tok_s, 1) : '\u2014');
            renderProgress(data);
            renderTotals(data);
            renderLogs(data);
            renderRequests(data);
          } catch (e) { /* keep the previous snapshot on poll failures */ }
        }
        $('log-filter').addEventListener('change', () => { if (lastData) renderLogs(lastData); });
        $('log-search').addEventListener('input', () => { if (lastData) renderLogs(lastData); });
        poll();
        setInterval(poll, 2000);
        </script>
        </body>
        </html>
      HTML
    end
  end
end
