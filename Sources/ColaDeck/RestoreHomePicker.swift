import DeckCore
import SwiftUI

/// Never infer a connection from an entity name or from the address in a file.
struct RestoreHomePicker: View {
    @ObservedObject var home: HomeAssistant
    let sources: [UUID: Set<String>]
    @Binding var choice: RestoreHomeChoice
    var serverNumbers: [UUID: Int] = [:]

    var body: some View {
        let destination = home.restoreDestination
        let other = sources.keys.filter { $0 != destination?.id }.sorted {
            if let lhs = serverNumbers[$0], let rhs = serverNumbers[$1] { return lhs < rhs }
            return $0.uuidString < $1.uuidString
        }
        if !other.isEmpty {
            Section("Home Assistant 연결") {
                if let destination {
                    Text(verbatim: "현재 연결 · \(destination.address)").textSelection(.enabled)
                    Text("같은 집의 기기인지 확인하고 연결을 선택하세요. 해당 서버의 짧게·길게, 표시, 프리셋과 다중 동작에 함께 적용됩니다.").font(.caption)
                    ForEach(Array(other.enumerated()), id: \.element) { index, id in
                        let entities = (sources[id] ?? []).sorted()
                        let found = entities.filter { home.entity($0) != nil }.count
                        Toggle("원본 연결 \(serverNumbers[id] ?? (index + 1))을 현재 연결로 지정 · 기기 및 센서 \(found)/\(entities.count)개 일치",
                               isOn: Binding(get: {
                            choice.destination == destination && choice.sources.contains(id)
                        }, set: { selected in
                            if choice.destination != destination { choice = RestoreHomeChoice(destination: destination) }
                            if selected { choice.sources.insert(id) } else { choice.sources.remove(id) }
                            if choice.sources.isEmpty { choice.destination = nil }
                        }))
                        DisclosureGroup("기기 및 센서 확인") {
                            Text(verbatim: entities.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                        }
                    }
                } else {
                    Text("현재 연결이 없습니다. 지금 연결하려면 먼저 Home Assistant에 로그인한 뒤 파일을 다시 여세요.")
                }
                Text("선택하지 않으면 원래 연결 정보를 유지합니다. 현재 연결과 다른 대상은 다시 지정해야 합니다.").font(.caption)
            }
            .onChange(of: destination) { choice = RestoreHomeChoice() }
        }
    }
}
