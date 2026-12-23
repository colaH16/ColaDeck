import Foundation
import DeckHID
import DeckCore

enum USBError: Error, Equatable {
    case missing, multiple, occupied, connection, disconnected, output, close

    var message: String {
        switch self {
        case .missing: "MK.2를 연결한 뒤 다시 시도하세요."
        case .multiple: "지원 기기가 여러 대입니다. 한 대만 연결하세요."
        case .occupied: "다른 앱의 점유 또는 접근 권한을 확인하세요."
        case .connection: "MK.2를 열 수 없습니다."
        case .disconnected: "기기 연결 또는 입력이 끊겼습니다."
        case .output: "키 표시 실패 · 기기 화면을 확인하세요."
        case .close: "USB 반납 확인 실패 · 기기 상태를 확인하세요."
        }
    }
}

protocol DeckTransport: AnyObject {
    func open() throws
    func read() throws -> [UInt8]?
    func write(_ bytes: [UInt8], feature: Bool) throws
    func close() -> Bool
}

/// Created and used exclusively inside a single worker thread.
final class USBTransport: DeckTransport {
    private var handle: OpaquePointer?
    private var buffer = [UInt8](repeating: 0, count: 1024)

    func open() throws {
        var status: Int32 = 0
        guard handle == nil, let device = cd_open(&status) else {
            switch status {
            case 1: throw USBError.missing
            case 2: throw USBError.multiple
            case 3: throw USBError.occupied
            default: throw USBError.connection
            }
        }
        handle = device
    }

    func read() throws -> [UInt8]? {
        guard let handle else { throw USBError.disconnected }
        let n = cd_read(handle, &buffer, 1024)
        guard n >= 0 else { throw USBError.disconnected }
        return n == 0 ? nil : Array(buffer.prefix(Int(n)))
    }

    func write(_ bytes: [UInt8], feature: Bool) throws {
        guard let handle, cd_write(handle, feature, bytes, Int32(bytes.count)) else {
            throw USBError.output
        }
    }

    func close() -> Bool {
        guard let handle else { return true }
        self.handle = nil
        return cd_close(handle)
    }
}
