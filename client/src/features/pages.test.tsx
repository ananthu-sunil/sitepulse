import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { health, mockApi, scan, target } from "../test/fixtures";
import { renderApp } from "../test/render";

afterEach(() => vi.unstubAllGlobals());

/** Two monitors: one up, one down with a 503, plus readiness. */
function twoMonitors() {
  return mockApi({
    "GET /ready": { status: 200, body: { status: "ready" } },
    "GET /targets": { status: 200, body: [target(1, "https://up.example.com"), target(2, "https://down.example.com")] },
    "GET /targets/1/status": { status: 200, body: health({ averageResponseTimeMs: 100, uptimePercentage: 100 }) },
    "GET /targets/2/status": { status: 200, body: health({ status: "down", averageResponseTimeMs: 300, uptimePercentage: 50, consecutiveFailures: 3 }) },
    "GET /targets/1/scans": { status: 200, body: [scan(1, 1), scan(2, 1)] },
    "GET /targets/2/scans": { status: 200, body: [scan(3, 2, { statusCode: 503, available: false }), scan(4, 2)] },
  });
}

describe("Overview", () => {
  it("shows a skeleton, then the statistics computed from the API", async () => {
    twoMonitors();
    renderApp("/");
    expect(screen.getByLabelText("Loading monitors")).toBeTruthy();

    const summary = await screen.findByRole("region", { name: "Summary" });
    expect(within(summary).getByText("Monitored websites").parentElement?.textContent).toContain("2");
    expect(within(summary).getByText("Operational").parentElement?.textContent).toContain("1");
    expect(within(summary).getByText("Avg. response time").parentElement?.textContent).toContain("200 ms");
    expect(within(summary).getByText("Avg. uptime").parentElement?.textContent).toContain("75.0%");

    const attention = screen.getByRole("region", { name: "Needs attention" });
    expect(within(attention).getByText("down.example.com")).toBeTruthy();
    expect(within(attention).getByText("HTTP 503")).toBeTruthy();
    expect(within(attention).getByText("3 failed in a row")).toBeTruthy();
  });

  it("shows an empty state with a call to action when there are no monitors", async () => {
    mockApi({ "GET /targets": { status: 200, body: [] }, "GET /ready": { status: 200, body: { status: "ready" } } });
    renderApp("/");
    expect(await screen.findByText("No websites are monitored yet")).toBeTruthy();
    expect(screen.getByRole("link", { name: /Add your first monitor/ }).getAttribute("href")).toBe("/monitors?new=1");
  });

  it("shows an error with a working retry", async () => {
    let fail = true;
    mockApi({
      "GET /ready": { status: 200, body: { status: "ready" } },
      "GET /targets": () => (fail ? { status: 500, body: { error: "Failed to list monitored targets" } } : { status: 200, body: [] }),
    });
    renderApp("/");
    const alert = await screen.findByRole("alert", undefined, { timeout: 3000 });
    expect(alert.textContent).toContain("Failed to list monitored targets");
    fail = false;
    await userEvent.click(within(alert).getByRole("button", { name: /Try again/ }));
    expect(await screen.findByText("No websites are monitored yet")).toBeTruthy();
  });

  it("does not request the same data twice when two components need it", async () => {
    const { calls } = twoMonitors();
    renderApp("/");
    await screen.findByRole("region", { name: "Summary" });
    expect(calls.filter((c) => c.path === "/targets")).toHaveLength(1);
    expect(calls.filter((c) => c.path.startsWith("/targets/1/status"))).toHaveLength(1);
  });
});

describe("Monitors", () => {
  it("lists monitors with their status and filters them", async () => {
    twoMonitors();
    renderApp("/monitors");
    const table = await screen.findByRole("table");
    expect(within(table).getByRole("link", { name: "up.example.com" }).getAttribute("href")).toBe("/monitors/1");
    expect(within(table).getAllByText("Down").length).toBeGreaterThan(0);

    await userEvent.click(screen.getByRole("button", { name: /^Down/ }));
    expect(within(screen.getByRole("table")).queryByText("up.example.com")).toBeNull();

    await userEvent.click(screen.getByRole("button", { name: /^All/ }));
    await userEvent.type(screen.getByLabelText("Search monitors by URL"), "nothing-matches");
    expect(screen.getByText("No matching monitors")).toBeTruthy();
  });

  it("validates the URL before sending anything", async () => {
    const { calls } = twoMonitors();
    renderApp("/monitors?new=1");
    const dialog = await screen.findByRole("dialog", { name: "Add monitor" });
    await userEvent.click(within(dialog).getByRole("button", { name: "Add monitor" }));
    expect(within(dialog).getByRole("alert").textContent).toContain("Enter the URL");

    await userEvent.type(within(dialog).getByLabelText("Website URL"), "example.com");
    await userEvent.click(within(dialog).getByRole("button", { name: "Add monitor" }));
    expect(within(dialog).getByRole("alert").textContent).toContain("must start with http");
    expect(within(dialog).getByLabelText("Website URL").getAttribute("aria-invalid")).toBe("true");
    expect(calls.some((c) => c.method === "POST")).toBe(false);
  });

  it("shows the server's conflict error", async () => {
    mockApi({
      "GET /ready": { status: 200, body: { status: "ready" } },
      "GET /targets": { status: 200, body: [] },
      "POST /targets": { status: 409, body: { error: "Target URL already exists" } },
    });
    renderApp("/monitors?new=1");
    const dialog = await screen.findByRole("dialog", { name: "Add monitor" });
    await userEvent.type(within(dialog).getByLabelText("Website URL"), "https://example.com");
    await userEvent.click(within(dialog).getByRole("button", { name: "Add monitor" }));
    expect((await within(dialog).findByRole("alert")).textContent).toContain("already monitored");
  });

  it("creates a monitor and opens its page", async () => {
    const created = target(9, "https://new.example.com");
    const { calls } = mockApi({
      "GET /ready": { status: 200, body: { status: "ready" } },
      "GET /targets": { status: 200, body: [] },
      "POST /targets": { status: 201, body: created },
      "GET /targets/9": { status: 200, body: created },
      "GET /targets/9/status": { status: 200, body: health({ status: "unknown", uptimePercentage: null, averageResponseTimeMs: null }) },
      "GET /targets/9/scans": { status: 200, body: [] },
    });
    renderApp("/monitors");
    await userEvent.click(await screen.findByRole("button", { name: "Add monitor" }));
    const dialog = screen.getByRole("dialog", { name: "Add monitor" });
    await userEvent.type(within(dialog).getByLabelText("Website URL"), "  https://new.example.com ");
    await userEvent.click(within(dialog).getByRole("button", { name: "Add monitor" }));

    expect(await screen.findByRole("heading", { level: 1, name: /new\.example\.com/ })).toBeTruthy();
    expect(calls.find((c) => c.method === "POST")?.body).toEqual({ url: "https://new.example.com" });
    expect(await screen.findByText("Waiting for the first check")).toBeTruthy();
    expect(screen.getAllByText("Pending").length).toBeGreaterThan(0);
  });
});

