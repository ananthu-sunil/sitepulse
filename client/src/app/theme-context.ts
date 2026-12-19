import { createContext, useContext } from "react";
import type { Theme, ThemePreference } from "../services/theme";

export type ThemeContextValue = {
  preference: ThemePreference;
  /** The theme in effect ("system" resolved). */
  theme: Theme;
  setPreference: (value: ThemePreference) => void;
};

export const ThemeContext = createContext<ThemeContextValue>({ preference: "system", theme: "light", setPreference: () => undefined });

export const useThemeContext = () => useContext(ThemeContext);
