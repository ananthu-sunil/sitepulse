// Init container for the server and worker Pods.
//
// Waits until every migration file bundled in this image is recorded in schema_migrations,
// then exits 0 so the main container can start. It only reads from the database; the
// migrations themselves are applied by the migration Job (backend/dist/db/migrate-cli.js).
//
// It runs with the image's own Node.js and "pg" module, so the check always matches the
// migrations the image expects. It never prints the database URL.
"use strict";

const { readdirSync, readFileSync } = require("node:fs");
const { createRequire } = require("node:module");

const { Client } = createRequire("/app/package.json")("pg");

const migrationsPath = process.env.MIGRATIONS_PATH;
const pollMs = Number(process.env.POLL_INTERVAL_SECONDS || "2") * 1000;
const expected = readdirSync(migrationsPath)
  .filter((file) => file.endsWith(".sql"))
  .sort();
const databaseUrl = readFileSync(process.env.DATABASE_URL_FILE, "utf8").trim();

async function missingMigrations() {
  const client = new Client({ connectionString: databaseUrl, connectionTimeoutMillis: 5000 });
  client.on("error", () => {});

  try {
    await client.connect();
    const { rows } = await client.query("SELECT filename FROM schema_migrations");
    const applied = new Set(rows.map((row) => row.filename));
    return expected.filter((file) => !applied.has(file));
  } finally {
    await client.end().catch(() => {});
  }
}

async function main() {
  console.log(`Expecting ${expected.length} migrations: ${expected.join(", ")}`);

  for (;;) {
    try {
      const missing = await missingMigrations();

      if (missing.length === 0) {
        console.log("All migrations are applied. Starting the application.");
        return;
      }

      console.log(`Waiting for the migration Job. Not applied yet: ${missing.join(", ")}`);
    } catch (error) {
      // 42P01: schema_migrations does not exist yet (the Job has not started).
      const reason = error && error.code === "42P01" ? "schema_migrations does not exist yet" : (error && error.code) || "database not reachable";
      console.log(`Waiting for the migration Job: ${reason}`);
    }

    await new Promise((resolve) => setTimeout(resolve, pollMs));
  }
}

main();
