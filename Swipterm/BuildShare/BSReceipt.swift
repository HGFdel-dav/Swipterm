#if SIDELOAD && !JAILBREAK
import Foundation

nonisolated enum BSFault: Error {
    case format, folder, expired, binding, storage, changed, conflict
}

nonisolated enum BSValue: Codable, Sendable, Equatable {
    case flag(Bool), number(Int), text(String)

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let b = try? value.decode(Bool.self) { self = .flag(b) }
        else if let n = try? value.decode(Int.self) { self = .number(n) }
        else { self = .text(try value.decode(String.self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case let .flag(b): try value.encode(b)
        case let .number(n): try value.encode(n)
        case let .text(s): try value.encode(s)
        }
    }

    var allowed: Bool {
        switch self {
        case .flag: true
        case let .number(n): (-9007199254740992 ... 9007199254740992).contains(n)
        case let .text(s): s.utf8.count <= 128 && s.utf8.allSatisfy { (32 ... 126).contains($0) }
        }
    }
}

// Only this app writes status.json. Require our exact serialization on replay,
// including an explicit JSON null for a running job's exit code.
nonisolated struct BSReceipt: Sendable, Equatable {
    let pair: String
    let id: String
    let state: String
    let step: String
    let log: [String]
    let code: Int?
    let data: [String: BSValue]

    var isFinal: Bool { state != "running" }

    func next(_ state: String, _ step: String, _ code: Int?, _ data: [String: BSValue] = [:]) -> Self {
        Self(pair: pair, id: id, state: state, step: step,
             log: Array((log + [step]).suffix(16)), code: code, data: data)
    }

    func interrupted() -> Self { next("interrupted", "previous_worker_stopped", 125) }

    static func token(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    private static func tag(_ value: String) -> Bool {
        guard let first = value.utf8.first, (97 ... 122).contains(first), value.utf8.count <= 40 else { return false }
        return value.utf8.allSatisfy { (97 ... 122).contains($0) || (48 ... 57).contains($0) || $0 == 95 || $0 == 45 }
    }

    private nonisolated struct Exit: Codable {
        let value: Int?

        init(_ value: Int?) { self.value = value }
        init(from decoder: any Decoder) throws {
            let field = try decoder.singleValueContainer()
            if field.decodeNil() { value = nil } else { value = try field.decode(Int.self) }
        }
        func encode(to encoder: any Encoder) throws {
            var field = encoder.singleValueContainer()
            if let value { try field.encode(value) } else { try field.encodeNil() }
        }
    }

    private nonisolated struct Payload: Codable {
        let v: Int
        let task: String
        let pair: String
        let id: String
        let state: String
        let step: String
        let log: [String]
        let code: Exit
        let data: [String: BSValue]
    }

    func encoded() throws -> Data {
        guard Self.token(pair), Self.token(id), Self.tag(step), log.count <= 16,
              log.last == step, log.allSatisfy(Self.tag), data.count <= 24,
              data.allSatisfy({ Self.tag($0.key) && $0.value.allowed }) else { throw BSFault.format }
        switch state {
        case "running" where code == nil && data.isEmpty: break
        case "cancelled" where code == 130 && data.isEmpty: break
        case "interrupted" where code == 125 && data.isEmpty: break
        case "failed" where (1 ... 255).contains(code ?? 0): break
        case "succeeded" where code == 0: break
        default: throw BSFault.format
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Payload(v: 1, task: "check", pair: pair, id: id, state: state,
                              step: step, log: log, code: Exit(code), data: data)
        var bytes = try encoder.encode(payload)
        bytes.append(10)
        guard bytes.count <= 8192 else { throw BSFault.format }
        return bytes
    }

    static func parse(_ raw: Data, pair: String, id: String) throws -> Self {
        guard (1 ... 8192).contains(raw.count), raw.allSatisfy({ $0 < 128 }) else { throw BSFault.format }
        let p = try JSONDecoder().decode(Payload.self, from: raw)
        guard p.v == 1, p.task == "check", p.pair == pair, p.id == id else { throw BSFault.format }
        let value = Self(pair: pair, id: id, state: p.state, step: p.step, log: p.log, code: p.code.value, data: p.data)
        guard try value.encoded() == raw else { throw BSFault.format }
        return value
    }
}
#endif
