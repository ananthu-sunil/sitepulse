import { ApiError } from "../services/api-client";
import { useResource } from "../services/resource";
import { sitepulseApi } from "../services/sitepulse-api";

export const API_READINESS_KEY = "api:ready";

/** Connection indicator from GET /ready (the API and its database). */
export function ApiStatus() {
  const { data, error, loading } = useResource(API_READINESS_KEY, () => sitepulseApi.getReadiness(), { refreshMs: 30_000, staleMs: 10_000 });

  let tone: "up" | "down" | "pending" = "pending";
  let label = "Connecting to API…";
  if (data?.status === "ready" && !error) {
    tone = "up";
    label = "API connected";
  } else if (error instanceof ApiError && error.status === 503) {
    tone = "down";
    label = "API up, database unreachable";
  } else if (error) {
    tone = "down";
    label = "API unreachable";
  } else if (loading) {
    tone = "pending";
  }

  return (
    <div className="api-status" role="status" aria-live="polite">
      <span className={`dot dot-${tone}`} aria-hidden="true" />
      {label}
    </div>
  );
}