describe("Monitor details", () => {
  function detailApi(active = true) {
    let current = target(2, "https://down.example.com", active);
    return mockApi({
      "GET /ready": { status: 200, body: { status: "ready" } },
      "GET /targets/2": () => ({ status: 200, body: current }),
      "GET /targets/2/status": { status: 200, body: health({ status: "down", uptimePercentage: 50, consecutiveFailures: 1 }) },
      "GET /targets/2/scans": { status: 200, body: [scan(3, 2, { statusCode: 503, available: false, responseTimeMs: 80 }), scan(4, 2, { responseTimeMs: 140 })] },
      "PATCH /targets/2": (_url, init) => {
        current = { ...current, active: JSON.parse(String(init.body)).active };
        return { status: 200, body: current };
      },
    });
  }

  it("shows the metrics the API exposes", async () => {
    detailApi();
    renderApp("/monitors/2");
    const state = await screen.findByRole("region", { name: "Current state" });
    await waitFor(() => expect(within(state).getByText("503")).toBeTruthy());
    expect(within(state).getByText("80 ms")).toBeTruthy();
    expect(within(state).getByText("50.0%")).toBeTruthy();
    expect(screen.getByRole("img", { name: "Last 2 checks: 1 available, 1 failed" })).toBeTruthy();
    expect(screen.getByText("Not available", { selector: ".nav-tag" })).toBeTruthy();
  });

  it("pauses only after confirmation", async () => {
    const { calls } = detailApi();
    renderApp("/monitors/2");
    await userEvent.click(await screen.findByRole("button", { name: /Pause/ }));
    const dialog = screen.getByRole("dialog", { name: "Pause monitoring?" });
    await userEvent.click(within(dialog).getByRole("button", { name: "Cancel" }));
    expect(calls.some((c) => c.method === "PATCH")).toBe(false);

    await userEvent.click(screen.getByRole("button", { name: /Pause/ }));
    await userEvent.click(within(screen.getByRole("dialog", { name: "Pause monitoring?" })).getByRole("button", { name: "Pause monitoring" }));
    await waitFor(() => expect(calls.find((c) => c.method === "PATCH")?.body).toEqual({ active: false }));
    expect(await screen.findByRole("button", { name: /Resume monitoring/ })).toBeTruthy();
    expect(screen.getAllByText("Paused").length).toBeGreaterThan(0);
  });

  it("shows not found for an unknown or invalid ID", async () => {
    mockApi({ "GET /ready": { status: 200, body: { status: "ready" } }, "GET /targets/99": { status: 404, body: { error: "Target not found" } } });
    renderApp("/monitors/99");
    expect(await screen.findByText("Monitor not found")).toBeTruthy();
  });

  it("never renders a non-http URL as a link", async () => {
    mockApi({
      "GET /ready": { status: 200, body: { status: "ready" } },
      "GET /targets/5": { status: 200, body: target(5, "javascript:alert(1)") },
      "GET /targets/5/status": { status: 200, body: health() },
      "GET /targets/5/scans": { status: 200, body: [] },
    });
    renderApp("/monitors/5");
    await screen.findByRole("region", { name: "Current state" });
    expect(document.querySelector('a[href^="javascript"]')).toBeNull();
  });
});

describe("Incidents and navigation", () => {
  it("says incidents are not available and lists current outages", async () => {
    twoMonitors();
    renderApp("/incidents");
    expect(screen.getByText("Incident history is not available yet.")).toBeTruthy();
    const outages = screen.getByRole("region", { name: "Current outages" });
    expect(await within(outages).findByText("down.example.com")).toBeTruthy();
    expect(within(outages).queryByText("up.example.com")).toBeNull();
  });

  it("marks the current page in the navigation", async () => {
    twoMonitors();
    renderApp("/settings");
    const nav = screen.getByRole("complementary", { name: "Main navigation" });
    expect(within(nav).getByRole("link", { name: "Settings" }).getAttribute("aria-current")).toBe("page");
    expect(await within(nav).findByText("API connected")).toBeTruthy();
  });
});
