import { readFileSync } from "node:fs";

/**
 * Resolves the PostgreSQL connection string for a SitePulse process.
 *
 * Precedence (deterministic):
 *   1. DATABASE_URL_FILE, when set to a non-empty value. The file is the only
 *      source in that case. DATABASE_URL is ignored, and a missing, unreadable
 *      or empty file is an error (there is no silent fallback).
 *   2. DATABASE_URL.
 *
 * Production uses DATABASE_URL_FILE so the credential never appears in Docker
 * container metadata. Local development keeps using DATABASE_URL.
 *
 * Error messages never contain the connection string or the file contents.
 */
export function resolveDatabaseUrl(
  env: NodeJS.ProcessEnv = process.env,
): string {
  const file = env.DATABASE_URL_FILE;

  if (file !== undefined && file.trim() !== "") {
    return validate(readSecretFile(file), `DATABASE_URL_FILE (${file})`);
  }

  const direct = env.DATABASE_URL;

  if (direct === undefined || direct.trim() === "") {
    throw new Error("DATABASE_URL or DATABASE_URL_FILE is required");
  }

  return validate(direct.trim(), "DATABASE_URL");
}

function readSecretFile(file: string): string {
  let contents: string;

  try {
    contents = readFileSync(file, "utf8");
  } catch (error) {
    const code =
      error instanceof Error && "code" in error ? String(error.code) : "unknown";

    throw new Error(`DATABASE_URL_FILE could not be read (${file}): ${code}`);
  }

  const value = contents.trim();

  if (value === "") {
    throw new Error(`DATABASE_URL_FILE is empty (${file})`);
  }

  return value;
}

function validate(value: string, source: string): string {
  if (!URL.canParse(value)) {
    throw new Error(`${source} does not contain a valid URL`);
  }

  return value;
}
