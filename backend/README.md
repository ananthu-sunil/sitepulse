# Shared backend package

`@sitepulse/backend` is the shared TypeScript package used by the API server and scan worker. It owns PostgreSQL access, schema migrations, target and scan persistence, scan execution, outbound URL safety checks, and health calculations. It does not start a web server or scheduler.

## Main areas

- `src/config/`: database pool configuration and resolution of `DATABASE_URL` or `DATABASE_URL_FILE`.
- `src/db/`: target/scan repositories, history queries, migration runner/CLI, SQL migrations, and test database helpers.
- `src/network/`: hostname resolution, IP safety checks, and safe outbound fetch behavior used by the scanner.
- `src/scanner/`: target scan and persistence orchestration.
- `src/health/`: health calculations based on scan history.

The package exports compiled modules through `package.json` exports. Build it before compiling/running consumers when working outside the root scripts:

```bash
npm run build --workspace=@sitepulse/backend
```

The build copies SQL migrations into `dist/db/migrations`. The Compose migration service runs `node backend/dist/db/migrate-cli.js` after PostgreSQL becomes healthy. Database URL resolution prefers a non-empty `DATABASE_URL_FILE`; otherwise it requires `DATABASE_URL`. Production Compose uses the file form so credentials are not container environment values.

## Development and checks

Install dependencies from the repository root with `npm ci`. Use `npm run typecheck --workspace=@sitepulse/backend`, `npm test --workspace=@sitepulse/backend`, or `npm run build --workspace=@sitepulse/backend`. Tests use Vitest and PostgreSQL helpers; configure `DATABASE_TEST_URL` as required by the test setup. The root README and `.env.example` describe the local Compose environment.

The backend package has no separate deployment unit: it is compiled into the server and worker images.
