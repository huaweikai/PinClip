import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";

export interface ShortcutConfig {
  clipboard: string;
  screenshot: string;
  translate: string;
  screenshot_translate: string;
}

export type PluginFieldType = "text" | "secret" | "select" | "textarea" | "boolean";

export interface PluginSelectOption {
  label: string;
  value: string;
}

export interface PluginFieldSpec {
  key: string;
  label: string;
  field_type: PluginFieldType;
  required: boolean;
  default_value: string | null;
  placeholder: string | null;
  description: string | null;
  options: PluginSelectOption[];
}

export interface TranslatorPluginView {
  id: string;
  name: string;
  version: string;
  author: string;
  description: string;
  builtin: boolean;
  enabled: boolean;
  configured: boolean;
  is_default: boolean;
  priority: number;
  config_schema: PluginFieldSpec[];
  config: Record<string, string>;
  custom_spec_json: string | null;
}

export interface TranslateRequest {
  text: string;
  source_lang?: string;
  target_lang?: string;
  provider_id?: string;
}

export interface TranslateResponse {
  provider_id: string;
  translated_text: string;
  detected_source_lang: string | null;
  resolved_target_lang: string;
}

export interface TranslatedBlock {
  original: string;
  translated: string;
  x: number;
  y: number;
  width: number;
  height: number;
  bg_color: string;
  text_color: string;
}

export interface ImageTranslateResult {
  image_data_url: string;
  image_width: number;
  image_height: number;
  provider_id: string;
  detected_source_lang: string | null;
  resolved_target_lang: string;
  blocks: TranslatedBlock[];
}

export type PendingTranslatePayload =
  | { kind: "text"; text: string }
  | {
      kind: "image_loading";
      job_id: number;
      image_data_url: string;
      image_width: number;
      image_height: number;
    }
  | { kind: "image"; job_id: number; result: ImageTranslateResult }
  | { kind: "image_error"; job_id: number; message: string }
  | { kind: "error"; message: string };

export interface PendingCapturePayload {
  data_url: string;
  width: number;
  height: number;
  mode: string;
}

export interface CropRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface ImagePayload {
  data_url: string;
  width: number;
  height: number;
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
    // Running outside Tauri
  }
}

export async function closeCurrentWindow(): Promise<void> {
  try {
    await getCurrentWindow().close();
  } catch {
    // Running outside Tauri
  }
}

export type AppLanguageSetting = "auto" | "zh-CN" | "en";
export type AppThemeSetting = "auto" | "light" | "dark";

export async function getAppLanguage(): Promise<AppLanguageSetting> {
  return invoke<AppLanguageSetting>("get_app_language");
}

export async function setAppLanguage(
  language: AppLanguageSetting
): Promise<AppLanguageSetting> {
  return invoke<AppLanguageSetting>("set_app_language", { language });
}

export async function getAppTheme(): Promise<AppThemeSetting> {
  return invoke<AppThemeSetting>("get_app_theme");
}

export async function setAppTheme(
  theme: AppThemeSetting
): Promise<AppThemeSetting> {
  return invoke<AppThemeSetting>("set_app_theme", { theme });
}

export async function getShortcuts(): Promise<ShortcutConfig> {
  return invoke<ShortcutConfig>("get_shortcuts");
}

export async function saveShortcuts(
  config: ShortcutConfig
): Promise<ShortcutConfig> {
  return invoke<ShortcutConfig>("save_shortcuts", { config });
}

export async function resetShortcuts(): Promise<ShortcutConfig> {
  return invoke<ShortcutConfig>("reset_shortcuts");
}

export async function setShortcutsPaused(paused: boolean): Promise<void> {
  return invoke<void>("set_shortcuts_paused", { paused });
}

export async function getAutostartEnabled(): Promise<boolean> {
  return invoke<boolean>("get_autostart_enabled");
}

export async function setAutostartEnabled(enabled: boolean): Promise<boolean> {
  return invoke<boolean>("set_autostart_enabled", { enabled });
}

export async function listTranslatorPlugins(): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("list_translator_plugins");
}

export async function setPluginEnabled(
  id: string,
  enabled: boolean
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_set_plugin_enabled", {
    id,
    enabled,
  });
}

export async function setPluginDefault(
  id: string
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_set_plugin_default", { id });
}

export async function movePluginPriority(
  id: string,
  direction: "up" | "down"
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_move_plugin", {
    id,
    direction,
  });
}

export async function savePluginConfig(
  id: string,
  config: Record<string, string>
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_save_plugin_config", {
    id,
    config,
  });
}

export async function installCustomPlugin(
  specJson: string
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_install_custom_plugin", {
    specJson,
  });
}

export async function deleteCustomPlugin(
  id: string
): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_delete_custom_plugin", { id });
}

