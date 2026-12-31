import DeckGuardShared
import Testing

struct MultiD200PairTests {
    private static let ids: [UInt64] = [10, 11]

    private func parent(_ id: UInt64) -> USBParentRecord {
        USBParentRecord(id: id, location: UInt32(id) << 20)
    }

    private func consumer(_ parent: UInt64) -> HIDRecord {
        HIDRecord(id: parent * 10, parentID: parent, location: UInt32(parent) << 20,
                  vendor: 0x2207, product: 0x0019, transport: "USB",
                  interface: 0, usagePage: 12, usage: 1, maxInput: 1024, maxOutput: 1024, serial: "S")
    }

    private func keyboard(_ parent: UInt64) -> HIDRecord {
        HIDRecord(id: parent * 10 + 1, parentID: parent, location: UInt32(parent) << 20,
                  vendor: 0x2207, product: 0x0019, transport: "USB",
                  interface: 2, usagePage: 1, usage: 6, maxInput: 8, maxOutput: 1, serial: "S")
    }

    private var parents: [USBParentRecord] { Self.ids.map(parent) }
    /// Interleaved, so that the order cannot pair them by accident.
    private var devices: [HIDRecord] { [keyboard(11), consumer(10), consumer(11), keyboard(10)] }

    private func select(_ id: UInt64, _ parents: [USBParentRecord], _ devices: [HIDRecord]) throws -> D200Pair {
        try D200Pair.select(parentID: id, parents: parents, devices: devices)
    }

    @Test func pairsOnlyInterfacesOfTheSameDevice() throws {
        let all = try D200Pair.validateAll(parents: parents.reversed(), devices: devices)
        #expect(all.map(\.parentID) == Self.ids)
        for pair in all {
            #expect(pair.consumerID == pair.parentID * 10 && pair.keyboardID == pair.parentID * 10 + 1)
            #expect(try select(pair.parentID, parents, devices) == pair)
        }
    }

    @Test func singleDeviceMatchesTheLegacyResult() throws {
        let own = [consumer(10), keyboard(10)]
        let legacy = try D200Pair.validate(parents: [parent(10)], devices: own)
        #expect(try select(10, [parent(10)], own) == legacy)
        #expect(try D200Pair.validateAll(parents: [parent(10)], devices: own) == [legacy])
    }

    @Test func legacyPathStaysAmbiguous() {
        #expect(throws: DeckGuardError.deviceAmbiguous) {
            try D200Pair.validate(parents: parents, devices: devices)
        }
    }

    @Test func nothingAttachedIsAnEmptyList() throws {
        #expect(try D200Pair.validateAll(parents: [], devices: []).isEmpty)
        #expect(throws: DeckGuardError.deviceNotFound) { try select(10, [], []) }
        #expect(throws: DeckGuardError.deviceMismatch) {
            try D200Pair.validateAll(parents: [], devices: devices)
        }
    }

    @Test func neverFallsBackToAnotherDevice() {
        for id: UInt64 in [0, 12, 100] {
            #expect(throws: DeckGuardError.deviceChanged) { try select(id, parents, devices) }
        }
        #expect(throws: DeckGuardError.deviceChanged) {
            try select(11, [parent(10)], [consumer(10), keyboard(10)])
        }
    }

    @Test func neverCompletesAPairFromTheOtherDevice() throws {
        // Two halves that would look like one complete pair.
        let halves = [consumer(10), keyboard(11)]
        for id in Self.ids {
            #expect(throws: DeckGuardError.deviceNotFound) { try select(id, parents, halves) }
        }
        #expect(throws: DeckGuardError.deviceNotFound) {
            try D200Pair.validateAll(parents: parents, devices: halves)
        }
        // An incomplete neighbor does not affect a complete selected device.
        let partial = [consumer(10), keyboard(10), consumer(11)]
        #expect(try select(10, parents, partial).keyboardID == 101)
        #expect(throws: DeckGuardError.deviceNotFound) {
            try D200Pair.validateAll(parents: parents, devices: partial)
        }
    }

    @Test func refusesInterfacesWithoutAKnownDevice() {
        for id in [nil, 12] as [UInt64?] {
            var stray = keyboard(11)
            stray.parentID = id
            #expect(throws: DeckGuardError.deviceMismatch) {
                try select(10, parents, [consumer(10), keyboard(10), consumer(11), stray])
            }
        }
    }

    @Test func anUnchangedBusIsReadOnce() throws {
        var reads = 0
        let found = try D200Pair.snapshot(parents: { parents }, devices: {
            reads += 1
            return devices
        })
        #expect(reads == 1 && found.parents == parents && found.devices.count == 4)
    }

    @Test func unplugBetweenBothListsKeepsTheOtherDevice() throws {
        var orphan = keyboard(11)
        orphan.parentID = nil
        let own = [consumer(10), keyboard(10)]
        #expect(throws: DeckGuardError.deviceMismatch) { try select(10, parents, own + [orphan]) }

        var parentLists = [parents, [parent(10)], [parent(10)]]
        var deviceLists = [own + [orphan], own]
        let found = try D200Pair.snapshot(parents: { parentLists.removeFirst() },
                                          devices: { deviceLists.removeFirst() })
        #expect(parentLists.isEmpty && deviceLists.isEmpty)
        #expect(try select(10, found.parents, found.devices).keyboardID == 101)
    }

    @Test func aBusThatNeverSettlesIsStillValidated() throws {
        var next: UInt64 = 20, reads = 0
        let found = try D200Pair.snapshot(parents: {
            next += 1
            return [parent(next)]
        }, devices: {
            reads += 1
            return devices
        })
        #expect(reads == 3)
        #expect(throws: DeckGuardError.deviceMismatch) {
            try D200Pair.validateAll(parents: found.parents, devices: found.devices)
        }
    }

    @Test func refusesSharedPorts() {
        var twin = parent(11)
        twin.location = parent(10).location
        #expect(throws: DeckGuardError.deviceAmbiguous) { try select(10, [parent(10), twin], devices) }
        #expect(throws: DeckGuardError.deviceAmbiguous) {
            try select(10, [parent(10), parent(10)], [consumer(10), keyboard(10)])
        }
        var intruder = keyboard(11)
        intruder.location = parent(10).location
        #expect(throws: DeckGuardError.deviceAmbiguous) {
            try select(10, parents, [consumer(10), keyboard(10), consumer(11), intruder])
        }
    }

    @Test func refusesDeviatingPropertiesOfTheSelectedDevice() {
        let changes: [(inout HIDRecord) -> Void] = [
            { $0.location = 1 }, { $0.vendor = 1 }, { $0.product = nil }, { $0.transport = "Bluetooth" },
            { $0.interface = 1 }, { $0.usage = 2 }, { $0.maxInput = 64 }, { $0.maxOutput = nil }
        ]
        for change in changes {
            var changed = keyboard(10)
            change(&changed)
            #expect(throws: DeckGuardError.deviceMismatch) {
                try select(10, parents, [consumer(10), changed, consumer(11), keyboard(11)])
            }
        }
    }
}
