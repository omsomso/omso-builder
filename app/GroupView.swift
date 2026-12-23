import SwiftUI
import AppKit

/// One entry of the repository menu: a repository, or the repositories that share a group name.
struct BuildEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let members: [Repository]
    let isGroup: Bool

    /// A group takes the place of its first repository; its members keep the list's order.
    static func entries(_ repositories: [Repository]) -> [BuildEntry] {
        var seen: Set<String> = []
        return repositories.compactMap { repository in
            guard let group = repository.group else {
                return BuildEntry(id: repository.path, name: repository.name, members: [repository], isGroup: false)
            }
            guard seen.insert(group).inserted else { return nil }
            return BuildEntry(id: "group:" + group, name: group, members: repositories.filter { $0.group == group }, isGroup: true)
        }
    }

    /// The saved entry, or the group that now contains the saved repository.
    static func find(_ id: String?, in entries: [BuildEntry]) -> BuildEntry? {
        guard let id else { return nil }
        return entries.first { $0.id == id } ?? entries.first { $0.members.contains { $0.path == id } }
    }
}

/// What is chosen for one repository. It is saved per repository, so it survives grouping.
struct BuildChoice: Equatable {
    var sourcePath: String
    var ticked: Set<String>
    var options: [String: Bool]

    init(sourcePath: String, ticked: Set<String>, options: [String: Bool] = [:]) {
        self.sourcePath = sourcePath; self.ticked = ticked; self.options = options
    }

    init(saved repository: Repository, defaults: UserDefaults = .standard) {
        let path = defaults.string(forKey: "selectedSource." + repository.path)
        let source = repository.sources.first { $0.path == path } ?? repository.sources.first { $0.primary } ?? repository.sources.first
        sourcePath = source?.path ?? ""
        ticked = Set(defaults.stringArray(forKey: "selectedProducts." + repository.path) ?? source?.products ?? [])
        options = (defaults.dictionary(forKey: "options." + repository.path) as? [String: Bool]) ?? [:]
    }

    /// The choices with the saved ones of repositories that had none yet.
    static func adding(_ repositories: [Repository], to choices: [String: BuildChoice],
                       defaults: UserDefaults = .standard) -> [String: BuildChoice] {
        var choices = choices
        for repository in repositories where choices[repository.path]?.sourcePath ?? "" == "" {
            choices[repository.path] = BuildChoice(saved: repository, defaults: defaults)
        }
        return choices
    }

    func save(_ repository: Repository, defaults: UserDefaults = .standard) {
        guard let source = source(in: repository) else { return }
        defaults.set(source.products.filter(ticked.contains), forKey: "selectedProducts." + repository.path)
        defaults.set(source.path, forKey: "selectedSource." + repository.path)
    }

    func source(in repository: Repository) -> BuildSource? { repository.sources.first { $0.path == sourcePath } }

    /// The ticked products that the chosen checkout has.
    func selected(in repository: Repository) -> Set<String> {
        ticked.intersection(source(in: repository)?.products ?? [])
    }

    /// The build of this choice after the checkouts were listed again. Before is how it was when
    /// the user clicked, so a checkout that disappeared since is reported and never skipped.
    static func job(before: (repository: Repository, choice: BuildChoice), now repository: Repository?) -> BuildJob? {
        guard let old = before.choice.source(in: before.repository), !before.choice.selected(in: before.repository).isEmpty else { return nil }
        let source = repository.flatMap { before.choice.source(in: $0) }
        let selected = repository.map { before.choice.selected(in: $0) } ?? []
        var problem: String?
        if let source {
            problem = source.problem ?? (selected.isEmpty
                ? "The selected products are not in this source version. Choose products and build again." : nil)
        } else {
            problem = "That source folder is no longer available. Choose another version."
        }
        return BuildJob(name: before.repository.name, source: source ?? old, selected: selected, options: before.choice.options,
                        problem: problem, change: source.flatMap { Builder.sourceChange(from: old, to: $0) })
    }

    static func selfTest() {
        func source(_ path: String, _ products: [String], primary: Bool = true, head: String = "aaaaaaaa1") -> BuildSource {
            BuildSource(path: path, branch: primary ? "main" : "feature", head: head, dirty: false, primary: primary, products: products)
        }
        func repository(_ name: String, group: String?, _ sources: [BuildSource]) -> Repository {
            Repository(path: "/r/" + name, name: name, group: group, problem: nil, sources: sources)
        }
        let plugins = repository("plugins", group: nil, [source("/r/plugins", ["Bands", "Clipper"])])
        let one = repository("one", group: "Apps", [source("/r/one", ["One"]), source("/r/one-feature", ["One"], primary: false)])
        let two = repository("two", group: "Apps", [source("/r/two", ["Two"])])
        let daw = repository("daw", group: nil, [source("/r/daw", ["DAW"])])
        let entries = BuildEntry.entries([plugins, one, daw, two])
        precondition(entries.map(\.id) == ["/r/plugins", "group:Apps", "/r/daw"], "A group stands where its first repository was")
        precondition(entries[1].isGroup && entries[1].members.map(\.name) == ["one", "two"])
        precondition(BuildEntry.find("/r/two", in: entries)?.id == "group:Apps", "A saved repository opens its new group")
        precondition(BuildEntry.find("/r/daw", in: entries)?.name == "daw" && BuildEntry.find("gone", in: entries) == nil)

        let suite = "com.omso.tools.builder.self-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var choice = BuildChoice(saved: one, defaults: defaults)
        precondition(choice.sourcePath == "/r/one" && choice.selected(in: one) == ["One"], "The main folder and all products by default")
        choice.sourcePath = "/r/one-feature"; choice.ticked = []
        choice.save(one, defaults: defaults)
        precondition(BuildChoice(saved: one, defaults: defaults) == choice, "A choice is remembered, also when nothing is ticked")

        let kept = BuildChoice.adding([repository("one", group: "Apps", [source("/r/one", ["One"])]), two], to: ["/r/one": choice], defaults: defaults)
        precondition(kept["/r/one"] == choice && kept["/r/two"]?.sourcePath == "/r/two", "A deleted checkout is not replaced by another one")

        choice.ticked = ["One", "Removed"]
        precondition(choice.selected(in: one) == ["One"])
        let moved = repository("one", group: "Apps", [source("/r/one-feature", ["One"], primary: false, head: "bbbbbbbb2")])
        let job = BuildChoice.job(before: (one, choice), now: moved)
        precondition(job?.problem == nil && job?.selected == ["One"] && job?.source.head == "bbbbbbbb2" && job?.change != nil)
        let deleted = repository("one", group: "Apps", [source("/r/one", ["One"])])
        precondition(BuildChoice.job(before: (one, choice), now: deleted)?.problem != nil, "Another checkout is never built instead")
        precondition(BuildChoice.job(before: (one, choice), now: nil)?.problem != nil)
        choice.ticked = []
        precondition(BuildChoice.job(before: (one, choice), now: one) == nil, "Unticked repositories are not built")
    }
}

