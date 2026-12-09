// Read-only checks for a save slot. No game data or metadata is rewritten.
import Foundation

struct SaveSlotAudit {
    let bytes: Int?
    let warnings: [String]
    var readable: Bool { bytes != nil }
    var summary: String {
        let size = bytes.map { "\($0) bytes" } ?? "unreadable sav.dat"
        return size + (warnings.isEmpty ? "; metadata checks passed" : "; " + warnings.joined(separator: "; "))
    }

    static func inspect(_ slot: URL) -> SaveSlotAudit {
        let fm = FileManager.default
        let dataURL = slot.appendingPathComponent("sav.dat")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let props = try? dataURL.resourceValues(forKeys: keys),
              props.isRegularFile == true, props.isSymbolicLink != true,
              let size = props.fileSize, size > 0,
              let handle = try? FileHandle(forReadingFrom: dataURL) else {
            return SaveSlotAudit(bytes: nil, warnings: ["missing, empty or inaccessible sav.dat"])
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), !header.isEmpty else {
            return SaveSlotAudit(bytes: nil, warnings: ["sav.dat could not be read"])
        }
        var warnings: [String] = []
        if !header.starts(with: [0x56, 0x41, 0x53, 0x43]) { warnings.append("unrecognized save header") }
        let metadata = ((try? fm.contentsOfDirectory(at: slot, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("metadata.") && $0.pathExtension == "json" }
        if metadata.isEmpty { warnings.append("metadata JSON missing") }
        for url in metadata {
            guard let p = try? url.resourceValues(forKeys: keys), p.isRegularFile == true,
                  p.isSymbolicLink != true, let count = p.fileSize, count > 0, count <= 1_048_576,
                  let data = try? Data(contentsOf: url),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let body = root["Data"] as? [String: Any],
                  let fields = body["metadata"] as? [String: Any] else {
                warnings.append("metadata unreadable or unfamiliar schema")
                continue
            }
            if let expected = fields["fileSize"] as? NSNumber, expected.int64Value != Int64(size) {
                warnings.append("metadata fileSize differs from sav.dat")
            }
        }
        return SaveSlotAudit(bytes: size, warnings: warnings)
    }

    /// Enumerate only ordinary files and directories; reject links even when they target
    /// a valid save. Return relative file names so comparisons ignore folder location.
    private static func fileMap(_ root: URL) -> [String: URL]? {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let top = try? root.resourceValues(forKeys: keys), top.isDirectory == true, top.isSymbolicLink != true else { return nil }
        var failed = false
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var files: [String: URL] = [:]
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: keys), v.isSymbolicLink != true else { return nil }
            if v.isDirectory == true { continue }
            guard v.isRegularFile == true else { return nil }
            let rel = String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            guard !rel.isEmpty, files[rel] == nil else { return nil }
            files[rel] = u
        }
        return failed ? nil : files
    }

    static func regularTree(_ root: URL) -> Bool { fileMap(root) != nil }

    static func sameFiles(_ a: URL, _ b: URL) -> Bool {
        guard let x = fileMap(a), let y = fileMap(b), Set(x.keys) == Set(y.keys) else { return false }
        let fm = FileManager.default
        return x.allSatisfy { key, url in
            guard let other = y[key] else { return false }
            return fm.contentsEqual(atPath: url.path, andPath: other.path)
        }
    }
}
