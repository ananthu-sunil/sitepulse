import { BrowserRouter, Link, Route, Routes } from "react-router";
import { EmptyState } from "../components/feedback";
import { IncidentsPage } from "../features/incidents/IncidentsPage";
import { MonitorDetailPage } from "../features/monitors/MonitorDetailPage";
import { MonitorsPage } from "../features/monitors/MonitorsPage";
import { OverviewPage } from "../features/overview/OverviewPage";
import { SettingsPage } from "../features/settings/SettingsPage";
import { useTheme } from "../services/theme";
import { Layout } from "./Layout";
import { ThemeContext } from "./theme-context";

export function AppRoutes() {
  return (
    <Routes>
      <Route element={<Layout />}>
        <Route index element={<OverviewPage />} />
        <Route path="monitors" element={<MonitorsPage />} />
        <Route path="monitors/:id" element={<MonitorDetailPage />} />
        <Route path="incidents" element={<IncidentsPage />} />
        <Route path="settings" element={<SettingsPage />} />
        <Route path="*" element={<NotFoundPage />} />
      </Route>
    </Routes>
  );
}

function NotFoundPage() {
  return (
    <div className="card">
      <EmptyState icon="search" title="Page not found" action={<Link className="btn" to="/">Go to the overview</Link>}>
        This address does not exist in SitePulse.
      </EmptyState>
    </div>
  );
}

export function App() {
  const theme = useTheme();
  return (
    <ThemeContext.Provider value={theme}>
      <BrowserRouter>
        <AppRoutes />
      </BrowserRouter>
    </ThemeContext.Provider>
  );
}
