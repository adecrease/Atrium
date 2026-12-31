import Foundation

/// Embedded HTML, CSS, and SVG assets for Atrium's built-in Web Dashboard.
/// Embedded directly as Swift constants so they work identically across `Atrium.app`, `atrium-cli`, and `swift test`.
public enum AtriumWebAssets {
    public static let faviconSVG = #"""
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <defs>
    <linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#ff9f43"/>
      <stop offset="100%" stop-color="#e55d17"/>
    </linearGradient>
  </defs>
  <rect width="64" height="64" rx="16" fill="url(#g)"/>
  <path d="M32 14L14 26l18 11 18-11L32 14zm0 19l-14-8.5L14 28l18 11 18-11-4-3.5L32 33zm0 10l-14-8.5L14 38l18 11 18-11-4-3.5L32 43z" fill="#fff"/>
</svg>
"""#

    public static let indexHTML = #"""
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <meta name="color-scheme" content="light dark">
  <title>Atrium Hub Dashboard</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/assets/app.css">
</head>
<body>
  <a href="#main-content" class="skip-link visually-hidden">Skip to main content</a>

  <div class="app-shell">
    <aside id="sidebar" class="sidebar" aria-label="Sidebar">
      <div class="brand">
        <img src="/favicon.svg" alt="" width="28" height="28" class="brand-icon">
        <div class="brand-text">
          <span id="sidebar-hub-name" class="brand-title">Atrium Hub</span>
          <span class="brand-sub">HomeKit &amp; Matter</span>
        </div>
        <button id="close-nav-btn" type="button" class="icon-btn mobile-only" aria-label="Close navigation">&times;</button>
      </div>

      <nav aria-label="Dashboard sections" class="nav-list">
        <ul role="list">
          <li><button type="button" class="nav-item" data-tab="overview" aria-current="page"><span class="nav-dot" aria-hidden="true">&#9673;</span> Overview</button></li>
          <li><button type="button" class="nav-item" data-tab="plugins"><span class="nav-dot" aria-hidden="true">&#9635;</span> Plugins <span id="badge-plugins" class="nav-badge">0</span></button></li>
          <li><button type="button" class="nav-item" data-tab="bridges"><span class="nav-dot" aria-hidden="true">&#9641;</span> Bridges &amp; Pairing <span id="badge-bridges" class="nav-badge">0</span></button></li>
          <li><button type="button" class="nav-item" data-tab="accessories"><span class="nav-dot" aria-hidden="true">&#8962;</span> Accessories <span id="badge-accessories" class="nav-badge">0</span></button></li>
          <li><button type="button" class="nav-item" data-tab="logs"><span class="nav-dot" aria-hidden="true">&#9776;</span> Live Logs</button></li>
          <li><button type="button" class="nav-item" data-tab="settings"><span class="nav-dot" aria-hidden="true">&#9881;</span> Settings</button></li>
        </ul>
      </nav>

      <footer class="sidebar-footer">
        <div class="hub-status-row">
          <span id="sidebar-status-dot" class="status-dot is-starting" aria-hidden="true"></span>
          <span id="sidebar-status-text" class="hub-status-text">Connecting…</span>
        </div>
        <div id="sidebar-metrics" class="sidebar-metrics">0.0% CPU &bull; 0 MB</div>
        <div id="sse-indicator" class="sse-indicator">Live stream: connecting</div>
      </footer>
    </aside>

    <div id="sidebar-backdrop" class="sidebar-backdrop" hidden></div>

    <div class="content-column">
      <header class="topbar">
        <button id="open-nav-btn" type="button" class="icon-btn mobile-only" aria-label="Open navigation" aria-controls="sidebar" aria-expanded="false">&#9776;</button>
        <div class="topbar-title-wrap">
          <span id="topbar-section-label" class="topbar-section">Overview</span>
        </div>
        <div class="topbar-actions">
          <button id="refresh-btn" type="button" class="btn btn-secondary btn-sm">Refresh</button>
          <button id="restart-hub-top-btn" type="button" class="btn btn-secondary btn-sm">Restart Hub</button>
        </div>
      </header>

