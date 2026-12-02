import Testing

@testable import Audiobookshelf

@Suite @MainActor struct AppIconChoiceTests {
    @Test func mappings() {
        #expect(AppIconChoice.default.alternateIconName == nil)
        #expect(AppIconChoice.enso.alternateIconName == "AppIcon-Enso")
        #expect(AppIconChoice.pages.alternateIconName == "AppIcon-Pages")
        #expect(AppIconChoice(alternateIconName: nil) == .default)
        #expect(AppIconChoice(alternateIconName: "AppIcon-Enso") == .enso)
        #expect(AppIconChoice(alternateIconName: "AppIcon-Pages") == .pages)
        #expect(AppIconChoice(alternateIconName: "unknown") == .default)
    }

    @Test func selectionUsesSetterAndRetainsSelectionOnFailure() async {
        enum Failure: Error { case rejected }
        var names: [String?] = []
        let model = AppIconPickerModel(alternateIconName: nil) { name in
            names.append(name)
            if name == "AppIcon-Pages" { throw Failure.rejected }
        }
        await model.select(.enso)
        #expect(model.selection == .enso)
        await model.select(.pages)
        #expect(model.selection == .enso)
        await model.select(.default)
        #expect(model.selection == .default)
        #expect(names.count == 3)
        #expect(names[0] == "AppIcon-Enso")
        #expect(names[1] == "AppIcon-Pages")
        #expect(names[2] == nil)
        #expect(!model.isChanging)
    }
}
