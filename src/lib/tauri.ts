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

export type ClipKind = "text" | "image";
export type ClipFilter = "all" | "text" | "image" | "pinned";

export interface ClipItem {
  id: number;
  kind: ClipKind;
  content: string;
  image_path: string | null;
  thumbnail_data_url: string | null;
  image_width: number | null;
  image_height: number | null;
  pinned: boolean;
  created_at: number;
  updated_at: number;
}

export interface ClipQuery {
  query?: string;
  filter?: ClipFilter;
  limit?: number;
}

export interface PasteResult {
  pasted: boolean;
  needs_permission: boolean;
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

export async function openWindow(
  label: "clipboard" | "translate" | "screenshot" | "settings"
): Promise<void> {
  return invoke<void>("open_window", { label });
}

export async function listClipboardItems(query: ClipQuery): Promise<ClipItem[]> {
  return invoke<ClipItem[]>("clipboard_list", { query });
}

export async function copyClipboardItem(
  id: number,
  autoPaste = true
): Promise<PasteResult> {
  return invoke<PasteResult>("clipboard_copy_item", { id, autoPaste });
}

export async function checkAccessibilityPermission(
  prompt = false
): Promise<boolean> {
  return invoke<boolean>("clipboard_check_accessibility", { prompt });
}

export async function hideClipboardWindow(): Promise<void> {
  try {
    await invoke<void>("clipboard_hide");
  } catch {
    await hideCurrentWindow();
  }
}

export async function togglePinClipboardItem(id: number): Promise<boolean> {
  return invoke<boolean>("clipboard_toggle_pin", { id });
}

export async function deleteClipboardItem(id: number): Promise<void> {
  return invoke<void>("clipboard_delete", { id });
}

export async function clearUnpinnedClipboard(): Promise<void> {
  return invoke<void>("clipboard_clear_unpinned");
}
