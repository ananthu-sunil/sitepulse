import { describe, expect, it } from "vitest";
import { labelValues, parseExposition, sampleValue } from "./exposition.js";

describe("parseExposition (test helper)", () => {
  it("parses counters, histograms and escaped label values", () => {
    const text = [
      "# HELP a_total A counter.",
      "# TYPE a_total counter",
      'a_total{route="/x",note="say \\"hi\\" \\\\ \\n"} 3',
      "# HELP d_seconds A histogram.",
      "# TYPE d_seconds histogram",
      'd_seconds_bucket{le="0.5"} 1',
      'd_seconds_bucket{le="+Inf"} 2',
      "d_seconds_sum 1.25",
      "d_seconds_count 2",
      "",
    ].join("\n");

    const parsed = parseExposition(text);

    expect(sampleValue(parsed, "a_total", { route: "/x" })).toBe(3);
    expect(parsed.samples[0]?.labels.note).toBe('say "hi" \\ \n');
    expect(sampleValue(parsed, "d_seconds_bucket", { le: "+Inf" })).toBe(2);
    expect(labelValues(parsed, "a_total", "route")).toEqual(["/x"]);
  });

  it("accepts the special float values Prometheus accepts, in any case", () => {
    const parsed = parseExposition("# TYPE a gauge\na{k=\"1\"} Nan\na{k=\"2\"} +Inf\na{k=\"3\"} -Inf\na{k=\"4\"} NaN\n");

    expect(parsed.samples.map((sample) => sample.value)).toEqual([NaN, Infinity, -Infinity, NaN]);
  });

  it.each([
    ["a sample without a TYPE line", "orphan_total 1\n"],
    ["a missing trailing newline", "# TYPE a gauge\na 1"],
    ["a bad value", "# TYPE a gauge\na one\n"],
    ["an unterminated label value", '# TYPE a gauge\na{x="1} 1\n'],
    ["an unknown type", "# TYPE a thing\n"],
    ["a duplicate label", '# TYPE a gauge\na{x="1",x="2"} 1\n'],
  ])("rejects %s", (_name, text) => {
    expect(() => parseExposition(text)).toThrow();
  });
});
