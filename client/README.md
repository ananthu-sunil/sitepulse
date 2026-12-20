# SitePulse client (monitoring dashboard)

The web dashboard of SitePulse: React 19, TypeScript and Vite, served by nginx in production. It
talks only to the existing SitePulse API (`server/`) and shows only what that API returns. Features
the API does not support are marked as not available; they are not simulated.

## Screens

| Route | Screen | Data |
|---|---|---|
| `/` | **Overview**: monitored / operational / down counts, average response time and uptime (24 h), status distribution, "Needs attention", recent checks across monitors | all monitors with their status and latest checks |
| `/monitors` | **Monitors**: table (cards on phones) with status, URL, latest response time, trend, 24 h uptime, last check; search and status filter; **Add monitor** dialog (`/monitors?new=1` opens it) | same |
| `/monitors/:id` | **Monitor details**: status, latest response time and HTTP status, 24 h uptime and average, failures in a row, last check, last successful check, monitoring since, check-history bars, response-time chart, the last 100 checks; **Pause / Resume** (pause asks for confirmation) | the monitor, its health, its last 100 scans |
| `/incidents` | **Incidents**: says that incident history is not available, lists current outages (monitors whose latest check failed) and the backend work needed | all monitors |
| `/settings` | **Settings**: theme (system / light / dark), API base URL, `/health` and `/ready` checks, features that do not exist yet | `/health`, `/ready` |
| anything else | Not found page | |

### Status values

| Badge | Meaning (derived only from API data) |
|---|---|
| **UP** | The latest check got a 2xx response (`status: "up"`). |
| **DOWN** | The latest check failed: non-2xx, timeout, network error or a blocked private address (`status: "down"`). |
| **PENDING** | Active, but never checked yet (`status: "unknown"` while `active: true`). |
| **PAUSED** | `active: false`: the worker does not check it. |
| **UNKNOWN** | The status request for this monitor failed. |

## Architecture

```text
src/
├── main.tsx                 entry: applies the theme before the first render, mounts <App>
├── app/                     App (routes), Layout (sidebar, mobile top bar), ApiStatus, theme context
├── features/
│   ├── overview/            OverviewPage
│   ├── monitors/            MonitorsPage, AddMonitorDialog, MonitorDetailPage, use-monitor-summaries
│   ├── incidents/           IncidentsPage
│   └── settings/            SettingsPage
├── components/              Icon, StatusBadge/StatusDot, Dialog/ConfirmDialog, charts (CheckBar,
│                            ResponseTimeChart, Sparkline), feedback (Skeleton, EmptyState, ErrorState,
│                            StaleDataBanner, RelativeTime, RefreshControl), PageHeader
├── services/
│   ├── api-client.ts        fetch wrapper: base URL, timeout, typed ApiError, retry for GET
│   ├── sitepulse-api.ts     one typed function per existing endpoint
│   ├── resource.ts          shared cache: request deduplication, polling, invalidation
│   ├── monitors.ts          status derivation and overview aggregates
│   ├── format.ts, validation.ts, theme.ts, time.ts, status-meta.ts
├── types/api.ts             response types, mirroring backend/src and server/src
├── styles/global.css        design system: tokens (light and dark), layout, components, utilities
│                            (the only place styles live; no inline styles, see the CSP section)
└── test/                    test setup, API fixtures and mock, router render helper
```

- **No UI, chart or data-fetching library.** The design system is one CSS file with custom
  properties; charts are small SVG components; `services/resource.ts` (about 150 lines) replaces a
  data-fetching library for six read endpoints. The only runtime dependency added is `react-router`.
- **Data flow.** Pages call `useResource(key, fetcher)`. Components that need the same key share one
  request and one cached result, so the Overview, Monitors and Incidents pages never fetch the
  monitor list twice. Data younger than 5 s is reused on navigation, lists poll every 15 s while
  the tab is visible, and the last good data stays on screen (with a warning banner) when a refresh
  fails. Writes update the cache and invalidate the affected keys.
