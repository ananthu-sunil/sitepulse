import { defineConfig } from "vitest/config";
import react from "@vitejs/plugin-react";

// Development only: `npm run dev` proxies /api to a running SitePulse. The default is the Docker
// Compose stack, whose nginx (localhost:8080) proxies /api/ to the API server. The production
// build never contains this: there the client's nginx serves the files and proxies /api/.
const apiProxyTarget = process.env.SITEPULSE_API_PROXY ?? "http://localhost:8080";

// https://vite.dev/config/
export default defineConfig({
  plugins: [react()],
  server: {
    proxy: {
      "/api": { target: apiProxyTarget, changeOrigin: true },
    },
  },
  build: {
    // No source maps in the image: nginx would serve them to anyone.
    sourcemap: false,
  },
  test: {
    environment: "jsdom",
    setupFiles: ["./src/test/setup.ts"],
    restoreMocks: true,
  },
});
