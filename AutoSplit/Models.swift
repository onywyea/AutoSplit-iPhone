import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(UIKit)
import UIKit
import ImageIO
#endif

enum Finish: String, Codable, CaseIterable { case white = "Білий кольоровий", natural = "Оригінальний", clean = "Чистий", mono = "Чорно-білий" }
struct Leaf: Codable, Identifiable {
    var id = UUID()
    var original: String
    var output: String
    var quad: Quad?
    var sourceKind: String? = nil
    var originalPDF: String? = nil
    var originalPDFPage: Int? = nil
    var outputTrim: CGRect? = nil
    var manualCrop: Bool? = nil
    var cropVerified: Bool? = nil
    var turns = 0
    var manualTurns: Int? = nil
    var finish = Finish.natural
    var sharpness:Double? = nil
    var inkStrength:Double? = nil
    var edgeFill = true
    var edgeOverlap:Double? = nil
    var edgeReach:Double? = nil
    var edgeChoiceExplicit:Bool? = nil
    var edgeRepairCount:Int? = nil
    var edgeRevision:Int? = nil
    var orientationRevision:Int? = nil
    var cleanupStrokes: [CleanupStroke]? = nil
    var text = ""
    var note = "Очікує обробки"
    var ocrReady = false
    var reviewed:Bool? = nil
}
struct CleanupStroke: Codable, Equatable {
    var points: [Point]
    var radius: Double
}
struct ScanDocument: Codable, Identifiable {
    var id = UUID()
    var title = "Новий скан"
    var folderID:UUID? = nil
    var personName:String? = nil
    var previousPersonName:String? = nil
    var previousNameSourceTitle:String? = nil
    var nameSuffix:String? = nil
    var created = Date()
    var pages: [Leaf] = []
    var candidates: [NameCandidate] = []
    var nameConfirmed = false
    var preferredFinish: Finish? = nil
    var preferredSharpness:Double? = nil
    var preferredInkStrength:Double? = nil
    var preferredEdgeFill:Bool? = nil
    var preferredEdgeOverlap:Double? = nil
    var preferredEdgeReach:Double? = nil
}
enum ScanError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}
// Open both protected indexes as a unit. A missing file is a valid first run,
// but a locked, unreadable or malformed index must never become an empty one.
final class ScanCatalog {
    private let directory: URL
    private(set) var isOpen = false

    init(directory: URL) { self.directory = directory }

    func open() throws -> (documents: [ScanDocument], folders: [ScanFolder]) {
        isOpen = false
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let documents: [ScanDocument] = try read("documents.json")
        let folders: [ScanFolder] = try read("folders.json")
        isOpen = true
        return (documents, folders)
    }

    private func read<Item: Decodable>(_ name: String) throws -> [Item] {
        let bytes: Data
        do { bytes = try Data(contentsOf: directory.appendingPathComponent(name)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([Item].self, from: bytes)
    }

    private func write<Item: Encodable>(_ values: [Item], to name: String) throws {
        guard isOpen else {
            throw ScanError.message("Бібліотеку не вдалося відкрити. Запис призупинено для захисту сканів.")
        }
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(values).write(to: directory.appendingPathComponent(name), options: options)
    }

    func save(_ documents: [ScanDocument]) throws { try write(documents, to: "documents.json") }
    func saveFolders(_ folders: [ScanFolder]) throws { try write(folders, to: "folders.json") }

    // Deletion is limited to media this app creates, never a catalog or directory.
    static func isManagedMedia(_ name: String) -> Bool {
        let file = name as NSString
        guard name == file.lastPathComponent, ["jpg", "pdf"].contains(file.pathExtension) else { return false }
        return UUID(uuidString: file.deletingPathExtension) != nil
    }

    func splitAtBoundaries(documents: [ScanDocument], id: UUID, expectedPages: [UUID],
                           boundaries: Set<Int>, titles: [String]) throws -> (documents: [ScanDocument], ids: [UUID]) {
        guard let i=documents.firstIndex(where:{$0.id==id}) else {throw ScanError.message("Скан недоступний")}
        let original=documents[i]
        guard original.pages.map(\.id)==expectedPages else {
            throw ScanError.message("Сторінки змінилися. Закрийте це вікно й оберіть межі ще раз.")
        }
        guard let ranges=ScanPagePartition.ranges(pageCount:original.pages.count,after:boundaries),
              ranges.count==titles.count else {
            throw ScanError.message("Перевірте межі та назви всіх частин")
        }
        let occupied=documents.filter{$0.folderID==original.folderID && $0.id != id}.map(\.title)
        guard let names=ScanPagePartition.uniqueTitles(titles,occupied:occupied) else {
            throw ScanError.message("Введіть різні непорожні назви. Вони не мають збігатися з іншими сканами в цій папці.")
        }
        let parts=zip(ranges,names).enumerated().map { position, entry -> ScanDocument in
            let (range,name)=entry
            var part=original
            if position != 0 {part.id=UUID();part.created=Date()}
            part.title=name
            part.pages=Array(original.pages[range])
            part.nameConfirmed=true
            part.candidates=NameFinder.candidates(part.pages.map(\.text).joined(separator:"\n"))
            if name != original.title {
                let prefix=original.title+"_"
                if name.hasPrefix(prefix) {
                    part.nameSuffix=ScanNaming.suffix([original.nameSuffix ?? "",String(name.dropFirst(prefix.count))].joined(separator:"_"))
                } else {
                    part.personName=nil;part.nameSuffix=nil
                }
            }
            return part
        }
        // Keep the first document's ID. Save all new parts and the trimmed source
        // in one atomic metadata write; Leaf originals, crops and OCR are unchanged.
        var updated=documents
        updated.replaceSubrange(i...i,with:parts)
        try save(updated)
        return (updated, parts.map(\.id))
    }
}

#if canImport(UIKit)
enum Disk {
    // ScanCatalog.open creates the directory before any scans become available.
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScanFlow-v2", isDirectory: true)
    static func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    static func writeImage(_ image: UIImage) throws -> String {
        let name=UUID().uuidString+".jpg"
        guard let bytes=image.jpegData(compressionQuality:0.97) else { throw ScanError.message("Не вдалося записати сторінку") }
        try bytes.write(to:url(name),options:[.atomic,.completeFileProtection]); return name
    }
    static func writeCameraOriginal(_ bytes:Data) throws -> String {
        guard let source=CGImageSourceCreateWithData(bytes as CFData,nil),CGImageSourceGetCount(source)>0 else {
            throw ScanError.message("Не вдалося прочитати оригінал камери")
        }
        let name=UUID().uuidString+".jpg"
        try bytes.write(to:url(name),options:[.atomic,.completeFileProtection])
        return name
    }
    static func image(_ name: String, limit: Int = 4096) -> UIImage? {
        guard let source=CGImageSourceCreateWithURL(url(name) as CFURL,nil),
              let cg=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:limit,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else { return nil }
        return UIImage(cgImage:cg)
    }
}
#endif
