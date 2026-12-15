import { useCallback, useEffect, useRef, useState } from "react";
import {
  ClipboardList,
  Languages,
  Scissors,
  ScanText,
  Settings,
  Save,
  Zap,
  CheckCircle2,
  AlertCircle,
  Loader2,
  Power,
  Keyboard,
  RotateCcw,
  Globe,
} from "lucide-react";
import { useI18n } from "../i18n";
import type { TranslationKey } from "../i18n/locales/zh-CN";
import {
  getAutostartEnabled,
  getShortcuts,
  getTranslateSettings,
  listTranslatorPlugins,
  openWindow,
  resetShortcuts,
  saveShortcuts,
  saveTranslateSettings,
  setAutostartEnabled,
  setShortcutsPaused,
  testTranslatorProvider,
  type AppLanguageSetting,
  type ShortcutConfig,
  type TranslateSettings,
  type TranslatorPluginMeta,
} from "../lib/tauri";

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
    icon: <ClipboardList className="h-4 w-4 text-sky-400" />,
  },
  {
    field: "translate",
    labelKey: "settings.shortcutTranslate",
    windowLabel: "translate",
    icon: <Languages className="h-4 w-4 text-emerald-400" />,
  },
  {
    field: "screenshot_translate",
    labelKey: "settings.shortcutScreenTranslate",
    windowLabel: "screenshot_translate",
    icon: <ScanText className="h-4 w-4 text-amber-400" />,
  },
  {
    field: "screenshot",
    labelKey: "settings.shortcutScreenshot",
    windowLabel: "screenshot",
    icon: <Scissors className="h-4 w-4 text-violet-400" />,
  },
];

