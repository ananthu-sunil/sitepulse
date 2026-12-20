/**
 * Client-side check of a monitor URL, mirroring server/src/targets/schema.ts (a valid URL that
 * uses http or https). The server stays the authority: its 400/409 answers are shown as well.
 * Returns an error message, or null when the URL is acceptable.
 */
export function validateMonitorUrl(raw: string): string | null {
  const value = raw.trim();
  if (!value) return "Enter the URL of the website to monitor.";
  if (!/^https?:\/\//i.test(value)) return "The URL must start with http:// or https://.";
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    return "This is not a valid URL.";
  }
  if (!parsed.hostname) return "The URL needs a host name, for example https://example.com.";
  return null;
}
