import { useCallback, useEffect, useRef, useState } from "react";
import {
  ClipboardList,
  Languages,
  Scissors,
  ScanText,
  Save,
  Zap,
  CheckCircle2,
  AlertCircle,
  Loader2,
  Power,
  Keyboard,
  RotateCcw,
  Globe,
  Sun,
  Moon,
  Monitor,
  Pin,
  SlidersHorizontal,
  Puzzle,
  Plus,
  FolderOpen,
  RefreshCw,
  Star,
  ChevronUp,
  ChevronDown,
  Wrench,
  Code2,
  Trash2,
  Eye,
  EyeOff,
  X,
} from "lucide-react";
import { useI18n } from "../i18n";
import { useTheme } from "../theme";
import type { TranslationKey } from "../i18n/locales/zh-CN";
import { PLUGIN_STARTER_TEMPLATES } from "../lib/pluginTemplates";
import {
  deleteCustomPlugin,
  getAutostartEnabled,
  getShortcuts,
  installCustomPlugin,
  listTranslatorPlugins,
  movePluginPriority,
  openPluginsDirectory,
  openWindow,
  reloadTranslatorPlugins,
  resetShortcuts,
  savePluginConfig,
  saveShortcuts,
  setAutostartEnabled,
  setPluginDefault,
  setPluginEnabled,
  setShortcutsPaused,
  testTranslatorProvider,
  type AppLanguageSetting,
  type AppThemeSetting,
  type ShortcutConfig,
  type TranslatorPluginView,
} from "../lib/tauri";

type SettingsTab = "general" | "shortcuts" | "plugins";
type ShortcutField = keyof ShortcutConfig;

const IS_MAC =
  typeof navigator !== "undefined" &&
  /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent);

function mapCodeToShortcutKey(code: string): string | null {
  if (/^Key[A-Z]$/.test(code)) return code.slice(3);
  if (/^Digit[0-9]$/.test(code)) return code.slice(5);
  if (/^F([1-9]|1[0-2])$/.test(code)) return code;
  const map: Record<string, string> = {
    Space: "Space",
    Minus: "Minus",
    Equal: "Equal",
    BracketLeft: "BracketLeft",
    BracketRight: "BracketRight",
    Backslash: "Backslash",
    Semicolon: "Semicolon",
    Quote: "Quote",
    Comma: "Comma",
    Period: "Period",
    Slash: "Slash",
    Backquote: "Backquote",
    ArrowUp: "Up",
    ArrowDown: "Down",
    ArrowLeft: "Left",
    ArrowRight: "Right",
    Tab: "Tab",
  };
  return map[code] ?? null;
}

function buildShortcutString(e: KeyboardEvent): string | null {
  const mainKey = mapCodeToShortcutKey(e.code);
  if (!mainKey) return null;

  const mods: string[] = [];
  if (e.metaKey) mods.push("Super");
  if (e.ctrlKey) mods.push("Ctrl");
  if (e.altKey) mods.push("Alt");
  if (e.shiftKey) mods.push("Shift");

  if (mods.length === 0) return null;
  return [...mods, mainKey].join("+");
}

function formatShortcutDisplay(raw: string): string {
  if (!raw) return "";
  const parts = raw.split("+");
  if (!IS_MAC) return parts.join(" + ");
  return parts
    .map((p) => {
      switch (p) {
        case "Super":
        case "Command":
        case "Cmd":
          return "⌘";
        case "Alt":
        case "Option":
          return "⌥";
        case "Ctrl":
        case "Control":
          return "⌃";
        case "Shift":
          return "⇧";
        case "Space":
          return "Space";
        default:
          return p;
      }
    })
    .join(" ");
}

const SHORTCUT_ITEMS: {
  field: ShortcutField;
  labelKey: TranslationKey;
  windowLabel: "clipboard" | "translate" | "screenshot_translate" | "screenshot";
  icon: React.ReactNode;
}[] = [
  {
    field: "clipboard",
    labelKey: "settings.shortcutClipboard",
    windowLabel: "clipboard",
    icon: <ClipboardList className="h-4 w-4 text-sky-500 dark:text-sky-400" />,
  },
  {
    field: "translate",
    labelKey: "settings.shortcutTranslate",
    windowLabel: "translate",
    icon: <Languages className="h-4 w-4 text-emerald-500 dark:text-emerald-400" />,
  },
  {
    field: "screenshot_translate",
    labelKey: "settings.shortcutScreenTranslate",
    windowLabel: "screenshot_translate",
    icon: <ScanText className="h-4 w-4 text-amber-500 dark:text-amber-400" />,
  },
  {
    field: "screenshot",
    labelKey: "settings.shortcutScreenshot",
    windowLabel: "screenshot",
    icon: <Scissors className="h-4 w-4 text-violet-500 dark:text-violet-400" />,
  },
];

const THEME_OPTIONS: {
  value: AppThemeSetting;
  labelKey: TranslationKey;
  icon: React.ReactNode;
}[] = [
  { value: "auto", labelKey: "settings.themeAuto", icon: <Monitor className="h-3.5 w-3.5" /> },
  { value: "light", labelKey: "settings.themeLight", icon: <Sun className="h-3.5 w-3.5" /> },
  { value: "dark", labelKey: "settings.themeDark", icon: <Moon className="h-3.5 w-3.5" /> },
];

