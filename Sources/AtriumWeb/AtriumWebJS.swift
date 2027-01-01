import Foundation

public extension AtriumWebAssets {
    static let appJS = #"""
(() => {
  'use strict';

  // Progressive enhancement fallback for browsers without native <input type="checkbox" switch>
  if (!('switch' in HTMLInputElement.prototype)) {
    document.documentElement.classList.add('switch-fallback');
  }

  // Progressive enhancement light-dismiss fallback for browsers without <dialog closedby>
  if (!('closedBy' in HTMLDialogElement.prototype)) {
    const outside = (e, dialog) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    for (const dialog of document.querySelectorAll('dialog[closedby="any"]')) {
      let pressedOutside = false;
      dialog.addEventListener('pointerdown', (e) => { pressedOutside = outside(e, dialog); });
      dialog.addEventListener('pointerup', (e) => {
        if (pressedOutside && outside(e, dialog)) dialog.close();
      });
    }
  }

  const state = {
    tab: 'overview',
    snapshot: null,
    logs: [],
    selectedPluginID: null,
    pluginDrafts: {},        // { [pluginID]: { settings: {...}, secrets: {...}, childName, childPort, dirty } }
    settingsDraft: null,
    accSearch: '',
    accPlugin: 'All',
    accGroup: true,
    logSearch: '',
    logLevel: 'info',
    logSource: 'All',
    logAutoScroll: true,
    cameraCacheBust: {},
    banner: null,
    eventSource: null,
  };

  const LEVEL_ORDER = { debug: 0, info: 1, warning: 2, error: 3 };
  const TAB_TITLES = {
    overview: 'Overview',
    plugins: 'Plugins',
    bridges: 'Bridges & Pairing',
    accessories: 'Accessories',
    logs: 'Live Logs',
    settings: 'Settings',
  };

  // Safe DOM construction helper (never uses innerHTML for untrusted data)
  function el(tag, props = {}, ...children) {
    const node = document.createElement(tag);
    for (const [key, val] of Object.entries(props || {})) {
      if (val === undefined || val === null || val === false) continue;
      if (key === 'className') {
        node.className = val;
      } else if (key === 'textContent') {
        node.textContent = String(val);
      } else if (key === 'dataset' && typeof val === 'object') {
        for (const [dk, dv] of Object.entries(val)) node.dataset[dk] = String(dv);
      } else if (key.startsWith('on') && typeof val === 'function') {
        node.addEventListener(key.slice(2).toLowerCase(), val);
      } else if (val === true) {
        node.setAttribute(key, '');
        if (key in node) {
          try { node[key] = true; } catch (_) {}
        }
      } else {
        node.setAttribute(key, String(val));
        if (key === 'value' || key === 'checked') {
          try { node[key] = val; } catch (_) {}
        }
      }
    }
    for (const child of children.flat(Infinity)) {
      if (child === null || child === undefined || child === false) continue;
      if (child instanceof Node) {
        node.appendChild(child);
      } else {
        node.appendChild(document.createTextNode(String(child)));
      }
    }
    return node;
  }

  function clearNode(node) {
    while (node.firstChild) node.removeChild(node.firstChild);
  }

  // API client
  async function apiGet(path) {
    const res = await fetch(path, { cache: 'no-store' });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || data.message || `HTTP ${res.status}`);
    return data;
  }

  async function apiPost(path, body = {}) {
    const res = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(data.error || data.message || `HTTP ${res.status}`);
    return data;
  }

  function showBanner(message, isError = false) {
    const banner = document.getElementById('banner');
    const textEl = document.getElementById('banner-text');
    const copyBtn = document.getElementById('banner-copy-btn');
    const linkEl = document.getElementById('banner-link');

    banner.hidden = false;
    banner.classList.toggle('is-error', Boolean(isError));
    textEl.textContent = message;

    const urlMatch = String(message).match(/https?:\/\/[^\s)]+/);
    if (urlMatch) {
      linkEl.href = urlMatch[0];
      linkEl.hidden = false;
      copyBtn.hidden = false;
      copyBtn.onclick = () => copyText(urlMatch[0]);
    } else {
      linkEl.hidden = true;
      copyBtn.hidden = true;
    }
  }

  async function copyText(str) {
    try {
      await navigator.clipboard.writeText(str);
      showBanner('Copied to clipboard.', false);
    } catch (_) {
      showBanner('Copy failed — select and copy manually.', true);
    }
  }

  function formatDuration(seconds) {
    const total = Math.max(0, Math.floor(seconds || 0));
    const d = Math.floor(total / 86400);
    const h = Math.floor((total % 86400) / 3600);
    const m = Math.floor((total % 3600) / 60);
    if (d > 0) return `${d}d ${h}h`;
    if (h > 0) return `${h}h ${m}m`;
    if (m > 0) return `${m}m`;
    return `${total}s`;
  }

  function formatTemp(celsius, unit) {
    if (typeof celsius !== 'number' || Number.isNaN(celsius)) return '—';
    if (unit === 'celsius') return `${celsius.toFixed(1)}°C`;
    return `${(celsius * 9 / 5 + 32).toFixed(1)}°F`;
  }

  function formatLogTime(iso) {
    try {
      const d = new Date(iso);
      return d.toTimeString().slice(0, 8);
    } catch (_) {
      return '';
    }
  }

  // Native confirmation modal dialog
  function confirmAction(title, description, confirmLabel = 'Confirm') {
    return new Promise((resolve) => {
      const dialog = document.getElementById('confirm-dialog');
      document.getElementById('confirm-dialog-title').textContent = title;
      document.getElementById('confirm-dialog-desc').textContent = description;
      document.getElementById('confirm-ok-btn').textContent = confirmLabel;
      dialog.returnValue = '';
      const onClose = () => {
        dialog.removeEventListener('close', onClose);
        const accepted = dialog.returnValue === 'confirm';
        dialog.returnValue = '';
        resolve(accepted);
      };
      dialog.addEventListener('close', onClose);
      dialog.showModal();
    });
  }

  // Native QR Pairing modal dialog
  function openQRDialog(bridgeID) {
    const snap = state.snapshot;
    if (!snap) return;
    const bridge = snap.bridges.find((b) => b.id === bridgeID);
    if (!bridge) return;

    const dialog = document.getElementById('qr-dialog');
    const kindLabels = {
      mainBridge: 'HomeKit Bridge',
      childBridge: 'Child Bridge',
      matterNode: 'Matter 1.4 Device',
      standaloneCamera: 'Standalone IP Camera',
      standaloneAccessory: 'Standalone Accessory',
    };

    document.getElementById('qr-dialog-title').textContent = bridge.name;
    document.getElementById('qr-dialog-subtitle').textContent =
      `${bridge.model} • ${kindLabels[bridge.kind] || bridge.kind}`;

    const badge = document.getElementById('qr-dialog-badge');
    badge.textContent = bridge.isPaired ? 'Paired' : 'Ready to Pair';
    badge.className = `pill ${bridge.isPaired ? 'pill-green' : 'pill-blue'}`;

    const img = document.getElementById('qr-dialog-img');
    img.src = `/api/qr?bridgeId=${encodeURIComponent(bridge.id)}&t=${Date.now()}`;

    const codeEl = document.getElementById('qr-dialog-code');
    codeEl.textContent = bridge.setupCode || 'Unavailable';

    document.getElementById('qr-dialog-hint').textContent =
      bridge.kind === 'matterNode'
        ? 'Open Apple Home → + → Add Accessory and scan this Matter QR code (or enter the 11-digit setup code).'
        : 'Open Apple Home → + → Add Accessory and scan this HomeKit QR code.';

    const meta = document.getElementById('qr-dialog-meta');
    clearNode(meta);
    if (bridge.deviceID) meta.appendChild(el('span', {}, `ID: ${bridge.deviceID}`));
    if (bridge.port) meta.appendChild(el('span', {}, `Port: ${bridge.port}`));
    meta.appendChild(el('span', {}, `c#: ${bridge.configurationNumber}`));

    const copyBtn = document.getElementById('qr-copy-code-btn');
    copyBtn.hidden = !bridge.setupCode;
    copyBtn.onclick = () => copyText(bridge.setupCode);

    const resetBtn = document.getElementById('qr-reset-btn');
    resetBtn.hidden = !bridge.isPaired;
    resetBtn.onclick = async () => {
      dialog.close();
      const ok = await confirmAction(
        `Reset pairing for ${bridge.name}?`,
        'You will need to remove the old bridge from Apple Home and scan the new QR code to re-pair.',
        'Reset Pairing'
      );
      if (!ok) return;
      try {
        const res = await apiPost(`/api/bridges/${encodeURIComponent(bridge.id)}/reset-pairing`);
        showBanner(res.message || 'Pairing reset.');
        await refreshSnapshot();
      } catch (err) {
        showBanner(err.message, true);
      }
    };

    dialog.returnValue = '';
    dialog.showModal();
  }

  // Navigation & mobile drawer
  function setMobileNavOpen(open) {
    const sidebar = document.getElementById('sidebar');
    const backdrop = document.getElementById('sidebar-backdrop');
    const openBtn = document.getElementById('open-nav-btn');
    sidebar.classList.toggle('is-open', open);
    backdrop.hidden = !open;
    openBtn.setAttribute('aria-expanded', open ? 'true' : 'false');
  }

