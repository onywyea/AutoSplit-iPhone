import SwiftUI
import PDFKit

@MainActor
final class ScannerStore:ObservableObject {
    @Published var folders:[ScanFolder]=[]
    @Published var documents:[ScanDocument]=[]
    @Published var busy=false
    @Published var savingPhotos=0
    @Published var status=""
    @Published var error:String?
    @Published var shareURLs:[URL]=[]
    @Published var exportSummary=""
    private(set) var stopped=false
    private let catalog = ScanCatalog(directory: Disk.root)
    @Published private(set) var openFailure: String?

    init() { openLibrary() }

    func openLibrary() {
        guard !catalog.isOpen else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {
            openFailure = "Захищені файли недоступні."
            return
        }
        do {
            let library = try catalog.open()
            documents = library.documents
            folders = library.folders
            openFailure = nil
        } catch {
            openFailure = error.localizedDescription
            return
        }
        var recolored=false
        for i in folders.indices where FolderColor(rawValue:folders[i].colorID ?? "")==nil {
            folders[i].colorID=FolderColor.next(used:folders.compactMap(\.colorID)).rawValue;recolored=true
        }
        if recolored {
            do { try catalog.saveFolders(folders) }
            catch { self.error = error.localizedDescription }
        }
        for i in documents.indices where !documents[i].nameConfirmed && NameFinder.plausiblePerson(documents[i].title) {
            documents[i].personName=documents[i].title
            documents[i].title=ScanNaming.compose(documents[i].title,suffix:documents[i].nameSuffix ?? "")
        }
    }
    func document(_ id:UUID)->ScanDocument? { documents.first{$0.id==id} }
    func index(_ id:UUID)->Int? { documents.firstIndex{$0.id==id} }
    func save() {
        do { try catalog.save(documents) }
        catch { self.error=error.localizedDescription }
    }
    func newDocument(folderID:UUID?=nil)->UUID? {
        guard !busy, savingPhotos == 0, catalog.isOpen else { return nil }
        var doc=ScanDocument();doc.folderID=folderID
        if let folderID, let folder = folders.first(where: { $0.id == folderID }) {
            switch folder.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "померлі": doc.nameSuffix = "ПКМУ975"
            case "загиблі": doc.nameSuffix = "ПКМУ168"
            default: break
            }
        }
        if let suffix = doc.nameSuffix { doc.title = ScanNaming.compose(doc.title, suffix: suffix) }
        if let previous=previousSubject(before:doc.created,excluding:doc.id) {
            doc.previousPersonName=previous.name;doc.previousNameSourceTitle=previous.sourceTitle
        }
        var updated=documents
        updated.insert(doc,at:0)
        do { try catalog.save(updated) }
        catch { self.error=error.localizedDescription;return nil }
        documents=updated
        return doc.id
    }
    private func previousSubject(before:Date,excluding:UUID)->ScanNameSuggestion? {
        let entries=documents.map {doc -> ScanNameHistoryItem in
            var base=doc.title
            let suffix=ScanNaming.suffix(doc.nameSuffix ?? "")
            if !suffix.isEmpty,base.hasSuffix("_"+suffix) {base=String(base.dropLast(suffix.count+1))}
            return ScanNameHistoryItem(id:doc.id,created:doc.created,title:doc.title,subjectName:doc.personName ?? base,hasPages:!doc.pages.isEmpty)
        }
        return ScanNameHistory.previous(entries,before:before,excluding:excluding)
    }
    func nameSuggestion(for id:UUID)->ScanNameSuggestion? {
        guard let doc=document(id) else {return nil}
        if let name=doc.previousPersonName,ScanNameHistory.isPerson(name) {
            return ScanNameSuggestion(name:name,sourceTitle:doc.previousNameSourceTitle ?? "Попередній скан")
        }
        return previousSubject(before:doc.created,excluding:id)
    }
    func folderCount(_ id:UUID?)->Int {documents.filter{$0.folderID==id}.count}
    func cancel() { stopped=true; status="Зупинка після поточної сторінки…" }
    func beginImport(_ id:UUID) -> Bool {
        guard !busy,savingPhotos == 0,index(id) != nil else { return false }
        busy=true; stopped=false; error=nil
        return true
    }
    @discardableResult
    func addImage(_ image:UIImage,to id:UUID,sourceKind:String="image",prepare:Bool=false,pdfFile:String?=nil,pdfPage:Int?=nil,encodedOriginal:Data?=nil) async -> Bool {
        guard index(id) != nil else { return false }
        savingPhotos += 1
        defer { savingPhotos -= 1 }
        do {
            let name=try await Task.detached(priority:.userInitiated) {
                try autoreleasepool {
                    let values=try FileManager.default.attributesOfFileSystem(forPath:Disk.root.path)
                    if let free=values[.systemFreeSize] as? NSNumber,free.int64Value<80_000_000 { throw ScanError.message("Замало вільного місця для наступної сторінки") }
                    if sourceKind=="camera",let encodedOriginal {return try Disk.writeCameraOriginal(encodedOriginal)}
                    return try Disk.writeImage(Imaging.resized(image,limit:sourceKind=="camera" ? 8192:4096))
                }
            }.value
            guard let i=index(id) else { return false }
            var leaf=Leaf(original:name,output:name)
            leaf.sourceKind=sourceKind;leaf.originalPDF=pdfFile;leaf.originalPDFPage=pdfPage
            leaf.finish=documents[i].preferredFinish ?? (sourceKind == "pdf" ? .natural : .white)
            leaf.sharpness=documents[i].preferredSharpness;leaf.inkStrength=documents[i].preferredInkStrength
            leaf.edgeFill=documents[i].preferredEdgeFill ?? true
            leaf.edgeOverlap=documents[i].preferredEdgeOverlap;leaf.edgeReach=documents[i].preferredEdgeReach
            if documents[i].preferredEdgeFill != nil {leaf.edgeChoiceExplicit=true}
            shareURLs=[];exportSummary=""
            if sourceKind=="pdf" {leaf.quad = .full;leaf.cropVerified=true}
            if prepare {leaf.note="Визначення меж аркуша…"}
            // Stop a batch on the first failed write; never silently skip a page.
            do {
                var updated=documents
                updated[i].pages.append(leaf)
                try catalog.save(updated)
                documents=updated
            }
            if prepare {
                let snapshot=leaf
                let preview=try await Task.detached(priority:.userInitiated) {try autoreleasepool {try Imaging.prepareCapture(snapshot)}}.value
                let output=try await Task.detached {try Disk.writeImage(preview.image)}.value
                if let d=index(id),let p=documents[d].pages.firstIndex(where:{$0.id==snapshot.id}) {
                    // The raw page is already durable if preparing the preview fails.
                    var updated=documents
                    updated[d].pages[p].output=output;updated[d].pages[p].quad=preview.quad
                    updated[d].pages[p].cropVerified=preview.verified;updated[d].pages[p].edgeRepairCount=preview.edgeRepairCount;updated[d].pages[p].edgeRevision=17
                    updated[d].pages[p].note=preview.verified ? "Межі знайдено. Розпізнавання після завершення зйомки":"Межі не знайдено — вкажіть кути або перезніміть ближче"
                    updated[d].pages[p].note += " · "+(preview.edgeRepairCount>0 ? "Край оброблено":"Край перевірено — без змін")
                    try catalog.save(updated)
                    documents=updated
                }
            }
            return true
        } catch { self.error=error.localizedDescription;return false }
    }
    func importFiles(_ urls:[URL],to id:UUID) async -> Bool {
        guard beginImport(id) else {return false}
        defer {busy=false}
        for url in urls {
            if stopped {return false}
            let access=url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                if url.pathExtension.lowercased()=="pdf" {
                    let sourceName=UUID().uuidString+".pdf"
                    let source=try await Task.detached(priority:.userInitiated) {
                        try ImportPDF(source:url,destination:Disk.url(sourceName))
                    }.value
                    for p in 0..<source.pageCount {
                        if stopped { return false }
                        status="Імпорт \(p+1)/\(source.pageCount)"
                        let image=try await source.thumbnail(at:p)
                        guard await addImage(image,to:id,sourceKind:"pdf",pdfFile:sourceName,pdfPage:p) else {
                            let reason=self.error ?? "Скан недоступний"
                            self.error="Імпорт зупинено на сторінці \(p+1) з \(source.pageCount). "+reason
                            return false
                        }
                    }
                } else {
                    // addImage performs the one required resize off the main thread.
                    guard let image=await Task.detached(priority:.userInitiated,operation:{
                        UIImage(contentsOfFile:url.path)
                    }).value else {throw ScanError.message("Не вдалося відкрити фото")}
                    guard await addImage(image,to:id) else {return false}
                }
            } catch { self.error=error.localizedDescription;return false }
        }
        return !stopped
    }
    func analyze(_ id:UUID,only pageID:UUID?=nil,force:Bool=false) async {
        guard !busy,let doc=document(id) else { return }; busy=true; stopped=false
        defer { busy=false }
        let pending=doc.pages.filter { pageID == nil ? (force || !$0.ocrReady) : $0.id==pageID }
        for (position,leaf) in pending.enumerated() {
            if stopped { break }
            status="Обробка \(position+1)/\(pending.count)"
            do {
                let seekName = !doc.nameConfirmed && leaf.id==doc.pages.first?.id
                let result=try await Task.detached(priority:.userInitiated) { try autoreleasepool { try Imaging.process(leaf,seekName:seekName) } }.value
                let output=try await Task.detached { try Disk.writeImage(result.image) }.value
                guard let i=index(id),let p=documents[i].pages.firstIndex(where:{$0.id==leaf.id}) else { continue }
                documents[i].pages[p].output=output; documents[i].pages[p].quad=result.quad
                documents[i].pages[p].turns=result.turns; documents[i].pages[p].text=result.text
                documents[i].pages[p].note=result.note;documents[i].pages[p].cropVerified=result.cropVerified;documents[i].pages[p].edgeRepairCount=result.edgeRepairCount;documents[i].pages[p].edgeRevision=17; documents[i].pages[p].ocrReady=true;documents[i].pages[p].orientationRevision=3;documents[i].pages[p].reviewed=nil;shareURLs=[];exportSummary="";save()
            } catch {
                if let i=index(id),let p=documents[i].pages.firstIndex(where:{$0.id==leaf.id}) { documents[i].pages[p].note=error.localizedDescription }
            }
        }
        refreshNames(id)
        status=stopped ? "Зупинено. Можна продовжити пізніше" : "Скан готовий до перегляду"
    }
    // Explicit action: choosing automatic rotation clears the saved manual override.
    func rotateAutomatically(_ id:UUID,pageID:UUID?=nil) async {
        guard !busy,let i=index(id) else {return}
        for p in documents[i].pages.indices where pageID == nil || documents[i].pages[p].id==pageID {
            documents[i].pages[p].manualTurns=nil;documents[i].pages[p].ocrReady=false;documents[i].pages[p].reviewed=nil
        }
        error=nil;save()
        await analyze(id,only:pageID,force:true)
    }
    func rebuildSafely(_ id:UUID) async {
        guard !busy,let i=index(id) else {return}
        for p in documents[i].pages.indices {
            documents[i].pages[p].manualTurns=nil
            documents[i].pages[p].ocrReady=false
            documents[i].pages[p].quad=nil;documents[i].pages[p].cropVerified=nil;documents[i].pages[p].manualCrop=nil
            documents[i].pages[p].cleanupStrokes=nil;documents[i].pages[p].reviewed=nil
            documents[i].pages[p].finish=documents[i].preferredFinish ?? documents[i].pages[p].finish
            documents[i].pages[p].edgeFill=true;documents[i].pages[p].edgeRevision=nil
        }
        error=nil;save();await analyze(id,force:true)
    }
    func ensureOrientation(_ id:UUID) async {
        guard !busy,let i=index(id) else {return}
        var changed=false
        for p in documents[i].pages.indices {
            let leaf=documents[i].pages[p]
            if leaf.manualTurns==nil && (leaf.orientationRevision ?? 0)<3 {
                documents[i].pages[p].ocrReady=false;changed=true
            }
        }
        if changed {save();await analyze(id)}
    }
    func ensureEdgeProcessing(_ id:UUID,force:Bool=false) async {
        guard !busy,let doc=document(id) else {return}
        let pending=doc.pages.filter {page in
            let expected=17
            return force || (page.edgeRevision ?? 0)<expected
        }
        guard !pending.isEmpty else {return}
        busy=true;stopped=false;error=nil
        defer {busy=false;save()}
        for (position,original) in pending.enumerated() {
            if stopped {break}
            var leaf=original
            if force || leaf.edgeChoiceExplicit != true {leaf.edgeFill=true}
            status="Обробка країв \(position+1)/\(pending.count)"
            do {
                let item=leaf
                let result=try await Task.detached(priority:.utility) {try autoreleasepool {try Imaging.renderWithEdgeReport(item)}}.value
                let output=try await Task.detached {try Disk.writeImage(result.image)}.value
                guard let d=index(id),let p=documents[d].pages.firstIndex(where:{$0.id==leaf.id}) else {continue}
                documents[d].pages[p].output=output;documents[d].pages[p].edgeFill=leaf.edgeFill
                documents[d].pages[p].edgeRepairCount=result.changed;documents[d].pages[p].edgeRevision=17;documents[d].pages[p].reviewed=nil;shareURLs=[];exportSummary=""
                let previous=original.note.components(separatedBy:" · ").filter {!$0.hasPrefix("Край ") && $0 != "Очистку краю вимкнено"}
                let edgeNote=leaf.edgeFill ? (result.changed>0 ? "Край оброблено":"Край перевірено — без змін") : "Очистку краю вимкнено"
                documents[d].pages[p].note=([edgeNote]+previous).joined(separator:" · ")
                save()
            } catch {self.error=error.localizedDescription;break}
        }
        status=stopped ? "Зупинено. Обробку країв можна продовжити" : "Краї перевірено"
    }
    func refreshNames(_ id:UUID) {
        guard let i=index(id) else { return }
        let text=documents[i].pages.map(\.text).joined(separator:"\n")
        let candidates=NameFinder.candidates(text); documents[i].candidates=candidates
        // Never silently choose between a deceased service member and a relative.
        let explicit=candidates.filter(\.explicit)
        let first=documents[i].pages.first.map {NameFinder.candidates($0.text).filter(\.explicit)} ?? []
        if !documents[i].nameConfirmed {
            let chosen:String?
            if first.count==1 {chosen=first[0].name}
            else if explicit.count==1 {chosen=explicit[0].name}
            else if candidates.count==1,NameFinder.plausiblePerson(candidates[0].name) {chosen=candidates[0].name}
            else {chosen=nil}
            if let chosen {
                documents[i].personName=chosen
                documents[i].title=ScanNaming.compose(chosen,suffix:documents[i].nameSuffix ?? "")
            }
        }
        save()
    }
    @discardableResult
    func applyStyle(_ finish:Finish,to id:UUID,pageIDs:Set<UUID>?=nil) async -> Bool {
        var appearance=Leaf(original:"",output:"");appearance.finish=finish
        return await applyAppearance(appearance,to:id,pageIDs:pageIDs,includeAdjustments:false)
    }
    func applyAppearance(_ appearance:Leaf,to id:UUID,pageIDs:Set<UUID>?=nil,includeAdjustments:Bool=true) async -> Bool {
        guard !busy,savingPhotos==0,let doc=document(id) else {return false}
        busy=true;stopped=false;error=nil;shareURLs=[];exportSummary=""
        defer {busy=false;save()}
        let targets=doc.pages.filter {pageIDs?.contains($0.id) ?? true}
        guard !targets.isEmpty else {return false}
        var completed=0
        for (position,original) in targets.enumerated() {
            if stopped {break}
            status="Стиль: \(position+1)/\(targets.count)"
            var leaf=original;leaf.finish=appearance.finish;leaf.reviewed=nil
            if includeAdjustments {
                leaf.sharpness=appearance.sharpness;leaf.inkStrength=appearance.inkStrength;leaf.edgeFill=appearance.edgeFill
                leaf.edgeOverlap=appearance.edgeOverlap;leaf.edgeReach=appearance.edgeReach;leaf.edgeChoiceExplicit=true
            }
            let item=leaf
            do {
                let result=try await Task.detached(priority:.userInitiated) {
                    try autoreleasepool {try Imaging.renderWithEdgeReport(item)}
                }.value
                let output=try await Task.detached {try Disk.writeImage(result.image)}.value
                guard let d=index(id),let p=documents[d].pages.firstIndex(where:{$0.id==item.id}) else {continue}
                leaf.output=output;leaf.edgeRepairCount=result.changed;leaf.edgeRevision=17
                documents[d].pages[p]=leaf
                completed+=1;save()
            } catch {self.error=error.localizedDescription;return false}
        }
        let success = !stopped && completed==targets.count
        if success,pageIDs==nil,let d=index(id) {
            documents[d].preferredFinish=appearance.finish
            if includeAdjustments {
                documents[d].preferredSharpness=appearance.sharpness
                documents[d].preferredInkStrength=appearance.inkStrength
                documents[d].preferredEdgeFill=appearance.edgeFill
                documents[d].preferredEdgeOverlap=appearance.edgeOverlap;documents[d].preferredEdgeReach=appearance.edgeReach
            }
        }
        status=success ? "Стиль застосовано · \(completed) стор.":"Зупинено. Змінено \(completed) сторінок"
        return success
    }
    func rename(_ id:UUID,_ title:String,suffix:String="") {
        guard let i=index(id) else{return}
        documents[i].personName=NameFinder.plausiblePerson(title) ? title:nil
        documents[i].nameSuffix=ScanNaming.suffix(suffix)
        documents[i].title=ScanNaming.compose(title,suffix:suffix)
        documents[i].nameConfirmed=true;save()
    }
    @discardableResult func createFolder(_ name:String,colorID:String?=nil)->UUID? {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !busy,savingPhotos==0,!name.isEmpty else{return nil}
        let color=FolderColor(rawValue:colorID ?? "") ?? FolderColor.next(used:folders.compactMap(\.colorID))
        let folder=ScanFolder(name:name,colorID:color.rawValue)
        do {try catalog.saveFolders(folders+[folder]);folders.append(folder);return folder.id}
        catch {self.error=error.localizedDescription;return nil}
    }
    func renameFolder(_ id:UUID,_ name:String) {
        guard !busy,savingPhotos==0,let i=folders.firstIndex(where:{$0.id==id}) else{return}
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines);guard !name.isEmpty else{return}
        var updated=folders;updated[i].name=name
        do {try catalog.saveFolders(updated);folders=updated}catch{self.error=error.localizedDescription}
    }
    func setFolderColor(_ id:UUID,_ color:FolderColor) {
        guard !busy,savingPhotos==0,let i=folders.firstIndex(where:{$0.id==id}) else {return}
        var updated=folders;updated[i].colorID=color.rawValue
        do {try catalog.saveFolders(updated);folders=updated}catch{self.error=error.localizedDescription}
    }
    func prepareMove(_ ids:Set<UUID>)->ScanMoveRequest? {
        guard !busy,savingPhotos==0 else {error="Дочекайтеся завершення обробки сторінок.";return nil}
        let items=documents.filter{ids.contains($0.id)}.map{ScanMoveItem(id:$0.id,title:$0.title,folderID:$0.folderID)}
        guard !items.isEmpty,items.count==ids.count else {error=ScanMoveFailure.missing.localizedDescription;return nil}
        error=nil;return ScanMoveRequest(items:items)
    }
    @discardableResult func moveDocuments(_ request:ScanMoveRequest,to folderID:UUID?)->Bool {
        guard !busy,savingPhotos==0 else {error="Дочекайтеся завершення обробки сторінок.";return false}
        do {
            let current=documents.map{ScanMoveItem(id:$0.id,title:$0.title,folderID:$0.folderID)}
            let plan=try ScanMoves.plan(current,request:request,to:folderID,folders:Set(folders.map(\.id)))
            let targets=Dictionary(uniqueKeysWithValues:plan.map{($0.id,$0)})
            var updated=documents
            for i in updated.indices where request.ids.contains(updated[i].id) {updated[i].folderID=targets[updated[i].id]?.folderID}
            let changed=zip(documents,updated).filter{pair in pair.0.folderID != pair.1.folderID}.count
            try catalog.save(updated)
            documents=updated;error=nil;status=changed>0 ? "Переміщено сканів: \(changed)":"Вибрані скани вже в цій папці"
            return true
        } catch {self.error=error.localizedDescription;return false}
    }
    func deleteFolder(_ id:UUID) {
        guard !busy,savingPhotos==0 else {return}
        var updatedDocuments=documents
        for i in updatedDocuments.indices where updatedDocuments[i].folderID==id {updatedDocuments[i].folderID=nil}
        let updatedFolders=folders.filter{$0.id != id}
        do {
            try catalog.save(updatedDocuments);documents=updatedDocuments
            try catalog.saveFolders(updatedFolders);folders=updatedFolders
        }catch{self.error=error.localizedDescription}
    }
    @discardableResult
    func saveRenderedPage(_ id:UUID,leaf:Leaf,image:UIImage,changed:Int) async -> Bool {
        guard !busy,savingPhotos==0,let d=index(id),documents[d].pages.contains(where:{$0.id==leaf.id}) else {return false}
        busy=true;error=nil;status="Збереження змін…"
        defer {busy=false}
        do {
            let output=try await Task.detached(priority:.userInitiated) {try Disk.writeImage(image)}.value
            guard let index=index(id),let p=documents[index].pages.firstIndex(where:{$0.id==leaf.id}) else {return false}
            var edited=leaf;edited.reviewed=nil;edited.output=output;edited.edgeRepairCount=changed;edited.edgeRevision=17
            if edited.manualCrop==true {edited.cropVerified=true}
            let previous=documents[index].pages[p]
            let geometryChanged=previous.quad != edited.quad || previous.turns != edited.turns || previous.outputTrim != edited.outputTrim || previous.cleanupStrokes != edited.cleanupStrokes
            if geometryChanged {edited.text="";edited.ocrReady=false}
            else {edited.text=previous.text;edited.ocrReady=previous.ocrReady}
            edited.note=geometryChanged ? "Зміни збережено — оновлення тексту після закриття":"Вигляд збережено"
            documents[index].pages[p]=edited
            if geometryChanged {documents[index].candidates=[];save()} else {refreshNames(id)}
            shareURLs=[];exportSummary="";return error==nil
        } catch {self.error=error.localizedDescription;return false}
    }
    func updatePage(_ doc:UUID,_ leaf:Leaf) async {
        guard !busy, savingPhotos == 0, document(doc)?.pages.contains(where: { $0.id == leaf.id }) == true else { return }
        busy=true;error=nil; status="Оновлення сторінки…"; defer{busy=false}
        do {
            let result=try await Task.detached {try autoreleasepool {try Imaging.renderWithEdgeReport(leaf)}}.value
            let name=try await Task.detached {try Disk.writeImage(result.image)}.value
            var edited=leaf;edited.reviewed=nil;edited.edgeRepairCount=result.changed;edited.edgeRevision=17;if edited.manualCrop==true {edited.cropVerified=true}; edited.output=name; edited.text=""; edited.ocrReady=false; edited.note="Зміни збережено — оновіть розпізнавання"
            guard let i=index(doc),let p=documents[i].pages.firstIndex(where:{$0.id==leaf.id}) else{return}
            documents[i].pages[p]=edited; documents[i].candidates=[];shareURLs=[];exportSummary="";save()
        } catch { self.error=error.localizedDescription }
    }
    func deletePage(_ doc:UUID,_ leaf:UUID) {
        guard !busy,savingPhotos==0,let i=index(doc) else{return}
        documents[i].pages.removeAll{$0.id==leaf}
        // A prepared PDF must not keep a page removed from the current scan.
        shareURLs=[];exportSummary=""
        refreshNames(doc)
    }
    @discardableResult
    func confirmReview(_ id:UUID,pageID:UUID)->Bool {
        guard !busy,savingPhotos==0,let d=index(id),let p=documents[d].pages.firstIndex(where:{$0.id==pageID}) else {return false}
        let page=documents[d].pages[p]
        guard page.sourceKind != "camera" || page.cropVerified==true else {return false}
        error=nil;documents[d].pages[p].reviewed=true;save();return error==nil
    }
    @discardableResult
    func deletePages(_ id:UUID,ids:Set<UUID>)->[(Int,Leaf)] {
        guard !busy,savingPhotos==0,let i=index(id) else {return []}
        let removed:[(Int,Leaf)]=documents[i].pages.enumerated().compactMap {position,page in ids.contains(page.id) ? (position,page):nil}
        documents[i].pages.removeAll {ids.contains($0.id)}
        shareURLs=[];exportSummary="";refreshNames(id)
        return removed
    }
    func restorePages(_ id:UUID,removed:[(Int,Leaf)]) {
        guard !busy,savingPhotos==0,let i=index(id) else {return}
        for (position,page) in removed.sorted(by:{$0.0<$1.0}) {
            if !documents[i].pages.contains(where:{$0.id==page.id}) {
                documents[i].pages.insert(page,at:min(position,documents[i].pages.count))
            }
        }
        shareURLs=[];exportSummary="";refreshNames(id)
    }
    @discardableResult
    func splitPages(_ id:UUID,ids:Set<UUID>,suffix:String)->UUID? {
        error=nil
        guard !busy,savingPhotos==0,let i=index(id) else {
            error="Зачекайте, поки ScanFlow завершить обробку";return nil
        }
        let original=documents[i]
        guard let parts=ScanPagePartition.split(original.pages,selecting:ids,id:\.id),
              let title=ScanNaming.splitTitle(original.title,suffix:suffix) else {
            error="Виберіть частину сторінок і введіть додаток до назви";return nil
        }
        guard !documents.contains(where:{
            $0.folderID==original.folderID &&
            NameFinder.safeName($0.title).caseInsensitiveCompare(NameFinder.safeName(title)) == .orderedSame
        }) else {
            error="Скан із такою назвою вже є в цій папці. Введіть інший додаток."
            return nil
        }

        // Move the existing Leaf values, including originals, OCR and manual edits.
        // Persist both changes together before publishing either document.
        var child=original
        child.id=UUID();child.created=Date();child.title=title;child.pages=parts.moved
        child.nameSuffix=ScanNaming.suffix([original.nameSuffix ?? "",suffix].joined(separator:"_"))
        child.nameConfirmed=true
        child.candidates=NameFinder.candidates(child.pages.map(\.text).joined(separator:"\n"))
        var updated=documents
        updated[i].pages=parts.remaining
        updated[i].nameConfirmed=true
        updated[i].candidates=NameFinder.candidates(parts.remaining.map(\.text).joined(separator:"\n"))
        updated.insert(child,at:0)
        do {try catalog.save(updated)}
        catch {self.error=error.localizedDescription;return nil}
        documents=updated
        shareURLs=[];exportSummary=""
        return child.id
    }
    @discardableResult
    func splitAtBoundaries(_ id:UUID,expectedPages:[UUID],boundaries:Set<Int>,titles:[String])->[UUID]? {
        error=nil
        guard !busy,savingPhotos==0 else {
            error="Зачекайте, поки ScanFlow завершить обробку";return nil
        }
        do {
            let result=try catalog.splitAtBoundaries(documents:documents,id:id,expectedPages:expectedPages,
                                                     boundaries:boundaries,titles:titles)
            documents=result.documents;shareURLs=[];exportSummary=""
            return result.ids
        } catch {self.error=error.localizedDescription;return nil}
    }
    func movePages(_ doc:UUID,from:IndexSet,to:Int) { guard !busy,let i=index(doc) else{return}; documents[i].pages.move(fromOffsets:from,toOffset:to);save() }
    func deleteDocument(_ id:UUID) {deleteDocuments([id])}
    func deleteDocuments(_ ids:Set<UUID>) {
        guard !busy,savingPhotos==0 else{return}
        let previous=documents
        let removed=documents.filter{ids.contains($0.id)}
        documents.removeAll{ids.contains($0.id)}
        do {try catalog.save(documents)}catch{documents=previous;self.error=error.localizedDescription;return}
        shareURLs=[];exportSummary=""
        let kept=Set(documents.flatMap{doc in doc.pages.flatMap{[$0.original,$0.output]+[$0.originalPDF].compactMap{$0}}})
        let files=Set(removed.flatMap{doc in doc.pages.flatMap{[$0.original,$0.output]+[$0.originalPDF].compactMap{$0}}}).subtracting(kept)
        Task.detached(priority:.utility) {
            for file in files where ScanCatalog.isManagedMedia(file) {
                try? FileManager.default.removeItem(at:Disk.url(file))
            }
        }
    }
    func export(_ ids:Set<UUID>,compression:PDFCompression = .original,
                archive: Bool = false, batchName: String? = nil) async {
        guard !busy, savingPhotos == 0 else { return }
        for id in ids {await ensureOrientation(id)}
        guard !busy else {return}
        busy=true;error=nil;status="Підготовка PDF…";shareURLs=[];exportSummary=""
        defer{busy=false}
        let selected=documents.filter{ids.contains($0.id)}
        do {
            guard !selected.isEmpty else{throw ScanError.message("Виберіть скани")}
            let urls=try await Task.detached(priority:.userInitiated) { () throws -> [URL] in
                let manager = FileManager.default
                let exports = try manager.url(for: .documentDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
                    .appendingPathComponent("Exports", isDirectory: true)
                try manager.createDirectory(at: exports, withIntermediateDirectories: true)
                let token = UUID().uuidString
                let folder = exports.appendingPathComponent("." + token, isDirectory: true)
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                defer { try? manager.removeItem(at: folder) }
                let batch = ExportArchive.fileStem(batchName ?? (selected.count == 1 ? selected[0].title : "Скани"))
                var urls:[URL]=[]
                var names = Set<String>()
                for doc in selected {
                    guard !doc.pages.isEmpty else{throw ScanError.message("Скан «\(doc.title)» порожній")}
                    // Export never requires per-page review. Unverified photo
                    // outputs already retain the complete frame via cropDecision.
                    let base = ExportArchive.fileStem(doc.title)
                    var filename = base + ".pdf"
                    var duplicate = 2
                    while !names.insert(filename.lowercased()).inserted {
                        filename = "\(duplicate)_" + base + ".pdf"
                        duplicate += 1
                    }
                    let url = folder.appendingPathComponent(filename)
                    // A PDF import does not need to be rasterized again on export.
                    // Keep original page contents and only update the page rotation.
                    let keepPDF=compression == .original && doc.pages.allSatisfy {
                        $0.originalPDF != nil && $0.originalPDFPage != nil && $0.manualCrop != true && $0.outputTrim == nil && ($0.cleanupStrokes ?? []).isEmpty && $0.finish == .natural && ($0.sharpness ?? 0)==0 && ($0.inkStrength ?? 0)==0 && ($0.edgeRepairCount ?? 0)==0
                    }
                    if keepPDF {
                        let merged=PDFDocument()
                        var sources:[String:PDFDocument]=[:]
                        for leaf in doc.pages {
                            guard let file=leaf.originalPDF,let number=leaf.originalPDFPage else {throw ScanError.message("Не знайдено вихідну сторінку PDF")}
                            if sources[file]==nil {sources[file]=PDFDocument(url:Disk.url(file))}
                            guard let source=sources[file],let original=source.page(at:number),let page=original.copy() as? PDFPage else {throw ScanError.message("Не вдалося відкрити вихідну сторінку PDF")}
                            page.rotation=(page.rotation+leaf.turns*90)%360
                            merged.insert(page,at:merged.pageCount)
                        }
                        guard merged.write(to:url) else {throw ScanError.message("Не вдалося зберегти PDF")}
                        urls.append(url)
                        continue
                    }
                    // Stream PDF pages directly to disk instead of building the whole PDF in memory.
                    guard let consumer=CGDataConsumer(url:url as CFURL) else{throw ScanError.message("Не вдалося створити PDF")}
                    var box=CGRect(x:0,y:0,width:595,height:842)
                    guard let context=CGContext(consumer:consumer,mediaBox:&box,nil) else{throw ScanError.message("Помилка PDF")}
                    do {
                        for leaf in doc.pages {
                            try autoreleasepool {
                                let cg=try PDFImage.load(leaf.output,compression:compression)
                                let imageSize=CGSize(width:cg.width,height:cg.height)
                                var bounds=imageSize.width>imageSize.height ? CGRect(x:0,y:0,width:842,height:595) : box
                                if leaf.outputTrim != nil {
                                    let scale = 842 / max(imageSize.width, imageSize.height)
                                    bounds = CGRect(x: 0, y: 0, width: imageSize.width * scale, height: imageSize.height * scale)
                                }
                                let media=Data(bytes:&bounds,count:MemoryLayout<CGRect>.size) as CFData
                                context.beginPDFPage([kCGPDFContextMediaBox as String:media] as CFDictionary)
                                let factor=min(bounds.width/imageSize.width,bounds.height/imageSize.height)
                                let size=CGSize(width:imageSize.width*factor,height:imageSize.height*factor)
                                context.draw(cg,in:CGRect(x:(bounds.width-size.width)/2,y:(bounds.height-size.height)/2,width:size.width,height:size.height))
                                context.endPDFPage()
                            }
                        }
                        context.closePDF()
                    } catch { context.closePDF();throw error }
                    urls.append(url)
                }
                if archive {
                    let pdfs = urls
                    urls = try ExportArchive.makeParts(pdfs, in: folder, name: batch)
                    for pdf in pdfs { try manager.removeItem(at: pdf) }
                }
                let destination = exports.appendingPathComponent(batch + "_" + String(token.prefix(8)), isDirectory: true)
                try manager.moveItem(at: folder, to: destination)
                return urls.map { destination.appendingPathComponent($0.lastPathComponent) }
            }.value
            shareURLs=urls
            let bytes=urls.reduce(Int64(0)) {sum,url in
                let values=try? url.resourceValues(forKeys:[.fileSizeKey])
                return sum+Int64(values?.fileSize ?? 0)
            }
            exportSummary="\(selected.count) PDF · \(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file))"
            status="Збережено в Exports"
        } catch { self.error=error.localizedDescription }
    }
    func exportOriginals(_ id:UUID,pageID:UUID?=nil) async -> [URL] {
        guard !busy,savingPhotos==0,let doc=document(id) else {return []}
        busy=true;error=nil;status="Підготовка оригіналів…"
        defer {busy=false}
        let selected=doc.pages.enumerated().filter {pageID==nil || $0.element.id==pageID}
        guard !selected.isEmpty else {error="Оригінал цієї сторінки недоступний";return []}
        do {
            return try await Task.detached(priority:.userInitiated) { () throws -> [URL] in
                let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true)
                    .appendingPathComponent("Exports", isDirectory: true)
                    .appendingPathComponent("Оригінали_" + String(UUID().uuidString.prefix(8)), isDirectory: true)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
                var urls:[URL]=[]
                do {
                    for item in selected {
                        let name=item.element.original
                        guard (name as NSString).lastPathComponent==name,
                              FileManager.default.fileExists(atPath:Disk.url(name).path) else {
                            throw ScanError.message("Оригінал сторінки \(item.offset+1) відсутній")
                        }
                        let ext=(name as NSString).pathExtension
                        let filename="Сторінка_\(item.offset+1)_оригінал."+(ext.isEmpty ? "jpg":ext)
                        let destination=folder.appendingPathComponent(filename)
                        // Copy saved original bytes; no render, crop, OCR or JPEG encoding.
                        try FileManager.default.copyItem(at:Disk.url(name),to:destination)
                        urls.append(destination)
                    }
                    return urls
                } catch {
                    try? FileManager.default.removeItem(at:folder)
                    throw error
                }
            }.value
        } catch {self.error=error.localizedDescription;return []}
    }
}


