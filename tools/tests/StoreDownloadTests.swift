import Foundation

private actor FetchProbe {
    var started = Set<Int>()
    var cancelled = Set<Int>()
    func fetch(_ index: Int) async throws -> Data {
        started.insert(index)
        do {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return Data([UInt8(index)])
        } catch {
            cancelled.insert(index)
            // URLSession cancellation need not arrive as a Swift CancellationError.
            throw URLError(.cancelled)
        }
    }
}

@main
struct StoreDownloadTests {
    static func main() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        try await checkUpdate(tmp)
        try await checkPause(tmp.appendingPathComponent("download"))
        print("Store download tests passed")
    }

    static func checkUpdate(_ root: URL) async throws {
        let previous = UserDefaults.standard.object(forKey: "CyPortGameVersion")
        defer {
            UserDefaults.standard.set(previous, forKey: "CyPortGameVersion")
            GameData.reset()
        }
        let path = "archive/Mac/base.archive", voice = "archive/Mac/voice.archive"
        let data = Data([1, 2, 3])
        let entry: [String: Any] = ["size": data.count, "chunks": [[data.count, Hash.md5(data).hex]], "group": "base"]
        let manifest: [String: Any] = [
            "version": "2.51",
            "files": [path: entry, voice: entry.merging(["group": "en"]) { _, new in new }],
        ]
        let manifestDir = root.appendingPathComponent("manifest")
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestDir.appendingPathComponent("CyPortData.json"))
        GameData.select(.init(name: "2.51", dir: manifestDir, number: 2.51))

        func expectUnavailable() async throws {
            do {
                _ = try await GameData.needed(root, offered: [], progress: { _ in })
                preconditionFailure("Expected missing required file to block the update")
            } catch let error as StoreError {
                precondition(error.message.contains(path))
            }
        }
        try await expectUnavailable()
        let local = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 4]).write(to: local)
        try await expectUnavailable() // same size, wrong contents
        let repair = try await GameData.needed(root, offered: [DLFile(path: path, size: 3, parts: [])], progress: { _ in })
        precondition(repair == [path])
        try data.write(to: local)
        try Data([1]).write(to: root.appendingPathComponent(voice)) // unavailable optional language
        let current = try await GameData.needed(root, offered: [], progress: { _ in })
        precondition(current.isEmpty)
    }

    static func checkPause(_ root: URL) async throws {
        let files = [DLFile(path: "fixture", size: 2, parts: [
            DLPart(chunk: 0, offset: 0, length: 1), DLPart(chunk: 1, offset: 0, length: 1),
        ])]
        let probe = FetchProbe()
        let plan = DLPlan(files: files, chunkCount: 2, version: "fixture", versionName: "fixture") { try await probe.fetch($0) }
        let download = Downloader(plan: plan, dest: root)
        let running = Task { try await download.run(progress: { _ in }) }
        for _ in 0..<100 {
            if await probe.started.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let started = await probe.started
        precondition(started == [0, 1], "Both chunk requests must be active before Pause")
        running.cancel()
        do {
            try await running.value
            preconditionFailure("Expected Pause to cancel the download")
        } catch is CancellationError {}
        for _ in 0..<100 {
            if await probe.cancelled.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancelled = await probe.cancelled
        precondition(cancelled == [0, 1], "Pause must cancel both active and prefetched chunks")
        var resume = plan
        resume.fetch = { Data([UInt8($0)]) }
        try await Downloader(plan: resume, dest: root).run(progress: { _ in })
        let output = try Data(contentsOf: root.appendingPathComponent("fixture"))
        precondition(output == Data([0, 1]))
    }
}
