import Foundation

/// A device lease: one worktree drives a device at a time, and anyone else who
/// tries to drive it is refused, told who has it and how to take it over.
///
/// Why. Several agent sessions in different worktrees share the same phone or
/// simulator, and nothing stopped two of them from driving it at once: each
/// `reticle` call is its own short process, so session B's `app launch` landed
/// between session A's tap and A's next read, and A read a screen it did not
/// cause. The design is borrowed from Pinky's `lease_held`.
///
/// What holds a lease. NOT a process: every `reticle` command exits as soon as it
/// answers, so a pid-scoped lock (flock held for the process's life) would only
/// serialize single commands and never span the tap → read → tap a session needs.
/// The holder is the worktree the command ran in (the nearest `.git` above the
/// cwd, else the cwd), and liveness is idleness: a lease nobody has used for
/// `idleTimeout` is free. That is how a dead session's lease releases itself.
///
/// What it gates. Only commands that change the device (`gates`): input, app
/// launch/inject, mutation, the system channel's input. Reads are not gated —
/// they cannot interrupt the holder, and refusing them would hide the very screen
/// someone needs to see to know why the device is busy.
///
/// Override: `RETICLE_LEASE_STEAL=1` takes the lease over. The previous holder's
/// next gated command is then refused in turn, so a steal is never silent.
struct DeviceLease: Codable, Equatable {
    /// The worktree (or cwd) that holds the device.
    var holder: String
    var branch: String?
    /// The last gated command that refreshed the lease, e.g. `act tap`.
    var command: String
    /// The `reticle` process that ran it. Informational only — it has exited.
    var pid: Int32
    var since: Date
    var lastUsed: Date

    // ponytail: fixed idle window, make it configurable when one session's
    // legitimate pause (a rebuild + reinstall) measurably exceeds it.
    static let idleTimeout: TimeInterval = 300
    static let stealEnv = "RETICLE_LEASE_STEAL"

    enum Decision: Equatable {
        case take(stolenFrom: DeviceLease?)
        case refuse(DeviceLease)
    }

    /// Pure: who gets the device, given the lease on file.
    static func decide(existing: DeviceLease?, holder: String, now: Date, steal: Bool) -> Decision {
        guard let existing, existing.holder != holder,
              now.timeIntervalSince(existing.lastUsed) < idleTimeout
        else { return .take(stolenFrom: nil) }
        return steal ? .take(stolenFrom: existing) : .refuse(existing)
    }

    /// Whether `command` (+ its subcommand) changes the device and so needs the lease.
    static func gates(_ command: String, _ sub: String?) -> Bool {
        switch command {
        case "act": return sub != nil && sub != "wait"
        case "app": return sub == "launch" || sub == "inject"
        case "launch", "inject", "mutate": return true
        // `prepare`/`stop` start and stop the runner, whose automation session
        // is exclusive on the device; the rest are input.
        case "system": return ["prepare", "stop", "tap", "swipe", "drag", "type", "home", "button", "activate"].contains(sub ?? "")
        default: return false
        }
    }

    /// Takes or refreshes the lease on `device`, or throws `lease held` naming the
    /// holder. The read-decide-write runs under an flock on the lease file, so two
    /// sessions racing for a free device cannot both win.
    static func acquire(
        device: String, command: String,
        dir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".reticle/leases"),
        cwd: String = FileManager.default.currentDirectoryPath,
        now: Date = Date(),
        steal: Bool = ProcessInfo.processInfo.environment[stealEnv] == "1",
        warn: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }
    ) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = device.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" }
        let path = dir.appendingPathComponent(String(safe) + ".json").path
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw HelperError("open(\(path)) failed: errno \(errno)") }
        defer { close(fd) } // also releases the flock
        guard flock(fd, LOCK_EX) == 0 else { throw HelperError("flock(\(path)) failed: errno \(errno)") }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let existing = try? decoder.decode(DeviceLease.self, from: handle.readDataToEndOfFile())
        let (holder, branch) = worktree(of: cwd)
        switch decide(existing: existing, holder: holder, now: now, steal: steal) {
        case .refuse(let lease):
            throw HelperError(heldMessage(device: device, lease: lease, now: now))
        case .take(let stolen):
            if let stolen {
                warn("lease: took \(device) over from \(describe(stolen)) (\(stealEnv)=1)\n")
            }
            let keep = existing?.holder == holder ? existing?.since : nil
            let lease = DeviceLease(
                holder: holder, branch: branch, command: command, pid: getpid(),
                since: keep ?? now, lastUsed: now
            )
            let data = try encoder.encode(lease)
            guard ftruncate(fd, 0) == 0 else { throw HelperError("ftruncate(\(path)) failed: errno \(errno)") }
            handle.seek(toFileOffset: 0)
            handle.write(data)
        }
    }

    static func heldMessage(device: String, lease: DeviceLease, now: Date) -> String {
        let idle = Int(now.timeIntervalSince(lease.lastUsed))
        return """
        lease held: device \(device) is being driven by another worktree
          holder: \(describe(lease))
          last:   `\(lease.command)` \(idle)s ago (pid \(lease.pid)); free after \(Int(idleTimeout))s idle, in \(max(0, Int(idleTimeout) - idle))s
        Reads (ui report/compact/…) still work. To take it over: \(stealEnv)=1 reticle …
        (the holder's next input command will then be refused in turn)
        """
    }

    private static func describe(_ lease: DeviceLease) -> String {
        lease.holder + (lease.branch.map { " (branch \($0))" } ?? "")
    }

    /// The nearest directory at or above `cwd` holding a `.git` (dir or worktree
    /// file), and its checked-out branch. Read from disk, not `git`, so a gated
    /// command spawns nothing extra.
    static func worktree(of cwd: String) -> (root: String, branch: String?) {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: cwd).standardizedFileURL
        while true {
            let dotGit = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                var gitDir = dotGit
                if !isDir.boolValue, let text = try? String(contentsOf: dotGit, encoding: .utf8),
                   let line = text.split(separator: "\n").first, line.hasPrefix("gitdir: ") {
                    let target = String(line.dropFirst("gitdir: ".count))
                    gitDir = URL(fileURLWithPath: target, relativeTo: dir).standardizedFileURL
                }
                let head = (try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let branch = head.flatMap { $0.hasPrefix("ref: refs/heads/") ? String($0.dropFirst(16)) : nil }
                return (dir.path, branch)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return (URL(fileURLWithPath: cwd).standardizedFileURL.path, nil) }
            dir = parent
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
