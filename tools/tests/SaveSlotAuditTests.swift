import Foundation

@main struct SaveSlotAuditTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let save = root.appendingPathComponent("sav.dat")
        let metadata = root.appendingPathComponent("metadata.9.json")
        precondition(!SaveSlotAudit.inspect(root).readable, "missing save")
        try Data().write(to: save)
        precondition(!SaveSlotAudit.inspect(root).readable, "empty save")
        try Data([0x56, 0x41, 0x53, 0x43, 1, 2, 3, 4]).write(to: save)
        precondition(SaveSlotAudit.inspect(root).warnings.contains("metadata JSON missing"), "missing metadata")
        try Data(#"{"Data":{"metadata":{"fileSize":8}}}"#.utf8).write(to: metadata)
        precondition(SaveSlotAudit.inspect(root).summary == "8 bytes; metadata checks passed", "healthy slot")
        try Data(#"{"Data":{"metadata":{"fileSize":9}}}"#.utf8).write(to: metadata)
        precondition(SaveSlotAudit.inspect(root).warnings.contains("metadata fileSize differs from sav.dat"), "size mismatch")
        try Data("not JSON".utf8).write(to: metadata)
        precondition(SaveSlotAudit.inspect(root).warnings.contains("metadata unreadable or unfamiliar schema"), "malformed metadata")
        let copy = root.appendingPathComponent("duplicate", isDirectory: true)
        let original = root.appendingPathComponent("original", isDirectory: true)
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        let originalFile = original.appendingPathComponent("sav.dat")
        try Data([0x56, 0x41, 0x53, 0x43, 1]).write(to: originalFile)
        try fm.copyItem(at: original, to: copy)
        precondition(SaveSlotAudit.regularTree(original), "regular tree accepted")
        precondition(SaveSlotAudit.sameFiles(original, copy), "identical save slots recognised")
        try Data([0x56, 0x41, 0x53, 0x43, 2]).write(to: copy.appendingPathComponent("sav.dat"))
        precondition(!SaveSlotAudit.sameFiles(original, copy), "different bytes detected")
        try fm.removeItem(at: copy.appendingPathComponent("sav.dat"))
        try fm.createSymbolicLink(at: copy.appendingPathComponent("sav.dat"), withDestinationURL: originalFile)
        precondition(!SaveSlotAudit.regularTree(copy), "symlink rejected")
        precondition(!SaveSlotAudit.sameFiles(original, copy), "symlink cannot pass as duplicate")
        print("SaveSlotAudit tests passed (11 checks)")
    }
}
