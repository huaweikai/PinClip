using PinClip.Windows.Generated;

namespace PinClip.Windows.Core;

public sealed record PluginTemplateItem(string Name, string Description, string SpecJson);

public static class PluginTemplates
{
    /// Backed by `shared/design/plugin_templates.json` via `shared/gen-resources.py`.
    public static IReadOnlyList<PluginTemplateItem> Presets => SharedPluginTemplates.Presets;
}
