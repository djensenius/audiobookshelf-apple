import ABSCore
import Observation

enum AppIconChoice: CaseIterable {
    case `default`, enso, pages

    init(alternateIconName: String?) {
        switch alternateIconName {
        case "AppIcon-Enso": self = .enso
        case "AppIcon-Pages": self = .pages
        default: self = .default
        }
    }

    var alternateIconName: String? {
        switch self {
        case .default: nil
        case .enso: "AppIcon-Enso"
        case .pages: "AppIcon-Pages"
        }
    }
}

@MainActor @Observable
final class AppIconPickerModel {
    private(set) var selection: AppIconChoice
    private(set) var isChanging = false
    private let setter: (String?) async throws -> Void

    init(alternateIconName: String?, setter: @escaping (String?) async throws -> Void) {
        selection = AppIconChoice(alternateIconName: alternateIconName)
        self.setter = setter
    }

    func refresh(alternateIconName: String?) {
        guard !isChanging else { return }
        selection = AppIconChoice(alternateIconName: alternateIconName)
    }

    func select(_ choice: AppIconChoice) async {
        guard !isChanging, choice != selection else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            try await setter(choice.alternateIconName)
            selection = choice
        } catch {
            // Keep the current selection when the system rejects the change.
            Log.ui.error("Could not change app icon: \(Log.redacted(error), privacy: .public)")
        }
    }
}
