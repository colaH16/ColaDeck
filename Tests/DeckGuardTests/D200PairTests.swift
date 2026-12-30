import DeckGuardShared
import Testing

struct D200PairTests {
    private let parent = USBParentRecord(id: 10, location: 0x0110_0000)
    private let consumer = HIDRecord(
        id: 20, parentID: 10, location: 0x0110_0000, vendor: 0x2207, product: 0x0019, transport: "USB",
        interface: 0, usagePage: 12, usage: 1, maxInput: 1024, maxOutput: 1024, serial: "S")
    private let keyboard = HIDRecord(
        id: 30, parentID: 10, location: 0x0110_0000, vendor: 0x2207, product: 0x0019, transport: "USB",
        interface: 2, usagePage: 1, usage: 6, maxInput: 8, maxOutput: 1, serial: "S")

    @Test func acceptsExactPairInAnyOrder() throws {
        for devices in [[consumer, keyboard], [keyboard, consumer]] {
            let pair = try D200Pair.validate(parents: [parent], devices: devices)
            #expect(pair.parentID == 10 && pair.consumerID == 20 && pair.keyboardID == 30)
            #expect(pair.serial == "S")
        }
    }

    @Test func emptySerialIsMissing() throws {
        var device = consumer
        device.serial = ""
        #expect(try D200Pair.validate(parents: [parent], devices: [device, keyboard]).serial == nil)
    }

    @Test func refusesMissingParts() {
        #expect(throws: DeckGuardError.deviceNotFound) { try D200Pair.validate(parents: [], devices: []) }
        #expect(throws: DeckGuardError.deviceNotFound) {
            try D200Pair.validate(parents: [], devices: [consumer, keyboard])
        }
        #expect(throws: DeckGuardError.deviceNotFound) {
            try D200Pair.validate(parents: [parent], devices: [keyboard])
        }
    }

    @Test func refusesExtras() {
        let second = USBParentRecord(id: 11, location: 0x0120_0000)
        #expect(throws: DeckGuardError.deviceAmbiguous) {
            try D200Pair.validate(parents: [parent, second], devices: [consumer, keyboard])
        }
        var extra = keyboard
        extra.id = 31
        extra.interface = 1
        #expect(throws: DeckGuardError.deviceAmbiguous) {
            try D200Pair.validate(parents: [parent], devices: [consumer, keyboard, extra])
        }
    }

    @Test func refusesTwoOfTheSameInterface() {
        #expect(throws: DeckGuardError.deviceMismatch) {
            try D200Pair.validate(parents: [parent], devices: [keyboard, keyboard])
        }
    }

    @Test func refusesUnknownLocation() {
        var nowhere = parent
        nowhere.location = nil
        var devices = [consumer, keyboard]
        devices[0].location = nil
        devices[1].location = nil
        #expect(throws: DeckGuardError.deviceMismatch) {
            try D200Pair.validate(parents: [nowhere], devices: devices)
        }
    }

    @Test func refusesAnyDeviatingProperty() {
        let changes: [(inout HIDRecord) -> Void] = [
            { $0.parentID = 11 }, { $0.parentID = nil }, { $0.location = 1 }, { $0.location = nil },
            { $0.vendor = 1 }, { $0.product = nil }, { $0.transport = "Bluetooth" },
            { $0.interface = 1 }, { $0.interface = nil }, { $0.usagePage = 7 }, { $0.usage = 2 },
            { $0.maxInput = 64 }, { $0.maxOutput = 64 }, { $0.maxOutput = nil }
        ]
        for change in changes {
            for index in 0...1 {
                var devices = [consumer, keyboard]
                change(&devices[index])
                #expect(throws: DeckGuardError.deviceMismatch) {
                    try D200Pair.validate(parents: [parent], devices: devices)
                }
            }
        }
    }
}
