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
  getAppLanguage,
  setAppLanguage,
  type AppLanguageSetting,
  type TranslatorPluginMeta,
} from "../lib/tauri";
import { zhCN, type TranslationDict, type TranslationKey } from "./locales/zh-CN";
import { en } from "./locales/en";

export type ResolvedLocale = "zh-CN" | "en";

const DICTS: Record<ResolvedLocale, TranslationDict> = {
  "zh-CN": zhCN,
  en,
};

function resolveLocale(setting: AppLanguageSetting): ResolvedLocale {
  if (setting === "zh-CN" || setting === "en") return setting;
  const nav = (typeof navigator !== "undefined" ? navigator.language : "en").toLowerCase();
  return nav.startsWith("zh") ? "zh-CN" : "en";
}

interface I18nContextValue {
  locale: ResolvedLocale;
  languageSetting: AppLanguageSetting;
  setLanguage: (next: AppLanguageSetting) => Promise<void>;
  t: (key: TranslationKey, vars?: Record<string, string | number>) => string;
  localizePlugin: (plugin: TranslatorPluginMeta) => { name: string; description: string };
}

const I18nContext = createContext<I18nContextValue | null>(null);

export function I18nProvider({ children }: { children: React.ReactNode }) {
  const [languageSetting, setLanguageSetting] = useState<AppLanguageSetting>("auto");

  useEffect(() => {
    void getAppLanguage()
      .then((lang) => {
        if (lang === "auto" || lang === "zh-CN" || lang === "en") {
          setLanguageSetting(lang);
        }
      })
      .catch(() => {});

    let disposed = false;
    let unlisten: (() => void) | undefined;

    void listen<AppLanguageSetting>("app:language-changed", (event) => {
      const next = event.payload;
      if (next === "auto" || next === "zh-CN" || next === "en") {
        setLanguageSetting(next);
      }
    }).then((fn) => {
      if (disposed) fn();
      else unlisten = fn;
    });

    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  const locale = useMemo(() => resolveLocale(languageSetting), [languageSetting]);

  useEffect(() => {
    document.documentElement.lang = locale;
  }, [locale]);

  const setLanguage = useCallback(async (next: AppLanguageSetting) => {
    setLanguageSetting(next);
    try {
      const saved = await setAppLanguage(next);
      setLanguageSetting(saved);
    } catch {
      // Keep local state if outside Tauri
    }
  }, []);

  const t = useCallback(
    (key: TranslationKey, vars?: Record<string, string | number>): string => {
      let template = DICTS[locale][key] ?? zhCN[key] ?? key;
      if (vars) {
        for (const [k, v] of Object.entries(vars)) {
          template = template.replace(new RegExp(`\\{${k}\\}`, "g"), String(v));
        }
      }
      return template;
    },
    [locale]
  );

  const localizePlugin = useCallback(
    (plugin: TranslatorPluginMeta) => {
      if (plugin.id === "google-free") {
        return {
          name: t("plugin.google.name"),
          description: t("plugin.google.desc"),
        };
      }
      if (plugin.id === "volcengine") {
        return {
          name: t("plugin.volcengine.name"),
          description: t("plugin.volcengine.desc"),
        };
      }
      return { name: plugin.name, description: plugin.description };
    },
    [t]
  );

  const value = useMemo(
    () => ({ locale, languageSetting, setLanguage, t, localizePlugin }),
    [locale, languageSetting, setLanguage, t, localizePlugin]
  );

  return <I18nContext.Provider value={value}>{children}</I18nContext.Provider>;
}

export function useI18n(): I18nContextValue {
  const ctx = useContext(I18nContext);
  if (!ctx) {
    throw new Error("useI18n must be used within I18nProvider");
  }
  return ctx;
}
