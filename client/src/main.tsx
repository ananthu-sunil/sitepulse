import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { App } from "./app/App";
import { applyTheme, readThemePreference, resolveTheme } from "./services/theme";
import "./styles/global.css";

// Apply the theme before the first render, so a dark-theme user never sees a light flash.
applyTheme(resolveTheme(readThemePreference()));

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