- **Loading, empty and error states** exist for every view: skeletons while loading, guidance and a
  call to action when empty, a message with **Try again** on errors.

## API integration

Base URL: `import.meta.env.VITE_API_BASE_URL`, default **`/api`** (same origin). In every
deployment the client's nginx proxies `/api/` to the server (`docker/client/nginx.conf`), so no
server address is ever compiled into the bundle.

| Call | Used for | Errors handled |
|---|---|---|
| `GET /targets` | all monitors | 500 |
| `GET /targets/:id` | monitor details | 400, 404 (not-found page), 500 |
| `POST /targets` `{url}` | add a monitor | 400 (zod `details` shown), 409 "already monitored", 500 |
| `PATCH /targets/:id` `{active}` | pause / resume | 404, 500 |
| `GET /targets/:id/status` | status, 24 h uptime and average response time, failures in a row | 404, 500 |
| `GET /targets/:id/scans?limit=N` | latest result, trend (30), history and chart (100, the API maximum) | 400, 404, 500 |
| `GET /health`, `GET /ready` | API and database connectivity (sidebar, Settings) | 503 "database unreachable" |

`services/api-client.ts`:
- **Timeout:** 10 s per request (5 s for health checks), using `AbortController`.
- **Errors:** `ApiError` with `kind` (`http`, `timeout`, `network`, `parse`), the status and the
  server's JSON body. Only the server's short `error` string or a generic message is shown, never a
  stack trace or raw exception.
- **Retries:** a GET is retried once after a network error, a timeout or a 502/503/504. POST and
  PATCH are never retried, so a write is never sent twice.

**Request volume.** The API has no aggregate endpoint, so the monitor list costs
`1 + 2 × monitors` requests (at most 6 in parallel) every 15 s. That is fine for tens of monitors;
see "Missing backend contracts".

## Development

```bash
npm ci                                   # from the repository root (npm workspaces)
docker compose up -d                     # API, worker, PostgreSQL and nginx on http://localhost:8080
npm run dev --workspace=client           # Vite on http://localhost:5173, /api proxied to :8080
```

| Variable | When | Default | Purpose |
|---|---|---|---|
| `VITE_API_BASE_URL` | build time | `/api` | API base URL in the bundle. Keep the default for every nginx-based deployment. Never put a secret here: everything with `VITE_` ends up in public JavaScript. |
| `SITEPULSE_API_PROXY` | `vite dev` only | `http://localhost:8080` | Where the dev server proxies `/api`. Not used by the production build. |

## Build, test, lint

```bash
npm run typecheck --workspace=client     # tsc -b
npm test --workspace=client              # Vitest + Testing Library in jsdom
npm run lint --workspace=client          # ESLint
npm run build --workspace=client         # dist/: index.html, hashed assets/, favicon.svg (no source maps)
```

The root `npm run typecheck` and `npm test` include the client, so CI runs them. The tests cover:
- the API client: base URL, JSON bodies, error mapping, timeout, retry rules;
- status derivation, aggregates, formatting and URL validation;
- every page with a mocked `fetch`: skeleton, data, empty state, error and retry, request
  deduplication, filtering;
- the add-monitor flow: client validation, 409 from the server, success and navigation;
- CSP compatibility: no inline styles, style writes, `<style>` elements or raw HTML in any source
  file;
- pause after confirmation (and no request on Cancel), the not-found page, never linking a
  non-http URL, and the incidents page.

## Production (Docker, Kubernetes, Helm, Argo CD)

`docker/client/Dockerfile` builds the client with `npm ci` and `vite build` and copies `dist/` into
`nginx:alpine`. Nothing in Kubernetes, Helm or Argo CD had to change. `docker/client/nginx.conf`
now also has:
- the existing `/api/` proxy and the block of `/api/metrics`, unchanged;
- the SPA fallback (`try_files … /index.html`), so a refresh on `/monitors/12` works;
- `/assets/` cached for a year (content-hashed names), `index.html` with `Cache-Control: no-cache`,
  and a real 404 for a missing asset;
