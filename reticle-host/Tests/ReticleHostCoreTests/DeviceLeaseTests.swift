import Foundation
import XCTest
@testable import ReticleHostCore

final class DeviceLeaseTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Two worktrees with a `.git` file each, the way `git worktree add` lays them out.
    private func worktree(_ name: String, branch: String) throws -> String {
        let gitDir = dir.appendingPathComponent("main/.git/worktrees/\(name)")
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try "ref: refs/heads/\(branch)\n".write(to: gitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let root = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub/dir"), withIntermediateDirectories: true)
        try "gitdir: \(gitDir.path)\n".write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        return root.appendingPathComponent("sub/dir").path
    }

    private func acquire(_ cwd: String, at offset: TimeInterval, steal: Bool = false, warned: UnsafeMutablePointer<String>? = nil) throws {
        try DeviceLease.acquire(
            device: "emulator-5554", command: "act tap", dir: dir.appendingPathComponent("leases"),
            cwd: cwd, now: t0.addingTimeInterval(offset), steal: steal,
            warn: { warned?.pointee += $0 }
        )
    }

    func testSecondWorktreeIsRefusedWithHolderUntilIdleThenFree() throws {
        let a = try worktree("wt-a", branch: "feat/a")
        let b = try worktree("wt-b", branch: "feat/b")
        try acquire(a, at: 0)
        try acquire(a, at: 200) // same holder refreshes
        XCTAssertThrowsError(try acquire(b, at: 400)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.hasPrefix("lease held: device emulator-5554"), message)
            XCTAssertTrue(message.contains("wt-a (branch feat/a)"), message)
            XCTAssertTrue(message.contains("`act tap` 200s ago"), message)
            XCTAssertTrue(message.contains("RETICLE_LEASE_STEAL=1"), message)
        }
        // 300s after A's last use (at 200), B gets it; then A is the one refused.
        try acquire(b, at: 500)
        XCTAssertThrowsError(try acquire(a, at: 510))
    }

    func testStealTakesOverLoudlyAndTheOldHolderIsThenRefused() throws {
        let a = try worktree("wt-a", branch: "feat/a")
        let b = try worktree("wt-b", branch: "feat/b")
        try acquire(a, at: 0)
        var warned = ""
        try acquire(b, at: 10, steal: true, warned: &warned)
        XCTAssertTrue(warned.contains("took emulator-5554 over from"), warned)
        XCTAssertTrue(warned.contains("feat/a"), warned)
        XCTAssertThrowsError(try acquire(a, at: 20))
    }

    func testWorktreeFallsBackToCwdOutsideGit() {
        let (root, branch) = DeviceLease.worktree(of: "/")
        XCTAssertEqual(root, "/")
        XCTAssertNil(branch)
    }

    func testGatesOnlyCommandsThatChangeTheDevice() {
        for (cmd, sub) in [("act", "tap"), ("act", "batch"), ("act", "hide-keyboard"), ("app", "launch"),
                           ("app", "inject"), ("mutate", nil), ("system", "tap"), ("system", "prepare"),
                           ("system", "swipe"), ("system", "drag"), ("system", "button")] as [(String, String?)] {
            XCTAssertTrue(DeviceLease.gates(cmd, sub), "\(cmd) \(sub ?? "")")
        }
        for (cmd, sub) in [("act", "wait"), ("ui", "report"), ("ui", "compact"), ("ui", "screenshot"), ("status", nil),
                           ("devices", nil), ("debug", "logs"), ("system", "tree"), ("system", "screenshot")] as [(String, String?)] {
            XCTAssertFalse(DeviceLease.gates(cmd, sub), "\(cmd) \(sub ?? "")")
        }
    }
}
