import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { resolveDatabaseUrl } from "./database-url.js";

const FILE_URL = "postgresql://file_user:file-s3cret@db.internal:5432/app";
const ENV_URL = "postgresql://env_user:env-s3cret@localhost:5432/app";

let directory: string;
let goodFile: string;
let emptyFile: string;
let whitespaceFile: string;
let invalidFile: string;
let missingFile: string;

beforeAll(async () => {
  directory = await mkdtemp(path.join(tmpdir(), "sitepulse-db-url-"));
  goodFile = path.join(directory, "good");
  emptyFile = path.join(directory, "empty");
  whitespaceFile = path.join(directory, "whitespace");
  invalidFile = path.join(directory, "invalid");
  missingFile = path.join(directory, "does-not-exist");

  await writeFile(goodFile, `${FILE_URL}\n`);
  await writeFile(emptyFile, "");
  await writeFile(whitespaceFile, " \n\t\n");
  await writeFile(invalidFile, "not-a-url-but-secret-text");
});

afterAll(async () => {
  await rm(directory, { recursive: true, force: true });
});

describe("resolveDatabaseUrl", () => {
  describe("DATABASE_URL (local development)", () => {
    it("returns DATABASE_URL when no file is configured", () => {
      expect(resolveDatabaseUrl({ DATABASE_URL: ENV_URL })).toBe(ENV_URL);
    });

    it("treats an empty DATABASE_URL_FILE as not configured", () => {
      expect(
        resolveDatabaseUrl({ DATABASE_URL: ENV_URL, DATABASE_URL_FILE: "" }),
      ).toBe(ENV_URL);
    });

    it("throws when neither variable is set", () => {
      expect(() => resolveDatabaseUrl({})).toThrow(
        "DATABASE_URL or DATABASE_URL_FILE is required",
      );
    });

    it("throws when DATABASE_URL is blank", () => {
      expect(() => resolveDatabaseUrl({ DATABASE_URL: "  " })).toThrow(
        "DATABASE_URL or DATABASE_URL_FILE is required",
      );
    });

    it("rejects an invalid DATABASE_URL without echoing it", () => {
      const act = () => resolveDatabaseUrl({ DATABASE_URL: "secret-nonsense" });

      expect(act).toThrow("DATABASE_URL does not contain a valid URL");
      expect(act).not.toThrow(/secret-nonsense/);
    });
  });

  describe("DATABASE_URL_FILE (production)", () => {
    it("reads the URL from the file and trims the trailing newline", () => {
      expect(resolveDatabaseUrl({ DATABASE_URL_FILE: goodFile })).toBe(
        FILE_URL,
      );
    });

    it("prefers the file when DATABASE_URL is also set", () => {
      expect(
        resolveDatabaseUrl({
          DATABASE_URL: ENV_URL,
          DATABASE_URL_FILE: goodFile,
        }),
      ).toBe(FILE_URL);
    });

    it("does not fall back to DATABASE_URL when the file is missing", () => {
      const act = () =>
        resolveDatabaseUrl({
          DATABASE_URL: ENV_URL,
          DATABASE_URL_FILE: missingFile,
        });

      expect(act).toThrow(/DATABASE_URL_FILE could not be read/);
      expect(act).toThrow(/ENOENT/);
    });

    it("does not fall back to DATABASE_URL when the file is empty", () => {
      expect(() =>
        resolveDatabaseUrl({
          DATABASE_URL: ENV_URL,
          DATABASE_URL_FILE: emptyFile,
        }),
      ).toThrow(/DATABASE_URL_FILE is empty/);
    });

    it("treats a whitespace-only file as empty", () => {
      expect(() =>
        resolveDatabaseUrl({ DATABASE_URL_FILE: whitespaceFile }),
      ).toThrow(/DATABASE_URL_FILE is empty/);
    });

    it("fails when the path is a directory", () => {
      expect(() => resolveDatabaseUrl({ DATABASE_URL_FILE: directory })).toThrow(
        /DATABASE_URL_FILE could not be read/,
      );
    });

    it("rejects invalid file contents without echoing them", () => {
      const act = () => resolveDatabaseUrl({ DATABASE_URL_FILE: invalidFile });

      expect(act).toThrow(/does not contain a valid URL/);
      expect(act).not.toThrow(/secret-text/);
    });

    it("never includes the secret in error messages", () => {
      for (const env of [
        { DATABASE_URL_FILE: missingFile, DATABASE_URL: ENV_URL },
        { DATABASE_URL_FILE: emptyFile, DATABASE_URL: ENV_URL },
        { DATABASE_URL_FILE: invalidFile },
      ]) {
        try {
          resolveDatabaseUrl(env);
          expect.unreachable();
        } catch (error) {
          const message = (error as Error).message;

          expect(message).not.toContain("s3cret");
          expect(message).not.toContain(ENV_URL);
        }
      }
    });
  });
});