      <div id="banner" class="banner" role="status" aria-live="polite" hidden>
        <span id="banner-text" class="banner-text"></span>
        <button id="banner-copy-btn" type="button" class="btn btn-secondary btn-xs" hidden>Copy</button>
        <a id="banner-link" class="btn btn-secondary btn-xs" target="_blank" rel="noopener noreferrer" hidden>Open Link</a>
        <button id="banner-dismiss-btn" type="button" class="icon-btn" aria-label="Dismiss message">&times;</button>
      </div>

      <main id="main-content" class="main-content" tabindex="-1">
        <div id="view-root" class="view-root"></div>
      </main>
    </div>
  </div>

  <!-- Native Modal Dialog: HomeKit / Matter QR Pairing -->
  <dialog id="qr-dialog" class="modal-dialog" closedby="any" aria-labelledby="qr-dialog-title">
    <div class="modal-header">
      <div>
        <h1 id="qr-dialog-title" class="modal-title">Pair Bridge</h1>
        <p id="qr-dialog-subtitle" class="modal-subtitle"></p>
      </div>
      <span id="qr-dialog-badge" class="pill"></span>
    </div>
    <div class="qr-body">
      <div class="qr-frame">
        <img id="qr-dialog-img" alt="Pairing QR code" width="210" height="210">
      </div>
      <div id="qr-dialog-code" class="qr-code-text"></div>
      <p id="qr-dialog-hint" class="muted-text center-text"></p>
      <div id="qr-dialog-meta" class="qr-meta"></div>
    </div>
    <form method="dialog" class="modal-footer">
      <button id="qr-reset-btn" type="button" class="btn btn-danger" hidden>Reset Pairing</button>
      <span class="spacer"></span>
      <button id="qr-copy-code-btn" type="button" class="btn btn-secondary">Copy Code</button>
      <button type="submit" value="close" class="btn btn-primary" autofocus>Done</button>
    </form>
  </dialog>

  <!-- Native Modal Dialog: Destructive Action Confirmation -->
  <dialog id="confirm-dialog" class="modal-dialog" aria-labelledby="confirm-dialog-title" aria-describedby="confirm-dialog-desc">
    <div class="modal-header">
      <h1 id="confirm-dialog-title" class="modal-title">Confirm Action</h1>
    </div>
    <p id="confirm-dialog-desc" class="confirm-desc"></p>
    <form method="dialog" class="modal-footer">
      <button type="submit" value="cancel" class="btn btn-secondary" autofocus>Cancel</button>
      <button id="confirm-ok-btn" type="submit" value="confirm" class="btn btn-danger">Confirm</button>
    </form>
  </dialog>