export function SettingsWindow() {
  const { t, languageSetting, setLanguage, localizePlugin } = useI18n();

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

  const [autostart, setAutostart] = useState(false);
  const [autostartBusy, setAutostartBusy] = useState(false);
  const [autostartError, setAutostartError] = useState<string | null>(null);

  const [plugins, setPlugins] = useState<TranslatorPluginMeta[]>([]);
  const [settings, setSettings] = useState<TranslateSettings>({
    active_provider: "google-free",
    default_target_lang: "auto",
    volcengine: {
      access_key_id: "",
      secret_access_key: "",
      region: "cn-beijing",
      version: "2020-06-01",
    },
  });
  const [saving, setSaving] = useState(false);
  const [testingId, setTestingId] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<{
    type: "ok" | "err";
    text: string;
  } | null>(null);

  const recordingRef = useRef<ShortcutField | null>(null);
  const shortcutsRef = useRef(shortcuts);
  const tRef = useRef(t);
  recordingRef.current = recordingField;
  shortcutsRef.current = shortcuts;
  tRef.current = t;

  useEffect(() => {
    void getShortcuts().then(setShortcuts).catch(() => {});
    void listTranslatorPlugins().then(setPlugins).catch(() => {});
    void getTranslateSettings().then(setSettings).catch(() => {});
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

  const handleSave = async () => {
    setSaving(true);
    setFeedback(null);
    try {
      const saved = await saveTranslateSettings(settings);
      setSettings(saved);
      const updatedPlugins = await listTranslatorPlugins();
      setPlugins(updatedPlugins);
      setFeedback({ type: "ok", text: t("settings.savedConfig") });
    } catch (err) {
      setFeedback({ type: "err", text: String(err) });
    } finally {
      setSaving(false);
    }
  };

  const handleTest = async (providerId: string) => {
    setTestingId(providerId);
    setFeedback(null);
    try {
      if (providerId === "volcengine") {
        await saveTranslateSettings(settings);
        const updatedPlugins = await listTranslatorPlugins();
        setPlugins(updatedPlugins);
      }
      const res = await testTranslatorProvider(providerId);
      setFeedback({
        type: "ok",
        text: t("settings.testSuccess", {
          provider: providerId,
          result: res.translated_text,
        }),
      });
    } catch (err) {
      setFeedback({ type: "err", text: String(err) });
    } finally {
      setTestingId(null);
    }
  };

  return (
    <div className="flex h-full w-full flex-col bg-zinc-950 text-zinc-100">
      <header className="flex items-center justify-between border-b border-zinc-800 px-5 py-3.5">
        <div className="flex items-center gap-2.5">
          <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-blue-600/20 text-blue-400">
            <Settings className="h-4 w-4" />
          </div>
          <div>
            <h1 className="text-sm font-semibold">{t("common.appName")}</h1>
            <p className="text-xs text-zinc-400">{t("settings.tagline")}</p>
          </div>
        </div>
        <span className="rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-0.5 text-[11px] text-emerald-400">
          {t("settings.trayStatus")}
        </span>
      </header>

      <main className="flex-1 space-y-5 overflow-y-auto p-5">
        {/* General: Language + Launch at Login */}
        <section className="space-y-2.5">
          <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
            {t("settings.generalTitle")}
          </h2>
          <div className="divide-y divide-zinc-800 rounded-xl border border-zinc-800 bg-zinc-900/60">
            {/* Interface Language */}
            <div className="flex items-center justify-between px-4 py-3">
              <div className="flex items-center gap-3">
                <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-zinc-800 text-sky-400">
                  <Globe className="h-4 w-4" />
                </div>
                <div>
                  <div className="text-xs font-medium text-zinc-100">
                    {t("settings.languageLabel")}
                  </div>
                  <div className="mt-0.5 text-[11px] text-zinc-400">
                    {t("settings.languageDesc")}
                  </div>
                </div>
              </div>

              <select
                value={languageSetting}
                onChange={(e) =>
                  void setLanguage(e.target.value as AppLanguageSetting)
                }
                className="rounded-md border border-zinc-700 bg-zinc-950 px-2.5 py-1.5 text-xs text-zinc-100 outline-none focus:border-blue-500"
              >
                <option value="auto">{t("settings.languageAuto")}</option>
                <option value="zh-CN">{t("settings.languageZh")}</option>
                <option value="en">{t("settings.languageEn")}</option>
              </select>
            </div>

            {/* Launch at Login */}
            <div className="flex items-center justify-between px-4 py-3">
              <div className="flex items-center gap-3">
                <div className="flex h-8 w-8 items-center justify-center rounded-lg bg-zinc-800 text-emerald-400">
                  <Power className="h-4 w-4" />
                </div>
                <div>
                  <div className="text-xs font-medium text-zinc-100">
                    {t("settings.autostartLabel")}
                  </div>
                  <div className="mt-0.5 text-[11px] text-zinc-400">
                    {t("settings.autostartDesc")}
                  </div>
                  {autostartError && (
                    <div className="mt-1 text-[11px] text-red-400">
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
                  autostart ? "bg-blue-600" : "bg-zinc-700"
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

        {/* Custom Global Shortcuts */}
        <section className="space-y-2.5">
          <div className="flex items-center justify-between">
            <div className="flex items-center gap-1.5">
              <Keyboard className="h-3.5 w-3.5 text-zinc-400" />
              <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
                {t("settings.shortcutsTitle")}
              </h2>
            </div>
            <button
              type="button"
              onClick={() => void handleResetShortcuts()}
              className="inline-flex items-center gap-1 rounded-md px-2 py-1 text-[11px] text-zinc-400 transition hover:bg-zinc-800 hover:text-zinc-200"
            >
              <RotateCcw className="h-3 w-3" />
              <span>{t("settings.shortcutsReset")}</span>
            </button>
          </div>

          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
            {SHORTCUT_ITEMS.map((item) => {
              const isRecording = recordingField === item.field;
              return (
                <div
                  key={item.field}
                  className="flex items-center justify-between gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 px-3.5 py-2.5"
                >
                  <button
                    type="button"
                    onClick={() => void openWindow(item.windowLabel)}
                    className="flex items-center gap-2.5 text-left transition hover:text-blue-400"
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
                    className={`rounded-lg border px-2.5 py-1 font-mono text-[11px] transition ${
                      isRecording
                        ? "animate-pulse border-blue-400 bg-blue-600/25 text-blue-200"
                        : "border-zinc-700 bg-zinc-950 text-zinc-200 hover:border-blue-500/60"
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
                shortcutFeedback.type === "ok" ? "text-emerald-400" : "text-red-400"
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

        {/* Translator Plugin Configuration */}
        <section className="space-y-3">
          <div className="flex items-center justify-between">
            <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
              {t("settings.pluginsTitle")}
            </h2>
            <div className="flex items-center gap-2 text-xs">
              <span className="text-zinc-400">{t("settings.defaultEngine")}</span>
              <select
                value={settings.active_provider}
                onChange={(e) =>
                  setSettings((prev) => ({
                    ...prev,
                    active_provider: e.target.value,
                  }))
                }
                className="rounded-md border border-zinc-700 bg-zinc-900 px-2 py-1 text-xs text-zinc-100 outline-none"
              >
                {plugins.map((p) => (
                  <option key={p.id} value={p.id}>
                    {localizePlugin(p).name}
                  </option>
                ))}
              </select>
            </div>
          </div>

          {/* Plugin Status List */}
          <div className="divide-y divide-zinc-800 rounded-xl border border-zinc-800 bg-zinc-900/50">
            {plugins.map((plugin) => {
              const loc = localizePlugin(plugin);
              return (
                <div
                  key={plugin.id}
                  className="flex items-center justify-between px-4 py-2.5 text-xs"
                >
                  <div>
                    <div className="font-medium text-zinc-200">{loc.name}</div>
                    <div className="mt-0.5 text-[11px] text-zinc-400">
                      {loc.description}
                    </div>
                  </div>
                  <div className="flex items-center gap-2">
                    <span
                      className={`rounded-md px-2 py-0.5 text-[11px] ${
                        plugin.enabled
                          ? "bg-blue-500/15 text-blue-400"
                          : "bg-zinc-800 text-zinc-400"
                      }`}
                    >
                      {plugin.enabled
                        ? t("settings.pluginReady")
                        : t("settings.pluginNeedsKey")}
                    </span>
                    <button
                      type="button"
                      disabled={testingId !== null}
                      onClick={() => void handleTest(plugin.id)}
                      className="inline-flex items-center gap-1 rounded-md border border-zinc-700 bg-zinc-800 px-2 py-1 text-[11px] text-zinc-200 hover:bg-zinc-700 disabled:opacity-50"
                    >
                      {testingId === plugin.id ? (
                        <Loader2 className="h-3 w-3 animate-spin" />
                      ) : (
                        <Zap className="h-3 w-3 text-amber-400" />
                      )}
                      <span>{t("common.test")}</span>
                    </button>
                  </div>
                </div>
              );
            })}
          </div>

          {/* Volcengine API Config Card */}
          <div className="space-y-3 rounded-xl border border-zinc-800 bg-zinc-900/60 p-4">
            <div>
              <h3 className="text-xs font-semibold text-zinc-100">
                {t("settings.volcTitle")}
              </h3>
              <p className="mt-0.5 text-[11px] text-zinc-400">
                {t("settings.volcDesc")}
              </p>
            </div>

            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <label className="space-y-1 text-xs">
                <span className="text-zinc-400">AccessKey ID</span>
                <input
                  type="text"
                  value={settings.volcengine.access_key_id}
                  onChange={(e) =>
                    setSettings((prev) => ({
                      ...prev,
                      volcengine: {
                        ...prev.volcengine,
                        access_key_id: e.target.value,
                      },
                    }))
                  }
                  placeholder={t("settings.volcAkPlaceholder")}
                  className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-2.5 py-1.5 font-mono text-xs text-zinc-100 placeholder-zinc-600 outline-none focus:border-blue-500 select-text"
                />
              </label>

              <label className="space-y-1 text-xs">
                <span className="text-zinc-400">SecretAccessKey</span>
                <input
                  type="password"
                  value={settings.volcengine.secret_access_key}
                  onChange={(e) =>
                    setSettings((prev) => ({
                      ...prev,
                      volcengine: {
                        ...prev.volcengine,
                        secret_access_key: e.target.value,
                      },
                    }))
                  }
                  placeholder={t("settings.volcSkPlaceholder")}
                  className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-2.5 py-1.5 font-mono text-xs text-zinc-100 placeholder-zinc-600 outline-none focus:border-blue-500 select-text"
                />
              </label>

              <label className="space-y-1 text-xs">
                <span className="text-zinc-400">Region</span>
                <input
                  type="text"
                  value={settings.volcengine.region}
                  onChange={(e) =>
                    setSettings((prev) => ({
                      ...prev,
                      volcengine: {
                        ...prev.volcengine,
                        region: e.target.value,
                      },
                    }))
                  }
                  placeholder="cn-beijing"
                  className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-2.5 py-1.5 font-mono text-xs text-zinc-100 outline-none focus:border-blue-500 select-text"
                />
              </label>

              <label className="space-y-1 text-xs">
                <span className="text-zinc-400">API Version</span>
                <input
                  type="text"
                  value={settings.volcengine.version}
                  onChange={(e) =>
                    setSettings((prev) => ({
                      ...prev,
                      volcengine: {
                        ...prev.volcengine,
                        version: e.target.value,
                      },
                    }))
                  }
                  placeholder="2020-06-01"
                  className="w-full rounded-lg border border-zinc-700 bg-zinc-950 px-2.5 py-1.5 font-mono text-xs text-zinc-100 outline-none focus:border-blue-500 select-text"
                />
              </label>
            </div>

            <div className="flex items-center justify-between pt-1">
              <div className="min-w-0 flex-1 pr-3 text-xs">
                {feedback && (
                  <div
                    className={`flex items-center gap-1.5 ${
                      feedback.type === "ok" ? "text-emerald-400" : "text-red-400"
                    }`}
                  >
                    {feedback.type === "ok" ? (
                      <CheckCircle2 className="h-3.5 w-3.5 shrink-0" />
                    ) : (
                      <AlertCircle className="h-3.5 w-3.5 shrink-0" />
                    )}
                    <span className="truncate">{feedback.text}</span>
                  </div>
                )}
              </div>

              <button
                type="button"
                disabled={saving}
                onClick={() => void handleSave()}
                className="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-blue-600 px-3 py-1.5 text-xs font-medium text-white transition hover:bg-blue-500 disabled:opacity-50"
              >
                {saving ? (
                  <Loader2 className="h-3.5 w-3.5 animate-spin" />
                ) : (
                  <Save className="h-3.5 w-3.5" />
                )}
                <span>{t("settings.saveConfig")}</span>
              </button>
            </div>
          </div>
        </section>
      </main>
    </div>
  );
}