export function SettingsWindow() {
  const { t, languageSetting, setLanguage, localizePlugin } = useI18n();
  const { themeSetting, setTheme } = useTheme();

  const [activeTab, setActiveTab] = useState<SettingsTab>("general");

  // Shortcuts state
  const [shortcuts, setShortcuts] = useState<ShortcutConfig>({
    clipboard: "Alt+V",
    screenshot: "Alt+A",
    translate: "Alt+T",
    screenshot_translate: "Alt+S",
  });
  const [recordingField, setRecordingField] = useState<ShortcutField | null>(null);
  const [shortcutFeedback, setShortcutFeedback] = useState<{
    type: "ok" | "err";
    text: string;
  } | null>(null);

  // Autostart state
  const [autostart, setAutostart] = useState(false);
  const [autostartBusy, setAutostartBusy] = useState(false);
  const [autostartError, setAutostartError] = useState<string | null>(null);

  // Plugins state
  const [plugins, setPlugins] = useState<TranslatorPluginView[]>([]);
  const [testingId, setTestingId] = useState<string | null>(null);
  const [pluginFeedback, setPluginFeedback] = useState<{
    type: "ok" | "err";
    text: string;
  } | null>(null);

  // Dynamic Plugin Config Modal state
  const [configModalPlugin, setConfigModalPlugin] =
    useState<TranslatorPluginView | null>(null);
  const [configDraft, setConfigDraft] = useState<Record<string, string>>({});
  const [revealedSecrets, setRevealedSecrets] = useState<Record<string, boolean>>({});
  const [savingConfig, setSavingConfig] = useState(false);

  // Add / Edit Custom Adapter JSON Modal state
  const [adapterModalOpen, setAdapterModalOpen] = useState(false);
  const [editingAdapterName, setEditingAdapterName] = useState<string | null>(null);
  const [adapterJson, setAdapterJson] = useState(PLUGIN_STARTER_TEMPLATES[0].json);
  const [adapterError, setAdapterError] = useState<string | null>(null);
  const [installingAdapter, setInstallingAdapter] = useState(false);

  const recordingRef = useRef<ShortcutField | null>(null);
  const shortcutsRef = useRef(shortcuts);
  const tRef = useRef(t);
  recordingRef.current = recordingField;
  shortcutsRef.current = shortcuts;
  tRef.current = t;

  useEffect(() => {
    void getShortcuts().then(setShortcuts).catch(() => {});
    void listTranslatorPlugins().then(setPlugins).catch(() => {});
    void getAutostartEnabled().then(setAutostart).catch(() => {});
  }, []);

  const stopRecording = useCallback((resume = true) => {
    setRecordingField(null);
    if (resume) {
      void setShortcutsPaused(false).catch(() => {});
    }
  }, []);

  const startRecording = useCallback(async (field: ShortcutField) => {
    setShortcutFeedback(null);
    try {
      await setShortcutsPaused(true);
      setRecordingField(field);
    } catch (err) {
      setShortcutFeedback({ type: "err", text: String(err) });
    }
  }, []);

  useEffect(() => {
    if (!recordingField) return;

    const onKeyDown = (e: KeyboardEvent) => {
      e.preventDefault();
      e.stopPropagation();

      if (e.key === "Escape") {
        stopRecording(true);
        return;
      }

      if (["Meta", "Control", "Alt", "Shift"].includes(e.key)) {
        return;
      }

      const combo = buildShortcutString(e);
      if (!combo) {
        setShortcutFeedback({
          type: "err",
          text: tRef.current("settings.shortcutNeedMod"),
        });
        return;
      }

      const field = recordingRef.current;
      if (!field) return;

      const next: ShortcutConfig = {
        ...shortcutsRef.current,
        [field]: combo,
      };

      setRecordingField(null);
      void saveShortcuts(next)
        .then((saved) => {
          setShortcuts(saved);
          setShortcutFeedback({
            type: "ok",
            text: tRef.current("settings.shortcutUpdated", {
              combo: formatShortcutDisplay(combo),
            }),
          });
        })
        .catch((err) => {
          void setShortcutsPaused(false).catch(() => {});
          setShortcutFeedback({ type: "err", text: String(err) });
        });
    };

    const onBlur = () => {
      stopRecording(true);
    };

    window.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("blur", onBlur);
    return () => {
      window.removeEventListener("keydown", onKeyDown, true);
      window.removeEventListener("blur", onBlur);
    };
  }, [recordingField, stopRecording]);

  useEffect(() => {
    return () => {
      if (recordingRef.current) {
        void setShortcutsPaused(false).catch(() => {});
      }
    };
  }, []);

  const handleResetShortcuts = async () => {
    if (recordingField) stopRecording(false);
    setShortcutFeedback(null);
    try {
      const defaults = await resetShortcuts();
      setShortcuts(defaults);
      setShortcutFeedback({ type: "ok", text: t("settings.shortcutResetDone") });
    } catch (err) {
      setShortcutFeedback({ type: "err", text: String(err) });
    }
  };

  const handleToggleAutostart = async () => {
    if (autostartBusy) return;
    setAutostartBusy(true);
    setAutostartError(null);
    try {
      const next = await setAutostartEnabled(!autostart);
      setAutostart(next);
    } catch (err) {
      setAutostartError(String(err));
    } finally {
      setAutostartBusy(false);
    }
  };

  // Plugin handlers
  const handleTogglePlugin = async (plugin: TranslatorPluginView) => {
    setPluginFeedback(null);
    try {
      const updated = await setPluginEnabled(plugin.id, !plugin.enabled);
      setPlugins(updated);
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    }
  };

  const handleSetDefaultPlugin = async (id: string) => {
    setPluginFeedback(null);
    try {
      const updated = await setPluginDefault(id);
      setPlugins(updated);
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    }
  };

  const handleMovePlugin = async (id: string, dir: "up" | "down") => {
    setPluginFeedback(null);
    try {
      const updated = await movePluginPriority(id, dir);
      setPlugins(updated);
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    }
  };

  const openConfigModal = (plugin: TranslatorPluginView) => {
    const draft: Record<string, string> = {};
    for (const field of plugin.config_schema) {
      draft[field.key] = plugin.config[field.key] ?? field.default_value ?? "";
    }
    setConfigDraft(draft);
    setRevealedSecrets({});
    setConfigModalPlugin(plugin);
  };

  const handleSavePluginConfig = async (runTestAfter = false) => {
    if (!configModalPlugin) return;
    const targetId = configModalPlugin.id;
    setSavingConfig(true);
    setPluginFeedback(null);
    try {
      const updated = await savePluginConfig(targetId, configDraft);
      setPlugins(updated);
      setConfigModalPlugin(null);
      if (runTestAfter) {
        await handleTestPlugin(targetId);
      } else {
        setPluginFeedback({ type: "ok", text: t("settings.savedConfig") });
      }
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    } finally {
      setSavingConfig(false);
    }
  };

  const handleTestPlugin = async (pluginId: string) => {
    setTestingId(pluginId);
    setPluginFeedback(null);
    try {
      const res = await testTranslatorProvider(pluginId);
      setPluginFeedback({
        type: "ok",
        text: t("settings.testSuccess", {
          provider: pluginId,
          result: res.translated_text,
        }),
      });
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    } finally {
      setTestingId(null);
    }
  };

  const openAddAdapterModal = () => {
    setEditingAdapterName(null);
    setAdapterJson(PLUGIN_STARTER_TEMPLATES[0].json);
    setAdapterError(null);
    setAdapterModalOpen(true);
  };

  const openEditAdapterModal = (plugin: TranslatorPluginView) => {
    setEditingAdapterName(plugin.name);
    setAdapterJson(plugin.custom_spec_json ?? PLUGIN_STARTER_TEMPLATES[3].json);
    setAdapterError(null);
    setAdapterModalOpen(true);
  };

  const handleInstallAdapter = async () => {
    setInstallingAdapter(true);
    setAdapterError(null);
    try {
      let parsedId: string | null = null;
      try {
        const obj = JSON.parse(adapterJson) as { id?: string };
        if (typeof obj.id === "string") parsedId = obj.id.trim();
      } catch {
        // Backend validation will report exact JSON error
      }
      const updated = await installCustomPlugin(adapterJson);
      setPlugins(updated);
      setAdapterModalOpen(false);
      setPluginFeedback({ type: "ok", text: t("settings.pluginInstalled") });

      // Automatically open dynamic config modal if the new plugin has unconfigured fields (e.g. API key).
      if (parsedId) {
        const installed = updated.find((p) => p.id === parsedId);
        if (installed && installed.config_schema.length > 0 && !installed.configured) {
          openConfigModal(installed);
        }
      }
    } catch (err) {
      setAdapterError(String(err));
    } finally {
      setInstallingAdapter(false);
    }
  };

  const handleDeleteCustomPlugin = async (id: string) => {
    setPluginFeedback(null);
    try {
      const updated = await deleteCustomPlugin(id);
      setPlugins(updated);
      setPluginFeedback({ type: "ok", text: t("settings.pluginDeleted") });
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    }
  };

  const handleReloadPlugins = async () => {
    setPluginFeedback(null);
    try {
      const updated = await reloadTranslatorPlugins();
      setPlugins(updated);
      setPluginFeedback({ type: "ok", text: t("settings.pluginReloaded") });
    } catch (err) {
      setPluginFeedback({ type: "err", text: String(err) });
    }
  };

  const tabs: { id: SettingsTab; labelKey: TranslationKey; icon: React.ReactNode }[] = [
    {
      id: "general",
      labelKey: "settings.tabGeneral",
      icon: <SlidersHorizontal className="h-4 w-4" />,
    },
    {
      id: "shortcuts",
      labelKey: "settings.tabShortcuts",
      icon: <Keyboard className="h-4 w-4" />,
    },
    {
      id: "plugins",
      labelKey: "settings.tabPlugins",
      icon: <Puzzle className="h-4 w-4" />,
    },
  ];

  return (
    <div className="flex h-full w-full flex-col bg-[#f4f6fa] text-zinc-900 dark:bg-zinc-950 dark:text-zinc-100">
      {/* Integrated Unified Compact Titlebar (38px matches macOS NSWindowToolbarStyleUnifiedCompact) */}
      <header
        data-tauri-drag-region
        className={`flex h-[38px] shrink-0 items-center justify-between border-b border-zinc-200/80 bg-[#eaeff7]/90 pr-3.5 dark:border-zinc-800 dark:bg-zinc-900/90 ${
          IS_MAC ? "pl-[92px]" : "pl-3.5"
        }`}
      >
        <div data-tauri-drag-region className="flex items-center gap-2">
          <div className="flex h-5 w-5 items-center justify-center rounded-[5px] bg-gradient-to-br from-blue-500 to-indigo-600 text-white shadow-xs">
            <Pin className="h-3 w-3" />
          </div>
          <h1
            data-tauri-drag-region
            className="text-[13px] leading-none font-semibold tracking-tight text-zinc-900 dark:text-zinc-100"
          >
            {t("common.appName")}
          </h1>
        </div>

        <span className="inline-flex h-5 items-center gap-1.5 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 text-[11px] leading-none font-medium text-emerald-700 dark:text-emerald-400">
          <span className="h-1.5 w-1.5 rounded-full bg-emerald-500" />
          <span>{t("settings.trayStatus")}</span>
        </span>
      </header>

      {/* Multi-Tab Sidebar + Content Pane */}
      <div className="flex min-h-0 flex-1">
        {/* Left Sidebar Navigation */}
        <aside className="flex w-40 shrink-0 flex-col gap-1 border-r border-zinc-200/80 bg-[#eef2f8]/70 p-2.5 dark:border-zinc-800 dark:bg-zinc-900/50">
          {tabs.map((tab) => {
            const active = activeTab === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                onClick={() => {
                  if (recordingField) stopRecording(true);
                  setActiveTab(tab.id);
                }}
                className={`flex items-center gap-2.5 rounded-lg px-3 py-2 text-left text-xs font-medium transition ${
                  active
                    ? "bg-blue-600 text-white shadow-xs"
                    : "text-zinc-600 hover:bg-zinc-200/70 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800/80 dark:hover:text-zinc-100"
                }`}
              >
                {tab.icon}
                <span>{t(tab.labelKey)}</span>
              </button>
            );
          })}
        </aside>

        {/* Right Tab Content */}
        <main className="flex-1 overflow-y-auto p-5">
          {activeTab === "general" && (
            <section className="space-y-3">
              <h2 className="text-xs font-medium tracking-wider text-zinc-500 uppercase dark:text-zinc-400">
                {t("settings.generalTitle")}
              </h2>

              <div className="divide-y divide-zinc-200/80 rounded-xl border border-zinc-200/90 bg-white shadow-xs dark:divide-zinc-800 dark:border-zinc-800 dark:bg-zinc-900/60 dark:shadow-none">
                {/* Appearance Theme */}
                <div className="flex items-center justify-between gap-3 px-4 py-3.5">
                  <div className="flex items-center gap-3">
                    <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-amber-50 text-amber-600 dark:bg-zinc-800 dark:text-amber-400">
                      <Sun className="h-4 w-4" />
                    </div>
                    <div>
                      <div className="text-xs font-medium text-zinc-900 dark:text-zinc-100">
                        {t("settings.themeLabel")}
                      </div>
                      <div className="mt-0.5 text-[11px] text-zinc-500 dark:text-zinc-400">
                        {t("settings.themeDesc")}
                      </div>
                    </div>
                  </div>

                  <div className="flex shrink-0 items-center rounded-lg border border-zinc-200 bg-zinc-100/90 p-0.5 text-xs dark:border-zinc-700 dark:bg-zinc-950">
                    {THEME_OPTIONS.map((opt) => {
                      const active = themeSetting === opt.value;
                      return (
                        <button
                          key={opt.value}
                          type="button"
                          onClick={() => void setTheme(opt.value)}
                          className={`inline-flex items-center gap-1 rounded-md px-2.5 py-1 text-[11px] font-medium transition ${
                            active
                              ? "bg-white text-zinc-900 shadow-xs dark:bg-zinc-800 dark:text-zinc-100"
                              : "text-zinc-500 hover:text-zinc-800 dark:text-zinc-400 dark:hover:text-zinc-200"
                          }`}
                        >
                          {opt.icon}
                          <span>{t(opt.labelKey)}</span>
                        </button>
                      );
                    })}
                  </div>
                </div>

                {/* Interface Language */}
                <div className="flex items-center justify-between px-4 py-3.5">
                  <div className="flex items-center gap-3">
                    <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-sky-50 text-sky-600 dark:bg-zinc-800 dark:text-sky-400">
                      <Globe className="h-4 w-4" />
                    </div>
                    <div>
                      <div className="text-xs font-medium text-zinc-900 dark:text-zinc-100">
                        {t("settings.languageLabel")}
                      </div>
                      <div className="mt-0.5 text-[11px] text-zinc-500 dark:text-zinc-400">
                        {t("settings.languageDesc")}
                      </div>
                    </div>
                  </div>

                  <div className="relative">
                    <select
                      value={languageSetting}
                      onChange={(e) =>
                        void setLanguage(e.target.value as AppLanguageSetting)
                      }
                      className="h-8 appearance-none rounded-lg border border-zinc-200 bg-zinc-50 pr-7 pl-2.5 text-xs text-zinc-900 outline-none transition hover:border-zinc-300 focus:border-blue-500 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100 dark:hover:border-zinc-600"
                    >
                      <option value="auto">{t("settings.languageAuto")}</option>
                      <option value="zh-CN">{t("settings.languageZh")}</option>
                      <option value="en">{t("settings.languageEn")}</option>
                    </select>
                    <ChevronDown className="pointer-events-none absolute top-1/2 right-2 h-3.5 w-3.5 -translate-y-1/2 text-zinc-400 dark:text-zinc-500" />
                  </div>
                </div>

                {/* Launch at Login */}
                <div className="flex items-center justify-between px-4 py-3.5">
                  <div className="flex items-center gap-3">
                    <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-emerald-50 text-emerald-600 dark:bg-zinc-800 dark:text-emerald-400">
                      <Power className="h-4 w-4" />
                    </div>
                    <div>
                      <div className="text-xs font-medium text-zinc-900 dark:text-zinc-100">
                        {t("settings.autostartLabel")}
                      </div>
                      <div className="mt-0.5 text-[11px] text-zinc-500 dark:text-zinc-400">
                        {t("settings.autostartDesc")}
                      </div>
                      {autostartError && (
                        <div className="mt-1 text-[11px] text-red-600 dark:text-red-400">
                          {autostartError}
                        </div>
                      )}
                    </div>
                  </div>

                  <button
                    type="button"
                    role="switch"
                    aria-checked={autostart}
                    disabled={autostartBusy}
                    onClick={() => void handleToggleAutostart()}
                    className={`relative inline-flex h-6 w-11 shrink-0 cursor-pointer items-center rounded-full transition disabled:opacity-50 ${
                      autostart ? "bg-blue-600" : "bg-zinc-300 dark:bg-zinc-700"
                    }`}
                  >
                    <span
                      className={`inline-block h-4 w-4 transform rounded-full bg-white shadow transition ${
                        autostart ? "translate-x-6" : "translate-x-1"
                      }`}
                    />
                  </button>
                </div>
              </div>
            </section>
          )}

          {activeTab === "shortcuts" && (
            <section className="space-y-3">
              <div className="flex items-center justify-between">
                <h2 className="text-xs font-medium tracking-wider text-zinc-500 uppercase dark:text-zinc-400">
                  {t("settings.shortcutsTitle")}
                </h2>
                <button
                  type="button"
                  onClick={() => void handleResetShortcuts()}
                  className="inline-flex items-center gap-1 rounded-md px-2 py-1 text-[11px] text-zinc-500 transition hover:bg-zinc-200/70 hover:text-zinc-900 dark:text-zinc-400 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                >
                  <RotateCcw className="h-3 w-3" />
                  <span>{t("settings.shortcutsReset")}</span>
                </button>
              </div>

              <div className="divide-y divide-zinc-200/80 rounded-xl border border-zinc-200/90 bg-white shadow-xs dark:divide-zinc-800 dark:border-zinc-800 dark:bg-zinc-900/60 dark:shadow-none">
                {SHORTCUT_ITEMS.map((item) => {
                  const isRecording = recordingField === item.field;
                  return (
                    <div
                      key={item.field}
                      className="flex items-center justify-between gap-2 px-4 py-3"
                    >
                      <button
                        type="button"
                        onClick={() => void openWindow(item.windowLabel)}
                        className="flex items-center gap-2.5 text-left transition hover:text-blue-600 dark:hover:text-blue-400"
                        title={t("settings.shortcutTriggerHint")}
                      >
                        {item.icon}
                        <span className="text-xs font-medium">{t(item.labelKey)}</span>
                      </button>

                      <button
                        type="button"
                        onClick={() =>
                          isRecording
                            ? stopRecording(true)
                            : void startRecording(item.field)
                        }
                        className={`rounded-lg border px-3 py-1 font-mono text-[11px] transition ${
                          isRecording
                            ? "animate-pulse border-blue-500 bg-blue-50 text-blue-700 dark:border-blue-400 dark:bg-blue-600/25 dark:text-blue-200"
                            : "border-zinc-200 bg-zinc-50 text-zinc-800 hover:border-blue-500/60 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-200"
                        }`}
                        title={
                          isRecording
                            ? t("settings.shortcutRecordingHint")
                            : t("settings.shortcutClickToRecord")
                        }
                      >
                        {isRecording
                          ? t("settings.shortcutRecording")
                          : formatShortcutDisplay(shortcuts[item.field])}
                      </button>
                    </div>
                  );
                })}
              </div>

              {shortcutFeedback && (
                <div
                  className={`flex items-center gap-1.5 text-xs ${
                    shortcutFeedback.type === "ok"
                      ? "text-emerald-600 dark:text-emerald-400"
                      : "text-red-600 dark:text-red-400"
                  }`}
                >
                  {shortcutFeedback.type === "ok" ? (
                    <CheckCircle2 className="h-3.5 w-3.5 shrink-0" />
                  ) : (
                    <AlertCircle className="h-3.5 w-3.5 shrink-0" />
                  )}
                  <span>{shortcutFeedback.text}</span>
                </div>
              )}
            </section>
          )}

          {activeTab === "plugins" && (
            <section className="space-y-3">
              {/* Header + Plugin Actions */}
              <div className="flex flex-wrap items-start justify-between gap-2">
                <div>
                  <h2 className="text-xs font-medium tracking-wider text-zinc-500 uppercase dark:text-zinc-400">
                    {t("settings.pluginsTitle")}
                  </h2>
                  <p className="mt-0.5 text-[11px] text-zinc-500 dark:text-zinc-400">
                    {t("settings.pluginsDesc")}
                  </p>
                </div>

                <div className="flex items-center gap-1.5">
                  <button
                    type="button"
                    onClick={() => void openPluginsDirectory()}
                    className="inline-flex items-center gap-1 rounded-lg border border-zinc-200 bg-white px-2.5 py-1.5 text-[11px] text-zinc-700 hover:bg-zinc-50 dark:border-zinc-700 dark:bg-zinc-900 dark:text-zinc-300 dark:hover:bg-zinc-800"
                  >
                    <FolderOpen className="h-3.5 w-3.5" />
                    <span>{t("settings.openPluginsDir")}</span>
                  </button>

                  <button
                    type="button"
                    onClick={() => void handleReloadPlugins()}
                    className="inline-flex items-center gap-1 rounded-lg border border-zinc-200 bg-white px-2.5 py-1.5 text-[11px] text-zinc-700 hover:bg-zinc-50 dark:border-zinc-700 dark:bg-zinc-900 dark:text-zinc-300 dark:hover:bg-zinc-800"
                  >
                    <RefreshCw className="h-3.5 w-3.5" />
                    <span>{t("settings.reloadPlugins")}</span>
                  </button>

                  <button
                    type="button"
                    onClick={openAddAdapterModal}
                    className="inline-flex items-center gap-1 rounded-lg bg-blue-600 px-2.5 py-1.5 text-[11px] font-medium text-white shadow-xs hover:bg-blue-500"
                  >
                    <Plus className="h-3.5 w-3.5" />
                    <span>{t("settings.addPlugin")}</span>
                  </button>
                </div>
              </div>

              {pluginFeedback && (
                <div
                  className={`flex items-center gap-1.5 rounded-lg border px-3 py-2 text-xs ${
                    pluginFeedback.type === "ok"
                      ? "border-emerald-200 bg-emerald-50 text-emerald-700 dark:border-emerald-500/20 dark:bg-emerald-500/10 dark:text-emerald-400"
                      : "border-red-200 bg-red-50 text-red-700 dark:border-red-500/20 dark:bg-red-500/10 dark:text-red-400"
                  }`}
                >
                  {pluginFeedback.type === "ok" ? (
                    <CheckCircle2 className="h-3.5 w-3.5 shrink-0" />
                  ) : (
                    <AlertCircle className="h-3.5 w-3.5 shrink-0" />
                  )}
                  <span className="truncate">{pluginFeedback.text}</span>
                </div>
              )}

              {/* Priority-ordered Plugin Cards */}
              <div className="space-y-2">
                {plugins.map((plugin, idx) => {
                  const loc = localizePlugin(plugin);
                  return (
                    <div
                      key={plugin.id}
                      className={`flex items-center justify-between gap-3 rounded-xl border bg-white px-3.5 py-3 shadow-xs transition dark:bg-zinc-900/60 dark:shadow-none ${
                        plugin.is_default
                          ? "border-blue-400/70 dark:border-blue-500/50"
                          : "border-zinc-200/90 dark:border-zinc-800"
                      }`}
                    >
                      {/* Priority arrows + Info */}
                      <div className="flex min-w-0 flex-1 items-center gap-2.5">
                        <div className="flex flex-col gap-0.5">
                          <button
                            type="button"
                            disabled={idx === 0}
                            onClick={() => void handleMovePlugin(plugin.id, "up")}
                            className="rounded p-0.5 text-zinc-400 hover:bg-zinc-100 hover:text-zinc-800 disabled:opacity-25 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                            title={t("settings.pluginMoveUp")}
                          >
                            <ChevronUp className="h-3.5 w-3.5" />
                          </button>
                          <button
                            type="button"
                            disabled={idx === plugins.length - 1}
                            onClick={() => void handleMovePlugin(plugin.id, "down")}
                            className="rounded p-0.5 text-zinc-400 hover:bg-zinc-100 hover:text-zinc-800 disabled:opacity-25 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
                            title={t("settings.pluginMoveDown")}
                          >
                            <ChevronDown className="h-3.5 w-3.5" />
                          </button>
                        </div>

                        <div className="min-w-0 flex-1">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <span className="text-xs font-semibold text-zinc-900 dark:text-zinc-100">
                              {loc.name}
                            </span>

                            {plugin.is_default && (
                              <span className="inline-flex items-center gap-0.5 rounded-full bg-blue-600/10 px-2 py-0.5 text-[10px] font-medium text-blue-700 dark:bg-blue-500/20 dark:text-blue-300">
                                <Star className="h-2.5 w-2.5 fill-current" />
                                {t("settings.pluginDefaultBadge")}
                              </span>
                            )}

                            <span className="rounded bg-zinc-100 px-1.5 py-0.5 text-[10px] text-zinc-500 dark:bg-zinc-800 dark:text-zinc-400">
                              {plugin.builtin
                                ? t("settings.pluginBuiltinBadge")
                                : t("settings.pluginCustomBadge")}
                            </span>

                            <span
                              className={`rounded px-1.5 py-0.5 text-[10px] ${
                                plugin.configured
                                  ? "bg-emerald-50 text-emerald-700 dark:bg-emerald-500/15 dark:text-emerald-400"
                                  : "bg-amber-50 text-amber-700 dark:bg-amber-500/15 dark:text-amber-400"
                              }`}
                            >
                              {plugin.configured
                                ? t("settings.pluginReady")
                                : t("settings.pluginNeedsKey")}
                            </span>
                          </div>
                          <p className="mt-0.5 truncate text-[11px] text-zinc-500 dark:text-zinc-400">
                            {loc.description}
                          </p>
                        </div>
                      </div>

                      {/* Controls */}
                      <div className="flex shrink-0 items-center gap-1.5">
                        {!plugin.is_default && (
                          <button
                            type="button"
                            onClick={() => void handleSetDefaultPlugin(plugin.id)}
                            className="rounded-md border border-zinc-200 bg-zinc-50 px-2 py-1 text-[11px] text-zinc-600 hover:border-blue-400 hover:text-blue-600 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300 dark:hover:text-blue-400"
                            title={t("settings.pluginSetDefault")}
                          >
                            {t("settings.pluginSetDefault")}
                          </button>
                        )}

                        {plugin.config_schema.length > 0 && (
                          <button
                            type="button"
                            onClick={() => openConfigModal(plugin)}
                            className="inline-flex items-center gap-1 rounded-md border border-zinc-200 bg-zinc-50 px-2 py-1 text-[11px] text-zinc-700 hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
                          >
                            <Wrench className="h-3 w-3" />
                            <span>{t("settings.pluginConfigBtn")}</span>
                          </button>
                        )}

                        {!plugin.builtin && (
                          <>
                            <button
                              type="button"
                              onClick={() => openEditAdapterModal(plugin)}
                              className="rounded-md border border-zinc-200 bg-zinc-50 p-1 text-zinc-600 hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300 dark:hover:bg-zinc-700"
                              title={t("settings.pluginEditJsonBtn")}
                            >
                              <Code2 className="h-3.5 w-3.5" />
                            </button>
                            <button
                              type="button"
                              onClick={() => void handleDeleteCustomPlugin(plugin.id)}
                              className="rounded-md border border-zinc-200 bg-zinc-50 p-1 text-zinc-500 hover:border-red-300 hover:text-red-600 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-400 dark:hover:text-red-400"
                              title={t("common.delete")}
                            >
                              <Trash2 className="h-3.5 w-3.5" />
                            </button>
                          </>
                        )}

                        <button
                          type="button"
                          disabled={testingId !== null}
                          onClick={() => void handleTestPlugin(plugin.id)}
                          className="inline-flex items-center gap-1 rounded-md border border-zinc-200 bg-zinc-50 px-2 py-1 text-[11px] text-zinc-700 hover:bg-zinc-100 disabled:opacity-50 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
                          title={t("common.test")}
                        >
                          {testingId === plugin.id ? (
                            <Loader2 className="h-3 w-3 animate-spin" />
                          ) : (
                            <Zap className="h-3 w-3 text-amber-500 dark:text-amber-400" />
                          )}
                          <span>{t("common.test")}</span>
                        </button>

                        <button
                          type="button"
                          role="switch"
                          aria-checked={plugin.enabled}
                          onClick={() => void handleTogglePlugin(plugin)}
                          className={`relative ml-1 inline-flex h-5 w-9 shrink-0 cursor-pointer items-center rounded-full transition ${
                            plugin.enabled
                              ? "bg-blue-600"
                              : "bg-zinc-300 dark:bg-zinc-700"
                          }`}
                        >
                          <span
                            className={`inline-block h-3.5 w-3.5 transform rounded-full bg-white shadow transition ${
                              plugin.enabled ? "translate-x-4.5" : "translate-x-1"
                            }`}
                          />
                        </button>
                      </div>
                    </div>
                  );
                })}
              </div>
            </section>
          )}
        </main>
      </div>

      {/* Modal 1: Dynamic Plugin Configuration (secrets only appear on demand) */}
      {configModalPlugin && (
        <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4 backdrop-blur-[2px]">
          <div className="w-full max-w-md overflow-hidden rounded-xl border border-zinc-200 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900">
            <div className="flex items-center justify-between border-b border-zinc-200 px-4 py-3 dark:border-zinc-800">
              <h3 className="text-xs font-semibold text-zinc-900 dark:text-zinc-100">
                {t("settings.pluginConfigTitle", {
                  name: localizePlugin(configModalPlugin).name,
                })}
              </h3>
              <button
                type="button"
                onClick={() => setConfigModalPlugin(null)}
                className="rounded p-1 text-zinc-400 hover:bg-zinc-100 hover:text-zinc-700 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
              >
                <X className="h-4 w-4" />
              </button>
            </div>

            <div className="max-h-[60vh] space-y-3 overflow-y-auto p-4">
              {configModalPlugin.config_schema.length === 0 ? (
                <p className="text-xs text-zinc-500">
                  {t("settings.pluginConfigNoFields")}
                </p>
              ) : (
                configModalPlugin.config_schema.map((field) => {
                  const val = configDraft[field.key] ?? "";
                  const isSecret = field.field_type === "secret";
                  const revealed = !!revealedSecrets[field.key];

                  if (field.field_type === "boolean") {
                    const checked = val === "true" || val === "1";
                    return (
                      <div
                        key={field.key}
                        className="flex items-center justify-between gap-3 rounded-lg border border-zinc-200/80 bg-zinc-50/70 px-3 py-2 dark:border-zinc-800 dark:bg-zinc-950/60"
                      >
                        <div>
                          <div className="text-xs font-medium text-zinc-800 dark:text-zinc-200">
                            {field.label}
                          </div>
                          {field.description && (
                            <p className="mt-0.5 text-[11px] text-zinc-500 dark:text-zinc-400">
                              {field.description}
                            </p>
                          )}
                        </div>
                        <button
                          type="button"
                          role="switch"
                          aria-checked={checked}
                          onClick={() =>
                            setConfigDraft((prev) => ({
                              ...prev,
                              [field.key]: checked ? "false" : "true",
                            }))
                          }
                          className={`relative inline-flex h-5 w-9 shrink-0 cursor-pointer items-center rounded-full transition ${
                            checked ? "bg-blue-600" : "bg-zinc-300 dark:bg-zinc-700"
                          }`}
                        >
                          <span
                            className={`inline-block h-3.5 w-3.5 transform rounded-full bg-white shadow transition ${
                              checked ? "translate-x-4.5" : "translate-x-1"
                            }`}
                          />
                        </button>
                      </div>
                    );
                  }

                  return (
                    <label key={field.key} className="block space-y-1 text-xs">
                      <span className="flex items-center gap-1 font-medium text-zinc-700 dark:text-zinc-300">
                        <span>{field.label}</span>
                        {field.required && <span className="text-red-500">*</span>}
                      </span>

                      {field.field_type === "select" ? (
                        <div className="relative">
                          <select
                            value={val}
                            onChange={(e) =>
                              setConfigDraft((prev) => ({
                                ...prev,
                                [field.key]: e.target.value,
                              }))
                            }
                            className="h-9 w-full appearance-none rounded-lg border border-zinc-200 bg-zinc-50 pr-8 pl-3 text-xs text-zinc-900 outline-none transition hover:border-zinc-300 focus:border-blue-500 focus:bg-white dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100 dark:hover:border-zinc-600 dark:focus:bg-zinc-950"
                          >
                            {field.options.map((opt) => (
                              <option key={opt.value} value={opt.value}>
                                {opt.label}
                              </option>
                            ))}
                          </select>
                          <ChevronDown className="pointer-events-none absolute top-1/2 right-2.5 h-3.5 w-3.5 -translate-y-1/2 text-zinc-400 dark:text-zinc-500" />
                        </div>
                      ) : field.field_type === "textarea" ? (
                        <textarea
                          rows={3}
                          spellCheck={false}
                          value={val}
                          onChange={(e) =>
                            setConfigDraft((prev) => ({
                              ...prev,
                              [field.key]: e.target.value,
                            }))
                          }
                          placeholder={field.placeholder ?? field.default_value ?? ""}
                          className="w-full resize-none rounded-lg border border-zinc-200 bg-zinc-50 px-3 py-2 font-mono text-xs text-zinc-900 outline-none transition hover:border-zinc-300 focus:border-blue-500 focus:bg-white select-text dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100 dark:hover:border-zinc-600"
                        />
                      ) : (
                        <div className="relative">
                          <input
                            type={isSecret && !revealed ? "password" : "text"}
                            autoComplete="off"
                            spellCheck={false}
                            value={val}
                            onChange={(e) =>
                              setConfigDraft((prev) => ({
                                ...prev,
                                [field.key]: e.target.value,
                              }))
                            }
                            placeholder={field.placeholder ?? field.default_value ?? ""}
                            className={`h-9 w-full rounded-lg border border-zinc-200 bg-zinc-50 pl-3 font-mono text-xs text-zinc-900 outline-none transition hover:border-zinc-300 focus:border-blue-500 focus:bg-white select-text dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100 dark:hover:border-zinc-600 dark:focus:bg-zinc-950 ${
                              isSecret ? "pr-9" : "pr-3"
                            }`}
                          />
                          {isSecret && (
                            <button
                              type="button"
                              onClick={() =>
                                setRevealedSecrets((prev) => ({
                                  ...prev,
                                  [field.key]: !prev[field.key],
                                }))
                              }
                              className="absolute top-1/2 right-2.5 -translate-y-1/2 text-zinc-400 hover:text-zinc-700 dark:hover:text-zinc-200"
                            >
                              {revealed ? (
                                <EyeOff className="h-3.5 w-3.5" />
                              ) : (
                                <Eye className="h-3.5 w-3.5" />
                              )}
                            </button>
                          )}
                        </div>
                      )}

                      {field.description && (
                        <p className="text-[11px] text-zinc-500 dark:text-zinc-400">
                          {field.description}
                        </p>
                      )}
                    </label>
                  );
                })
              )}
            </div>

            <div className="flex items-center justify-end gap-2 border-t border-zinc-200 bg-zinc-50 px-4 py-2.5 dark:border-zinc-800 dark:bg-zinc-950/60">
              <button
                type="button"
                onClick={() => setConfigModalPlugin(null)}
                className="rounded-lg border border-zinc-200 bg-white px-3 py-1.5 text-xs text-zinc-700 hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300"
              >
                {t("common.close")}
              </button>
              <button
                type="button"
                disabled={savingConfig}
                onClick={() => void handleSavePluginConfig(true)}
                className="inline-flex items-center gap-1.5 rounded-lg border border-zinc-200 bg-white px-3 py-1.5 text-xs font-medium text-zinc-800 hover:bg-zinc-100 disabled:opacity-50 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:bg-zinc-700"
              >
                <Zap className="h-3.5 w-3.5 text-amber-500 dark:text-amber-400" />
                <span>{t("settings.saveAndTest")}</span>
              </button>
              <button
                type="button"
                disabled={savingConfig}
                onClick={() => void handleSavePluginConfig(false)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-blue-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-blue-500 disabled:opacity-50"
              >
                {savingConfig ? (
                  <Loader2 className="h-3.5 w-3.5 animate-spin" />
                ) : (
                  <Save className="h-3.5 w-3.5" />
                )}
                <span>{t("settings.saveConfig")}</span>
              </button>
            </div>
          </div>
        </div>
      )}

      {/* Modal 2: Add / Edit Custom HTTP/JSON Adapter Plugin */}
      {adapterModalOpen && (
        <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4 backdrop-blur-[2px]">
          <div className="flex max-h-[85vh] w-full max-w-xl flex-col overflow-hidden rounded-xl border border-zinc-200 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900">
            <div className="flex items-center justify-between border-b border-zinc-200 px-4 py-3 dark:border-zinc-800">
              <h3 className="text-xs font-semibold text-zinc-900 dark:text-zinc-100">
                {editingAdapterName
                  ? t("settings.pluginModalEditTitle", { name: editingAdapterName })
                  : t("settings.pluginModalAddTitle")}
              </h3>
              <button
                type="button"
                onClick={() => setAdapterModalOpen(false)}
                className="rounded p-1 text-zinc-400 hover:bg-zinc-100 hover:text-zinc-700 dark:hover:bg-zinc-800 dark:hover:text-zinc-200"
              >
                <X className="h-4 w-4" />
              </button>
            </div>

            <div className="flex min-h-0 flex-1 flex-col gap-2.5 p-4">
              {!editingAdapterName && (
                <div className="flex flex-wrap items-center gap-1.5 text-[11px]">
                  <span className="text-zinc-500 dark:text-zinc-400">
                    {t("settings.pluginTemplateLabel")}
                  </span>
                  {PLUGIN_STARTER_TEMPLATES.map((tpl) => (
                    <button
                      key={tpl.key}
                      type="button"
                      onClick={() => {
                        setAdapterJson(tpl.json);
                        setAdapterError(null);
                      }}
                      className="rounded-md border border-zinc-200 bg-zinc-50 px-2 py-0.5 text-zinc-700 hover:border-blue-400 hover:text-blue-600 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-200 dark:hover:text-blue-400"
                    >
                      {tpl.label}
                    </button>
                  ))}
                </div>
              )}

              <p className="text-[11px] text-zinc-500 dark:text-zinc-400">
                {t("settings.pluginSpecHint")}
              </p>

              <textarea
                value={adapterJson}
                onChange={(e) => setAdapterJson(e.target.value)}
                spellCheck={false}
                className="min-h-[260px] flex-1 resize-none rounded-lg border border-zinc-200 bg-zinc-50 p-3 font-mono text-[11px] leading-relaxed text-zinc-900 outline-none focus:border-blue-500 select-text dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100"
              />

              {adapterError && (
                <div className="flex items-center gap-1.5 text-xs text-red-600 dark:text-red-400">
                  <AlertCircle className="h-3.5 w-3.5 shrink-0" />
                  <span>{adapterError}</span>
                </div>
              )}
            </div>

            <div className="flex items-center justify-end gap-2 border-t border-zinc-200 bg-zinc-50 px-4 py-2.5 dark:border-zinc-800 dark:bg-zinc-950/60">
              <button
                type="button"
                onClick={() => setAdapterModalOpen(false)}
                className="rounded-lg border border-zinc-200 bg-white px-3 py-1.5 text-xs text-zinc-700 hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:text-zinc-300"
              >
                {t("common.close")}
              </button>
              <button
                type="button"
                disabled={installingAdapter}
                onClick={() => void handleInstallAdapter()}
                className="inline-flex items-center gap-1.5 rounded-lg bg-blue-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-blue-500 disabled:opacity-50"
              >
                {installingAdapter ? (
                  <Loader2 className="h-3.5 w-3.5 animate-spin" />
                ) : (
                  <Save className="h-3.5 w-3.5" />
                )}
                <span>{t("settings.pluginInstallBtn")}</span>
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
