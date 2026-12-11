import { spawnSync } from "node:child_process";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

const cliPath = path.resolve(import.meta.dirname, "migrate-cli.ts");
const backendRoot = path.resolve(import.meta.dirname, "..", "..");

// Port 1 is not listening, so connection attempts fail immediately.
const UNREACHABLE_URL = "postgresql://cli_user:cli-s3cret@127.0.0.1:1/app";

let directory: string;

function runCli(env: Record<string, string>) {
  return spawnSync(process.execPath, ["--import", "tsx/esm", cliPath], {
    cwd: backendRoot,
    encoding: "utf8",
    timeout: 30_000,
    // A minimal environment: nothing is inherited from the developer's shell.
    env: { PATH: process.env.PATH ?? "", NODE_ENV: "production", ...env },
  });
}

beforeAll(async () => {
  directory = await mkdtemp(path.join(tmpdir(), "sitepulse-migrate-cli-"));
});

afterAll(async () => {
  await rm(directory, { recursive: true, force: true });
});

describe("migrate-cli database configuration", () => {
  it("fails clearly when no database configuration is provided", () => {
    const result = runCli({});

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain(
      "DATABASE_URL or DATABASE_URL_FILE is required",
    );
  });

  it("fails when DATABASE_URL_FILE points to a missing file", () => {
    const result = runCli({
      DATABASE_URL_FILE: path.join(directory, "missing"),
      DATABASE_URL: UNREACHABLE_URL,
    });

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("DATABASE_URL_FILE could not be read");
    expect(result.stderr).not.toContain("cli-s3cret");
  });

  it("fails when DATABASE_URL_FILE is empty", async () => {
    const emptyFile = path.join(directory, "empty");
    await writeFile(emptyFile, "");

    const result = runCli({ DATABASE_URL_FILE: emptyFile });

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("DATABASE_URL_FILE is empty");
  });

  it("connects using the file and never prints the credential", async () => {
    const secretFile = path.join(directory, "secret");
    await writeFile(secretFile, `${UNREACHABLE_URL}\n`);

    const result = runCli({
      DATABASE_URL_FILE: secretFile,
      // Would point somewhere else entirely if it were used.
      DATABASE_URL: "postgresql://wrong:wrong@127.0.0.1:2/other",
    });

    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain("Migration failed");
    // The file URL (port 1) was used, not DATABASE_URL (port 2).
    expect(result.stderr).toContain(":1");
    expect(result.stderr).not.toContain(":2/");
    expect(result.stdout + result.stderr).not.toContain("cli-s3cret");
  });
});
