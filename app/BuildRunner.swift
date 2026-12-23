import AppKit
import CryptoKit
import Darwin
import Foundation

/// A finished build's installation as prepared by the builder core: the install
/// script it validated, and fingerprints binding it to the tested files.
struct Installation: Decodable {
    struct Refusal: Decodable { let path: String; let message: String }
    let source: String
    let lock_path: String
    let summary: [String]
    let fingerprints: [String: String]
    let post_install: [[String]]
    let refuse_if_exists: [Refusal]
    let notes: [String]
    let script: String

    func validate(source: BuildSource) throws {
        guard self.source == source.path, lock_path.hasPrefix(source.path + "/"), !summary.isEmpty,
              !script.isEmpty, !fingerprints.isEmpty, fingerprints.keys.allSatisfy({ $0.hasPrefix(source.path + "/") }),
              post_install.allSatisfy({ !$0.isEmpty && $0[0].hasPrefix("/") }) else {
            throw Builder.error("Invalid installation result. Build again.")
        }
        for refusal in refuse_if_exists where FileManager.default.fileExists(atPath: refusal.path) {
            throw Builder.error(refusal.message)
        }
        for (path, expected) in fingerprints {
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? file.close() }
            var digest = SHA256()
            while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { digest.update(data: data) }
            let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw Builder.error("The built files changed. Build again before installing.") }
        }
    }
}

private struct BuilderResponse: Decodable {
    struct Failure: Decodable { let code: String?; let message: String }
    let ok: Bool
    let status: String?
    let error: Failure?
    let installation: Installation?
}

final class BuildRunner: ObservableObject {
    static var isBusy = false
    /// The runner of the latest build, for the quit dialog.
    static weak var active: BuildRunner?
    @Published var running = false { didSet { Self.isBusy = running } }
    /// A run can be stopped while its builds run; installation cannot.
    @Published private(set) var canStop = false
    @Published private(set) var stopping = false
    /// The builds of the latest run, in the order they run.
    @Published private(set) var jobs: [JobProgress] = []
    private var current: Process?
    private var quitWhenStopped = false
    @Published var log = "Build progress will appear here."
    @Published var message = "Close apps that use the products before installing."
    @Published var failure = false
    @Published var canInstall = false
    @Published var logURL: URL?
    private var pending: [PendingInstallation] = []
    /// Runs an approved installation script as root; the self-test replaces it.
    lazy var elevate: (String) throws -> String = { [unowned self] script in
        var error: NSDictionary?
        let result = self.administratorScript.executeAppleEvent(Self.runEvent(script), error: &error)
        if let error { throw Builder.error("\(error)") }
        return result.stringValue ?? ""
    }
    // Reuse one unchanged script in this process. macOS controls how long its
    // authorization is cached; no password or permanent authorization is stored.
    private let administratorScript = NSAppleScript(source: """
        on run argv
            do shell script (item 1 of argv) with administrator privileges without altering line endings
        end run
        """)!

    private static func runEvent(_ command: String) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                          targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        let arguments = NSAppleEventDescriptor.list()
        arguments.insert(NSAppleEventDescriptor(string: command), at: 1)
        event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    static func selfTest() throws {
        let runner = BuildRunner()
        var scriptError: NSDictionary?
        precondition(runner.administratorScript.compileAndReturnError(&scriptError), "Invalid authorization script")
        // Exercise the same Apple-event argument transport without elevation.
        let echo = NSAppleScript(source: "on run argv\nreturn item 1 of argv\nend run")!
        let payload = "literal 'quoted' \"text\" and $variables\nsecond line"
        let echoed = echo.executeAppleEvent(runEvent(payload), error: &scriptError)
        precondition(scriptError == nil && echoed.stringValue == payload)
        var output = ""
        let exitCode = try process(["/bin/echo", "fixture progress"], report: { output += $0 })
        precondition(exitCode == 0)
        precondition(output.contains("fixture progress"))
        // Stopping signals the running process (the builder core then ends its job).
        var launched: Process?
        let stoppedCode = try process(["/bin/sleep", "30"], started: { launched = $0; $0.terminate() }, report: { _ in })
        precondition(launched != nil && launched?.terminationReason == .uncaughtSignal && stoppedCode == SIGTERM)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("build/Demo.app/Contents/Info.plist")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data("fixture".utf8)
        try data.write(to: file)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let source = BuildSource(path: root.path, branch: "fixture", head: "fixture", dirty: false, primary: true, products: ["Demo"])
        func installation(source path: String? = nil, lock: String? = nil, fingerprints: [String: String]? = nil,
                          post: [[String]] = [], refuse: [Installation.Refusal] = []) -> Installation {
            Installation(source: path ?? root.path, lock_path: lock ?? root.appendingPathComponent("build/.omso-builder.lock").path,
                         summary: ["Copy Demo.app to /Applications/omso"], fingerprints: fingerprints ?? [file.path: hash],
                         post_install: post, refuse_if_exists: refuse, notes: [], script: "set -e\n")
        }
        try installation().validate(source: source)
        try installation(post: [[root.appendingPathComponent("register.sh").path]]).validate(source: source)
        try Data("changed build".utf8).write(to: file)
        do { try installation().validate(source: source); preconditionFailure("Stale output accepted") } catch {}
        try data.write(to: file)
        let invalid = [installation(source: "/tmp/elsewhere"), installation(lock: "/tmp/x.lock"),
                       installation(fingerprints: [:]), installation(fingerprints: ["/etc/hosts": hash]),
                       installation(post: [["relative.sh"]]),
                       installation(refuse: [Installation.Refusal(path: file.path, message: "Resolve it first.")])]
        for item in invalid {
            do { try item.validate(source: source); preconditionFailure("Invalid installation accepted") } catch {}
        }
    }

