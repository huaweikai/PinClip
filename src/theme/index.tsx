import React, {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
} from "react";
import { listen } from "@tauri-apps/api/event";
import {
  getAppTheme,
  setAppTheme,
  type AppThemeSetting,
} from "../lib/tauri";

export type ResolvedTheme = "light" | "dark";

function getSystemTheme(): ResolvedTheme {
  if (typeof window !== "undefined" && window.matchMedia) {
    return window.matchMedia("(prefers-color-scheme: dark)").matches
      ? "dark"
      : "light";
  }
  return "light";
}

interface ThemeContextValue {
  themeSetting: AppThemeSetting;
  resolvedTheme: ResolvedTheme;
  setTheme: (next: AppThemeSetting) => Promise<void>;
}

const ThemeContext = createContext<ThemeContextValue | null>(null);

export function ThemeProvider({ children }: { children: React.ReactNode }) {
  const [themeSetting, setThemeSetting] = useState<AppThemeSetting>("auto");
  const [systemTheme, setSystemTheme] = useState<ResolvedTheme>(() =>
    getSystemTheme()
  );

  useEffect(() => {
    void getAppTheme()
      .then((t) => {
        if (t === "auto" || t === "light" || t === "dark") {
          setThemeSetting(t);
        }
      })
      .catch(() => {});

    let disposed = false;
    let unlisten: (() => void) | undefined;

    void listen<AppThemeSetting>("app:theme-changed", (event) => {
      const next = event.payload;
      if (next === "auto" || next === "light" || next === "dark") {
        setThemeSetting(next);
      }
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });

    const mql = window.matchMedia("(prefers-color-scheme: dark)");
    const onMediaChange = (e: MediaQueryListEvent) => {
      setSystemTheme(e.matches ? "dark" : "light");
    };
    mql.addEventListener("change", onMediaChange);

    return () => {
      disposed = true;
      unlisten?.();
      mql.removeEventListener("change", onMediaChange);
    };
  }, []);

  const resolvedTheme: ResolvedTheme =
    themeSetting === "auto" ? systemTheme : themeSetting;

  useEffect(() => {
    document.documentElement.classList.toggle("dark", resolvedTheme === "dark");
  }, [resolvedTheme]);

  const setTheme = useCallback(async (next: AppThemeSetting) => {
    setThemeSetting(next);
    try {
      const saved = await setAppTheme(next);
      setThemeSetting(saved);
    } catch {
      // Keep local state if outside Tauri
    }
  }, []);

  const value = useMemo(
    () => ({ themeSetting, resolvedTheme, setTheme }),
    [themeSetting, resolvedTheme, setTheme]
  );

  return <ThemeContext.Provider value={value}>{children}</ThemeContext.Provider>;
}

export function useTheme(): ThemeContextValue {
  const ctx = useContext(ThemeContext);
  if (!ctx) {
    throw new Error("useTheme must be used within ThemeProvider");
  }
  return ctx;
}
