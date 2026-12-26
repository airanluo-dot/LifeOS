import Foundation

enum BoundedJSON {
    /// Bound depth and catch duplicate names before either Foundation decoder
    /// chooses a value. Actual JSON syntax and value decoding stay with Foundation.
    static func object(_ data: Data, maximum: Int, invalid: ModuleError) throws -> [String: Any] {
        guard data.count <= maximum else { throw ModuleError.quota }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw invalid }
        let bytes = Array(data)
        var frames: [Set<String>] = []
        var i = 0, keys = 0
        while i < bytes.count {
            switch bytes[i] {
            case 123, 91: // { [
                guard frames.count < 16 else { throw ModuleError.quota }
                frames.append([])
            case 125, 93:
                guard frames.popLast() != nil else { throw invalid }
            case 34:
                let start = i
                i += 1
                while i < bytes.count && bytes[i] != 34 {
                    i += bytes[i] == 92 ? 2 : 1
                }
                guard i < bytes.count else { throw invalid }
                var next = i + 1
                while next < bytes.count && [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if next < bytes.count && bytes[next] == 58 {
                    keys += 1
                    guard keys <= 1024, i - start <= 1024 else { throw ModuleError.quota }
                    guard !frames.isEmpty,
                          let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start...i])),
                          frames[frames.count - 1].insert(key).inserted
                    else { throw invalid }
                }
            default: break
            }
            i += 1
        }
        guard frames.isEmpty,
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw invalid }
        return result
    }
}
