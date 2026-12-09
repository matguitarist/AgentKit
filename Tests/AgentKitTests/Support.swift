@testable import AgentKit
import Foundation

/// A stand-in for an app's model.
@MainActor
final class Shelf {
    var items: [String] = []
    var locked = false
    var actor = "window"
    var actors: [String] = []
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

enum Sample {
    static let commands: [AgentCommand<Shelf>] = [
        AgentCommand(name: "status", summary: "Show counts.", example: "shelf status --json", readOnly: true) { _, shelf in
            ["items": shelf.items.count]
        },
        AgentCommand(name: "items list", summary: "List items.",
                     params: [.init(name: "limit", kind: .integer, help: "at most this many")],
                     example: "shelf items list --json", readOnly: true) { args, shelf in
            ["items": shelf.items.prefix(try args.int("limit", default: 50)).map { ["title": $0] }]
        },
        AgentCommand(name: "items add", summary: "Add an item.",
                     params: [.init(name: "title", required: true, help: "the title"),
                              .init(name: "starred", kind: .boolean, help: "star it")],
                     example: "shelf items add --title Milk") { args, shelf in
            shelf.items.append(try args.required("title"))
            shelf.actors.append(shelf.actor)
            return ["title": try args.required("title"), "starred": try args.bool("starred") ?? false]
        },
        AgentCommand(name: "items show", summary: "Show one item.",
                     params: [.init(name: "id", required: true, positional: true, help: "its title")],
                     example: "shelf items show Milk", readOnly: true) { args, shelf in
            let title = try args.required("id")
            guard shelf.items.contains(title) else { throw AgentError.notFound("no item \(title)") }
            return ["title": title]
        },
        AgentCommand(name: "items delete", summary: "Delete an item.",
                     params: [.init(name: "id", required: true, positional: true, help: "its title")],
                     example: "shelf items delete Milk --yes", destructive: true) { args, shelf in
            let title = try args.required("id")
            guard args.confirmed else { return ["deleted": false] }
            shelf.items.removeAll { $0 == title }
            return ["deleted": true]
        },
    ]

    static func socketPath() -> String {
        // Short: a socket path holds at most 103 bytes.
        "/tmp/ak-\(UUID().uuidString.prefix(8)).sock"
    }

    static func app(path: String = socketPath()) -> AgentApp<Shelf> {
        AgentApp(name: "Shelf", command: "shelf", commands: commands, socket: AgentSocket(path: path, appName: "Shelf"))
    }
}
