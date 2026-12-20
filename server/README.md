# SitePulse API server

The `server` workspace runs the Express HTTP API. It uses `@sitepulse/backend` for PostgreSQL access, migrations-related types, and health logic. It does not schedule scans; that work belongs to [`worker`](../worker/README.md).

## Routes

| Route | Purpose |
|---|---|
| `GET /health` | Process-level liveness response. |
| `GET /ready` | Runs `SELECT 1` and returns readiness or HTTP 503. |
| `GET /metrics` | Prometheus exposition endpoint, excluded from application request metrics. |
| `GET /targets` | List monitored targets. |
| `GET /targets/:id` | Read one target. |
| `POST /targets` | Create a target from a validated URL; duplicate URL returns 409. |
| `PATCH /targets/:id` | Update target active state. |
| `GET /targets/:id/scans` | Recent scan history; default limit 50, maximum 100. |
| `GET /targets/:id/status` | Health derived from the last 24 hours of scans. |

The Docker client Nginx configuration routes browser API requests through `/api` to the server. In Docker Compose the server listens on port 3000 only inside the Compose network (no host port is published); from the host, use `http://localhost:8080/api/` through the client. See the root README and client README for browser behavior and dashboard views.

## Configuration

- `PORT` (default `3000`)
- `NODE_ENV` (`development`, `test`, or `production`; default `development`)
- `DATABASE_URL` or `DATABASE_URL_FILE` (required; file takes precedence)
- `DATABASE_POOL_MAX` (default `10`)
- `DATABASE_IDLE_TIMEOUT_MS` (default `10000`)
- `DATABASE_CONNECTION_TIMEOUT_MS` (default `5000`)

See the root [`.env.example`](../.env.example). Do not commit credentials.

## Development and checks

From the repository root:

```bash
npm run build --workspace=@sitepulse/backend
npm run dev --workspace=server
npm run typecheck --workspace=server
npm test --workspace=server
```

The API expects a reachable PostgreSQL database. Root scripts run package build, typecheck, and test tasks across workspaces. `npm run build --workspace=server` emits the server artifact after the backend package has been built.