export async function reloadTranslatorPlugins(): Promise<TranslatorPluginView[]> {
  return invoke<TranslatorPluginView[]>("translate_reload_plugins");
}

export async function openPluginsDirectory(): Promise<void> {
  return invoke<void>("translate_open_plugins_dir");
}

export async function openWindow(
  label: "clipboard" | "translate" | "screenshot" | "screenshot_translate" | "settings"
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

export async function translateText(
  request: TranslateRequest
): Promise<TranslateResponse> {
  return invoke<TranslateResponse>("translate_text", { request });
}

export async function testTranslatorProvider(
  providerId: string
): Promise<TranslateResponse> {
  return invoke<TranslateResponse>("translate_test_provider", { providerId });
}

export async function takePendingTranslate(): Promise<PendingTranslatePayload | null> {
  return invoke<PendingTranslatePayload | null>("translate_take_pending");
}

export async function openTranslateWithText(text: string): Promise<void> {
  return invoke<void>("translate_open_with_text", { text });
}

export async function startScreenshotCapture(
  mode: "translate" | "annotate" = "translate"
): Promise<void> {
  return invoke<void>("screenshot_start_capture", { mode });
}

export async function getPendingScreenshot(): Promise<PendingCapturePayload | null> {
  return invoke<PendingCapturePayload | null>("screenshot_get_pending");
}

export async function cancelScreenshot(): Promise<void> {
  return invoke<void>("screenshot_cancel");
}

export async function cropAndTranslateScreenshot(
  rect: CropRect,
  providerId?: string,
  targetLang?: string
): Promise<void> {
  return invoke<void>("screenshot_crop_and_translate", {
    rect,
    providerId,
    targetLang,
  });
}

export async function cropScreenshotToEditor(rect: CropRect): Promise<void> {
  return invoke<void>("screenshot_crop_to_editor", { rect });
}

export async function getPendingEditorImage(): Promise<ImagePayload | null> {
  return invoke<ImagePayload | null>("editor_get_pending");
}

export async function closeEditorWindow(): Promise<void> {
  return invoke<void>("editor_close");
}

export async function copyEditorPng(pngBase64: string): Promise<void> {
  return invoke<void>("editor_copy_png", { pngBase64 });
}

export async function saveEditorPng(pngBase64: string): Promise<string> {
  return invoke<string>("editor_save_png", { pngBase64 });
}

export async function pinEditorPng(
  pngBase64: string,
  displayWidth?: number,
  displayHeight?: number
): Promise<string> {
  return invoke<string>("editor_pin_png", {
    pngBase64,
    displayWidth,
    displayHeight,
  });
}

export async function translateEditorPng(pngBase64: string): Promise<void> {
  return invoke<void>("editor_translate_png", { pngBase64 });
}

export async function getPinData(label: string): Promise<ImagePayload | null> {
  return invoke<ImagePayload | null>("pin_get_data", { label });
}

export async function copyPinImage(label: string): Promise<void> {
  return invoke<void>("pin_copy", { label });
}

export async function translatePinImage(label: string): Promise<void> {
  return invoke<void>("pin_translate", { label });
}

export interface ClipboardSettings {
  ignore_concealed: boolean;
  max_items: number;
  retention_days: number;
}

export interface SystemPermissionsStatus {
  platform: string;
  accessibility: boolean;
  screen_recording: boolean;
}

export interface OcrBlock {
  text: string;
  x: number;
  y: number;
  width: number;
  height: number;
  bg_color: string;
  text_color: string;
}

export async function getClipboardSettings(): Promise<ClipboardSettings> {
  return invoke<ClipboardSettings>("get_clipboard_settings");
}

export async function saveClipboardSettings(
  settings: ClipboardSettings
): Promise<ClipboardSettings> {
  return invoke<ClipboardSettings>("save_clipboard_settings", { settings });
}

export async function getSystemPermissions(): Promise<SystemPermissionsStatus> {
  return invoke<SystemPermissionsStatus>("get_system_permissions");
}

export async function requestSystemPermission(
  kind: "accessibility" | "screen_recording"
): Promise<SystemPermissionsStatus> {
  return invoke<SystemPermissionsStatus>("request_system_permission", { kind });
}

export async function ocrEditorCurrent(): Promise<OcrBlock[]> {
  return invoke<OcrBlock[]>("editor_ocr_current");
}

export async function ocrPinWindow(label: string): Promise<OcrBlock[]> {
  return invoke<OcrBlock[]>("pin_ocr", { label });
}

export async function retranslateImageBlocks(
  blocks: TranslatedBlock[],
  providerId?: string,
  targetLang?: string
): Promise<[TranslatedBlock[], string, string | null, string]> {
  return invoke<[TranslatedBlock[], string, string | null, string]>(
    "translate_retranslate_blocks",
    { blocks, providerId, targetLang }
  );
}
