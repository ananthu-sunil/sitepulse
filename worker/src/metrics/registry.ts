import { collectDefaultMetrics, Registry } from "@prometheus-io/client";

export type RegistryOptions = {
  /** Register the standard Node.js process metrics (memory, CPU, event loop, GC). Default: true. */
  collectDefaults?: boolean;
};

/**
 * Creates a new, private metrics registry for the worker.
 *
 * It is separate from the server's registry (they are different processes anyway), and nothing
 * is registered in the library's global registry, so tests can create as many as they like
 * without "metric has already been registered" errors. collectDefaultMetrics() throws when it
 * is called twice on the SAME registry, which is why it is called here once per new registry.
 */
export function createWorkerRegistry(options: RegistryOptions = {}): Registry {
  const registry = new Registry();

  if (options.collectDefaults ?? true) {
    collectDefaultMetrics({ register: registry });
  }

  return registry;
}
