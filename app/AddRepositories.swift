import Foundation

/// What became of the folders chosen in the Add… panel.
struct AddedRepositories {
    /// Primary checkouts, in the order chosen.
    var added: [String] = []
    var listed: [String] = []
    /// Folder names by the reason they were not added, in the order the reasons came up.
    var refused: [(reason: String, folders: [String])] = []

    /// The repository to show afterwards.
    var shown: String? { added.first ?? listed.first }

    /// Adds each folder on its own, so one that cannot be added does not stop the others.
    /// Register returns the path of the folder's repository in the list.
    init(folders: [URL], known: [Repository], register: (URL) throws -> String) {
        for folder in folders {
            do {
                // A checkout that is shown already is not registered again; that would reset its entry.
                let shown = known.first { $0.path == folder.path || $0.sources.contains { $0.path == folder.path } }
                let path = try shown?.path ?? register(folder)
                if added.contains(path) || listed.contains(path) { continue }
                if known.contains(where: { $0.path == path }) { listed.append(path) } else { added.append(path) }
            } catch {
                let reason = error.localizedDescription
                if let index = refused.firstIndex(where: { $0.reason == reason }) {
                    refused[index].folders.append(folder.lastPathComponent)
                } else {
                    refused.append((reason, [folder.lastPathComponent]))
                }
            }
        }
    }

    func summary(_ repositories: [Repository]) -> String {
        func names(_ paths: [String]) -> String {
            Self.list(paths.map { path in
                repositories.first { $0.path == path }?.name ?? URL(fileURLWithPath: path).lastPathComponent
            })
        }
        var parts: [String] = []
        if !added.isEmpty { parts.append("Added \(names(added)).") }
        if !listed.isEmpty { parts.append("Already in the list: \(names(listed)).") }
        for item in refused { parts.append("Not added: \(Self.list(item.folders)). \(item.reason)") }
        return parts.joined(separator: "\n")
    }

    private static func list(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    static func selfTest() {
        func repository(_ name: String, _ others: [String] = []) -> Repository {
            Repository(path: "/r/" + name, name: name.uppercased(), group: nil, problem: nil,
                       sources: ([name] + others).map {
                           BuildSource(path: "/r/" + $0, branch: $0, head: "1", dirty: false, primary: $0 == name, products: [])
                       })
        }
        func folders(_ names: String...) -> [URL] { names.map { URL(fileURLWithPath: "/r/" + $0, isDirectory: true) } }
        let known = [repository("one", ["one-feature"])]
        var registered: [String] = []
        let result = AddedRepositories(folders: folders("notes", "two", "one-feature", "three", "two-feature", "photos", "one"), known: known) {
            registered.append($0.lastPathComponent)
            switch $0.lastPathComponent {
            case "notes", "photos": throw Builder.error("No manifest.")
            case "two-feature": return "/r/two"
            default: return $0.path
            }
        }
        precondition(result.added == ["/r/two", "/r/three"], "A refused folder does not stop the others")
        precondition(result.listed == ["/r/one"] && !registered.contains("one") && !registered.contains("one-feature"),
                     "A listed repository keeps its entry")
        precondition(result.shown == "/r/two")
        precondition(result.summary(known + [repository("two"), repository("three")]) ==
                     "Added TWO and THREE.\nAlready in the list: ONE.\nNot added: notes and photos. No manifest.")
        let again = AddedRepositories(folders: folders("one"), known: known) { $0.path }
        precondition(again.shown == "/r/one" && again.summary(known) == "Already in the list: ONE.")
        // A folder inside a listed repository is recognised by the path that registering it returns.
        precondition(AddedRepositories(folders: folders("one/app"), known: known) { _ in "/r/one" }.listed == ["/r/one"])
    }
}
