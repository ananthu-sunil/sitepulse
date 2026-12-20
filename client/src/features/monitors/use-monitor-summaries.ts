import { loadMonitorSummaries, MONITOR_SUMMARIES_KEY } from "../../services/monitors";
import { useResource } from "../../services/resource";

/** Poll interval of the list views. The worker checks every few seconds; 15 s keeps the API load low. */
export const LIST_REFRESH_MS = 15_000;

/** All monitors with their health and latest checks; shared by Overview, Monitors and Incidents. */
export function useMonitorSummaries() {
  return useResource(MONITOR_SUMMARIES_KEY, loadMonitorSummaries, { refreshMs: LIST_REFRESH_MS });
}
