import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";

const FILE_URL = "postgresql://file_user:file-s3cret@db.internal:5432/app";
const ENV_URL = "postgresql://env_user:env-s3cret@localhost:5432/app";

let directory: string;

beforeAll(async () => {
  directory = await mkdtemp(path.join(tmpdir(), "sitepulse-server-env-"));
});

afterAll(async () => {
  await rm(directory, { recursive: true, force: true });
});

afterEach(() => {
  vi.unstubAllEnvs();
  vi.resetModules();
});

async function loadConfig() {
  vi.resetModules();
  return (await import("./env.js")).config;
}

describe("server database configuration", () => {
  it("uses DATABASE_URL when no file is configured (local development)", async () => {
    vi.stubEnv("DATABASE_URL_FILE", "");
    vi.stubEnv("DATABASE_URL", ENV_URL);

    expect((await loadConfig()).database.url).toBe(ENV_URL);
  });

  it("uses DATABASE_URL_FILE and prefers it over DATABASE_URL", async () => {
    const file = path.join(directory, "secret");
    await writeFile(file, `${FILE_URL}\n`);

    vi.stubEnv("DATABASE_URL_FILE", file);
    vi.stubEnv("DATABASE_URL", ENV_URL);

    expect((await loadConfig()).database.url).toBe(FILE_URL);
  });

  it("fails when DATABASE_URL_FILE is missing", async () => {
    vi.stubEnv("DATABASE_URL_FILE", path.join(directory, "missing"));
    vi.stubEnv("DATABASE_URL", ENV_URL);

    await expect(loadConfig()).rejects.toThrow(
      /DATABASE_URL_FILE could not be read/,
    );
  });

  it("fails when DATABASE_URL_FILE is empty", async () => {
    const file = path.join(directory, "empty");
    await writeFile(file, "");

    vi.stubEnv("DATABASE_URL_FILE", file);
    vi.stubEnv("DATABASE_URL", ENV_URL);

    await expect(loadConfig()).rejects.toThrow(/DATABASE_URL_FILE is empty/);
  });
});
