import SwiftUI

struct MultiScanSplitSheet: View {
    let pages:[Leaf]
    let title:String
    let blocked:Bool
    let cancel:()->Void
    let manual:()->Void
    let save:(Set<Int>,[String])->String?
    @State private var boundaries:Set<Int>=[]
    @State private var draftNames:[Int:String]=[:]
    @State private var naming=false
    @State private var error:String?

    private var ranges:[Range<Int>] {
        ScanPagePartition.ranges(pageCount:pages.count,after:boundaries) ?? []
    }
    var body:some View {
        NavigationStack {
            Group {
                if naming {nameEditor}
                else {boundaryGrid}
            }
            .navigationTitle(naming ? "Назви частин":"Розділити скан")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(naming ? "До меж":"Скасувати") {
                        if naming {naming=false;error=nil}
                        else {cancel()}
                    }
                }
            }
        }
    }

    private var boundaryGrid:some View {
        let cuts=boundaries.sorted()
        let ends=Set(cuts)
        let columns=[GridItem(.adaptive(minimum:91),spacing:9)]
        return ScrollView {
            VStack(alignment:.leading,spacing:12) {
                Text("Торкніться сторінки, після якої потрібна межа. Повторний дотик прибере її.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if !cuts.isEmpty {
                    Text("Після сторінок: "+cuts.map{String($0)}.joined(separator:", "))
                        .font(.footnote.weight(.semibold)).foregroundStyle(.primary)
                }
                LazyVGrid(columns:columns,spacing:9) {
                    ForEach(Array(pages.enumerated()),id:\.element.id) { index,page in
                        let number=index+1
                        pageTile(page,number:number,part:1+cuts.prefix(while:{$0<number}).count,
                                 marked:ends.contains(number))
                    }
                }
            }.padding(14)
        }.safeAreaInset(edge:.bottom) {gridActions}
    }

    private var gridActions:some View {
        VStack(spacing:5) {
            Button {naming=true} label:{
                Text("Назвати частини · \(boundaries.count+1)").frame(maxWidth:.infinity,minHeight:44)
            }.scanPrimaryButton().disabled(blocked || ranges.isEmpty)
            Button("Вибрати окремі сторінки",action:manual)
                .font(.subheadline).frame(minHeight:44).disabled(blocked)
        }.padding(.horizontal,16).padding(.top,8).background(.regularMaterial)
    }

    @ViewBuilder private func pageTile(_ page:Leaf,number:Int,part:Int,marked:Bool)->some View {
        if number<pages.count {
            Button {
                if boundaries.remove(number)==nil {boundaries.insert(number)}
            } label:{pagePreview(page,number:number,part:part,marked:marked,hasCut:true)}
                .buttonStyle(.plain).disabled(blocked)
                .accessibilityLabel("Межа після сторінки \(number), частина \(part)")
                .accessibilityValue(marked ? "Позначено":"Не позначено")
                .accessibilityAddTraits(marked ? .isSelected:[])
        } else {
            pagePreview(page,number:number,part:part,marked:false,hasCut:false)
                .accessibilityElement(children:.ignore)
                .accessibilityLabel("Остання сторінка \(number), частина \(part)")
        }
    }

    private func pagePreview(_ page:Leaf,number:Int,part:Int,marked:Bool,hasCut:Bool)->some View {
        VStack(spacing:5) {
            Text("Ч. \(part) · стор. \(number)")
                .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
            Thumb(file:page.output)
                .frame(maxWidth:.infinity).frame(height:78)
                .background(.white,in:RoundedRectangle(cornerRadius:5))
                .clipShape(RoundedRectangle(cornerRadius:5)).accessibilityHidden(true)
            Label(marked ? "Межа":(hasCut ? "Після":"Кінець"),
                  systemImage:marked ? "checkmark.circle.fill":(hasCut ? "scissors":"flag.checkered"))
                .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(marked ? Color.accent:Color.secondary)
        }.padding(6).frame(maxWidth:.infinity)
            .background(Color.accent.opacity(marked ? 0.20:(part.isMultiple(of:2) ? 0.08:0.02)),in:RoundedRectangle(cornerRadius:11))
            .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(marked ? Color.accent:Color.scanOutline,lineWidth:marked ? 2:1).allowsHitTesting(false))
            .contentShape(Rectangle())
    }

    private var nameEditor:some View {
        let parts=ranges
        return Form {
            Section {
                Text("Перша частина залишиться в поточному скані. Решта з’явиться окремими сканами в цій самій папці.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(Array(parts.enumerated()),id:\.element.lowerBound) { index,range in
                Section("Частина \(index+1) · \(pageRange(range))") {
                    TextField("Назва скану",text:partName(at:index,start:range.lowerBound),axis:.vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(1...3)
                        .accessibilityLabel("Назва частини \(index+1)")
                }
            }
            if let error {Text(error).font(.subheadline).foregroundStyle(.red)}
        }.scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement:.confirmationAction) {
                    Button("Зберегти всі") {
                        error=save(boundaries,parts.enumerated().map { partName(at:$0.offset,start:$0.element.lowerBound).wrappedValue })
                    }.disabled(blocked || parts.isEmpty)
                }
            }
    }

    private func partName(at index:Int,start:Int)->Binding<String> {
        Binding(
            get:{draftNames[start] ?? (index==0 ? title : title+"_частина_\(index+1)")},
            set:{draftNames[start]=$0;error=nil}
        )
    }
    private func pageRange(_ range:Range<Int>)->String {
        range.count==1 ? "стор. \(range.lowerBound+1)" : "стор. \(range.lowerBound+1)–\(range.upperBound)"
    }
}
