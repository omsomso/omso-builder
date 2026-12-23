import Foundation

/// One checkout's build in a run. A run builds its jobs one after another, so the log stays
/// readable and the builds do not compete for the processor; then it installs what passed together.
struct BuildJob {
    let name: String
    let source: BuildSource
    let selected: Set<String>
    let options: [String: Bool]
    /// Why it cannot be built, found while rechecking the checkout. It is reported; the other jobs still run.
    var problem: String? = nil
    /// Log line when the checkout moved since it was listed.
    var change: String? = nil
}

enum JobState: Equatable {
    case waiting, building, previewed, stopped, built, installed
    case failed(String)

    var label: String {
        switch self {
        case .waiting: return "Waiting"
        case .building: return "In progress…"
        case .previewed: return "Previewed"
        case .stopped: return "Not built"
        case .built: return "Ready to install"
        case .installed: return "Installed"
        case .failed: return "Failed"
        }
    }
}

struct JobProgress: Identifiable, Equatable {
    let name: String
    let path: String
    var state: JobState = .waiting
    var id: String { path }

    /// What a finished run did, for the message under the buttons.
    static func summary(_ jobs: [JobProgress]) -> String {
        func names(_ matches: (JobState) -> Bool) -> String? {
            let names = jobs.filter { matches($0.state) }.map(\.name)
            return names.isEmpty ? nil : names.joined(separator: ", ")
        }
        return [
            names { $0 == .installed }.map { "Installed: \($0)." },
            names { $0 == .previewed }.map { "Previewed: \($0). Nothing was built or installed." },
            names { if case .failed = $0 { return true } else { return false } }.map { "Failed: \($0). See the log." },
            names { $0 == .built }.map { "Built, not installed: \($0). Use Retry installation or Ready to install." },
            names { $0 == .stopped }.map { "Not built: \($0)." },
        ].compactMap { $0 }.joined(separator: " ")
    }
}

/// A tested build waiting for its installation.
struct PendingInstallation {
    let name: String
    let source: BuildSource
    let installation: Installation
}

/// Several installations behind one macOS approval. Each one runs in its own shell, so one that
/// fails neither stops the others nor counts as installed.
enum InstallScript {
    static func combined(_ scripts: [String], token: String) -> String {
        guard scripts.count > 1 else { return scripts.first ?? "" }
        return scripts.enumerated().map { index, script in
            "if /bin/sh -c \(Builder.quote(script)) 2>&1; then echo '\(token) \(index) installed'; "
                + "else echo '\(token) \(index) failed'; fi\n"
        }.joined()
    }

    /// Which of the scripts finished, and the output without the marker lines. A single script
    /// reports its failure as the approval's own error, so reaching this point means it finished.
    static func outcome(_ output: String, count: Int, token: String) -> (installed: Set<Int>, log: String) {
        guard count > 1 else { return (Set(0..<count), output) }
        var installed: Set<Int> = [], log: [Substring] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix(token + " ") else { log.append(line); continue }
            let words = line.split(separator: " ")
            if words.count == 3, words[2] == "installed", let index = Int(words[1]) { installed.insert(index) }
        }
        return (installed, log.joined(separator: "\n"))
    }
}

