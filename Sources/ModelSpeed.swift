import AppKit
import SwiftUI

struct ModelServiceTier: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var description: String
    static let standard = Self(id: "default", name: "标准", description: "标准速度")
    static func canonical(_ id: String?) -> String {
        switch id?.lowercased() {
        case nil, "", "default", "standard": return "default"
        case "fast", "priority": return "priority"
        default: return id!.lowercased()
        }
    }
    static func decode(_ value: Any?) -> [Self]? {
        guard let rows = value as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty, seen.insert(canonical(id)).inserted else { return nil }
            return Self(id: id, name: row["name"] as? String ?? id, description: row["description"] as? String ?? "")
        }
    }
    var accelerated: Bool { Self.canonical(id) != "default" }
    var label: String {
        switch Self.canonical(id) {
        case "default": return "标准"
        case "priority": return "加速"
        case "ultrafast": return "超高速"
        default: return name
        }
    }
    // A multiplier is shown only when the model's own catalog calls it speed.
    // Usage multipliers must never be presented as measured speed gains.
    var speedLabel: String? {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)(\d+(?:\.\d+)?)\s*[x×]\s*(?:faster\s+)?speed"#),
              let match = regex.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
              let range = Range(match.range(at: 1), in: description) else { return nil }
        return String(description[range]) + "×"
    }
}

extension IslandStore {
    var availableServiceTiers: [ModelServiceTier] {
        [.standard] + (effectiveModel?.serviceTiers ?? []).filter { $0.accelerated }
    }
    var selectedServiceTier: String? {
        guard let saved = serviceTierSelections[selected] else { return nil }
        return availableServiceTiers.first { ModelServiceTier.canonical($0.id) == ModelServiceTier.canonical(saved) }?.id
    }
    var effectiveServiceTier: ModelServiceTier {
        let inherited = followsOriginalModel ? serverServiceTiers[selected] : effectiveModel?.defaultServiceTier
        let id = selectedServiceTier ?? inherited ?? effectiveModel?.defaultServiceTier ?? "default"
        return availableServiceTiers.first { ModelServiceTier.canonical($0.id) == ModelServiceTier.canonical(id) } ?? .standard
    }
    var outgoingServiceTier: String? {
        selectedServiceTier ?? (selectedModel != nil && !followsOriginalModel ? effectiveModel?.defaultServiceTier ?? "default" : nil)
    }
    func chooseServiceTier(_ id: String) {
        guard !sending else { return }
        if id.isEmpty { serviceTierSelections.removeValue(forKey: selected) }
        else if let tier = availableServiceTiers.first(where: { ModelServiceTier.canonical($0.id) == ModelServiceTier.canonical(id) }) {
            serviceTierSelections[selected] = tier.id
        } else { return }
        persistServiceTiers()
    }
    func persistServiceTiers() {
        if !previewOnly { UserDefaults.standard.set(serviceTierSelections, forKey: "conversationServiceTiers.v1") }
    }
    func recordServiceTier(_ value: [String: Any], thread: String) {
        guard value.keys.contains("serviceTier") else { return }
        let id = value["serviceTier"] as? String ?? "default"
        if serverServiceTiers[thread] != id { serverServiceTiers[thread] = id }
    }
    var modelButtonTitle: NSAttributedString {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: ChatAppearance.secondaryColor]
        let title = NSMutableAttributedString(string: modelLabel, attributes: attributes)
        let tier = effectiveServiceTier
        if tier.accelerated {
            title.append(NSAttributedString(string: "  ", attributes: attributes))
            if let icon = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "加速")?.withSymbolConfiguration(.init(paletteColors: [.systemOrange])) {
                let attachment = NSTextAttachment()
                attachment.image = icon
                attachment.bounds = NSRect(x: 0, y: -1, width: 10, height: 12)
                title.append(NSAttributedString(attachment: attachment))
            }
            title.append(NSAttributedString(string: " " + (tier.speedLabel ?? tier.label), attributes: attributes))
        }
        return title
    }
}
