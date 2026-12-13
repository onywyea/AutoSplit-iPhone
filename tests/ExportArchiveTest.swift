import Foundation

@main
struct ExportArchiveTest {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdf = folder.appendingPathComponent("Тест_ПКМУ975.pdf")
        try Data("%PDF-fixture".utf8).write(to: pdf)
        let parts = try ExportArchive.makeParts([pdf], in: folder, name: "Тест")
        guard parts.count == 1 else { throw ScanError.message("Expected one ZIP") }
    }
}

enum ScanError: Error { case message(String) }
