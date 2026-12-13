import SwiftUI
import PhotosUI

extension ScannerStore {
    func importGallery(_ items:[PhotosPickerItem],to id:UUID) async -> Bool {
        guard beginImport(id) else {return false}
        defer {busy=false}
        for (position,item) in items.enumerated() {
            if stopped {return false}
            status="Фото з галереї \(position+1)/\(items.count)"
            do {
                guard let bytes=try await item.loadTransferable(type:Data.self) else {throw ScanError.message("Фото недоступне. Якщо воно в iCloud, перевірте інтернет.")}
                let image=try await Task.detached(priority:.userInitiated) {() throws -> UIImage in
                    guard let image=UIImage(data:bytes) else {throw ScanError.message("Не вдалося відкрити вибране фото")}
                    return image
                }.value
                guard await addImage(image,to:id,sourceKind:"image") else {return false}
            } catch {self.error=error.localizedDescription;return false}
        }
        return !stopped
    }
}
