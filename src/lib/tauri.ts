import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";

export interface ShortcutConfig {
  clipboard: string;
  screenshot: string;
  translate: string;
}

export interface TranslatorPluginMeta {
  id: string;
  name: string;
  description: string;
  requires_api_key: boolean;
  enabled: boolean;
}

export function getWindowLabel(): string {
  try {
    return getCurrentWindow().label;
  } catch {
    return "settings";
  }
}

export async function hideCurrentWindow(): Promise<void> {
  try {
    await getCurrentWindow().hide();
  } catch {
    // Running outside Tauri (e.g., plain browser preview)
  }
}

export async function closeCurrentWindow(): Promise<void> {
  try {
    await getCurrentWindow().close();
  } catch {
    // Running outside Tauri
  }
}

export async function getShortcuts(): Promise<ShortcutConfig> {
  return invoke<ShortcutConfig>("get_shortcuts");
}

export async function listTranslatorPlugins(): Promise<TranslatorPluginMeta[]> {
  return invoke<TranslatorPluginMeta[]>("list_translator_plugins");
}

export async function openWindow(label: "clipboard" | "translate" | "screenshot" | "settings"): Promise<void> {
  return invoke<void>("open_window", { label });
}
