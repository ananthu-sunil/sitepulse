import type { Pool } from "pg";
import { listActiveMonitoredTargets } from "@sitepulse/backend/db/monitored-targets.js";
import { performScan } from "@sitepulse/backend/scanner/perform-scan.js";
import type { ScanOutcome } from "./metrics/worker-metrics.js";

/** Called once per completed scan with its outcome and duration in seconds. */
export type ScanObserver = (outcome: ScanOutcome, durationSeconds: number) => void;

export async function runScanCycle(
  db: Pool,
  observeScan?: ScanObserver,
  now: () => number = () => performance.now(),
): Promise<void> {
  const targets = await listActiveMonitoredTargets(db);

  for (const target of targets) {
    const startedAt = now();
    let outcome: ScanOutcome = "success";

    try {
      await performScan(db, target.id);
    } catch (error) {
      outcome = "failure";
      console.error(`Scan failed for target ${target.id}:`, error);
    }

    // Recording metrics must never stop the remaining targets from being scanned.
    try {
      observeScan?.(outcome, (now() - startedAt) / 1000);
    } catch (error) {
      console.error("Failed to record scan metrics:", error);
    }
  }
}