import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// The common device settings. Temporary files and preferences only. No window, device or helper.
@MainActor
struct DeviceSettingsTests {
    private func initial(_ assigned: [DeckGrid], connected: [DeckGrid] = [], last: DeckGrid? = nil) -> DeckGrid {
        DeviceSettingsChoice.initial(assigned: assigned, connected: connected, last: last)
    }

    // MARK: Which device is shown first

    @Test(arguments: DeckGrid.allCases)
    func theOnlyAssignedDeviceComesFirstEvenOffline(_ kind: DeckGrid) {
        for other in DeckGrid.allCases {
            #expect(initial([kind]) == kind)
            #expect(initial([kind], connected: [other], last: other) == kind)
        }
    }

    @Test func otherwiseTheOnlyConnectedDeviceDecides() {
        for assigned in [[], DeckGrid.allCases] {
            #expect(initial(assigned, connected: [.d200], last: .mk2) == .d200)
            #expect(initial(assigned, connected: [.mk2], last: .d200) == .mk2)
        }
    }

    @Test func thenTheLastChoiceDecides() {
        for assigned in [[], DeckGrid.allCases] {
            for connected in [[], DeckGrid.allCases] {
                #expect(initial(assigned, connected: connected, last: .d200) == .d200)
                #expect(initial(assigned, connected: connected, last: .mk2) == .mk2)
                #expect(initial(assigned, connected: connected) == .mk2)
            }
        }
    }

    @Test func theLastChoiceIsKept() throws {
        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DeviceSettingsChoice.remembered(in: defaults) == nil)
        for kind in DeckGrid.allCases {
            DeviceSettingsChoice.remember(kind, in: defaults)
            #expect(DeviceSettingsChoice.remembered(in: defaults) == kind)
        }
        defaults.set("unknown", forKey: DeviceSettingsChoice.key)
        #expect(DeviceSettingsChoice.remembered(in: defaults) == nil)
    }

    // MARK: Editor header

    @Test func theEditorShowsOnlyItsOwnDevices() {
        let d200 = EditorDeviceControls(assigned: [.d200])
        #expect(!d200.showsMK2 && !d200.isEmpty)
        // Without an MK.2, the way to the D200 stays visible even before its helper is registered.
        #expect(d200.showsD200Row(isInUse: false) && d200.showsD200Row(isInUse: true))

        let mk2 = EditorDeviceControls(assigned: [.mk2])
        #expect(mk2.showsMK2 && !mk2.showsD200Row(isInUse: true))

        let both = EditorDeviceControls(assigned: [.mk2, .d200])
        #expect(both.showsMK2 && both.showsD200Row(isInUse: true) && !both.showsD200Row(isInUse: false))

        let none = EditorDeviceControls(assigned: [])
        #expect(none.isEmpty && !none.showsD200Row(isInUse: true))
    }

    // MARK: Status

    @Test func theConnectionIsToldApartFromAnAttempt() {
        func mk2(_ isConnected: Bool, _ status: String, isChanging: Bool = false) -> DeviceLinkState {
            .mk2(isConnected: isConnected, isChanging: isChanging, status: status)
        }
        #expect(mk2(false, "USB 연결 안 됨") == .disconnected)
        #expect(mk2(true, "MK.2 연결 중…") == .working && mk2(true, "MK.2 두 대 연결 중…") == .working)
        #expect(mk2(true, "MK.2 · 일반 · 페이지 1") == .connected)
        #expect(mk2(false, "", isChanging: true) == .working && mk2(true, "", isChanging: true) == .working)
        #expect(DeviceLinkState.d200(isConnected: true, isBusy: false) == .connected)
        #expect(DeviceLinkState.d200(isConnected: true, isBusy: true) == .working)
        #expect(DeviceLinkState.d200(isConnected: false, isBusy: false) == .disconnected)
    }

    @Test func rowsNameTheProfileAndTheConnection() {
        let offline = DeviceSettingsRow(kind: .d200, profile: "작업", link: .disconnected)
        #expect(offline.text == "D200 · 프로필: 작업 · 연결 안 됨")
        let unassigned = DeviceSettingsRow(kind: .mk2, profile: nil, link: .disconnected)
        #expect(unassigned.text == "Stream Deck MK.2 · 프로필 지정 안 함 · 연결 안 됨")
        for kind in DeckGrid.allCases {
            let note = DeviceSettingsRow.unassignedNote(kind)
            #expect(note.hasPrefix(DeviceSettingsRow.name(kind)) && note.contains("프로필 관리"))
        }
    }

    // MARK: Assignments

    @Test func assignmentsDecideWhatTheEditorAndTheSettingsShow() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for id in ProfileID.allCases {
            let url = root.appending(path: id == .mk2 ? "board.json" : "D200/board.json")
            try BoardStore(url: url, grid: id).save(Board(first: [], grid: id))
        }
        let workspace = EditorWorkspace(root: root)
        #expect(workspace.select(.mk2))
        let names = Dictionary(uniqueKeysWithValues: workspace.profiles.map { ($0, workspace.model($0).profileName) })
        workspace.mk2.draft.title = "작성 중"

        // The first profile, once made for an MK.2, is used by a D200 only.
        let moved = workspace.applyManagement(names: names, assignments: [.d200: .mk2])
        #expect(moved && workspace.assignment(on: .mk2) == nil)
        let kinds = workspace.assignedKinds(to: .mk2)
        #expect(!EditorDeviceControls(assigned: kinds).showsMK2)
        #expect(initial(kinds, connected: [.mk2], last: .mk2) == .d200)

        // No device at all. The editor goes on.
        let cleared = workspace.applyManagement(names: names, assignments: [:])
        #expect(cleared && EditorDeviceControls(assigned: workspace.assignedKinds(to: .mk2)).isEmpty)
        #expect(workspace.selected == .mk2 && workspace.mk2.draft.title == "작성 중")
        workspace.mk2.saveDraft()
        #expect(workspace.mk2.tile(at: 0)?.title == "작성 중")
    }
}
