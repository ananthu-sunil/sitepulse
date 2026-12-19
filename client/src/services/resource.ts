import { useCallback, useEffect, useSyncExternalStore } from "react";

/**
 * A small shared cache for GET requests: one in-flight request per key (two components asking for
 * the same data share it), the last good data kept while refreshing, optional polling while the tab
 * is visible, and invalidation after writes. Deliberately tiny instead of a data-fetching library:
 * SitePulse has a handful of read endpoints.
 */

export type ResourceState<T> = {
  data: T | undefined;
  error: unknown;
  /** No data yet and a request is running: show a skeleton. */
  loading: boolean;
  /** A request is running while older data is shown. */
  refreshing: boolean;
  /** When the data was last fetched successfully (ms since epoch), 0 if never. */
  updatedAt: number;
};

type Entry = {
  state: ResourceState<unknown>;
  inFlight: Promise<unknown> | null;
  fetcher: (() => Promise<unknown>) | null;
  listeners: Set<() => void>;
};

const EMPTY: ResourceState<never> = { data: undefined, error: undefined, loading: false, refreshing: false, updatedAt: 0 };
const cache = new Map<string, Entry>();

function entryFor(key: string): Entry {
  let entry = cache.get(key);
  if (!entry) {
    entry = { state: EMPTY, inFlight: null, fetcher: null, listeners: new Set() };
    cache.set(key, entry);
  }
  return entry;
}

function update(entry: Entry, patch: Partial<ResourceState<unknown>>) {
  entry.state = { ...entry.state, ...patch };
  entry.listeners.forEach((listener) => listener());
}

/** Fetches `key` unless a request for it is already running; returns that request. */
export function loadResource<T>(key: string, fetcher: () => Promise<T>): Promise<T> {
  const entry = entryFor(key);
  entry.fetcher = fetcher;
  if (entry.inFlight) {
    return entry.inFlight as Promise<T>;
  }
  const hasData = entry.state.data !== undefined;
  update(entry, { loading: !hasData, refreshing: hasData });
  const request = fetcher().then(
    (data) => {
      update(entry, { data, error: undefined, loading: false, refreshing: false, updatedAt: Date.now() });
      return data;
    },
    (error: unknown) => {
      // Keep showing the last good data; the error is shown next to it.
      update(entry, { error, loading: false, refreshing: false });
      throw error;
    },
  );
  entry.inFlight = request;
  request.then(
    () => { entry.inFlight = null; },
    () => { entry.inFlight = null; },
  );
  return request;
}

/** Marks every key starting with `prefix` as stale and refetches the ones that are on screen. */
export function invalidateResources(prefix: string): void {
  for (const [key, entry] of cache) {
    if (!key.startsWith(prefix)) continue;
    entry.state = { ...entry.state, updatedAt: 0 };
    if (entry.listeners.size > 0 && entry.fetcher) {
      loadResource(key, entry.fetcher).catch(() => undefined);
    }
  }
}

/** Puts known-good data into the cache (for example the response of a write). */
export function setResourceData<T>(key: string, data: T): void {
  update(entryFor(key), { data, error: undefined, updatedAt: Date.now() });
}

/** Test helper: forget everything. */
export function resetResources(): void {
  cache.clear();
}

export type UseResourceOptions = {
  /** Poll every N ms while the page is visible. */
  refreshMs?: number;
  /** Data younger than this is reused without a request when a component mounts. Default 5 s. */
  staleMs?: number;
};

/**
 * Subscribes to the cached resource `key`, loading it with `fetcher` when missing or stale.
 * `key` null means "not ready to fetch" (for example an invalid route parameter).
 */
export function useResource<T>(
  key: string | null,
  fetcher: () => Promise<T>,
  options: UseResourceOptions = {},
): ResourceState<T> & { reload: () => void } {
  const { refreshMs, staleMs = 5000 } = options;

  const subscribe = useCallback(
    (listener: () => void) => {
      if (!key) return () => undefined;
      const entry = entryFor(key);
      entry.listeners.add(listener);
      return () => { entry.listeners.delete(listener); };
    },
    [key],
  );
  const getSnapshot = useCallback(() => (key ? entryFor(key).state : EMPTY), [key]);
  const state = useSyncExternalStore(subscribe, getSnapshot, getSnapshot) as ResourceState<T>;

  // The latest fetcher is stored on the entry, so a re-rendered closure never causes a refetch.
  useEffect(() => {
    if (!key) return;
    const entry = entryFor(key);
    entry.fetcher = fetcher;
  });

  useEffect(() => {
    if (!key) return;
    const entry = entryFor(key);
    const fresh = entry.state.updatedAt > 0 && Date.now() - entry.state.updatedAt < staleMs;
    if (!fresh) {
      loadResource(key, entry.fetcher ?? fetcher).catch(() => undefined);
    }
    if (!refreshMs) return;
    const timer = setInterval(() => {
      if (typeof document !== "undefined" && document.visibilityState === "hidden") return;
      loadResource(key, entry.fetcher ?? fetcher).catch(() => undefined);
    }, refreshMs);
    return () => clearInterval(timer);
    // fetcher is intentionally not a dependency (see above).
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, refreshMs, staleMs]);

  const reload = useCallback(() => {
    if (!key) return;
    const entry = entryFor(key);
    loadResource(key, entry.fetcher ?? fetcher).catch(() => undefined);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);

  return { ...state, reload };
}
