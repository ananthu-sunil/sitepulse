/**
 * A small, strict parser for the Prometheus text exposition format (version 0.0.4).
 *
 * Tests use it to prove that /metrics returns well-formed output (not just text that happens to
 * contain a metric name) and to read sample values. It throws a descriptive error for anything
 * a Prometheus server would reject.
 */

export type Sample = {
  name: string;
  labels: Record<string, string>;
  value: number;
};

export type Exposition = {
  samples: Sample[];
  /** metric family name -> counter | gauge | histogram | summary | untyped */
  types: Map<string, string>;
  help: Map<string, string>;
};

const NAME = /^[a-zA-Z_:][a-zA-Z0-9_:]*$/;
const LABEL_NAME = /^[a-zA-Z_][a-zA-Z0-9_]*$/;
const TYPES = new Set(["counter", "gauge", "histogram", "summary", "untyped"]);
const SUFFIXES: Record<string, string[]> = {
  counter: [""],
  gauge: [""],
  untyped: [""],
  histogram: ["_bucket", "_sum", "_count"],
  summary: ["", "_sum", "_count"],
};

function parseValue(token: string, line: string): number {
  // Prometheus parses values with Go's ParseFloat, which accepts these special values in any
  // letter case. @prometheus-io/client writes "Nan" (for example the event loop mean before any sample).
  const special = token.toLowerCase();

  if (special === "+inf" || special === "inf" || special === "+infinity" || special === "infinity") return Infinity;
  if (special === "-inf" || special === "-infinity") return -Infinity;
  if (special === "nan") return NaN;

  if (!/^[-+]?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?$/.test(token)) {
    throw new Error(`Invalid sample value "${token}" in: ${line}`);
  }

  return Number(token);
}

function parseSampleLine(line: string): Sample {
  let i = 0;

  while (i < line.length && /[a-zA-Z0-9_:]/.test(line[i]!)) i++;

  const name = line.slice(0, i);

  if (!NAME.test(name)) {
    throw new Error(`Invalid metric name in: ${line}`);
  }

  const labels: Record<string, string> = {};

  if (line[i] === "{") {
    i++;

    while (line[i] !== "}") {
      const start = i;

      while (i < line.length && /[a-zA-Z0-9_]/.test(line[i]!)) i++;

      const labelName = line.slice(start, i);

      if (!LABEL_NAME.test(labelName) || line[i] !== "=" || line[i + 1] !== '"') {
        throw new Error(`Invalid label in: ${line}`);
      }

      i += 2;

      let value = "";

      for (;;) {
        const ch = line[i];

        if (ch === undefined) throw new Error(`Unterminated label value in: ${line}`);
        if (ch === '"') break;

        if (ch === "\\") {
          const next = line[i + 1];

          if (next === "\\") value += "\\";
          else if (next === '"') value += '"';
          else if (next === "n") value += "\n";
          else throw new Error(`Invalid escape in label value in: ${line}`);

          i += 2;
        } else {
          value += ch;
          i++;
        }
      }

      i++;

      if (labelName in labels) {
        throw new Error(`Duplicate label "${labelName}" in: ${line}`);
      }

      labels[labelName] = value;

      if (line[i] === ",") i++;
      else if (line[i] !== "}") throw new Error(`Expected "," or "}" in: ${line}`);
    }

    i++;
  }

  const rest = line.slice(i);
  const match = /^ (\S+)( -?\d+)?$/.exec(rest);

  if (!match) {
    throw new Error(`Invalid sample (expected "name{labels} value"): ${line}`);
  }

  return { name, labels, value: parseValue(match[1]!, line) };
}

export function parseExposition(text: string): Exposition {
  const samples: Sample[] = [];
  const types = new Map<string, string>();
  const help = new Map<string, string>();

  if (text.length > 0 && !text.endsWith("\n")) {
    throw new Error("Exposition output must end with a newline");
  }

  for (const line of text.split("\n")) {
    if (line === "") continue;

    if (line.startsWith("# HELP ")) {
      const [, , name, ...words] = line.split(" ");

      if (!name || !NAME.test(name)) throw new Error(`Invalid HELP line: ${line}`);

      help.set(name, words.join(" "));
    } else if (line.startsWith("# TYPE ")) {
      const [, , name, type] = line.split(" ");

      if (!name || !NAME.test(name) || !type || !TYPES.has(type)) {
        throw new Error(`Invalid TYPE line: ${line}`);
      }

      if (types.has(name)) throw new Error(`Duplicate TYPE for ${name}`);

      types.set(name, type);
    } else if (line.startsWith("#")) {
      continue;
    } else {
      samples.push(parseSampleLine(line));
    }
  }

  // Every sample must belong to a declared metric family.
  for (const sample of samples) {
    const belongs = [...types].some(([family, type]) =>
      (SUFFIXES[type] ?? [""]).some((suffix) => sample.name === `${family}${suffix}`),
    );

    if (!belongs) {
      throw new Error(`Sample ${sample.name} has no matching # TYPE line`);
    }
  }

  return { samples, types, help };
}

/** Returns the value of the one sample with this name whose labels include `labels`. */
export function sampleValue(
  exposition: Exposition,
  name: string,
  labels: Record<string, string> = {},
): number | undefined {
  const matches = exposition.samples.filter(
    (sample) =>
      sample.name === name &&
      Object.entries(labels).every(([key, value]) => sample.labels[key] === value),
  );

  if (matches.length > 1) {
    throw new Error(`${matches.length} samples match ${name} ${JSON.stringify(labels)}`);
  }

  return matches[0]?.value;
}

/** All distinct values of one label across the samples of one metric. */
export function labelValues(exposition: Exposition, name: string, label: string): string[] {
  const values = exposition.samples
    .filter((sample) => sample.name === name && label in sample.labels)
    .map((sample) => sample.labels[label]!);

  return [...new Set(values)].sort();
}