  <script nonce="__CSP_NONCE__" src="/assets/app.js" defer></script>
</body>
</html>
"""#

    public static let appCSS = #"""
@layer base, layout, components, utilities;

@layer base {
  :root {
    --bg-light: #f5f5f7;
    --bg-dark: #141518;
    --surface-light: #ffffff;
    --surface-dark: #1e2026;
    --surface-alt-light: #f0f1f4;
    --surface-alt-dark: #272a32;
    --border-light: rgba(15, 23, 42, 0.10);
    --border-dark: rgba(255, 255, 255, 0.11);
    --text-light: #15171c;
    --text-dark: #f2f4f8;
    --muted-light: #5c6370;
    --muted-dark: #9da4b4;
    --accent-light: #d95d16;
    --accent-dark: #ff8c42;
    --blue-light: #0066cc;
    --blue-dark: #4da3ff;
    --green-light: #16803c;
    --green-dark: #4ade80;
    --amber-light: #b45309;
    --amber-dark: #fbbf24;
    --red-light: #c81e1e;
    --red-dark: #f87171;

    --bg: var(--bg-light);
    --surface: var(--surface-light);
    --surface-alt: var(--surface-alt-light);
    --border: var(--border-light);
    --text: var(--text-light);
    --muted: var(--muted-light);
    --accent: var(--accent-light);
    --blue: var(--blue-light);
    --green: var(--green-light);
    --amber: var(--amber-light);
    --red: var(--red-light);

    @media (prefers-color-scheme: dark) {
      --bg: var(--bg-dark);
      --surface: var(--surface-dark);
      --surface-alt: var(--surface-alt-dark);
      --border: var(--border-dark);
      --text: var(--text-dark);
      --muted: var(--muted-dark);
      --accent: var(--accent-dark);
      --blue: var(--blue-dark);
      --green: var(--green-dark);
      --amber: var(--amber-dark);
      --red: var(--red-dark);
    }

    @supports (color: light-dark(white, black)) {
      --bg: light-dark(var(--bg-light), var(--bg-dark));
      --surface: light-dark(var(--surface-light), var(--surface-dark));
      --surface-alt: light-dark(var(--surface-alt-light), var(--surface-alt-dark));
      --border: light-dark(var(--border-light), var(--border-dark));
      --text: light-dark(var(--text-light), var(--text-dark));
      --muted: light-dark(var(--muted-light), var(--muted-dark));
      --accent: light-dark(var(--accent-light), var(--accent-dark));
      --blue: light-dark(var(--blue-light), var(--blue-dark));
      --green: light-dark(var(--green-light), var(--green-dark));
      --amber: light-dark(var(--amber-light), var(--amber-dark));
      --red: light-dark(var(--red-light), var(--red-dark));
    }

    --radius-sm: 8px;
    --radius-md: 12px;
    --radius-lg: 16px;
    --shadow-sm: 0 1px 2px rgba(0, 0, 0, 0.06);
    --shadow-md: 0 10px 30px rgba(0, 0, 0, 0.22);
    --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
    --font-mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, Monaco, Consolas, monospace;

    color-scheme: light dark;
    accent-color: var(--accent);
  }

  html, body {
    margin: 0;
    padding: 0;
    height: 100%;
    background: var(--bg);
    color: var(--text);
    font-family: var(--font-sans);
    font-size: 14px;
    line-height: 1.45;
    -webkit-font-smoothing: antialiased;
  }

  h1, h2, h3, h4, p {
    margin: 0;
  }

  a {
    color: var(--blue);
  }

  :where(button, a, input, select, textarea):focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }

  code, pre {
    font-family: var(--font-mono);
  }
}