// Keep one PDFKit reader per import, isolated from the main actor. Read only
// the protected copy that later supplies lossless PDF export.
private actor ImportPDF {
    private let pdf: PDFDocument
    nonisolated let pageCount: Int

    init(source: URL, destination: URL) throws {
        let manager = FileManager.default
        try manager.copyItem(at: source, to: destination)
        do {
            try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
            guard let document = PDFDocument(url: destination), !document.isLocked, document.pageCount > 0 else {
                throw ScanError.message("PDF порожній, недоступний або захищений паролем")
            }
            pdf = document
            pageCount = document.pageCount
        } catch {
            // This UUID copy has never been published to a scan.
            try? manager.removeItem(at: destination)
            throw error
        }
    }

    func thumbnail(at index: Int) throws -> UIImage {
        try autoreleasepool {
            guard let page = pdf.page(at: index) else {
                throw ScanError.message("Не вдалося відкрити сторінку PDF \(index + 1)")
            }
            let box = page.bounds(for: .mediaBox)
            guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else {
                throw ScanError.message("Некоректний розмір сторінки PDF \(index + 1)")
            }
            let scale = min(4, 2800 / max(box.width, box.height))
            return page.thumbnail(of: CGSize(width: box.width * scale, height: box.height * scale), for: .mediaBox)
        }
    }
}