extension BuildRunner {
    /// Runs whole queues against a stand-in builder core and without elevation.
    static func queueSelfTest() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? files.removeItem(at: root) }
        let builder = Builder(root: root)
        try files.createDirectory(at: builder.api.deletingLastPathComponent(), withIntermediateDirectories: true)
        // "Bad" fails its build, "Slow" waits to be stopped, "Stuck" passes but its installation fails.
        try Data("""
            import hashlib, json, pathlib, sys, time
            request = json.load(sys.stdin)
            source, name = pathlib.Path(request["source_dir"]), request["products"][0]
            print("building", name, file=sys.stderr, flush=True)
            if name == "Slow":
                time.sleep(30)
            if name == "Bad":
                print(json.dumps(dict(ok=False, status="failed", error=dict(code="workflow_failed", message="Tests failed."))))
                sys.exit(1)
            bundle = source / "build/product"
            bundle.parent.mkdir(parents=True, exist_ok=True)
            bundle.write_text(name)
            script = "set -e\\n" + ("false\\n" if name == "Stuck" else "") + f"/bin/cp '{bundle}' '{source}/installed it''s'\\necho copied {name}\\n"
            print(json.dumps(dict(ok=True, status="awaiting_install", installation=dict(
                source=str(source), lock_path=str(source / "build/.lock"), summary=["Copy " + name], script=script,
                fingerprints={str(bundle): hashlib.sha256(name.encode()).hexdigest()},
                post_install=[], refuse_if_exists=[], notes=["Same note."]))))
            """.utf8).write(to: builder.api)
        func job(_ name: String, problem: String? = nil) throws -> BuildJob {
            let folder = root.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            return BuildJob(name: name, source: BuildSource(path: folder.path, branch: "main", head: "1", dirty: false, primary: true,
                                                           products: [name]), selected: [name], options: [:], problem: problem)
        }
        func installed(_ name: String) -> Bool { files.fileExists(atPath: root.appendingPathComponent("\(name)/installed its").path) }
        let runner = BuildRunner()
        func wait(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(8)
            while !condition() {
                precondition(Date() < deadline, "The build queue did not finish: \(runner.jobs) \(runner.log)")
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
        }
        var approvals = 0, approved = true
        runner.elevate = { script in
            approvals += 1
            guard approved else { throw Builder.error("User canceled.") }
            var output = ""
            let code = try process(["/bin/sh", "-c", script]) { output += $0 }
            guard code == 0 else { throw Builder.error("The script failed.") }
            return output
        }
        // A failed build, checkout or installation leaves the others alone; one approval covers the rest.
        runner.start(builder: builder, jobs: [try job("One"), try job("Bad"), try job("Gone", problem: "No such folder."),
                                              try job("Stuck"), try job("Two")], preview: false)
        wait { !runner.running }
        precondition(approvals == 1 && installed("One") && installed("Two") && !installed("Stuck") && !installed("Bad"))
        precondition(runner.jobs.map(\.state) == [.installed, .failed("Tests failed."), .failed("No such folder."),
                                                  .failed("The installation failed. See the log and retry."), .installed])
        precondition(runner.failure && runner.canInstall, "The failed installation can be retried")
        precondition(runner.message == "Installed: One, Two. Failed: Bad, Gone, Stuck. See the log. Same note.", runner.message)
        let log = try String(contentsOf: runner.logURL!, encoding: .utf8)
        precondition(log.contains("=== Two (5 of 5) ===") && log.contains("building Two") && log.contains("copied One")
                     && log.contains("Tests failed.") && !log.contains("omso-builder-"))
        // A canceled approval installs nothing and keeps every build for a retry.
        approved = false
        runner.start(builder: builder, jobs: [try job("Three"), try job("Four")], preview: false)
        wait { !runner.running }
        precondition(runner.jobs.map(\.state) == [.built, .built] && runner.canInstall && !installed("Three"))
        // A build that changed meanwhile is left out of the retry.
        approved = true
        try Data("changed".utf8).write(to: root.appendingPathComponent("Four/build/product"))
        runner.install()
        wait { !runner.running }
        precondition(installed("Three") && !installed("Four") && runner.jobs[0].state == .installed && runner.canInstall)
        // Stopping ends the running build and starts none of the waiting ones.
        approvals = 0
        runner.start(builder: builder, jobs: [try job("Five"), try job("Slow"), try job("Six")], preview: false)
        wait { runner.log.contains("building Slow") }
        runner.stop()
        wait { !runner.running }
        precondition(approvals == 0 && runner.jobs.map(\.state) == [.built, .stopped, .stopped] && runner.canInstall)
        precondition(!installed("Five") && !runner.canStop && !runner.log.contains("building Six"))
        // One build keeps its own short messages.
        runner.start(builder: builder, jobs: [try job("Seven")], preview: false)
        wait { !runner.running }
        precondition(installed("Seven") && !runner.failure && !runner.canInstall && runner.message == "Installed. Same note.")
        runner.start(builder: builder, jobs: [try job("Bad")], preview: false)
        wait { !runner.running }
        precondition(runner.failure && runner.message == "Tests failed.")
    }
}