    private func append(_ text: String) {
        log += text
        if log.count > 120_000 { log = String(log.suffix(100_000)) }
    }

    func note(_ text: String) {
        append(text)
        if let url = logURL, let file = try? FileHandle(forWritingTo: url) {
            defer { try? file.close() }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: Data(text.utf8))
        }
    }

    static func process(_ command: [String], input: Data? = nil, output: URL? = nil,
                        started: ((Process) -> Void)? = nil, report: @escaping (String) -> Void) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = Builder.environment
        let logs = Pipe()
        process.standardError = logs
        let outputFile: FileHandle?
        if let output {
            FileManager.default.createFile(atPath: output.path, contents: nil)
            outputFile = try FileHandle(forWritingTo: output)
            process.standardOutput = outputFile
        } else {
            outputFile = nil
            process.standardOutput = logs
        }
        defer { try? outputFile?.close() }
        let stdin = Pipe()
        process.standardInput = stdin
        try process.run()
        started?(process)
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        try stdin.fileHandleForWriting.close()
        var pending = Data()
        // FileHandle.read(upToCount:) waits for that many bytes, which held back short output;
        // read what is there, a few times a second so a chatty build does not flood the window.
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(logs.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            pending.append(contentsOf: buffer[..<count])
            if let text = String(data: pending, encoding: .utf8) { report(text); pending.removeAll(keepingCapacity: true) }
            else if pending.count > 65536 { report(String(decoding: pending, as: UTF8.self)); pending.removeAll() }
            usleep(100_000)
        }
        if !pending.isEmpty { report(String(decoding: pending, as: UTF8.self)) }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func newLog(builder: Builder) throws -> URL {
        let folder = builder.root.appendingPathComponent("build/runs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        logURL = url
        return url
    }

    /// Asks the builder core to stop: it ends the running step and everything that step
    /// started, keeps the checkout's build outputs and installs nothing. Builds still
    /// waiting in the same run are not started.
    func stop(thenQuit: Bool = false) {
        guard canStop else { return }
        quitWhenStopped = quitWhenStopped || thenQuit
        guard !stopping else { return }
        stopping = true
        message = "Stopping the build…"
        note("\nStop requested.\n")
        if let current, current.isRunning { current.terminate() }
    }

    private func quitIfAsked() {
        guard quitWhenStopped else { return }
        quitWhenStopped = false
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    /// Builds the jobs one after another. A failed one does not stop the others; whatever
    /// passed is installed at the end with one approval.
    func start(builder: Builder, jobs queue: [BuildJob], preview: Bool) {
        guard !running, !queue.isEmpty else { return }
        Self.active = self
        do {
            let logURL = try newLog(builder: builder)
            log = ""; failure = false; running = true; canInstall = false; pending = []
            jobs = queue.map { JobProgress(name: $0.name, path: $0.source.path) }
            build(0, of: queue, builder: builder, preview: preview, logURL: logURL)
        } catch { failure = true; message = error.localizedDescription }
    }

    private func build(_ index: Int, of queue: [BuildJob], builder: Builder, preview: Bool, logURL: URL) {
        guard index < queue.count, !stopping else { return finishBuilds(preview: preview) }
        let job = queue[index]
        func finish(_ state: JobState) {
            current = nil
            jobs[index].state = state
            if case .failed(let reason) = state { note(reason + "\n") }
            build(index + 1, of: queue, builder: builder, preview: preview, logURL: logURL)
        }
        if queue.count > 1 { note((index == 0 ? "" : "\n") + "=== \(job.name) (\(index + 1) of \(queue.count)) ===\n") }
        if let problem = job.problem { return finish(.failed(problem)) }
        let input: Data
        do {
            input = try builder.request(source: job.source, selected: job.selected, options: job.options, preview: preview)
        } catch { return finish(.failed(error.localizedDescription)) }
        if let change = job.change { note(change + "\n") }
        jobs[index].state = .building
        message = queue.count > 1 ? "\(preview ? "Previewing" : "Building and testing") \(job.name) (\(index + 1) of \(queue.count))…"
            : preview ? "Previewing…" : "Building and testing…"
        let name = logURL.deletingPathExtension().lastPathComponent + (queue.count > 1 ? "-\(index + 1)" : "")
        let responseURL = logURL.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension("json")
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () throws -> (Int32, BuilderResponse) in
                // Appending, because notes from the window go into the same file.
                let descriptor = Darwin.open(logURL.path, O_WRONLY | O_APPEND)
                guard descriptor >= 0 else { throw Builder.error("The build log is unavailable.") }
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                let code = try Self.process([Builder.python, builder.api.path], input: input, output: responseURL,
                                            started: { process in DispatchQueue.main.async { self.launched(process) } }) { text in
                    try? file.write(contentsOf: Data(text.utf8))
                    DispatchQueue.main.async { self.append(text) }
                }
                return (code, try JSONDecoder().decode(BuilderResponse.self, from: Data(contentsOf: responseURL)))
            }
            DispatchQueue.main.async {
                self.note("\nWorkflow elapsed: \(Int(Date().timeIntervalSince(started))) seconds.\n")
                switch result {
                case .success((_, let response)) where response.error?.code == "stopped":
                    finish(.stopped)
                case .success((let code, let response)):
                    guard code == 0 && response.ok else {
                        return finish(.failed(response.error?.message ?? "Build did not complete. See the log."))
                    }
                    if preview && response.status == "previewed" {
                        finish(.previewed)
                    } else if response.status == "awaiting_install", let installation = response.installation {
                        self.pending.append(PendingInstallation(name: job.name, source: job.source, installation: installation))
                        finish(.built)
                    } else {
                        finish(.failed("Unexpected builder result; installation was not started."))
                    }
                case .failure(let error):
                    // Stopped before the builder core could answer (it was still starting).
                    finish(self.stopping ? .stopped : .failed(error.localizedDescription))
                }
            }
        }
    }

    private func launched(_ process: Process) {
        current = process; canStop = true
        if stopping, process.isRunning { process.terminate() }
    }

    private func finishBuilds(preview: Bool) {
        let stopRequested = stopping
        canStop = false; stopping = false; running = false
        for index in jobs.indices where jobs[index].state == .waiting { jobs[index].state = .stopped }
        canInstall = !pending.isEmpty
        if stopRequested {
            if pending.isEmpty {
                message = "Build stopped. Nothing was installed."
            } else if jobs.count == 1 {
                message = "The build finished before it could stop, so it was not installed. "
                    + "Install it with Retry installation or under Ready to install."
            } else {
                message = "Stopped. " + JobProgress.summary(jobs)
            }
            note(message + "\n")
            quitIfAsked()
        } else if !pending.isEmpty {
            install()
        } else if preview, !jobs.contains(where: { $0.state != .previewed }) {
            message = "Preview complete. Nothing was built or installed."
        } else {
            report(jobs.first.flatMap { if case .failed(let reason) = $0.state { return reason } else { return nil } } ?? "")
        }
    }

    /// Ends a run: the given message for one build, or what happened to each of several.
    private func report(_ single: String, notes: [String] = []) {
        failure = !pending.isEmpty || jobs.contains { if case .failed = $0.state { return true } else { return false } }
        message = jobs.count > 1 ? ([JobProgress.summary(jobs)] + notes).joined(separator: " ") : single
        if jobs.count > 1 { note("\n" + message + "\n") }
    }

    /// Installs a build that already passed its tests, without rebuilding it.
    func installReady(builder: Builder, build: ReadyBuild) {
        guard !running else { return }
        do { _ = try newLog(builder: builder) } catch { failure = true; message = error.localizedDescription; return }
        log = ""; failure = false; running = true; canInstall = false; pending = []; jobs = []
        message = "Checking the finished build…"
        note("Installing ready build: \(build.repository.name) · \(build.name) · \(build.configuration) · "
             + build.products.joined(separator: ", ") + "\nBuild \(build.build_id)\nFolder: \(build.source.path)\n")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try JSONDecoder().decode(BuilderResponse.self, from: builder.call([
                "api_version": 2, "operation": "install", "source_dir": build.source.path,
                "build": build.key, "build_id": build.build_id])) }
            DispatchQueue.main.async {
                self.running = false
                switch result {
                case .success(let response):
                    guard response.ok, response.status == "awaiting_install", let installation = response.installation else {
                        self.failure = true
                        self.message = response.error?.message ?? "This build cannot be installed. Refresh the list."
                        self.note(self.message + "\n")
                        return
                    }
                    self.pending = [PendingInstallation(name: build.repository.name, source: build.source, installation: installation)]
                    self.canInstall = true
                    self.install()
                case .failure(let error):
                    self.failure = true; self.message = error.localizedDescription
                    self.note(error.localizedDescription + "\n")
                }
            }
        }
    }

    /// Takes the checkout's lock and checks the tested files. The caller releases the lock.
    private static func locked(_ item: PendingInstallation) throws -> Int32 {
        let descriptor = Darwin.open(item.installation.lock_path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw Builder.error("Could not lock this build.") }
        do {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw Builder.error("Another build is running. Retry installation when it finishes.")
            }
            try item.installation.validate(source: item.source)
            return descriptor
        } catch {
            release([descriptor])
            throw error
        }
    }

    private static func release(_ locks: [Int32]) {
        for descriptor in locks { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
    }

    /// Installs everything pending with one approval. A build that changed since its tests, or
    /// whose checkout is busy, is left out and stays pending.
    func install() {
        guard !running, !pending.isEmpty else { return }
        let items = pending
        running = true; failure = false; message = "Checking built files before installation…"
        DispatchQueue.global(qos: .userInitiated).async {
            var locks: [Int32] = [], checked: [PendingInstallation] = [], problems: [String: String] = [:]
            for item in items {
                do { locks.append(try Self.locked(item)); checked.append(item) }
                catch { problems[item.source.path] = error.localizedDescription }
            }
            DispatchQueue.main.async {
                guard !checked.isEmpty else { return self.finishInstall(done: [], problems: problems) }
                self.message = "Installing… Approve the macOS dialog if shown."
                self.note("\nInstalling:\n" + checked.flatMap(\.installation.summary).map { "  " + $0 }.joined(separator: "\n") + "\n")
                let token = "omso-builder-" + UUID().uuidString
                let installed: [PendingInstallation]
                do {
                    let output = try self.elevate(InstallScript.combined(checked.map(\.installation.script), token: token))
                    let outcome = InstallScript.outcome(output, count: checked.count, token: token)
                    self.note(outcome.log + "\n")
                    installed = checked.enumerated().filter { outcome.installed.contains($0.offset) }.map(\.element)
                    for (index, item) in checked.enumerated() where !outcome.installed.contains(index) {
                        problems[item.source.path] = "The installation failed. See the log and retry."
                    }
                } catch {
                    Self.release(locks)
                    self.note("\nInstallation: \(error.localizedDescription)\n")
                    return self.finishInstall(done: [], problems: problems)
                }
                let failed = problems
                DispatchQueue.global(qos: .userInitiated).async {
                    var done: [PendingInstallation] = [], problems = failed
                    for item in installed {
                        do {
                            for command in item.installation.post_install {
                                let code = try Self.process(command) { text in DispatchQueue.main.async { self.note(text) } }
                                guard code == 0 else { throw Builder.error("Files installed, but a follow-up step failed. See the log and retry.") }
                            }
                            done.append(item)
                        } catch {
                            problems[item.source.path] = error.localizedDescription
                        }
                    }
                    Self.release(locks)
                    DispatchQueue.main.async { self.finishInstall(done: done, problems: problems) }
                }
            }
        }
    }

    /// Problems are by checkout. A build that is neither done nor a problem was not approved.
    private func finishInstall(done: [PendingInstallation], problems: [String: String]) {
        for item in pending {
            if let problem = problems[item.source.path] { note("\n\(item.name): \(problem)\n") }
        }
        let paths = Set(done.map(\.source.path))
        let single = pending.first.flatMap { problems[$0.source.path] }
            ?? "Installation was not completed. You can retry without rebuilding."
        pending.removeAll { paths.contains($0.source.path) }
        for index in jobs.indices {
            if paths.contains(jobs[index].path) { jobs[index].state = .installed }
            else if let problem = problems[jobs[index].path] { jobs[index].state = .failed(problem) }
        }
        running = false; canInstall = !pending.isEmpty
        var notes: [String] = []
        for note in done.flatMap(\.installation.notes) where !notes.contains(note) { notes.append(note) }
        if !done.isEmpty { note((["Installation completed."] + notes).joined(separator: "\n") + "\n") }
        report(pending.isEmpty ? (["Installed."] + notes).joined(separator: " ") : single, notes: notes)
    }
}
