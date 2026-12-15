import { useEffect, useState } from "react";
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
} from "lucide-react";
import {
  getShortcuts,
  getTranslateSettings,
  listTranslatorPlugins,
  openWindow,
  saveTranslateSettings,
  testTranslatorProvider,
  type ShortcutConfig,
  type TranslateSettings,
  type TranslatorPluginMeta,
} from "../lib/tauri";

export function SettingsWindow() {
  const [shortcuts, setShortcuts] = useState<ShortcutConfig>({
    clipboard: "Alt+V",
    screenshot: "Alt+A",
    translate: "Alt+T",
    screenshot_translate: "Alt+S",
  });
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

  useEffect(() => {
    void getShortcuts().then(setShortcuts).catch(() => {});
    void listTranslatorPlugins().then(setPlugins).catch(() => {});
    void getTranslateSettings().then(setSettings).catch(() => {});
  }, []);

  const handleSave = async () => {
    setSaving(true);
    setFeedback(null);
    try {
      const saved = await saveTranslateSettings(settings);
      setSettings(saved);
      const updatedPlugins = await listTranslatorPlugins();
      setPlugins(updatedPlugins);
      setFeedback({ type: "ok", text: "翻译插件配置已保存" });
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
      // Save latest form values before testing Volcengine
      if (providerId === "volcengine") {
        await saveTranslateSettings(settings);
        const updatedPlugins = await listTranslatorPlugins();
        setPlugins(updatedPlugins);
      }
      const res = await testTranslatorProvider(providerId);
      setFeedback({
        type: "ok",
        text: `测试成功（${providerId}）：Hello, PinClip! → ${res.translated_text}`,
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
            <h1 className="text-sm font-semibold">PinClip</h1>
            <p className="text-xs text-zinc-400">
              轻量跨平台 截图 · 翻译 · 剪贴板 一体工具
            </p>
          </div>
        </div>
        <span className="rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-0.5 text-[11px] text-emerald-400">
          菜单栏常驻中
        </span>
      </header>

      <main className="flex-1 space-y-5 overflow-y-auto p-5">
        {/* Quick Launch & Shortcuts */}
        <section className="space-y-2.5">
          <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
            快捷入口 & 全局快捷键
          </h2>
          <div className="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
            <button
              type="button"
              onClick={() => void openWindow("clipboard")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <ClipboardList className="h-4 w-4 text-sky-400" />
              <div>
                <div className="text-xs font-medium">剪贴板历史</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.clipboard}
                </div>
              </div>
            </button>

            <button
              type="button"
              onClick={() => void openWindow("translate")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <Languages className="h-4 w-4 text-emerald-400" />
              <div>
                <div className="text-xs font-medium">划词 / 文本翻译</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.translate}
                </div>
              </div>
            </button>

            <button
              type="button"
              onClick={() => void openWindow("screenshot_translate")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <ScanText className="h-4 w-4 text-amber-400" />
              <div>
                <div className="text-xs font-medium">截图翻译</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.screenshot_translate}
                </div>
              </div>
            </button>

            <button
              type="button"
              onClick={() => void openWindow("screenshot")}
              className="flex flex-col items-start gap-2 rounded-xl border border-zinc-800 bg-zinc-900/70 p-3 text-left transition hover:border-blue-500/50 hover:bg-zinc-900"
            >
              <Scissors className="h-4 w-4 text-violet-400" />
              <div>
                <div className="text-xs font-medium">截图 & 贴图</div>
                <div className="mt-0.5 font-mono text-[11px] text-zinc-400">
                  {shortcuts.screenshot}
                </div>
              </div>
            </button>
          </div>
        </section>

        {/* Translator Plugin Configuration */}
        <section className="space-y-3">
          <div className="flex items-center justify-between">
            <h2 className="text-xs font-medium tracking-wider text-zinc-400 uppercase">
              翻译引擎插件
            </h2>
            <div className="flex items-center gap-2 text-xs">
              <span className="text-zinc-400">默认引擎：</span>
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
                    {p.name}
                  </option>
                ))}
              </select>
            </div>
          </div>

          {/* Plugin Status List */}
          <div className="divide-y divide-zinc-800 rounded-xl border border-zinc-800 bg-zinc-900/50">
            {plugins.map((plugin) => (
              <div
                key={plugin.id}
                className="flex items-center justify-between px-4 py-2.5 text-xs"
              >
                <div>
                  <div className="font-medium text-zinc-200">{plugin.name}</div>
                  <div className="mt-0.5 text-[11px] text-zinc-400">
                    {plugin.description}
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
                    {plugin.enabled ? "已就绪" : "待配置 Key"}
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
                    <span>测试</span>
                  </button>
                </div>
              </div>
            ))}
          </div>

          {/* Volcengine API Config Card */}
          <div className="space-y-3 rounded-xl border border-zinc-800 bg-zinc-900/60 p-4">
            <div className="flex items-center justify-between">
              <div>
                <h3 className="text-xs font-semibold text-zinc-100">
                  火山引擎机器翻译（TranslateText）配置
                </h3>
                <p className="mt-0.5 text-[11px] text-zinc-400">
                  凭证仅保存在本机应用数据目录，支持原生批量接口加速截图翻译
                </p>
              </div>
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
                  placeholder="AKLT..."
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
                  placeholder="输入 SecretAccessKey"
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
                <span>保存配置</span>
              </button>
            </div>
          </div>
        </section>
      </main>
    </div>
  );
}
