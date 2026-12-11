import { resolveDatabaseUrl } from "../config/database-url.js";
import { migrate } from "./migrate.js";

const databaseUrl =
  process.argv[2] === "test"
    ? process.env.DATABASE_TEST_URL
    : resolveDatabaseUrl();

if (!databaseUrl) {
  throw new Error("DATABASE_TEST_URL is required");
}

migrate(databaseUrl).catch((error) => {
  console.error("Migration failed:", error);
  process.exit(1);
});
