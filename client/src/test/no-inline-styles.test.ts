import { describe, expect, it } from "vitest";

/**
 * The nginx Content-Security-Policy allows styles only from the stylesheet (style-src 'self', no
 * 'unsafe-inline', no style-src-attr). React applies the `style` prop through the CSSOM, which CSP
 * does not restrict, so inline styles would work today. They would be blocked, though, as soon as
 * markup is rendered as HTML (server-side rendering) or a library writes the style attribute
 * directly. To keep the policy strict without relying on that detail, the application has no
 * inline styles at all: every style is a class in styles/global.css.
 */
const sources = import.meta.glob(["../**/*.{ts,tsx}", "!../**/*.test.{ts,tsx}", "!../test/**"], {
  query: "?raw",
  import: "default",
  eager: true,
}) as Record<string, string>;

const FORBIDDEN: [RegExp, string][] = [
  [/\bstyle=\{/, "an inline style prop (style={...})"],
  [/\.style\.|\.style\s*=|\bcssText\b/, "a direct style write (element.style)"],
  [/setAttribute\(\s*["']style["']/, "setAttribute(\"style\")"],
  [/dangerouslySetInnerHTML/, "dangerouslySetInnerHTML"],
  [/<style[\s>]/, "a <style> element"],
];

describe("Content-Security-Policy compatibility", () => {
  it("scans the application sources", () => {
    expect(Object.keys(sources).length).toBeGreaterThan(20);
  });

  it.each(Object.entries(sources))("%s uses no inline styles or raw HTML", (_file, source) => {
    const found = FORBIDDEN.filter(([pattern]) => pattern.test(source)).map(([, what]) => what);
    expect(found).toEqual([]);
  });
});
