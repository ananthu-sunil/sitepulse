import { resolveDatabaseUrl } from "./database-url.js";

export const databaseConfig = {
  databaseUrl: resolveDatabaseUrl(),
};
