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
}
