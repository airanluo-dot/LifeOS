import Foundation
import LifeCore

@main
enum Tool {
    static func main() async throws {
        for raw in CommandLine.arguments.dropFirst() {
            guard let url = URL(string: raw) else { throw LibraryError.invalidReference }
            print(try Reference(url: url).url.absoluteString)
        }
    }
}