  function selectTab(tab, opts = {}) {
    if (!TAB_TITLES[tab]) tab = 'overview';
    state.tab = tab;
    if (opts.pluginID) state.selectedPluginID = opts.pluginID;
    document.title = `${TAB_TITLES[tab]} | ${state.snapshot?.hubName || 'Atrium Hub'}`;
    document.getElementById('topbar-section-label').textContent = TAB_TITLES[tab];

    for (const btn of document.querySelectorAll('.nav-item[data-tab]')) {
      if (btn.dataset.tab === tab) {
        btn.setAttribute('aria-current', 'page');
      } else {
        btn.removeAttribute('aria-current');
      }
    }
    setMobileNavOpen(false);
    renderView();
  }

  function updateChrome(snap) {
    document.getElementById('sidebar-hub-name').textContent = snap.hubName;
    document.getElementById('badge-plugins').textContent = String(snap.plugins.length);
    document.getElementById('badge-bridges').textContent = String(snap.bridges.length);
    document.getElementById('badge-accessories').textContent = String(snap.accessories.length);

    const dot = document.getElementById('sidebar-status-dot');
    dot.className = `status-dot ${snap.isRunning ? 'is-running' : 'is-starting'}`;
    document.getElementById('sidebar-status-text').textContent = snap.isRunning ? 'Hub Running' : 'Starting…';

    const procs = (snap.metrics.childProcessCount || 0) + 1;
    document.getElementById('sidebar-metrics').textContent =
      `${snap.metrics.cpuPercent.toFixed(1)}% CPU • ${Math.round(snap.metrics.residentMemoryMB)} MB (${procs})`;
  }

  function shouldDeferFullRender() {
    const active = document.activeElement;
    if (!active) return false;
    const viewRoot = document.getElementById('view-root');
    if (!viewRoot.contains(active)) return false;
    const tag = active.tagName;
    return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';
  }

  function applySnapshot(snap, forceRender = false) {
    state.snapshot = snap;
    if (Array.isArray(snap.recentLogs) && snap.recentLogs.length > 0 && state.logs.length === 0) {
      state.logs = snap.recentLogs.slice(-600);
    }
    if (!state.selectedPluginID && snap.plugins.length > 0) {
      state.selectedPluginID = snap.plugins[0].id;
    }
    updateChrome(snap);

    // Avoid clobbering form inputs while the user is typing in Plugins or Settings
    if (!forceRender && (state.tab === 'plugins' || state.tab === 'settings') && shouldDeferFullRender()) {
      return;
    }
    if (state.tab === 'logs' && !forceRender) {
      return;
    }
    renderView();
  }

  function appendLogs(entries) {
    if (!Array.isArray(entries) || entries.length === 0) return;
    const existingIDs = new Set(state.logs.slice(-200).map((e) => e.id));
    let added = false;
    for (const entry of entries) {
      if (!existingIDs.has(entry.id)) {
        state.logs.push(entry);
        added = true;
      }
    }
    if (state.logs.length > 1000) {
      state.logs = state.logs.slice(-1000);
    }
    if (added && state.tab === 'logs') {
      renderLogLinesOnly();
    }
  }

  async function refreshSnapshot() {
    try {
      const snap = await apiGet('/api/snapshot?logLimit=400');
      state.logs = snap.recentLogs || [];
      applySnapshot(snap, true);
    } catch (err) {
      showBanner(`Refresh failed: ${err.message}`, true);
    }
  }

  function connectSSE() {
    const indicator = document.getElementById('sse-indicator');
    if (state.eventSource) {
      state.eventSource.close();
      state.eventSource = null;
    }
    const es = new EventSource('/api/events');
    state.eventSource = es;

    es.addEventListener('open', () => {
      indicator.textContent = 'Live stream: connected';
    });

    es.addEventListener('snapshot', (ev) => {
      try {
        const snap = JSON.parse(ev.data);
        applySnapshot(snap, false);
      } catch (_) {}
    });

    es.addEventListener('logs', (ev) => {
      try {
        const batch = JSON.parse(ev.data);
        appendLogs(batch);
      } catch (_) {}
    });

    es.addEventListener('error', () => {
      indicator.textContent = 'Live stream: reconnecting…';
    });
  }

  // MARK: - View Router

  function renderView() {
    const root = document.getElementById('view-root');
    const snap = state.snapshot;
    if (!snap) {
      clearNode(root);
      root.appendChild(el('div', { className: 'empty-state' }, 'Loading Atrium Hub telemetry…'));
      return;
    }

    switch (state.tab) {
      case 'overview': renderOverview(root, snap); break;
      case 'plugins': renderPlugins(root, snap); break;
      case 'bridges': renderBridges(root, snap); break;
      case 'accessories': renderAccessories(root, snap); break;
      case 'logs': renderLogs(root, snap); break;
      case 'settings': renderSettings(root, snap); break;
      default: renderOverview(root, snap); break;
    }
  }

  // MARK: - 1. Overview Tab

