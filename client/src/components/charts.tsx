import type { Scan } from "../types/api";
import { describeScan, formatDateTime, formatMs } from "../services/format";

/** Oldest first, for drawing left to right. The API returns newest first. */
function chronological(scans: Scan[]): Scan[] {
  return [...scans].reverse();
}

/**
 * One bar per check, newest on the right: green = available, red = not available. Empty slots on
 * the left when there are fewer checks than slots.
 */
export function CheckBar({ scans, slots = 60 }: { scans: Scan[]; slots?: number }) {
  const shown = chronological(scans.slice(0, slots));
  const empty = slots - shown.length;
  const failures = shown.filter((s) => !s.available).length;
  return (
    <div>
      <div
        className="checkbar"
        role="img"
        aria-label={`Last ${shown.length} checks: ${shown.length - failures} available, ${failures} failed`}
      >
        {Array.from({ length: empty }, (_, i) => <span key={`e${i}`} className="empty" />)}
        {shown.map((scan) => (
          <span key={scan.id} className={scan.available ? "ok" : "fail"} title={`${formatDateTime(scan.scannedAt)} · ${describeScan(scan)} · ${formatMs(scan.responseTimeMs)}`} />
        ))}
      </div>
      <div className="checkbar-axis" aria-hidden="true">
        <span>{shown.length ? formatDateTime(shown[0].scannedAt) : ""}</span>
        <span>Now</span>
      </div>
    </div>
  );
}

const WIDTH = 720;
const HEIGHT = 180;
const PAD = { top: 12, right: 12, bottom: 22, left: 44 };

function niceMax(value: number): number {
  if (value <= 0) return 100;
  const magnitude = 10 ** Math.floor(Math.log10(value));
  const step = [1, 2, 2.5, 5, 10].find((s) => s * magnitude >= value) ?? 10;
  return step * magnitude;
}

/** Response time of each check over time. Failed checks are marked in red at their measured time. */
export function ResponseTimeChart({ scans }: { scans: Scan[] }) {
  const points = chronological(scans);
  if (points.length < 2) {
    return <p className="muted">Not enough checks yet to draw a chart.</p>;
  }
  const max = niceMax(Math.max(...points.map((s) => s.responseTimeMs)));
  const innerW = WIDTH - PAD.left - PAD.right;
  const innerH = HEIGHT - PAD.top - PAD.bottom;
  const x = (i: number) => PAD.left + (i / (points.length - 1)) * innerW;
  const y = (ms: number) => PAD.top + innerH - (ms / max) * innerH;
  const line = points.map((s, i) => `${i === 0 ? "M" : "L"}${x(i).toFixed(1)},${y(s.responseTimeMs).toFixed(1)}`).join(" ");
  const area = `${line} L${x(points.length - 1).toFixed(1)},${PAD.top + innerH} L${PAD.left},${PAD.top + innerH} Z`;
  const ticks = [0, 0.5, 1].map((f) => max * f);
  // One unit for the whole axis.
  const axis = (ms: number) => (max >= 2000 ? `${(ms / 1000).toFixed(ms % 1000 ? 1 : 0)} s` : `${Math.round(ms)} ms`);
  const average = points.reduce((sum, s) => sum + s.responseTimeMs, 0) / points.length;

  return (
    <svg
      className="chart"
      viewBox={`0 0 ${WIDTH} ${HEIGHT}`}
      preserveAspectRatio="none"
      role="img"
      aria-label={`Response time of the last ${points.length} checks, average ${formatMs(average)}, maximum ${formatMs(Math.max(...points.map((s) => s.responseTimeMs)))}`}
    >
      {ticks.map((tick) => (
        <g key={tick}>
          <line className="grid-line" x1={PAD.left} x2={WIDTH - PAD.right} y1={y(tick)} y2={y(tick)} />
          <text className="axis-label" x={PAD.left - 6} y={y(tick) + 3} textAnchor="end">{axis(tick)}</text>
        </g>
      ))}
      <path className="area" d={area} />
      <path className="line" d={line} vectorEffect="non-scaling-stroke" />
      {points.map((s, i) => (!s.available ? <circle key={s.id} className="fail-point" cx={x(i)} cy={y(s.responseTimeMs)} r={3} /> : null))}
      <text className="axis-label" x={PAD.left} y={HEIGHT - 6}>{formatDateTime(points[0].scannedAt)}</text>
      <text className="axis-label" x={WIDTH - PAD.right} y={HEIGHT - 6} textAnchor="end">{formatDateTime(points[points.length - 1].scannedAt)}</text>
    </svg>
  );
}

/** A tiny response-time trend for table rows. */
export function Sparkline({ scans }: { scans: Scan[] }) {
  const points = chronological(scans);
  if (points.length < 2) return <span className="muted">—</span>;
  const max = Math.max(...points.map((s) => s.responseTimeMs), 1);
  const d = points
    .map((s, i) => `${i === 0 ? "M" : "L"}${((i / (points.length - 1)) * 96).toFixed(1)},${(26 - (s.responseTimeMs / max) * 24).toFixed(1)}`)
    .join(" ");
  return (
    <svg className="sparkline" viewBox="0 0 96 28" role="img" aria-label={`Response time trend of the last ${points.length} checks`}>
      <path d={d} />
    </svg>
  );
}
