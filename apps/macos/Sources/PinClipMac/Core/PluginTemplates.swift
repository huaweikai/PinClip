import Foundation

struct PluginTemplateItem: Identifiable {
    let id: String
    let name: String
    let description: String
    let specJson: String
}

enum PluginTemplates {
    /// Backed by `shared/design/plugin_templates.json` via `shared/gen-resources.py`.
    static var presets: [PluginTemplateItem] { SharedPluginTemplates.presets }
}
