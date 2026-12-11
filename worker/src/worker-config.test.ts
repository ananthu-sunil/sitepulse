import { spawnSync } from "node:child_process";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

const workerPath = path.resolve(import.meta.dirname, "worker.ts");
const workerRoot = path.resolve(import.meta.dirname, "..");

let directory: string;

function runWorker(env: Record<string, string>) {
  return spawnSync(process.execPath, ["--import", "tsx/esm", workerPath], {
    cwd: workerRoot,
    encoding: "utf8",
    timeout: 30_000,
    env: {
      PATH: process.env.PATH ?? "",
      NODE_ENV: "production",
      SCAN_INTERVAL_MS: "5000",
      ...env,
    },
  });
}

beforeAll(async () => {
  directory = await mkdtemp(path.join(tmpdir(), "sitepulse-worker-config-"));
});

afterAll(async () => {
  await rm(directory, { recursive: true, force: true });
});

describe("worker database configuration", () => {
  it("fails when neither DATABASE_URL nor DATABASE_URL_FILE is set", () => {
    const result = runWorker({});

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain(
      "DATABASE_URL or DATABASE_URL_FILE is required",
    );
  });

  it("fails when DATABASE_URL_FILE points to a missing file", () => {
    const result = runWorker({
      DATABASE_URL_FILE: path.join(directory, "missing"),
      DATABASE_URL: "postgresql://worker_user:worker-s3cret@127.0.0.1:1/app",
    });

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("DATABASE_URL_FILE could not be read");
    expect(result.stderr).not.toContain("worker-s3cret");
  });

  it("fails when DATABASE_URL_FILE is empty", async () => {
    const emptyFile = path.join(directory, "empty");
    await writeFile(emptyFile, "\n");

    const result = runWorker({ DATABASE_URL_FILE: emptyFile });

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("DATABASE_URL_FILE is empty");
  });
});