/// The repositories of a group as one list of products to tick, each built from its own checkout.
struct GroupView: View {
    let members: [Repository]
    let choice: (Repository) -> Binding<BuildChoice>
    let jobs: [JobProgress]
    let busy: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(members) { repository in
                    if repository.id != members.first?.id { Divider() }
                    GroupRow(repository: repository, choice: choice(repository), jobs: jobs, busy: busy)
                }
            }.padding(.horizontal, 14).padding(.vertical, 4)
        }.frame(minHeight: 200).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct GroupRow: View {
    let repository: Repository
    @Binding var choice: BuildChoice
    let jobs: [JobProgress]
    let busy: Bool

    private var source: BuildSource? { choice.source(in: repository) }
    private var progress: JobProgress? { jobs.first { $0.path == source?.path } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(source?.products ?? [], id: \.self) { product in
                        Toggle(product, isOn: ticked(product)).toggleStyle(.checkbox).disabled(source?.problem != nil)
                    }
                    if source?.products.isEmpty ?? true { Text(repository.name).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 8)
                if let progress { JobBadge(state: progress.state) }
                // Most repositories have one checkout; a menu is only useful when there is a choice.
                if repository.sources.count > 1 || (source == nil && !repository.sources.isEmpty) {
                    Picker("Build \(repository.name) from", selection: $choice.sourcePath) {
                        if source == nil { Text("Choose a checkout").tag(choice.sourcePath) }
                        ForEach(SourceOrdering.sorted(repository.sources)) { Text(Self.title($0)).tag($0.path) }
                    }.pickerStyle(.menu).labelsHidden().controlSize(.small).frame(maxWidth: 190, alignment: .trailing).disabled(busy)
                }
            }
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let problem = repository.problem ?? source?.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            ForEach(source?.options ?? []) { option in
                Toggle(option.label, isOn: Binding(get: { choice.options[option.id] ?? option.default },
                                                   set: { choice.options[option.id] = $0 }))
                    .toggleStyle(.checkbox).controlSize(.small).help(option.help)
                    .disabled(!Builder.applicable(option, selected: choice.selected(in: repository)))
            }
        }
        .padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        .help(([source?.path ?? repository.path] + (source?.notes ?? [])).joined(separator: "\n\n"))
        .contextMenu {
            Button("Reveal folder in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([source?.root ?? repository.root])
            }
        }
    }

    /// Detached checkouts are told apart by their folder.
    private static func title(_ source: BuildSource) -> String {
        source.branch == "Detached HEAD" ? source.root.lastPathComponent + " (detached)" : source.title
    }

    private var detail: String? {
        guard let source else { return repository.problem == nil ? "That source folder is no longer available." : nil }
        return [source.branch, SourcePicker.age(source).map { "\(source.head.prefix(8)), \($0)" } ?? String(source.head.prefix(8)),
                source.dirty ? "includes local edits" : nil,
                source.manifest?.kind == "tooling" ? "built with the main checkout's omso-build.json" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func ticked(_ product: String) -> Binding<Bool> {
        Binding(get: { choice.ticked.contains(product) },
                set: { on in if on { choice.ticked.insert(product) } else { choice.ticked.remove(product) } })
    }
}

/// How the latest run went for one repository of the group.
struct JobBadge: View {
    let state: JobState

    private var symbol: (name: String, color: Color) {
        switch state {
        case .waiting: return ("clock", .secondary)
        case .building: return ("hammer.fill", .accentColor)
        case .previewed: return ("eye", .secondary)
        case .stopped: return ("minus.circle", .secondary)
        case .built: return ("shippingbox.fill", .accentColor)
        case .installed: return ("checkmark.circle.fill", .green)
        case .failed: return ("xmark.octagon.fill", .red)
        }
    }

    var body: some View {
        Label(state.label, systemImage: symbol.name).font(.caption).foregroundStyle(symbol.color).fixedSize()
            .help({ if case .failed(let reason) = state { return reason } else { return state.label } }())
    }
}
