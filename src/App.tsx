import { useMemo } from "react";
import { getWindowLabel } from "./lib/tauri";
import { ClipboardWindow } from "./windows/ClipboardWindow";
import { TranslateWindow } from "./windows/TranslateWindow";
import { ScreenshotWindow } from "./windows/ScreenshotWindow";
import { EditorWindow } from "./windows/EditorWindow";
import { PinWindow } from "./windows/PinWindow";
import { SettingsWindow } from "./windows/SettingsWindow";

export default function App() {
  const label = useMemo(() => getWindowLabel(), []);

  if (label === "clipboard") {
    return <ClipboardWindow />;
  }
  if (label === "translate") {
    return <TranslateWindow />;
  }
  if (label === "screenshot") {
    return <ScreenshotWindow />;
  }
  if (label === "editor") {
    return <EditorWindow />;
  }
  if (label.startsWith("pin-")) {
    return <PinWindow windowLabel={label} />;
  }
  return <SettingsWindow />;
}
