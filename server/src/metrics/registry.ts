import { collectDefaultMetrics, Registry } from "prom-client";

export type RegistryOptions = {
  /** Register the standard Node.js process metrics (memory, CPU, event loop, GC). Default: true. */
  collectDefaults?: boolean;
};

/**
 * Creates a new, private metrics registry.
 *
 * Every call returns a separate registry on purpose: nothing is registered in prom-client's
 * global registry, so creating several apps (as the tests do) never raises "metric has already
 * been registered", and the server's metrics can never mix with another component's. Calling
 * collectDefaultMetrics() twice on the SAME registry throws, which is why it only happens here,
 * once per registry.
 */
export function createServerRegistry(options: RegistryOptions = {}): Registry {
  const registry = new Registry();

  if (options.collectDefaults ?? true) {
    collectDefaultMetrics({ register: registry });
  }

  return registry;
}
