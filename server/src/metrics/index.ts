import type { Registry } from "@prometheus-io/client";
import { createHttpMetrics, type HttpMetrics, type HttpMetricsOptions } from "./http-metrics.js";
import { createServerRegistry, type RegistryOptions } from "./registry.js";

export { createMetricsHandler } from "./endpoint.js";
export { createHttpMetrics, routeLabel, UNMATCHED_ROUTE } from "./http-metrics.js";
export { createServerRegistry } from "./registry.js";

export type ServerMetrics = {
  registry: Registry;
  http: HttpMetrics;
};

export type ServerMetricsOptions = RegistryOptions & HttpMetricsOptions;

/**
 * Creates a complete, independent set of server metrics: one private registry with the default
 * Node.js collectors and the HTTP metrics. createApp() creates one per app unless it is given
 * one, so tests can build as many apps as they like.
 */
export function createServerMetrics(options: ServerMetricsOptions = {}): ServerMetrics {
  const registry = createServerRegistry(options);

  return {
    registry,
    http: createHttpMetrics(registry, options),
  };
}