  function renderOverview(root, snap) {
    clearNode(root);

    const activePlugins = snap.plugins.filter((p) => p.isEnabled && p.isHealthy).length;
    const pairedBridges = snap.bridges.filter((b) => b.isPaired).length;
    const procs = (snap.metrics.childProcessCount || 0) + 1;

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, snap.hubName),
          el('p', { className: 'page-subtitle' },
            `Uptime ${formatDuration(snap.metrics.uptimeSeconds)} • ${snap.isRunning ? 'Online' : 'Starting'} • Remote Web Dashboard`)
        ),
        el('div', { className: 'row' },
          el('button', {
            type: 'button',
            className: 'btn btn-secondary btn-sm',
            onClick: () => selectTab('accessories'),
          }, 'Control Accessories'),
          el('button', {
            type: 'button',
            className: 'btn btn-primary btn-sm',
            onClick: () => selectTab('bridges'),
          }, 'Pair Bridges')
        )
      )
    );

    root.appendChild(
      el('div', { className: 'kpi-grid' },
        kpiCard('Plugins', `${activePlugins}/${snap.plugins.length}`, 'Active & healthy'),
        kpiCard('Bridges & Nodes', `${pairedBridges}/${snap.bridges.length}`, 'Paired to Apple Home'),
        kpiCard('Accessories', String(snap.accessories.length), 'Exposed to HomeKit / Matter'),
        kpiCard('CPU & Memory', `${snap.metrics.cpuPercent.toFixed(1)}%`, `${Math.round(snap.metrics.residentMemoryMB)} MB across ${procs} process(es)`)
      )
    );

    // Plugins quick overview
    const pluginCards = el('div', { className: 'cards-grid' });
    for (const p of snap.plugins) {
      const procText = p.processMetrics
        ? `PID ${p.processMetrics.pid} • ${p.processMetrics.cpuPercent.toFixed(1)}% CPU • ${Math.round(p.processMetrics.residentMemoryMB)} MB`
        : p.runtimeKind;
      pluginCards.appendChild(
        el('article', { className: 'card' },
          el('div', { className: 'card-header' },
            el('div', { className: 'row' },
              el('span', { className: `status-dot is-${p.healthState}`, 'aria-hidden': 'true' }),
              el('h2', { className: 'card-title' }, p.name)
            ),
            el('span', { className: pillClassForHealth(p.healthState) }, p.healthLabel)
          ),
          el('p', { className: 'muted-text' }, p.statusDetail || p.summary),
          el('div', { className: 'card-header' },
            el('span', { className: 'muted-text mono' }, `${p.exposedAccessoryCount} acc • ${procText}`),
            el('button', {
              type: 'button',
              className: 'btn btn-secondary btn-xs',
              onClick: () => selectTab('plugins', { pluginID: p.id }),
            }, 'Configure')
          )
        )
      );
    }

    root.appendChild(
      el('section', { className: 'stack' },
        el('div', { className: 'card-header' },
          el('h2', { className: 'card-title' }, 'Plugins'),
          el('button', { type: 'button', className: 'btn btn-secondary btn-xs', onClick: () => selectTab('plugins') }, 'View All')
        ),
        pluginCards
      )
    );

    // Bridges quick overview
    const bridgeCards = el('div', { className: 'cards-grid' });
    for (const b of snap.bridges.slice(0, 6)) {
      bridgeCards.appendChild(
        el('article', { className: 'card' },
          el('div', { className: 'card-header' },
            el('h2', { className: 'card-title' }, b.name),
            el('span', { className: `pill ${b.isPaired ? 'pill-green' : 'pill-blue'}` }, b.isPaired ? 'Paired' : 'Ready to Pair')
          ),
          el('p', { className: 'muted-text' }, `${b.model} • ${b.accessoryCount} accessory(ies)`),
          el('div', { className: 'card-header' },
            el('span', { className: 'muted-text mono' }, b.port ? `Port ${b.port} • c#${b.configurationNumber}` : `c#${b.configurationNumber}`),
            el('button', {
              type: 'button',
              className: 'btn btn-secondary btn-xs',
              onClick: () => openQRDialog(b.id),
            }, 'Pair QR')
          )
        )
      );
    }

    root.appendChild(
      el('section', { className: 'stack' },
        el('div', { className: 'card-header' },
          el('h2', { className: 'card-title' }, 'Bridges & Pairing'),
          el('button', { type: 'button', className: 'btn btn-secondary btn-xs', onClick: () => selectTab('bridges') }, 'All Bridges')
        ),
        bridgeCards
      )
    );
  }

  function kpiCard(label, value, sub) {
    return el('div', { className: 'kpi-card' },
      el('span', { className: 'kpi-label' }, label),
      el('span', { className: 'kpi-value' }, value),
      el('span', { className: 'kpi-sub' }, sub)
    );
  }

  function pillClassForHealth(h) {
    if (h === 'running') return 'pill pill-green';
    if (h === 'starting') return 'pill pill-blue';
    if (h === 'degraded') return 'pill pill-amber';
    if (h === 'error') return 'pill pill-red';
    return 'pill';
  }

  // MARK: - 2. Plugins Tab

  function ensurePluginDraft(plugin) {
    const existing = state.pluginDrafts[plugin.id];
    if (existing && existing.dirty) return existing;
    const settingsCopy = {};
    for (const [k, v] of Object.entries(plugin.settings || {})) {
      settingsCopy[k] = v;
    }
    const draft = {
      settings: settingsCopy,
      secrets: {},
      childName: plugin.childBridgeName || '',
      childPort: plugin.childBridgePort ? String(plugin.childBridgePort) : '',
      dirty: false,
    };
    state.pluginDrafts[plugin.id] = draft;
    return draft;
  }

  function renderPlugins(root, snap) {
    clearNode(root);

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, 'Plugins'),
          el('p', { className: 'page-subtitle' }, 'Manage in-process and out-of-process JSON-RPC plugins, devices, and configuration.')
        ),
        el('button', {
          type: 'button',
          className: 'btn btn-secondary btn-sm',
          onClick: async () => {
            try {
              const res = await apiPost('/api/plugins/rescan');
              showBanner(res.message);
              await refreshSnapshot();
            } catch (err) {
              showBanner(err.message, true);
            }
          },
        }, 'Rescan External Plugins')
      )
    );

    if (snap.plugins.length === 0) {
      root.appendChild(el('div', { className: 'empty-state' }, 'No plugins registered.'));
      return;
    }

    const selected = snap.plugins.find((p) => p.id === state.selectedPluginID) || snap.plugins[0];
    state.selectedPluginID = selected.id;

    const listEl = el('div', { className: 'plugin-list' });
    for (const p of snap.plugins) {
      listEl.appendChild(
        el('button', {
          type: 'button',
          className: `plugin-row-btn${p.id === selected.id ? ' is-selected' : ''}`,
          onClick: () => {
            state.selectedPluginID = p.id;
            renderView();
          },
        },
          el('span', { className: `status-dot is-${p.healthState}`, 'aria-hidden': 'true' }),
          el('span', { className: 'plugin-row-meta' },
            el('span', { className: 'plugin-row-name' }, p.name),
            el('span', { className: 'plugin-row-sub' }, p.statusDetail || p.healthLabel)
          ),
          el('span', { className: 'nav-badge' }, String(p.exposedAccessoryCount))
        )
      );
    }

    const detailEl = renderPluginDetail(selected, snap);
    root.appendChild(el('div', { className: 'plugins-split' }, listEl, detailEl));
  }

  function renderPluginDetail(plugin, snap) {
    const draft = ensurePluginDraft(plugin);
    const wrap = el('div', { className: 'stack' });

    // Header card
    const childBridge = snap.bridges.find((b) => b.pluginID === plugin.id && b.kind === 'childBridge');
    const enableId = `plugin-enable-${plugin.id}`;
    wrap.appendChild(
      el('section', { className: 'card' },
        el('div', { className: 'card-header' },
          el('div', {},
            el('div', { className: 'row' },
              el('h2', { className: 'card-title' }, plugin.name),
              el('span', { className: pillClassForHealth(plugin.healthState) }, plugin.healthLabel),
              el('span', { className: 'pill' }, `v${plugin.version}`),
              el('span', { className: 'pill' }, plugin.runtimeKind)
            ),
            el('p', { className: 'muted-text' }, plugin.statusDetail || plugin.summary)
          ),
          el('div', { className: 'row' },
            el('label', { for: enableId, className: 'field-label' }, 'Enabled'),
            el('input', {
              id: enableId,
              type: 'checkbox',
              switch: true,
              checked: plugin.isEnabled,
              onChange: async (e) => {
                try {
                  const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/enabled`, { isEnabled: e.target.checked });
                  showBanner(res.message);
                  await refreshSnapshot();
                } catch (err) {
                  showBanner(err.message, true);
                }
              },
            }),
            el('button', {
              type: 'button',
              className: 'btn btn-secondary btn-sm',
              onClick: async () => {
                try {
                  const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/restart`);
                  showBanner(res.message);
                  await refreshSnapshot();
                } catch (err) {
                  showBanner(err.message, true);
                }
              },
            }, 'Restart'),
            childBridge
              ? el('button', {
                  type: 'button',
                  className: 'btn btn-secondary btn-sm',
                  onClick: () => openQRDialog(childBridge.id),
                }, 'Pair QR')
              : null
          )
        ),
        plugin.processMetrics
          ? el('div', { className: 'metrics-chips' },
              el('span', { className: 'metric-chip' }, `PID ${plugin.processMetrics.pid}`),
              el('span', { className: 'metric-chip' }, `CPU ${plugin.processMetrics.cpuPercent.toFixed(1)}%`),
              el('span', { className: 'metric-chip' }, `RAM ${Math.round(plugin.processMetrics.residentMemoryMB)} MB`),
              el('span', { className: 'metric-chip' }, `Uptime ${formatDuration(plugin.processMetrics.uptimeSeconds)}`),
              el('span', { className: 'metric-chip' }, `Restarts ${plugin.processMetrics.restartCount}`)
            )
          : null
      )
    );

    // Bridge exposure card
    if (plugin.supportsChildBridge) {
      const modeSelectId = `bridge-mode-${plugin.id}`;
      const childNameId = `child-name-${plugin.id}`;
      const childPortId = `child-port-${plugin.id}`;

      wrap.appendChild(
        el('section', { className: 'card' },
          el('h3', { className: 'card-title' }, 'HomeKit Bridge Exposure'),
          el('div', { className: 'field-row' },
            el('label', { for: modeSelectId, className: 'field-label' }, 'Bridge Mode'),
            el('select', {
              id: modeSelectId,
              className: 'select',
              value: plugin.bridgeMode,
              onChange: async (e) => {
                try {
                  const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/bridge-mode`, { mode: e.target.value });
                  showBanner(res.message);
                  await refreshSnapshot();
                } catch (err) {
                  showBanner(err.message, true);
                }
              },
            },
              el('option', { value: 'mainBridge', selected: plugin.bridgeMode === 'mainBridge' }, 'Main Bridge (Atrium Hub)'),
              el('option', { value: 'childBridge', selected: plugin.bridgeMode === 'childBridge' }, 'Child Bridge (Dedicated QR)')
            )
          ),
          plugin.bridgeMode === 'childBridge'
            ? el('div', { className: 'row' },
                el('div', { className: 'field-row', style: 'flex:1;min-width:160px' },
                  el('label', { for: childNameId, className: 'field-label' }, 'Child Bridge Name'),
                  el('input', {
                    id: childNameId,
                    type: 'text',
                    className: 'input input-full',
                    value: draft.childName,
                    placeholder: plugin.name,
                    onInput: (e) => { draft.childName = e.target.value; draft.dirty = true; },
                  })
                ),
                el('div', { className: 'field-row', style: 'width:140px' },
                  el('label', { for: childPortId, className: 'field-label' }, 'Fixed Port (opt.)'),
                  el('input', {
                    id: childPortId,
                    type: 'number',
                    min: '1024',
                    max: '65535',
                    className: 'input input-full',
                    value: draft.childPort,
                    placeholder: 'Auto',
                    onInput: (e) => { draft.childPort = e.target.value; draft.dirty = true; },
                  })
                ),
                el('button', {
                  type: 'button',
                  className: 'btn btn-secondary btn-sm',
                  style: 'align-self:flex-end',
                  onClick: async () => {
                    try {
                      const portNum = draft.childPort.trim() ? Number(draft.childPort.trim()) : null;
                      const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/bridge-mode`, {
                        childBridgeName: draft.childName.trim() || null,
                        childBridgePort: portNum && Number.isFinite(portNum) ? portNum : null,
                      });
                      draft.dirty = false;
                      showBanner(res.message);
                      await refreshSnapshot();
                    } catch (err) {
                      showBanner(err.message, true);
                    }
                  },
                }, 'Apply Bridge')
              )
            : null
        )
      );
    }

    // Managed Devices section
    if (plugin.devices && plugin.devices.length > 0) {
      const devicesList = el('div', { className: 'stack' });
      for (const dev of plugin.devices) {
        const metricsChips = el('div', { className: 'metrics-chips' });
        for (const [k, v] of Object.entries(dev.metrics || {}).sort(([a], [b]) => a.localeCompare(b))) {
          metricsChips.appendChild(el('span', { className: 'metric-chip' }, `${k}: ${v}`));
        }

        const controlsRow = el('div', { className: 'device-controls' });
        for (const ctrl of dev.controls || []) {
          if (ctrl.kind === 'toggle') {
            const cid = `dev-ctrl-${plugin.id}-${dev.id}-${ctrl.id}`;
            controlsRow.appendChild(
              el('div', { className: 'control-pair' },
                el('label', { for: cid, className: 'field-label' }, ctrl.label),
                el('input', {
                  id: cid,
                  type: 'checkbox',
                  switch: true,
                  checked: Boolean(ctrl.boolValue),
                  onChange: async (e) => {
                    const payload = { deviceId: dev.id };
                    payload[ctrl.payloadKey || 'value'] = e.target.checked;
                    try {
                      const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/actions/${encodeURIComponent(ctrl.actionID)}`, { payload });
                      if (res.message) showBanner(res.message, !res.ok);
                      await refreshSnapshot();
                    } catch (err) {
                      showBanner(err.message, true);
                    }
                  },
                })
              )
            );
          } else if (ctrl.kind === 'select') {
            const cid = `dev-ctrl-${plugin.id}-${dev.id}-${ctrl.id}`;
            controlsRow.appendChild(
              el('div', { className: 'control-pair' },
                el('label', { for: cid, className: 'field-label' }, ctrl.label),
                el('select', {
                  id: cid,
                  className: 'select select-sm',
                  value: ctrl.stringValue || '',
                  onChange: async (e) => {
                    const payload = { deviceId: dev.id };
                    payload[ctrl.payloadKey || 'value'] = e.target.value;
                    try {
                      const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/actions/${encodeURIComponent(ctrl.actionID)}`, { payload });
                      if (res.message) showBanner(res.message, !res.ok);
                      await refreshSnapshot();
                    } catch (err) {
                      showBanner(err.message, true);
                    }
                  },
                },
                  ...(ctrl.options || []).map((opt) =>
                    el('option', { value: opt.value, selected: opt.value === ctrl.stringValue }, opt.label)
                  )
                )
              )
            );
          } else {
            controlsRow.appendChild(
              el('button', {
                type: 'button',
                className: 'btn btn-secondary btn-xs',
                onClick: async () => {
                  try {
                    const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/actions/${encodeURIComponent(ctrl.actionID)}`, {
                      payload: { deviceId: dev.id },
                    });
                    if (res.message) showBanner(res.message, !res.ok);
                    await refreshSnapshot();
                  } catch (err) {
                    showBanner(err.message, true);
                  }
                },
              }, ctrl.label)
            );
          }
        }

        devicesList.appendChild(
          el('div', { className: 'device-card' },
            el('div', { className: 'card-header' },
              el('div', {},
                el('div', { className: 'row' },
                  el('strong', {}, dev.name),
                  el('span', { className: `pill ${dev.isHealthy ? 'pill-green' : 'pill-amber'}` }, dev.statusLabel)
                ),
                el('p', { className: 'muted-text' }, dev.subtitle)
              )
            ),
            controlsRow.childNodes.length > 0 ? controlsRow : null,
            metricsChips.childNodes.length > 0 ? metricsChips : null
          )
        );
      }

      wrap.appendChild(
        el('section', { className: 'card' },
          el('h3', { className: 'card-title' }, `Managed Devices (${plugin.devices.length})`),
          devicesList
        )
      );
    }

    // Actions card
    if (plugin.actions && plugin.actions.length > 0) {
      const actionsRow = el('div', { className: 'row' });
      for (const act of plugin.actions) {
        actionsRow.appendChild(
          el('button', {
            type: 'button',
            className: `btn ${act.isDestructive ? 'btn-danger' : 'btn-secondary'} btn-sm`,
            onClick: async () => {
              if (act.isDestructive) {
                const ok = await confirmAction(act.title, `Run "${act.title}" on ${plugin.name}?`, act.title);
                if (!ok) return;
              }
              try {
                const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/actions/${encodeURIComponent(act.id)}`, { payload: {} });
                showBanner(res.message || 'Action completed.', !res.ok);
                await refreshSnapshot();
              } catch (err) {
                showBanner(err.message, true);
              }
            },
          }, act.title)
        );
      }
      wrap.appendChild(
        el('section', { className: 'card' },
          el('h3', { className: 'card-title' }, 'Actions'),
          actionsRow
        )
      );
    }

    // Dynamic ConfigSchema form grouped by section
    if (plugin.fields && plugin.fields.length > 0) {
      const grouped = new Map();
      for (const f of plugin.fields) {
        const sec = f.section || 'Configuration';
        if (!grouped.has(sec)) grouped.set(sec, []);
        grouped.get(sec).push(f);
      }

      const form = el('form', {
        className: 'card',
        onSubmit: async (e) => {
          e.preventDefault();
          try {
            const res = await apiPost(`/api/plugins/${encodeURIComponent(plugin.id)}/config`, {
              settings: draft.settings,
              secrets: draft.secrets,
            });
            draft.secrets = {};
            draft.dirty = false;
            showBanner(res.message || 'Saved configuration.');
            await refreshSnapshot();
          } catch (err) {
            showBanner(err.message, true);
          }
        },
      },
        el('div', { className: 'card-header' },
          el('h3', { className: 'card-title' }, 'Configuration'),
          el('button', { type: 'submit', className: 'btn btn-primary btn-sm' }, 'Save & Apply')
        )
      );

      for (const [secName, fields] of grouped.entries()) {
        const fieldset = el('fieldset', { className: 'form-section' }, el('legend', {}, secName));
        for (const f of fields) {
          fieldset.appendChild(renderSchemaField(plugin, f, draft));
        }
        form.appendChild(fieldset);
      }

      wrap.appendChild(form);
    }

    return wrap;
  }

  function renderSchemaField(plugin, field, draft) {
    const inputId = `cfg-${plugin.id}-${field.key}`;
    const helpId = field.helpText ? `${inputId}-help` : undefined;
    const current = draft.settings[field.key] !== undefined ? draft.settings[field.key] : field.defaultValue;

    if (field.kind === 'boolean') {
      return el('div', { className: 'field-row' },
        el('div', { className: 'field-row-inline' },
          el('label', { for: inputId, className: 'field-label' }, field.label),
          el('input', {
            id: inputId,
            type: 'checkbox',
            switch: true,
            checked: Boolean(current),
            'aria-describedby': helpId,
            onChange: (e) => {
              draft.settings[field.key] = e.target.checked;
              draft.dirty = true;
            },
          })
        ),
        field.helpText ? el('span', { id: helpId, className: 'field-help' }, field.helpText) : null
      );
    }

    if (field.kind === 'select') {
      return el('div', { className: 'field-row' },
        el('label', { for: inputId, className: 'field-label' }, field.label),
        field.helpText ? el('span', { id: helpId, className: 'field-help' }, field.helpText) : null,
        el('select', {
          id: inputId,
          className: 'select input-full',
          'aria-describedby': helpId,
          value: current ?? '',
          onChange: (e) => {
            draft.settings[field.key] = e.target.value;
            draft.dirty = true;
          },
        },
          ...(field.options || []).map((opt) =>
            el('option', { value: opt.value, selected: String(current ?? '') === opt.value }, opt.label)
          )
        )
      );
    }

    if (field.kind === 'secret') {
      const isSet = (plugin.setSecretKeys || []).includes(field.key);
      return el('div', { className: 'field-row' },
        el('div', { className: 'field-row-inline' },
          el('label', { for: inputId, className: 'field-label' }, field.label),
          isSet ? el('span', { className: 'pill pill-green' }, 'Configured') : el('span', { className: 'pill' }, 'Not set')
        ),
        field.helpText ? el('span', { id: helpId, className: 'field-help' }, field.helpText) : null,
        el('input', {
          id: inputId,
          type: 'password',
          className: 'input input-full',
          autocomplete: 'new-password',
          placeholder: isSet ? 'Leave blank to keep existing secret' : (field.placeholder || 'Enter secret'),
          'aria-describedby': helpId,
          value: draft.secrets[field.key] || '',
          onInput: (e) => {
            draft.secrets[field.key] = e.target.value;
            draft.dirty = true;
          },
        })
      );
    }

    if (field.kind === 'integer') {
      return el('div', { className: 'field-row' },
        el('label', { for: inputId, className: 'field-label' }, field.label),
        field.helpText ? el('span', { id: helpId, className: 'field-help' }, field.helpText) : null,
        el('input', {
          id: inputId,
          type: 'number',
          className: 'input input-full',
          min: field.min ?? undefined,
          max: field.max ?? undefined,
          placeholder: field.placeholder || '',
          'aria-describedby': helpId,
          value: current !== undefined && current !== null ? String(current) : '',
          onInput: (e) => {
            const trimmed = e.target.value.trim();
            draft.settings[field.key] = trimmed === '' ? null : Number(trimmed);
            draft.dirty = true;
          },
        })
      );
    }

    // string or host
    return el('div', { className: 'field-row' },
      el('label', { for: inputId, className: 'field-label' }, field.label),
      field.helpText ? el('span', { id: helpId, className: 'field-help' }, field.helpText) : null,
      el('input', {
        id: inputId,
        type: 'text',
        className: 'input input-full',
        placeholder: field.placeholder || '',
        'aria-describedby': helpId,
        value: current !== undefined && current !== null ? String(current) : '',
        onInput: (e) => {
          draft.settings[field.key] = e.target.value;
          draft.dirty = true;
        },
      })
    );
  }

  // MARK: - 3. Bridges & Pairing Tab

  function renderBridges(root, snap) {
    clearNode(root);

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, 'Bridges & Pairing'),
          el('p', { className: 'page-subtitle' }, 'Pair HomeKit bridges, standalone cameras, and Matter 1.4 devices from any device.')
        )
      )
    );

    const groups = [
      { title: 'HomeKit Bridges', items: snap.bridges.filter((b) => b.kind === 'mainBridge' || b.kind === 'childBridge') },
      { title: 'Matter 1.4 Devices', items: snap.bridges.filter((b) => b.kind === 'matterNode') },
      { title: 'Standalone Cameras & Accessories', items: snap.bridges.filter((b) => b.kind === 'standaloneCamera' || b.kind === 'standaloneAccessory') },
    ];

    for (const grp of groups) {
      if (grp.items.length === 0) continue;
      const grid = el('div', { className: 'cards-grid' });
      for (const b of grp.items) {
        grid.appendChild(
          el('article', { className: 'card' },
            el('div', { className: 'card-header' },
              el('div', {},
                el('h2', { className: 'card-title' }, b.name),
                el('p', { className: 'muted-text' }, `${b.model} • ${b.accessoryCount} accessory(ies)`)
              ),
              el('span', { className: `pill ${b.isPaired ? 'pill-green' : 'pill-blue'}` }, b.isPaired ? 'Paired' : 'Ready to Pair')
            ),
            el('div', { className: 'metrics-chips' },
              b.setupCode ? el('span', { className: 'metric-chip mono' }, `Code ${b.setupCode}`) : null,
              b.port ? el('span', { className: 'metric-chip mono' }, `Port ${b.port}`) : null,
              el('span', { className: 'metric-chip mono' }, `c# ${b.configurationNumber}`)
            ),
            el('div', { className: 'row' },
              el('button', {
                type: 'button',
                className: 'btn btn-primary btn-sm',
                onClick: () => openQRDialog(b.id),
              }, 'Show QR Code'),
              b.isPaired
                ? el('button', {
                    type: 'button',
                    className: 'btn btn-danger btn-sm',
                    onClick: async () => {
                      const ok = await confirmAction(
                        `Reset pairing for ${b.name}?`,
                        'This clears saved controller pairings so you can re-add the bridge in Apple Home.',
                        'Reset Pairing'
                      );
                      if (!ok) return;
                      try {
                        const res = await apiPost(`/api/bridges/${encodeURIComponent(b.id)}/reset-pairing`);
                        showBanner(res.message);
                        await refreshSnapshot();
                      } catch (err) {
                        showBanner(err.message, true);
                      }
                    },
                  }, 'Reset Pairing')
                : null
            )
          )
        );
      }
      root.appendChild(
        el('section', { className: 'stack' },
          el('h2', { className: 'card-title' }, `${grp.title} (${grp.items.length})`),
          grid
        )
      );
    }
  }

  // MARK: - 4. Accessories Tab

  async function writeAcc(acc, svcID, charKind, valueType, value) {
    try {
      await apiPost('/api/accessories/write', {
        pluginID: acc.pluginID,
        accessoryID: acc.accessoryID,
        serviceID: svcID,
        characteristic: charKind,
        valueType,
        value,
      });
      await refreshSnapshot();
    } catch (err) {
      showBanner(`Control failed: ${err.message}`, true);
    }
  }

  function renderAccessories(root, snap) {
    clearNode(root);

    const pluginNameByID = Object.fromEntries(snap.plugins.map((p) => [p.id, p.name]));
    const pluginIDs = [...new Set(snap.accessories.map((a) => a.pluginID))];

    const filtered = snap.accessories.filter((acc) => {
      if (state.accPlugin !== 'All' && acc.pluginID !== state.accPlugin) return false;
      const q = state.accSearch.trim().toLowerCase();
      if (!q) return true;
      return (
        acc.name.toLowerCase().includes(q) ||
        acc.model.toLowerCase().includes(q) ||
        acc.bridgeName.toLowerCase().includes(q) ||
        acc.services.some((s) => s.displayName.toLowerCase().includes(q))
      );
    });

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, 'Accessories'),
          el('p', { className: 'page-subtitle' }, `${filtered.length} of ${snap.accessories.length} accessory(ies) exposed to HomeKit & Matter.`)
        ),
        el('div', { className: 'segmented', role: 'group', 'aria-label': 'Temperature unit' },
          el('button', {
            type: 'button',
            className: snap.temperatureUnit === 'fahrenheit' ? 'is-active' : '',
            onClick: async () => {
              await apiPost('/api/settings', { temperatureUnit: 'fahrenheit' });
              await refreshSnapshot();
            },
          }, '°F'),
          el('button', {
            type: 'button',
            className: snap.temperatureUnit === 'celsius' ? 'is-active' : '',
            onClick: async () => {
              await apiPost('/api/settings', { temperatureUnit: 'celsius' });
              await refreshSnapshot();
            },
          }, '°C')
        )
      )
    );

    const searchId = 'acc-search-input';
    const filterId = 'acc-plugin-select';
    const groupId = 'acc-group-toggle';

    root.appendChild(
      el('search', { className: 'toolbar' },
        el('label', { for: searchId, className: 'visually-hidden' }, 'Search accessories'),
        el('input', {
          id: searchId,
          type: 'search',
          className: 'input',
          style: 'min-width:220px;flex:1;max-width:320px',
          placeholder: 'Search accessories, models, bridges…',
          value: state.accSearch,
          onInput: (e) => { state.accSearch = e.target.value; renderAccessories(root, state.snapshot); },
        }),
        el('label', { for: filterId, className: 'visually-hidden' }, 'Filter by plugin'),
        el('select', {
          id: filterId,
          className: 'select',
          value: state.accPlugin,
          onChange: (e) => { state.accPlugin = e.target.value; renderAccessories(root, state.snapshot); },
        },
          el('option', { value: 'All', selected: state.accPlugin === 'All' }, 'All Plugins'),
          ...pluginIDs.map((id) => el('option', { value: id, selected: state.accPlugin === id }, pluginNameByID[id] || id))
        ),
        el('label', { for: groupId, className: 'field-label' }, 'Group'),
        el('input', {
          id: groupId,
          type: 'checkbox',
          switch: true,
          checked: state.accGroup,
          onChange: (e) => { state.accGroup = e.target.checked; renderAccessories(root, state.snapshot); },
        })
      )
    );

    if (filtered.length === 0) {
      root.appendChild(el('div', { className: 'empty-state' }, 'No accessories match your filter.'));
      return;
    }

    const renderGroup = (items) => {
      const container = el('div', { className: 'stack' });
      const cameras = items.filter((a) => a.isCamera);
      const standard = items.filter((a) => !a.isCamera);

      if (cameras.length > 0) {
        const grid = el('div', { className: 'camera-grid' });
        for (const cam of cameras) {
          grid.appendChild(renderCameraCard(cam));
        }
        container.appendChild(grid);
      }

      if (standard.length > 0) {
        const grid = el('div', { className: 'cards-grid' });
        for (const acc of standard) {
          grid.appendChild(renderStandardAccessoryCard(acc, snap.temperatureUnit));
        }
        container.appendChild(grid);
      }
      return container;
    };

    if (state.accGroup && state.accPlugin === 'All') {
      const byPlugin = new Map();
      for (const acc of filtered) {
        if (!byPlugin.has(acc.pluginID)) byPlugin.set(acc.pluginID, []);
        byPlugin.get(acc.pluginID).push(acc);
      }
      for (const [pid, items] of byPlugin.entries()) {
        root.appendChild(
          el('section', { className: 'stack' },
            el('div', { className: 'row' },
              el('h2', { className: 'card-title' }, pluginNameByID[pid] || pid),
              el('span', { className: 'pill' }, String(items.length))
            ),
            renderGroup(items)
          )
        );
      }
    } else {
      root.appendChild(renderGroup(filtered));
    }
  }

  function renderCameraCard(cam) {
    const motionChar = cam.services
      .flatMap((s) => s.characteristics)
      .find((c) => c.kind === 'motionDetected');
    const motionActive = Boolean(motionChar && motionChar.value === true);
    const bust = state.cameraCacheBust[cam.bridgeID] || Math.floor(Date.now() / 15000);
    const imgUrl = `/api/cameras/${encodeURIComponent(cam.bridgeID)}/snapshot.jpg?maxSize=640&t=${bust}`;

    const img = el('img', {
      src: imgUrl,
      alt: `${cam.name} live snapshot`,
      width: '320',
      height: '180',
      loading: 'lazy',
    });

    return el('article', { className: 'card' },
      el('div', { className: 'camera-frame' },
        img,
        el('div', { className: 'camera-overlay' },
          motionActive ? el('span', { className: 'pill pill-amber' }, 'Motion') : null,
          el('button', {
            type: 'button',
            className: 'btn btn-secondary btn-xs',
            onClick: () => {
              state.cameraCacheBust[cam.bridgeID] = Date.now();
              img.src = `/api/cameras/${encodeURIComponent(cam.bridgeID)}/snapshot.jpg?maxSize=640&t=${Date.now()}`;
            },
          }, 'Refresh')
        )
      ),
      el('div', { className: 'card-header' },
        el('div', {},
          el('h3', { className: 'card-title' }, cam.name),
          el('p', { className: 'muted-text' }, `${cam.model} • ${motionActive ? 'Motion Detected' : 'Clear'}`)
        ),
        el('button', {
          type: 'button',
          className: 'btn btn-secondary btn-xs',
          onClick: () => openQRDialog(cam.bridgeID),
        }, 'Pair QR')
      )
    );
  }

  function renderStandardAccessoryCard(acc, tempUnit) {
    const servicesEl = el('div', { className: 'service-list' });
    for (const svc of acc.services) {
      servicesEl.appendChild(renderServiceControl(acc, svc, tempUnit));
    }

    return el('article', { className: 'card' },
      el('div', { className: 'card-header' },
        el('div', {},
          el('h3', { className: 'card-title' }, acc.name),
          el('p', { className: 'muted-text' }, `${acc.manufacturer} ${acc.model} • ${acc.bridgeName}`)
        ),
        el('span', { className: 'pill' }, acc.category)
      ),
      servicesEl
    );
  }

  function findChar(svc, kind) {
    return (svc.characteristics || []).find((c) => c.kind === kind);
  }

  function renderServiceControl(acc, svc, tempUnit) {
    const row = el('div', { className: 'service-row' });
    const controls = el('div', { className: 'controls-wrap' });
    const summaryChips = el('div', { className: 'metrics-chips' });

    const onChar = findChar(svc, 'on');
    const activeChar = findChar(svc, 'active');
    const brightnessChar = findChar(svc, 'brightness');
    const speedChar = findChar(svc, 'rotationSpeed');
    const swingChar = findChar(svc, 'swingMode');
    const targetModeChar = findChar(svc, 'targetHeatingCoolingState');
    const targetTempChar = findChar(svc, 'targetTemperature');
    const heatThreshChar = findChar(svc, 'heatingThresholdTemperature');
    const targetHCChar = findChar(svc, 'targetHeaterCoolerState');
    const targetPurifierChar = findChar(svc, 'targetAirPurifierState');
    const lockTargetChar = findChar(svc, 'lockTargetState');
    const secTargetChar = findChar(svc, 'securitySystemTargetState');

    // Read-only sensor telemetry pills
    const curTemp = findChar(svc, 'currentTemperature');
    if (curTemp && typeof curTemp.value === 'number') {
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `Temp ${formatTemp(curTemp.value, tempUnit)}`));
    }
    const curHum = findChar(svc, 'currentRelativeHumidity');
    if (curHum && typeof curHum.value === 'number') {
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `Humidity ${Math.round(curHum.value)}%`));
    }
    const aq = findChar(svc, 'airQuality');
    if (aq && typeof aq.value === 'number') {
      const labels = ['Unknown', 'Excellent', 'Good', 'Fair', 'Inferior', 'Poor'];
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `Air ${labels[aq.value] || aq.value}`));
    }
    const pm25 = findChar(svc, 'pm25Density');
    if (pm25 && typeof pm25.value === 'number') {
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `PM2.5 ${Math.round(pm25.value)}`));
    }
    const contact = findChar(svc, 'contactSensorState');
    if (contact) {
      const open = Number(contact.value) !== 0;
      summaryChips.appendChild(el('span', { className: `pill ${open ? 'pill-amber' : 'pill-green'}` }, open ? 'Open' : 'Closed'));
    }
    const motion = findChar(svc, 'motionDetected');
    if (motion) {
      const active = motion.value === true;
      summaryChips.appendChild(el('span', { className: `pill ${active ? 'pill-amber' : 'pill-green'}` }, active ? 'Motion' : 'Clear'));
    }
    const smoke = findChar(svc, 'smokeDetected');
    if (smoke) {
      const alarm = Number(smoke.value) !== 0;
      summaryChips.appendChild(el('span', { className: `pill ${alarm ? 'pill-red' : 'pill-green'}` }, alarm ? 'Smoke!' : 'Normal'));
    }
    const battery = findChar(svc, 'batteryLevel');
    if (battery && typeof battery.value === 'number') {
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `Battery ${Math.round(battery.value)}%`));
    }
    const filterLife = findChar(svc, 'filterLifeLevel');
    if (filterLife && typeof filterLife.value === 'number') {
      summaryChips.appendChild(el('span', { className: 'metric-chip' }, `Filter ${Math.round(filterLife.value)}%`));
    }

    // Writable controls
    if (onChar && onChar.isWritable) {
      const cid = `sw-${acc.id}-${svc.id}-on`;
      controls.appendChild(
        el('div', { className: 'control-pair' },
          el('label', { for: cid, className: 'field-label' }, 'Power'),
          el('input', {
            id: cid,
            type: 'checkbox',
            switch: true,
            checked: Boolean(onChar.value),
            onChange: (e) => writeAcc(acc, svc.id, 'on', 'bool', e.target.checked),
          })
        )
      );
    }

    if (activeChar && activeChar.isWritable) {
      const cid = `sw-${acc.id}-${svc.id}-active`;
      controls.appendChild(
        el('div', { className: 'control-pair' },
          el('label', { for: cid, className: 'field-label' }, 'Active'),
          el('input', {
            id: cid,
            type: 'checkbox',
            switch: true,
            checked: Number(activeChar.value) === 1,
            onChange: (e) => writeAcc(acc, svc.id, 'active', 'int', e.target.checked ? 1 : 0),
          })
        )
      );
    }

    if (targetModeChar && targetModeChar.isWritable) {
      const modes = [
        { val: 0, label: 'Off' },
        { val: 1, label: 'Heat' },
        { val: 2, label: 'Cool' },
        { val: 3, label: 'Auto' },
      ].filter((m) => !targetModeChar.validValues || targetModeChar.validValues.includes(m.val));

      controls.appendChild(
        el('div', { className: 'segmented', role: 'group', 'aria-label': `${svc.displayName} mode` },
          ...modes.map((m) =>
            el('button', {
              type: 'button',
              className: Number(targetModeChar.value) === m.val ? 'is-active' : '',
              onClick: () => writeAcc(acc, svc.id, 'targetHeatingCoolingState', 'int', m.val),
            }, m.label)
          )
        )
      );
    }

    if (targetHCChar && targetHCChar.isWritable) {
      const modes = [
        { val: 0, label: 'Auto' },
        { val: 1, label: 'Heat' },
        { val: 2, label: 'Cool' },
      ].filter((m) => !targetHCChar.validValues || targetHCChar.validValues.includes(m.val));
      controls.appendChild(
        el('div', { className: 'segmented', role: 'group', 'aria-label': `${svc.displayName} mode` },
          ...modes.map((m) =>
            el('button', {
              type: 'button',
              className: Number(targetHCChar.value) === m.val ? 'is-active' : '',
              onClick: () => writeAcc(acc, svc.id, 'targetHeaterCoolerState', 'int', m.val),
            }, m.label)
          )
        )
      );
    }

    if (targetPurifierChar && targetPurifierChar.isWritable) {
      controls.appendChild(
        el('div', { className: 'segmented', role: 'group', 'aria-label': `${svc.displayName} mode` },
          el('button', {
            type: 'button',
            className: Number(targetPurifierChar.value) === 0 ? 'is-active' : '',
            onClick: () => writeAcc(acc, svc.id, 'targetAirPurifierState', 'int', 0),
          }, 'Manual'),
          el('button', {
            type: 'button',
            className: Number(targetPurifierChar.value) === 1 ? 'is-active' : '',
            onClick: () => writeAcc(acc, svc.id, 'targetAirPurifierState', 'int', 1),
          }, 'Auto')
        )
      );
    }

    const tempControlChar = (targetTempChar && targetTempChar.isWritable)
      ? targetTempChar
      : (heatThreshChar && heatThreshChar.isWritable ? heatThreshChar : null);

    if (tempControlChar && typeof tempControlChar.value === 'number') {
      const stepC = tempUnit === 'celsius' ? 0.5 : (5 / 9);
      const minC = tempControlChar.minValue ?? 10;
      const maxC = tempControlChar.maxValue ?? 32.2;
      const curVal = tempControlChar.value;
      controls.appendChild(
        el('div', { className: 'row' },
          el('button', {
            type: 'button',
            className: 'btn btn-secondary btn-xs',
            'aria-label': `Decrease target temperature for ${svc.displayName}`,
            onClick: () => {
              const next = Math.max(minC, Math.round((curVal - stepC) * 10) / 10);
              writeAcc(acc, svc.id, tempControlChar.kind, 'double', next);
            },
          }, '−'),
          el('span', { className: 'metric-chip mono' }, `Target ${formatTemp(curVal, tempUnit)}`),
          el('button', {
            type: 'button',
            className: 'btn btn-secondary btn-xs',
            'aria-label': `Increase target temperature for ${svc.displayName}`,
            onClick: () => {
              const next = Math.min(maxC, Math.round((curVal + stepC) * 10) / 10);
              writeAcc(acc, svc.id, tempControlChar.kind, 'double', next);
            },
          }, '+')
        )
      );
    }

    if (speedChar && speedChar.isWritable) {
      const rid = `rng-${acc.id}-${svc.id}-speed`;
      const valLabel = el('span', { className: 'muted-text mono' }, `${Math.round(Number(speedChar.value) || 0)}%`);
      controls.appendChild(
        el('div', { className: 'range-group' },
          el('label', { for: rid, className: 'muted-text' }, 'Speed'),
          el('input', {
            id: rid,
            type: 'range',
            min: String(speedChar.minValue ?? 0),
            max: String(speedChar.maxValue ?? 100),
            step: String(speedChar.minStep ?? 10),
            value: String(Number(speedChar.value) || 0),
            onInput: (e) => { valLabel.textContent = `${Math.round(Number(e.target.value))}%`; },
            onChange: (e) => writeAcc(acc, svc.id, 'rotationSpeed', 'double', Number(e.target.value)),
          }),
          valLabel
        )
      );
    }

    if (brightnessChar && brightnessChar.isWritable) {
      const rid = `rng-${acc.id}-${svc.id}-bri`;
      const valLabel = el('span', { className: 'muted-text mono' }, `${Math.round(Number(brightnessChar.value) || 0)}%`);
      controls.appendChild(
        el('div', { className: 'range-group' },
          el('label', { for: rid, className: 'muted-text' }, 'Brightness'),
          el('input', {
            id: rid,
            type: 'range',
            min: '0',
            max: '100',
            step: '1',
            value: String(Number(brightnessChar.value) || 0),
            onInput: (e) => { valLabel.textContent = `${Math.round(Number(e.target.value))}%`; },
            onChange: (e) => writeAcc(acc, svc.id, 'brightness', 'int', Number(e.target.value)),
          }),
          valLabel
        )
      );
    }

    if (swingChar && swingChar.isWritable) {
      const cid = `sw-${acc.id}-${svc.id}-swing`;
      controls.appendChild(
        el('div', { className: 'control-pair' },
          el('label', { for: cid, className: 'field-label' }, 'Oscillate'),
          el('input', {
            id: cid,
            type: 'checkbox',
            switch: true,
            checked: Number(swingChar.value) === 1,
            onChange: (e) => writeAcc(acc, svc.id, 'swingMode', 'int', e.target.checked ? 1 : 0),
          })
        )
      );
    }

    if (lockTargetChar && lockTargetChar.isWritable) {
      const locked = Number(lockTargetChar.value) === 1;
      controls.appendChild(
        el('button', {
          type: 'button',
          className: `btn btn-sm ${locked ? 'btn-primary' : 'btn-secondary'}`,
          onClick: () => writeAcc(acc, svc.id, 'lockTargetState', 'int', locked ? 0 : 1),
        }, locked ? 'Locked (Tap to Unlock)' : 'Unlocked (Tap to Lock)')
      );
    }

    if (secTargetChar && secTargetChar.isWritable) {
      const modes = [
        { val: 3, label: 'Disarm' },
        { val: 0, label: 'Stay' },
        { val: 1, label: 'Away' },
        { val: 2, label: 'Night' },
      ];
      controls.appendChild(
        el('div', { className: 'segmented', role: 'group', 'aria-label': `${svc.displayName} arm mode` },
          ...modes.map((m) =>
            el('button', {
              type: 'button',
              className: Number(secTargetChar.value) === m.val ? 'is-active' : '',
              onClick: () => writeAcc(acc, svc.id, 'securitySystemTargetState', 'int', m.val),
            }, m.label)
          )
        )
      );
    }

    // Fallback: show raw characteristic chips if nothing specialized matched
    if (summaryChips.childNodes.length === 0 && controls.childNodes.length === 0) {
      for (const c of svc.characteristics || []) {
        summaryChips.appendChild(el('span', { className: 'metric-chip' }, `${c.kind}: ${c.displayString}`));
      }
    }

    row.appendChild(
      el('div', { className: 'service-head' },
        el('span', { className: 'service-name' }, svc.displayName || svc.kind),
        summaryChips.childNodes.length > 0 ? summaryChips : null
      )
    );
    if (controls.childNodes.length > 0) row.appendChild(controls);
    return row;
  }

  // MARK: - 5. Live Logs Tab

  function renderLogs(root) {
    clearNode(root);

    const sources = ['All', ...new Set(state.logs.map((l) => l.source))].sort((a, b) => (a === 'All' ? -1 : b === 'All' ? 1 : a.localeCompare(b)));

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, 'Live Logs'),
          el('p', { className: 'page-subtitle' }, 'Real-time Server-Sent Events log stream from Atrium Core, HAP, Matter, and plugins.')
        ),
        el('div', { className: 'row' },
          el('a', { href: '/api/logs/export', className: 'btn btn-secondary btn-sm' }, 'Export .log'),
          el('button', {
            type: 'button',
            className: 'btn btn-danger btn-sm',
            onClick: async () => {
              await apiPost('/api/logs/clear');
              state.logs = [];
              renderLogLinesOnly();
              showBanner('Cleared live logs.');
            },
          }, 'Clear')
        )
      )
    );

    const searchId = 'log-search-input';
    const levelId = 'log-level-select';
    const sourceId = 'log-source-select';
    const scrollId = 'log-autoscroll-switch';

    root.appendChild(
      el('search', { className: 'toolbar' },
        el('label', { for: searchId, className: 'visually-hidden' }, 'Search logs'),
        el('input', {
          id: searchId,
          type: 'search',
          className: 'input',
          style: 'min-width:200px;flex:1;max-width:300px',
          placeholder: 'Filter log messages…',
          value: state.logSearch,
          onInput: (e) => { state.logSearch = e.target.value; renderLogLinesOnly(); },
        }),
        el('label', { for: levelId, className: 'visually-hidden' }, 'Minimum log level'),
        el('select', {
          id: levelId,
          className: 'select',
          value: state.logLevel,
          onChange: (e) => { state.logLevel = e.target.value; renderLogLinesOnly(); },
        },
          el('option', { value: 'debug', selected: state.logLevel === 'debug' }, 'Debug+'),
          el('option', { value: 'info', selected: state.logLevel === 'info' }, 'Info+'),
          el('option', { value: 'warning', selected: state.logLevel === 'warning' }, 'Warning+'),
          el('option', { value: 'error', selected: state.logLevel === 'error' }, 'Error only')
        ),
        el('label', { for: sourceId, className: 'visually-hidden' }, 'Filter by source'),
        el('select', {
          id: sourceId,
          className: 'select',
          value: state.logSource,
          onChange: (e) => { state.logSource = e.target.value; renderLogLinesOnly(); },
        },
          ...sources.map((s) => el('option', { value: s, selected: state.logSource === s }, s))
        ),
        el('label', { for: scrollId, className: 'field-label' }, 'Auto-scroll'),
        el('input', {
          id: scrollId,
          type: 'checkbox',
          switch: true,
          checked: state.logAutoScroll,
          onChange: (e) => { state.logAutoScroll = e.target.checked; },
        })
      )
    );

    root.appendChild(el('div', { id: 'log-console', className: 'log-console', role: 'region', 'aria-label': 'Live log output', tabindex: '0' }));
    renderLogLinesOnly();
  }

  function renderLogLinesOnly() {
    const box = document.getElementById('log-console');
    if (!box) return;
    const minOrd = LEVEL_ORDER[state.logLevel] ?? 1;
    const q = state.logSearch.trim().toLowerCase();

    const filtered = state.logs.filter((e) => {
      if ((LEVEL_ORDER[e.level] ?? 1) < minOrd) return false;
      if (state.logSource !== 'All' && e.source !== state.logSource) return false;
      if (q && !e.message.toLowerCase().includes(q) && !e.source.toLowerCase().includes(q)) return false;
      return true;
    });

    clearNode(box);
    const frag = document.createDocumentFragment();
    for (const entry of filtered.slice(-500)) {
      frag.appendChild(
        el('div', { className: 'log-line' },
          el('span', { className: 'log-time' }, formatLogTime(entry.timestamp)),
          el('span', { className: `log-lvl-${entry.level}` }, entry.level.toUpperCase()),
          el('span', { className: 'log-source' }, entry.source),
          el('span', { className: 'log-msg' }, entry.message)
        )
      );
    }
    box.appendChild(frag);
    if (state.logAutoScroll) {
      box.scrollTop = box.scrollHeight;
    }
  }

  // MARK: - 6. Settings & Backup Tab

  function renderSettings(root, snap) {
    clearNode(root);

    if (!state.settingsDraft || !state.settingsDraft.dirty) {
      state.settingsDraft = {
        hubName: snap.hubName,
        mainBridgePort: snap.mainBridgePort ? String(snap.mainBridgePort) : '',
        webEnabled: snap.webDashboard.enabled,
        webPort: String(snap.webDashboard.port),
        webBindAll: snap.webDashboard.bindAllInterfaces,
        includeSecrets: true,
        dirty: false,
      };
    }
    const d = state.settingsDraft;

    root.appendChild(
      el('div', { className: 'page-header' },
        el('div', {},
          el('h1', {}, 'Settings & Backup'),
          el('p', { className: 'page-subtitle' }, 'Configure hub identity, sleep prevention, remote Web Dashboard, and backup archives.')
        )
      )
    );

    // Hub Identity & Runtime
    const hubForm = el('form', {
      className: 'card',
      onSubmit: async (e) => {
        e.preventDefault();
        try {
          const portStr = d.mainBridgePort.trim();
          const payload = { hubName: d.hubName.trim() || snap.hubName };
          if (portStr === '') {
            payload.clearMainBridgePort = true;
          } else {
            payload.mainBridgePort = Number(portStr);
          }
          const res = await apiPost('/api/settings', payload);
          d.dirty = false;
          showBanner(res.message);
          await refreshSnapshot();
        } catch (err) {
          showBanner(err.message, true);
        }
      },
    },
      el('h2', { className: 'card-title' }, 'Hub Identity & Runtime'),
      el('div', { className: 'row' },
        el('div', { className: 'field-row', style: 'flex:1;min-width:200px' },
          el('label', { for: 'set-hub-name', className: 'field-label' }, 'Hub Name'),
          el('input', {
            id: 'set-hub-name',
            type: 'text',
            className: 'input input-full',
            value: d.hubName,
            onInput: (e) => { d.hubName = e.target.value; d.dirty = true; },
          })
        ),
        el('div', { className: 'field-row', style: 'width:180px' },
          el('label', { for: 'set-main-port', className: 'field-label' }, 'Main Bridge Port (opt.)'),
          el('input', {
            id: 'set-main-port',
            type: 'number',
            min: '1024',
            max: '65535',
            className: 'input input-full',
            placeholder: 'Auto',
            value: d.mainBridgePort,
            onInput: (e) => { d.mainBridgePort = e.target.value; d.dirty = true; },
          })
        ),
        el('button', { type: 'submit', className: 'btn btn-primary btn-sm', style: 'align-self:flex-end' }, 'Save')
      ),
      el('div', { className: 'field-row-inline' },
        el('label', { for: 'set-temp-unit', className: 'field-label' }, 'Temperature Units'),
        el('select', {
          id: 'set-temp-unit',
          className: 'select',
          value: snap.temperatureUnit,
          onChange: async (e) => {
            await apiPost('/api/settings', { temperatureUnit: e.target.value });
            await refreshSnapshot();
          },
        },
          el('option', { value: 'fahrenheit', selected: snap.temperatureUnit === 'fahrenheit' }, 'Fahrenheit (°F)'),
          el('option', { value: 'celsius', selected: snap.temperatureUnit === 'celsius' }, 'Celsius (°C)')
        )
      ),
      el('div', { className: 'field-row' },
        el('div', { className: 'field-row-inline' },
          el('label', { for: 'set-prevent-sleep', className: 'field-label' }, 'Prevent Mac from sleeping while running'),
          el('input', {
            id: 'set-prevent-sleep',
            type: 'checkbox',
            switch: true,
            checked: snap.preventSystemSleep,
            onChange: async (e) => {
              await apiPost('/api/settings', { preventSystemSleep: e.target.checked });
              showBanner(e.target.checked ? 'Prevent system sleep enabled.' : 'Prevent system sleep disabled.');
              await refreshSnapshot();
            },
          })
        ),
        el('span', { className: 'field-help' }, 'Keeps HomeKit/Matter bridges and remote Web Dashboard reachable 24/7 while allowing display sleep.')
      )
    );
    root.appendChild(hubForm);

    // Web Dashboard settings card
    const urlList = el('div', { className: 'url-list' });
    for (const u of snap.webDashboard.urls || []) {
      urlList.appendChild(
        el('div', { className: 'url-chip' },
          el('a', { href: u, target: '_blank', rel: 'noopener noreferrer' }, u),
          el('button', { type: 'button', className: 'btn btn-secondary btn-xs', onClick: () => copyText(u) }, 'Copy')
        )
      );
    }

    const webForm = el('form', {
      className: 'card',
      onSubmit: async (e) => {
        e.preventDefault();
        const portVal = Number(d.webPort);
        if (!Number.isInteger(portVal) || portVal < 1024 || portVal > 65535) {
          showBanner('Port must be between 1024 and 65535.', true);
          return;
        }
        try {
          const res = await apiPost('/api/settings', {
            webDashboardEnabled: d.webEnabled,
            webDashboardPort: portVal,
            webDashboardBindAllInterfaces: d.webBindAll,
          });
          d.dirty = false;
          showBanner(res.message + (portVal !== snap.webDashboard.port ? ` Reconnect on port ${portVal}.` : ''));
        } catch (err) {
          showBanner(err.message, true);
        }
      },
    },
      el('h2', { className: 'card-title' }, 'Remote Web Dashboard'),
      el('div', { className: 'field-row-inline' },
        el('label', { for: 'set-web-bind', className: 'field-label' }, 'Accessible on LAN & VPN (0.0.0.0)'),
        el('input', {
          id: 'set-web-bind',
          type: 'checkbox',
          switch: true,
          checked: d.webBindAll,
          onChange: (e) => { d.webBindAll = e.target.checked; d.dirty = true; },
        })
      ),
      el('div', { className: 'row' },
        el('div', { className: 'field-row', style: 'width:160px' },
          el('label', { for: 'set-web-port', className: 'field-label' }, 'Web Port'),
          el('input', {
            id: 'set-web-port',
            type: 'number',
            min: '1024',
            max: '65535',
            className: 'input input-full',
            value: d.webPort,
            onInput: (e) => { d.webPort = e.target.value; d.dirty = true; },
          })
        ),
        el('button', { type: 'submit', className: 'btn btn-primary btn-sm', style: 'align-self:flex-end' }, 'Apply Web Settings')
      ),
      el('div', { className: 'field-row' },
        el('span', { className: 'field-label' }, 'Reachable URLs'),
        urlList
      )
    );
    root.appendChild(webForm);

    // Backup & Restore card
    const fileInput = el('input', {
      id: 'restore-file-input',
      type: 'file',
      accept: '.zip,application/zip',
      className: 'visually-hidden',
      onChange: async (e) => {
        const file = e.target.files?.[0];
        e.target.value = '';
        if (!file) return;
        const ok = await confirmAction(
          'Restore Atrium Backup?',
          `Restoring "${file.name}" will replace your current hub config, accessory IDs, and HomeKit pairings, then restart Atrium Hub.`,
          'Restore & Restart'
        );
        if (!ok) return;
        try {
          const buf = await file.arrayBuffer();
          const res = await fetch('/api/backup/restore', {
            method: 'POST',
            headers: { 'Content-Type': 'application/zip' },
            body: buf,
          });
          const data = await res.json().catch(() => ({}));
          if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
          showBanner(data.message || 'Backup restored.');
          await refreshSnapshot();
        } catch (err) {
          showBanner(err.message, true);
        }
      },
    });

    root.appendChild(
      el('section', { className: 'card' },
        el('h2', { className: 'card-title' }, 'Backup & Restore'),
        el('p', { className: 'muted-text' }, 'Archives config.json, accessory-map.json, HomeKit pairings, and plugin data into a single .zip file.'),
        el('div', { className: 'field-row-inline' },
          el('label', { for: 'set-backup-secrets', className: 'field-label' }, 'Include saved credentials (secrets.json)'),
          el('input', {
            id: 'set-backup-secrets',
            type: 'checkbox',
            switch: true,
            checked: d.includeSecrets,
            onChange: (e) => { d.includeSecrets = e.target.checked; },
          })
        ),
        fileInput,
        el('div', { className: 'row' },
          el('button', {
            type: 'button',
            className: 'btn btn-secondary btn-sm',
            onClick: () => {
              const inc = d.includeSecrets ? '1' : '0';
              window.location.href = `/api/backup/export?includeSecrets=${inc}`;
            },
          }, 'Download Backup (.zip)'),
          el('button', {
            type: 'button',
            className: 'btn btn-danger btn-sm',
            onClick: () => fileInput.click(),
          }, 'Restore Backup (.zip)…')
        )
      )
    );
  }

  // Wire global event listeners
  function init() {
    for (const btn of document.querySelectorAll('.nav-item[data-tab]')) {
      btn.addEventListener('click', () => selectTab(btn.dataset.tab));
    }
    document.getElementById('open-nav-btn').addEventListener('click', () => setMobileNavOpen(true));
    document.getElementById('close-nav-btn').addEventListener('click', () => setMobileNavOpen(false));
    document.getElementById('sidebar-backdrop').addEventListener('click', () => setMobileNavOpen(false));
    document.getElementById('banner-dismiss-btn').addEventListener('click', () => {
      document.getElementById('banner').hidden = true;
    });
    document.getElementById('refresh-btn').addEventListener('click', () => refreshSnapshot());
    document.getElementById('restart-hub-top-btn').addEventListener('click', async () => {
      const ok = await confirmAction(
        'Restart Atrium Hub?',
        'HomeKit bridges, cameras, and plugins will briefly reconnect.',
        'Restart Hub'
      );
      if (!ok) return;
      try {
        const res = await apiPost('/api/hub/restart');
        showBanner(res.message);
        await refreshSnapshot();
      } catch (err) {
        showBanner(err.message, true);
      }
    });

    refreshSnapshot();
    connectSSE();
  }

  init();
})();
"""#
}
