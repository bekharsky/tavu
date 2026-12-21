import Foundation
import SwiftUI

struct ExampleWork: Decodable, Identifiable {
    let id: String
    let title: String
    let author: String
    let originalLanguage: String
    let editions: [ExampleEdition]

    var byline: String {
        let languages = Set(editions.map(\.language))
        let first = languages.contains(originalLanguage) ? [originalLanguage] : []
        let remaining = languages.subtracting(first).sorted()
        let codes = (first + remaining).joined(separator: ", ")
        return codes.isEmpty ? author : "\(author): \(codes)"
    }
}

struct ExampleEdition: Decodable, Identifiable {
    let language: String
    let file: String
    let title: String
    let source: String
    let rights: String

    var id: String { language }
}

enum ExampleLibrary {
    private static var directory: URL {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ExampleLibrary"),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("catalog.json").path) {
            return bundled
        }
        // Swift Package builds run directly from the source checkout.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("web/public/library")
    }

    static func load() throws -> [ExampleWork] {
        let data = try Data(contentsOf: directory.appendingPathComponent("catalog.json"))
        return try JSONDecoder().decode([ExampleWork].self, from: data)
    }

    static func url(for edition: ExampleEdition) -> URL {
        directory.appendingPathComponent(edition.file)
    }

    static func languageName(_ code: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

struct ExampleLibrarySelection {
    var workID = ""
    var sourceLanguage = ""
    var translationLanguage = ""
}

struct ExampleLibraryView: View {
    @Binding var selection: ExampleLibrarySelection
    let choose: (URL, URL) -> Void
    @State private var works: [ExampleWork] = []
    @State private var loadError = false

    private var selectedWork: ExampleWork? { works.first { $0.id == selection.workID } }
    private var translations: [ExampleEdition] {
        selectedWork?.editions.filter { $0.language != selection.sourceLanguage } ?? []
    }

    var body: some View {
        HStack(spacing: 16) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(works) { work in
                        Button {
                            selection.workID = work.id
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(work.title).font(.system(size: 13, weight: .semibold))
                                Text(work.byline).font(.system(size: 11)).foregroundStyle(WorkshopTheme.muted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(selection.workID == work.id ? WorkshopTheme.soft : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection.workID == work.id ? .isSelected : [])
                    }
                    if loadError {
                        Text("Examples are unavailable.").foregroundStyle(WorkshopTheme.muted)
                    }
                }
            }
            .frame(width: 260)
            Divider()
            VStack(alignment: .leading, spacing: 24) {
                if let work = selectedWork {
                    Text(work.title)
                        .font(.system(size: 19, weight: .semibold))
                        .lineLimit(2)
                    VStack(spacing: 10) {
                        field("Edition", source: work.editions.first(where: { $0.language == selection.sourceLanguage })?.source) {
                            ExampleEditionPicker(label: "Edition", editions: work.editions,
                                                 originalLanguage: work.originalLanguage,
                                                 selection: $selection.sourceLanguage)
                        }
                        field("Translation", source: work.editions.first(where: { $0.language == selection.translationLanguage })?.source) {
                            ExampleEditionPicker(label: "Translation", editions: translations,
                                                 originalLanguage: work.originalLanguage,
                                                 selection: $selection.translationLanguage)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: WorkshopLayout.cardHeight, maxHeight: .infinity)
        .background(WorkshopTheme.card, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(WorkshopTheme.line))
        .onAppear {
            do {
                works = try ExampleLibrary.load()
                if selection.workID.isEmpty {
                    selection.workID = works.first?.id ?? ""
                } else {
                    applySelection()
                }
            } catch {
                loadError = true
            }
        }
        .onChange(of: selection.workID) { _, _ in configureWork() }
        .onChange(of: selection.sourceLanguage) { _, _ in
            if !translations.contains(where: { $0.language == selection.translationLanguage }) {
                selection.translationLanguage = preferredTranslation()
            }
            applySelection()
        }
        .onChange(of: selection.translationLanguage) { _, _ in applySelection() }
    }

    private func field<Content: View>(_ title: String, source: String?, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let source, let url = URL(string: source) {
                    Link(destination: url) {
                        HStack(spacing: 3) {
                            Text("Source")
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 9))
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(WorkshopTheme.greenInk)
                    }
                    .accessibilityLabel("\(title) source")
                    .help("Open \(title.lowercased()) source")
                }
            }
            .frame(width: 84, alignment: .leading)
            content()
                .frame(maxWidth: .infinity)
        }
    }

    private func preferredTranslation() -> String {
        (translations.first { $0.language == "en" } ?? translations.first)?.language ?? ""
    }

    private func configureWork() {
        guard let work = selectedWork else { return }
        selection.sourceLanguage = work.editions.first { $0.language == work.originalLanguage }?.language
            ?? work.editions.first?.language ?? ""
        selection.translationLanguage = preferredTranslation()
        applySelection()
    }

    private func applySelection() {
        guard selection.sourceLanguage != selection.translationLanguage,
              let source = selectedWork?.editions.first(where: { $0.language == selection.sourceLanguage }),
              let translation = selectedWork?.editions.first(where: { $0.language == selection.translationLanguage }) else { return }
        choose(ExampleLibrary.url(for: source), ExampleLibrary.url(for: translation))
    }
}


private struct ExampleEditionPicker: View {
    let label: String
    let editions: [ExampleEdition]
    let originalLanguage: String
    @Binding var selection: String
    @State private var showingOptions = false

    private var selected: ExampleEdition? { editions.first { $0.language == selection } }

    var body: some View {
        Button {
            showingOptions.toggle()
        } label: {
            HStack(spacing: 10) {
                if let selected {
                    editionText(selected)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WorkshopTheme.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(WorkshopTheme.paper, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkshopTheme.line))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(selected.map {
            "\($0.title), \(ExampleLibrary.languageName($0.language))" + ($0.language == originalLanguage ? ", Original" : "")
        } ?? "")
        .popover(isPresented: $showingOptions, arrowEdge: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(editions) { edition in
                        Button {
                            selection = edition.language
                            showingOptions = false
                        } label: {
                            HStack {
                                editionText(edition)
                                Spacer(minLength: 8)
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selection == edition.language ? WorkshopTheme.soft : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection == edition.language ? .isSelected : [])
                    }
                }
                .padding(6)
            }
            .frame(width: 290, height: min(CGFloat(editions.count) * 49 + 12, 250))
            .background(WorkshopTheme.card)
            .onExitCommand { showingOptions = false }
        }
    }

    private func editionText(_ edition: ExampleEdition) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(edition.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .help(edition.title)
            Text(ExampleLibrary.languageName(edition.language) + (edition.language == originalLanguage ? ", Original" : ""))
                .font(.system(size: 11))
                .foregroundStyle(WorkshopTheme.muted)
        }
    }
}
