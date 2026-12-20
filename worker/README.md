# SitePulse scan worker

The `worker` workspace is a standalone process that loads active monitored targets, scans each target, persists scan results through `@sitepulse/backend`, and schedules another cycle. A scan result can represent an unavailable website; a worker-level failure means the scan operation itself threw. The scheduler is independent of API request handling.

## Metrics and shutdown

The worker serves `GET` and `HEAD /metrics` on `WORKER_METRICS_PORT` (default `9464`). It exposes scan outcome/duration and scan/heartbeat timestamps along with default Node.js metrics. The listener is intended for internal scraping and is not published by the local client. The heartbeat updates every five seconds independently of scan cycles. If the metrics port cannot bind, startup behavior is logged by the worker metrics wiring; consult implementation and tests for that failure path.

On `SIGINT` or `SIGTERM`, the worker stops scheduling, waits for the active scan cycle, stops the metrics endpoint/heartbeat, and closes the PostgreSQL pool.

## Configuration

- `DATABASE_URL` or `DATABASE_URL_FILE` (required; file takes precedence)
- `SCAN_INTERVAL_MS` (required positive number; Compose default `5000`)
- `WORKER_METRICS_PORT` (optional integer from 1 to 65535; default `9464`)

Local values are shown in the root [`.env.example`](../.env.example). Production Compose provides the database URL through a file-backed secret.

## Development and checks

From the repository root:

```bash
npm run build --workspace=@sitepulse/backend
npm run dev --workspace=worker
npm run typecheck --workspace=worker
npm test --workspace=worker
```

The worker is built into its own container image and also runs in the local Compose, Kind, Helm, and EC2 Compose configurations. Prometheus scrape configuration for Kind is documented in the [observability chart README](../infra/helm/observability/README.md).
