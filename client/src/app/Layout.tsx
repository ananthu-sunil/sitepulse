import { useEffect, useState } from "react";
import { Link, NavLink, Outlet, useLocation } from "react-router";
import { Icon, type IconName } from "../components/Icon";
import { ApiStatus } from "./ApiStatus";
import { useThemeContext } from "./theme-context";

type NavItem = { to: string; label: string; icon: IconName; end?: boolean; tag?: string };

const NAV: NavItem[] = [
  { to: "/", label: "Overview", icon: "overview", end: true },
  { to: "/monitors", label: "Monitors", icon: "monitors" },
  // No incident API exists yet: the page explains that instead of showing invented data.
  { to: "/incidents", label: "Incidents", icon: "incidents", tag: "Soon" },
  { to: "/settings", label: "Settings", icon: "settings" },
];

/** The browser tab title of each route (screen readers announce it on navigation). */
function titleFor(pathname: string): string {
  if (pathname === "/") return "Overview";
  if (pathname === "/monitors") return "Monitors";
  if (pathname.startsWith("/monitors/")) return "Monitor details";
  if (pathname === "/incidents") return "Incidents";
  if (pathname === "/settings") return "Settings";
  return "Page not found";
}

function Logo() {
  return (
    <span className="brand-mark" aria-hidden="true">
      <Icon name="pulse" size={16} />
    </span>
  );
}

export function Layout() {
  const [open, setOpen] = useState(false);
  const location = useLocation();
  const { theme, setPreference } = useThemeContext();

  // Name the page (screen readers announce the new title).
  useEffect(() => {
    document.title = `${titleFor(location.pathname)} · SitePulse`;
  }, [location.pathname]);

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => event.key === "Escape" && setOpen(false);
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open]);

  const isDark = theme === "dark";

  return (
    <div className="shell">
      <a className="skip-link" href="#main">Skip to content</a>

      <aside className="sidebar" id="sidebar" data-open={open} aria-label="Main navigation">
        <Link className="brand" to="/" onClick={() => setOpen(false)}>
          <Logo />
          <span>SitePulse<small>Website monitoring</small></span>
        </Link>
        <nav className="nav">
          {NAV.map((item) => (
            <NavLink key={item.to} to={item.to} end={item.end} className="nav-link" onClick={() => setOpen(false)}>
              <Icon name={item.icon} />
              {item.label}
              {item.tag ? <span className="nav-tag" title="Not available yet: the API has no incident endpoints">{item.tag}</span> : null}
            </NavLink>
          ))}
        </nav>
        <div className="sidebar-footer">
          <ApiStatus />
          <button
            type="button"
            className="btn btn-ghost btn-sm"
            style={{ justifyContent: "flex-start", padding: 0 }}
            onClick={() => setPreference(isDark ? "light" : "dark")}
          >
            <Icon name={isDark ? "sun" : "moon"} size={14} />
            {isDark ? "Light theme" : "Dark theme"}
          </button>
        </div>
      </aside>
      <div className="backdrop" data-open={open} onClick={() => setOpen(false)} aria-hidden="true" />

      <div className="main">
        <div className="topbar">
          <button
            type="button"
            className="btn btn-ghost icon-btn"
            aria-label={open ? "Close navigation" : "Open navigation"}
            aria-expanded={open}
            aria-controls="sidebar"
            onClick={() => setOpen((v) => !v)}
          >
            <Icon name={open ? "close" : "menu"} size={18} />
          </button>
          <Link className="brand" to="/" style={{ padding: 0 }}>
            <Logo />
            <span>SitePulse</span>
          </Link>
        </div>
        <main id="main" className="content" tabIndex={-1}>
          <Outlet />
        </main>
      </div>
    </div>
  );
}