@layer layout {
  .app-shell {
    display: grid;
    grid-template-columns: 232px minmax(0, 1fr);
    min-height: 100dvh;
  }

  .sidebar {
    position: sticky;
    top: 0;
    height: 100dvh;
    box-sizing: border-box;
    display: flex;
    flex-direction: column;
    background: var(--surface);
    border-inline-end: 1px solid var(--border);
    padding: 14px 12px;
    gap: 14px;
    z-index: 30;
  }

  .content-column {
    display: flex;
    flex-direction: column;
    min-width: 0;
    min-height: 100dvh;
  }

  .topbar {
    position: sticky;
    top: 0;
    z-index: 20;
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 10px 20px;
    background: color-mix(in srgb, var(--surface) 88%, transparent);
    backdrop-filter: blur(12px);
    border-bottom: 1px solid var(--border);
  }

  .topbar-title-wrap {
    flex: 1;
    min-width: 0;
  }

  .topbar-section {
    font-weight: 600;
    font-size: 15px;
  }

  .topbar-actions {
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .main-content {
    flex: 1;
    padding: 20px;
    max-width: 1260px;
    width: 100%;
    box-sizing: border-box;
    margin-inline: auto;
  }

  .view-root {
    display: flex;
    flex-direction: column;
    gap: 18px;
  }

  .mobile-only {
    display: none;
  }

  .sidebar-backdrop {
    position: fixed;
    inset: 0;
    background: rgba(0, 0, 0, 0.45);
    z-index: 25;
  }

  @media (max-width: 860px) {
    .app-shell {
      grid-template-columns: minmax(0, 1fr);
    }

    .mobile-only {
      display: inline-flex;
    }

    .sidebar {
      position: fixed;
      inset-block: 0;
      inset-inline-start: 0;
      width: min(275px, 84vw);
      transform: translateX(-100%);
      transition: transform 0.2s ease;
      box-shadow: var(--shadow-md);
    }

    .sidebar.is-open {
      transform: translateX(0);
    }

    .main-content {
      padding: 14px;
    }
  }
}

@layer components {
  .brand {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 4px 6px;
  }

  .brand-icon {
    border-radius: 7px;
    flex-shrink: 0;
  }

  .brand-text {
    display: flex;
    flex-direction: column;
    min-width: 0;
    flex: 1;
  }

  .brand-title {
    font-weight: 700;
    font-size: 14px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .brand-sub {
    font-size: 11px;
    color: var(--muted);
  }

  .nav-list ul {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .nav-item {
    width: 100%;
    display: flex;
    align-items: center;
    gap: 9px;
    padding: 9px 10px;
    min-block-size: 36px;
    border: 0;
    border-radius: var(--radius-sm);
    background: transparent;
    color: var(--text);
    font: inherit;
    font-weight: 500;
    text-align: start;
    cursor: pointer;
  }

  .nav-item:hover:not([aria-current="page"]) {
    background: var(--surface-alt);
  }

  .nav-item[aria-current="page"] {
    background: color-mix(in srgb, var(--accent) 16%, transparent);
    color: var(--accent);
    font-weight: 600;
  }

  .nav-dot {
    width: 16px;
    text-align: center;
    font-size: 13px;
  }

  .nav-badge {
    margin-inline-start: auto;
    font-size: 11px;
    font-variant-numeric: tabular-nums;
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--surface-alt);
    color: var(--muted);
  }

  .sidebar-footer {
    margin-top: auto;
    padding-top: 12px;
    border-top: 1px solid var(--border);
    display: flex;
    flex-direction: column;
    gap: 4px;
    font-size: 12px;
  }

  .hub-status-row {
    display: flex;
    align-items: center;
    gap: 7px;
    font-weight: 600;
  }

  .sidebar-metrics,
  .sse-indicator {
    font-size: 11px;
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }

  .status-dot {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    display: inline-block;
    flex-shrink: 0;
    background: var(--muted);
  }

  .status-dot.is-running { background: var(--green); }
  .status-dot.is-starting { background: var(--blue); }
  .status-dot.is-degraded { background: var(--amber); }
  .status-dot.is-error { background: var(--red); }
  .status-dot.is-disabled,
  .status-dot.is-stopped { background: var(--muted); }

  .banner {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 10px 20px;
    font-size: 13px;
    border-bottom: 1px solid var(--border);
    background: color-mix(in srgb, var(--green) 14%, var(--surface));
  }

  .banner.is-error {
    background: color-mix(in srgb, var(--red) 15%, var(--surface));
  }

  .banner-text {
    flex: 1;
    word-break: break-word;
  }

  .page-header {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    justify-content: space-between;
    gap: 10px;
  }

  .page-header h1 {
    font-size: 24px;
    font-weight: 700;
    letter-spacing: -0.02em;
  }

  .page-subtitle {
    color: var(--muted);
    font-size: 13px;
    margin-top: 2px;
  }

  .card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius-md);
    padding: 16px;
    box-shadow: var(--shadow-sm);
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .card-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    flex-wrap: wrap;
  }

  .card-title {
    font-size: 15px;
    font-weight: 600;
  }

  .kpi-grid {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(170px, 1fr));
    gap: 12px;
  }

  .kpi-card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius-md);
    padding: 14px 16px;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .kpi-label {
    font-size: 12px;
    color: var(--muted);
    font-weight: 500;
  }

  .kpi-value {
    font-size: 24px;
    font-weight: 700;
    font-variant-numeric: tabular-nums;
  }

  .kpi-sub {
    font-size: 11px;
    color: var(--muted);
  }

  .cards-grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(280px, 1fr));
    gap: 12px;
  }

  .camera-grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(270px, 1fr));
    gap: 12px;
  }

  .camera-frame {
    position: relative;
    aspect-ratio: 16 / 9;
    background: #0d0e11;
    border-radius: var(--radius-sm);
    overflow: hidden;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .camera-frame img {
    width: 100%;
    height: 100%;
    object-fit: cover;
    display: block;
  }

  .camera-overlay {
    position: absolute;
    inset-block-start: 8px;
    inset-inline-end: 8px;
    display: flex;
    gap: 6px;
    align-items: center;
  }

  .plugins-split {
    display: grid;
    grid-template-columns: 260px minmax(0, 1fr);
    gap: 16px;
    align-items: start;
  }

  @media (max-width: 960px) {
    .plugins-split {
      grid-template-columns: minmax(0, 1fr);
    }
  }

  .plugin-list {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .plugin-row-btn {
    width: 100%;
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 10px 12px;
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    background: var(--surface);
    color: var(--text);
    text-align: start;
    cursor: pointer;
    font: inherit;
  }

  .plugin-row-btn:hover:not(.is-selected) {
    background: var(--surface-alt);
  }

  .plugin-row-btn.is-selected {
    border-color: var(--accent);
    background: color-mix(in srgb, var(--accent) 10%, var(--surface));
  }

  .plugin-row-meta {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .plugin-row-name {
    font-weight: 600;
    font-size: 13px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .plugin-row-sub {
    font-size: 11px;
    color: var(--muted);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .btn {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    gap: 6px;
    min-block-size: 34px;
    padding: 6px 12px;
    border-radius: var(--radius-sm);
    border: 1px solid var(--border);
    background: var(--surface-alt);
    color: var(--text);
    font: inherit;
    font-size: 13px;
    font-weight: 500;
    cursor: pointer;
    text-decoration: none;
  }

  .btn:hover:not(:disabled) {
    filter: brightness(0.95);
  }

  .btn:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }

  .btn-primary {
    background: var(--accent);
    border-color: transparent;
    color: #fff;
  }

  .btn-secondary {
    background: var(--surface-alt);
    color: var(--text);
  }

  .btn-danger {
    background: color-mix(in srgb, var(--red) 16%, var(--surface));
    border-color: color-mix(in srgb, var(--red) 40%, transparent);
    color: var(--red);
  }

  .btn-sm {
    min-block-size: 30px;
    padding: 4px 10px;
    font-size: 12px;
  }

  .btn-xs {
    min-block-size: 26px;
    padding: 2px 8px;
    font-size: 11px;
  }

  .icon-btn {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-inline-size: 32px;
    min-block-size: 32px;
    border: 1px solid transparent;
    border-radius: var(--radius-sm);
    background: transparent;
    color: var(--text);
    font-size: 18px;
    cursor: pointer;
  }

  .icon-btn:hover {
    background: var(--surface-alt);
  }

  .pill {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 2px 9px;
    border-radius: 999px;
    font-size: 11px;
    font-weight: 600;
    background: var(--surface-alt);
    color: var(--muted);
    white-space: nowrap;
  }

  .pill-green {
    background: color-mix(in srgb, var(--green) 16%, transparent);
    color: var(--green);
  }

  .pill-blue {
    background: color-mix(in srgb, var(--blue) 16%, transparent);
    color: var(--blue);
  }

  .pill-amber {
    background: color-mix(in srgb, var(--amber) 18%, transparent);
    color: var(--amber);
  }

  .pill-red {
    background: color-mix(in srgb, var(--red) 16%, transparent);
    color: var(--red);
  }

  .toolbar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
  }

  .input,
  .select {
    min-block-size: 34px;
    padding: 6px 10px;
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    background: var(--bg);
    color: var(--text);
    font: inherit;
    font-size: 13px;
    box-sizing: border-box;
  }

  .input-full {
    width: 100%;
  }

  .form-section {
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    padding: 12px 14px;
    display: flex;
    flex-direction: column;
    gap: 12px;
    margin: 0;
  }

  .form-section legend {
    font-size: 12px;
    font-weight: 600;
    color: var(--muted);
    padding-inline: 6px;
  }

  .field-row {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .field-row-inline {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    flex-wrap: wrap;
  }

  .field-label {
    font-size: 13px;
    font-weight: 500;
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .field-help {
    font-size: 12px;
    color: var(--muted);
  }

  /* Native switch + cross-browser fallback when HTMLInputElement.prototype.switch is absent */
  input[type="checkbox"][switch] {
    cursor: pointer;
    margin: 0;
  }

  html.switch-fallback input[type="checkbox"][switch] {
    appearance: none;
    inline-size: 38px;
    block-size: 22px;
    border-radius: 999px;
    background: color-mix(in srgb, var(--muted) 35%, transparent);
    position: relative;
    transition: background-color 0.16s ease;
    flex-shrink: 0;
  }

  html.switch-fallback input[type="checkbox"][switch]::before {
    content: "";
    position: absolute;
    inset-block-start: 2px;
    inset-inline-start: 2px;
    inline-size: 18px;
    block-size: 18px;
    border-radius: 50%;
    background: #fff;
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.28);
    transition: transform 0.16s ease;
  }

  html.switch-fallback input[type="checkbox"][switch]:checked {
    background: var(--accent);
  }

  html.switch-fallback input[type="checkbox"][switch]:checked::before {
    transform: translateX(16px);
  }

  .device-card {
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    padding: 12px;
    background: var(--bg);
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .device-controls {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 10px 14px;
    padding-top: 8px;
    border-top: 1px solid var(--border);
  }

  .control-pair {
    display: inline-flex;
    align-items: center;
    gap: 8px;
  }

  .select-sm {
    min-block-size: 30px;
    padding: 4px 8px;
    font-size: 12px;
  }

  .metrics-chips {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }

  .metric-chip {
    font-size: 11px;
    padding: 2px 8px;
    border-radius: 6px;
    background: var(--surface-alt);
    color: var(--text);
    font-variant-numeric: tabular-nums;
  }

  .service-list {
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  .service-row {
    border-top: 1px solid var(--border);
    padding-top: 10px;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .service-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    flex-wrap: wrap;
  }

  .service-name {
    font-size: 13px;
    font-weight: 600;
  }

  .controls-wrap {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 10px;
  }

  .segmented {
    display: inline-flex;
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    overflow: hidden;
    background: var(--bg);
  }

  .segmented button {
    border: 0;
    background: transparent;
    color: var(--text);
    padding: 5px 10px;
    min-block-size: 30px;
    font: inherit;
    font-size: 12px;
    font-weight: 500;
    cursor: pointer;
  }

  .segmented button.is-active {
    background: var(--accent);
    color: #fff;
  }

  .range-group {
    display: flex;
    align-items: center;
    gap: 8px;
    min-inline-size: 180px;
  }

  .range-group input[type="range"] {
    flex: 1;
  }

  .log-console {
    background: #101216;
    color: #e6ebf5;
    border: 1px solid var(--border);
    border-radius: var(--radius-md);
    padding: 12px;
    font-family: var(--font-mono);
    font-size: 12px;
    line-height: 1.5;
    height: min(65dvh, 580px);
    overflow: auto;
    color-scheme: dark;
  }

  .log-line {
    display: grid;
    grid-template-columns: 76px 56px 140px minmax(0, 1fr);
    gap: 8px;
    padding: 2px 0;
    border-bottom: 1px solid rgba(255, 255, 255, 0.04);
  }

  @media (max-width: 720px) {
    .log-line {
      grid-template-columns: auto auto minmax(0, 1fr);
      gap: 2px 8px;
      padding: 6px 0;
    }
    .log-source {
      text-align: end;
      opacity: 0.75;
    }
    .log-msg {
      grid-column: 1 / -1;
    }
  }

  .log-time { color: #8c96ab; font-variant-numeric: tabular-nums; }
  .log-lvl-debug { color: #8c96ab; }
  .log-lvl-info { color: #60a5fa; }
  .log-lvl-warning { color: #fbbf24; }
  .log-lvl-error { color: #f87171; font-weight: 600; }
  .log-source { color: #a7b4cc; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .log-msg { word-break: break-word; white-space: pre-wrap; }

  /* Native Modal Dialogs */
  dialog.modal-dialog {
    border: 1px solid var(--border);
    border-radius: var(--radius-lg);
    background: var(--surface);
    color: var(--text);
    padding: 20px;
    width: min(410px, calc(100vw - 28px));
    box-shadow: var(--shadow-md);
  }

  dialog.modal-dialog:modal {
    overscroll-behavior: contain;
  }

  dialog.modal-dialog::backdrop {
    background: rgba(0, 0, 0, 0.55);
    backdrop-filter: blur(3px);
    overflow: hidden;
    overscroll-behavior: contain;
  }

  .modal-header {
    display: flex;
    align-items: flex-start;
    justify-content: space-between;
    gap: 10px;
    margin-bottom: 14px;
  }

  .modal-title {
    font-size: 17px;
    font-weight: 700;
  }

  .modal-subtitle {
    font-size: 12px;
    color: var(--muted);
    margin-top: 2px;
  }

  .qr-body {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 10px;
    margin-bottom: 16px;
  }

  .qr-frame {
    background: #fff;
    padding: 14px;
    border-radius: 14px;
    box-shadow: 0 2px 10px rgba(0, 0, 0, 0.12);
  }

  .qr-frame img {
    display: block;
    image-rendering: pixelated;
  }

  .qr-code-text {
    font-family: var(--font-mono);
    font-size: 24px;
    font-weight: 700;
    letter-spacing: 0.04em;
    user-select: all;
  }

  .qr-meta {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 10px;
    font-family: var(--font-mono);
    font-size: 11px;
    color: var(--muted);
  }

  .confirm-desc {
    color: var(--muted);
    margin-bottom: 18px;
    line-height: 1.5;
  }

  .modal-footer {
    display: flex;
    align-items: center;
    gap: 8px;
    padding-top: 12px;
    border-top: 1px solid var(--border);
  }

  .url-list {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .url-chip {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 7px 10px;
    border-radius: var(--radius-sm);
    background: var(--bg);
    border: 1px solid var(--border);
    font-family: var(--font-mono);
    font-size: 12px;
  }

  .empty-state {
    padding: 36px 20px;
    text-align: center;
    color: var(--muted);
    border: 1px dashed var(--border);
    border-radius: var(--radius-md);
  }

  @media (pointer: coarse) {
    .btn, .nav-item, .input, .select {
      min-block-size: 42px;
    }
  }
}

@layer utilities {
  [hidden] { display: none !important; }
  .spacer { flex: 1; }
  .muted-text { color: var(--muted); font-size: 12px; }
  .center-text { text-align: center; }
  .mono { font-family: var(--font-mono); }
  .row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .stack { display: flex; flex-direction: column; gap: 10px; }

  .visually-hidden:where(:not(:focus-within, :active)) {
    position: absolute !important;
    clip-path: inset(50%) !important;
    overflow: hidden !important;
    width: 1px !important;
    height: 1px !important;
    margin: -1px !important;
    padding: 0 !important;
    border: 0 !important;
    white-space: nowrap !important;
  }
}
"""#
}