- security headers on every response: a strict Content-Security-Policy (below),
  `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` and `Referrer-Policy`;
  `server_tokens off`; gzip.

### Content-Security-Policy

```text
default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self';
connect-src 'self'; object-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'none'
```

There is no `'unsafe-inline'`, no `'unsafe-eval'` and no `style-src-attr` exception. The client is
built so it needs none:
- **Styles** come only from the bundled stylesheet (`src/styles/global.css`). The components use no
  `style={…}` props: static styles are classes, skeleton sizes are size classes (`sk-*`), and the
  status-distribution bar is an SVG whose segment widths are SVG attributes and whose colours are
  classes (`fill-up`, …). Charts and sparklines are SVG with attributes, not inline CSS.
- **Why no inline styles even though React would get away with them.** React applies the `style`
  prop through the CSSOM (`element.style.setProperty`), which CSP does not restrict. A browser test
  confirmed this: the earlier version with 37 inline styles produced no violation, while a control
  page with one `style` attribute was blocked. That behaviour stops covering us as soon as markup is
  rendered as HTML (server-side rendering) or a library writes the `style` attribute itself. Without
  inline styles, the policy holds regardless.
- **`style-src-attr 'unsafe-inline'` was evaluated and not needed.** It would allow `style`
  attributes only (not `<style>` elements or scripts), so its risk is limited to CSS injection
  through attributes. Nothing in the app uses them, so the exception would only weaken the policy.
- **Scripts:** one hashed module bundle, no inline script, no `eval`.

The policy is checked in CI three ways:
- `scripts/tests/check-nginx-metrics.sh` checks the exact header and that `index.html` has no inline
  script or style;
- `src/test/no-inline-styles.test.ts` fails on any `style={…}`, `element.style` write,
  `setAttribute("style")`, `<style>` element or `dangerouslySetInnerHTML` in the sources;
- `scripts/tests/check-client-csp.sh` opens every route of the built image in headless Chromium
  behind its real nginx. It fails on any CSP violation, on a page that does not render, or on any
  `style` attribute in the rendered DOM. A positive-control page must be blocked, which proves the
  detection works.

## Security review

- **XSS:** no `dangerouslySetInnerHTML`, no HTML from the API; React escapes all text. Monitor
  URLs are user input: they are only used as a link target when they parse as `http:` or
  `https:` (`safeHref`), and external links use `rel="noopener noreferrer"`. The CSP blocks inline
  and third-party scripts and inline styles as a second line of defence.
- **Storage:** only the theme preference (`sitepulse.theme`) is kept in `localStorage`. There are no
  tokens, cookies or credentials.
- **Secrets:** the bundle contains no credentials and no infrastructure addresses: only the
  relative `/api` path. Database, AWS and Slack secrets stay in the backend and the infrastructure.
- **Source maps** are not generated for production.

## Known limitations and missing backend contracts

| Feature | Status | What the backend would need |
|---|---|---|
| Authentication | **None.** Anyone who can reach the dashboard can add and pause monitors. Expose it only on trusted networks. | Auth on the API (session or OIDC) and a login flow. |
| Delete a monitor | **Not available.** The detail page explains it and offers Pause. | `DELETE /targets/:id` (scans reference targets, so cascade or soft-delete). |
| Incidents | **Not available.** Only current outages are shown. | An incidents table maintained by the worker; `GET /incidents`, `GET /targets/:id/incidents`. |
| Overview efficiency | Works, with `1 + 2N` requests per refresh. | `GET /targets/summary` returning each target with its health and latest scan. |
| Longer history | The detail page shows the last 100 checks (the API maximum), which is a few minutes at a 5 s interval. | Pagination or time-range queries on scans, or aggregated buckets. |
| Uptime periods | 24 h only (fixed in the API). | A `since`/`window` parameter on `/targets/:id/status`. |
| Edit a monitor's URL, interval or timeout | Not available. | Fields and endpoints for them. |
| Live updates | Polling every 15 s. | Server-sent events or WebSockets. |
