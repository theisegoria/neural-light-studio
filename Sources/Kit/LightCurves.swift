import Foundation
import LightRuntime

/// A validated gain sidecar. Decode once, then sample in any order.
public struct LightCurves: Sendable {
    private struct File: Codable, Sendable {
        let format: String
        let schemaVersion: Int
        let layers: [String: Layer]
    }

    private struct Layer: Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case steady, flicker, fail, restore, scripted

            var code: UInt32 {
                switch self {
                case .steady: 0
                case .flicker: 1
                case .fail: 2
                case .restore: 3
                case .scripted: 4
                }
            }
        }
        let kind: Kind
        let start, gain, rate, depth, duration: Float?
        let seed: UInt32?
        let keys: [[Float]]?

        func validate(_ name: String) throws {
            guard (0...86_400).contains(start ?? 0),
                  (0...3).contains(gain ?? 1),
                  (0...1).contains(depth ?? 0.75),
                  (rate ?? 12) > 0, (rate ?? 12) <= 1_000,
                  (duration ?? 1) > 0, (duration ?? 1) <= 86_400 else {
                throw StudioError("Invalid curve parameter for \(name).")
            }
            if kind == .fail || kind == .restore {
                guard duration != nil else { throw StudioError("Missing duration for \(name).") }
            } else if duration != nil {
                throw StudioError("Unexpected duration for \(name).")
            }
            if kind != .fail && kind != .flicker && (depth != nil || rate != nil || seed != nil) {
                throw StudioError("Unexpected noise parameter for \(name).")
            }
            if kind == .scripted {
                guard gain == nil, let keys, (1...4096).contains(keys.count) else {
                    throw StudioError("Use 1–4,096 absolute gain keys for \(name).")
                }
                var last: Float = -1
                for pair in keys {
                    guard pair.count == 2, (0...86_400).contains(pair[0]), pair[0] > last,
                          (0...3).contains(pair[1]) else {
                        throw StudioError("Invalid gain keys for \(name). Use increasing seconds and gains in 0–3.")
                    }
                    last = pair[0]
                }
            } else if keys != nil {
                throw StudioError("Only scripted curves accept keys for \(name).")
            }
        }
    }

    private struct Entry: Sendable {
        let name: String
        let curve: Layer
        let pairs: [Float]

        func sample(at seconds: Float) throws -> Float {
            let value = pairs.withUnsafeBufferPointer { buffer in
                nl_gain(curve.kind.code, max(0, seconds - (curve.start ?? 0)),
                        curve.gain ?? 1, curve.rate ?? 12, curve.depth ?? 0.75, curve.duration ?? 1,
                        curve.seed ?? 0, buffer.baseAddress, UInt32(buffer.count / 2))
            }
            guard (0...3).contains(value) else { throw StudioError("Invalid evaluated gain for \(name).") }
            return value
        }
    }

    private let file: File
    private let entries: [Entry]
    public let previewDuration: Float
    public var names: [String] { entries.map(\.name) }

    public init(_ data: Data) throws {
        guard data.count <= 4_194_304 else { throw StudioError("Light curves must fit within 4 MiB.") }
        let source = try JSONDecoder().decode(File.self, from: data)
        guard source.format == "neurallight.curves", source.schemaVersion == 1,
              (1...32).contains(source.layers.count) else {
            throw StudioError("Use neurallight.curves schema 1 with 1–32 layers.")
        }
        var items: [Entry] = []
        var end: Float = 0
        for (name, curve) in source.layers.sorted(by: { $0.key < $1.key }) {
            guard let index = Int(name.dropFirst(4)), (0..<32).contains(index), name == "lamp\(index)" else {
                throw StudioError("Unknown light layer \(name).")
            }
            try curve.validate(name)
            let keys = curve.keys?.flatMap { $0 } ?? []
            items.append(Entry(name: name, curve: curve, pairs: keys))
            let length = curve.duration ?? curve.keys?.last?.first ?? 5
            end = max(end, (curve.start ?? 0) + length)
        }
        file = source
        entries = items
        previewDuration = max(1,end)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(file)
    }

    public func values(for project: Project, at seconds: Float) throws -> [String: Float] {
        guard seconds.isFinite, seconds >= 0, seconds <= 172_800 else {
            throw StudioError("Curve time must be between 0 and 172,800 seconds.")
        }
        guard let count = Int(exactly: project["layers"]), (1...32).contains(count) else {
            throw StudioError("The active project must have 1–32 layers.")
        }
        var gains: [String: Float] = [:]
        for item in entries {
            guard let index = Int(item.name.dropFirst(4)), index < count else {
                throw StudioError("Unknown light layer \(item.name). This project has \(count) layers.")
            }
            gains[item.name] = try item.sample(at: seconds)
        }
        return gains
    }

    public func applying(to project: Project, at seconds: Float) throws -> Project {
        let gains = try values(for: project, at: seconds)
        var result = project
        for (name,gain) in gains { result.values[name] = Double(gain) }
        return result
    }
}

extension Engine {
    public static func applyCurves(_ data: Data, to project: Project, at seconds: Float) throws -> Project {
        try LightCurves(data).applying(to: project, at: seconds)
    }
}
