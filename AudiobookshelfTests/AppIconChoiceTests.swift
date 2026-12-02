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

    @Test func refreshAndSelectingCurrentChoice() async {
        var calls = 0
        let model = AppIconPickerModel(alternateIconName: nil) { _ in calls += 1 }
        model.refresh(alternateIconName: "AppIcon-Enso")
        #expect(model.selection == .enso)
        await model.select(.enso)
        #expect(calls == 0)
        model.refresh(alternateIconName: "AppIcon-Pages")
        #expect(model.selection == .pages)
        model.refresh(alternateIconName: "unknown")
        #expect(model.selection == .default)
        model.refresh(alternateIconName: nil)
        #expect(model.selection == .default)
    }

    @Test func sharedModelBlocksRefreshAndSelectionWhileChanging() async {
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        var names: [String?] = []
        let firstWindow = AppIconPickerModel(alternateIconName: nil) { name in
            names.append(name)
            signalEntered.yield(())
            for await _ in release {}
        }
        let secondWindow = firstWindow
        let change = Task { await firstWindow.select(.enso) }
        for await _ in entered { break }
        #expect(secondWindow.isChanging)
        secondWindow.refresh(alternateIconName: "AppIcon-Pages")
        #expect(secondWindow.selection == .default)
        await secondWindow.select(.pages)
        #expect(names.count == 1)
        signalRelease.finish()
        await change.value
        signalEntered.finish()
        #expect(!secondWindow.isChanging)
        #expect(secondWindow.selection == .enso)
        secondWindow.refresh(alternateIconName: "AppIcon-Pages")
        #expect(firstWindow.selection == .pages)
    }

}
