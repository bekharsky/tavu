import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum WorkshopOperation: String, CaseIterable, Identifiable, Sendable {
    // PDF and FB2 conversion stay implemented but are intentionally hidden from the workshop UI for now.
    case bilingual = "Bilingual EPUB"
    case pdf = "PDF to EPUB"
    case fb2 = "FB2 to EPUB"

    var id: String { rawValue }
    var inputCount: Int { self == .bilingual ? 2 : 1 }
}

@MainActor @Observable
final class WorkshopModel {
    var operation: WorkshopOperation = .bilingual { didSet { inputs = Array(repeating: nil, count: operation.inputCount); resetResult(); status = "Select files" } }
    var inputs: [URL?] = [nil, nil]
    private(set) var options = ParallelBookOptions.load()

    func saveOptions(_ updated: ParallelBookOptions) throws {
        try updated.store()
        guard options != updated else { return }
        options = updated
        if !running, pendingOutput != nil { resetResult() }
    }
    var status = "Select files"
    var progress = 0.0
    var running = false
    private(set) var cancelRequested = false
    private(set) var startedAt: Date?
    private(set) var completion: BookCompletion?
    private(set) var presentingSavePanel = false
    var resultURL: URL?
    var error: String?
    var warning: String?
    private let chooseDestination: @MainActor (String) -> URL?
    #if TAVU_STORE
    let access = FullAccess()
    var showingPurchase = false
    var showingFreeNotice = false
    private var previewOnly: Bool { operation == .bilingual && !access.unlocked }
    #else
    private var previewOnly: Bool { false }
    #endif
    private var pendingOutput: PreparedOutput?
    var canSave: Bool { pendingOutput != nil && !running }
    private var conversionTask: Task<Void, Never>?
    private var activeRunID: UUID?
    private var acceptsProgress = false

    init(chooseDestination: (@MainActor (String) -> URL?)? = nil) {
        self.chooseDestination = chooseDestination ?? Self.showSavePanel
    }

    var canRun: Bool {
        inputs.count == operation.inputCount && inputs.allSatisfy { $0 != nil } && !running
    }

    func input(at index: Int) -> URL? {
        inputs.indices.contains(index) ? inputs[index] : nil
    }

    func chooseFile(for index: Int) {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = allowedTypes
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        accept(url, at: index)
    }

    func accept(_ url: URL, at index: Int) {
        guard !running else { return }
        guard inputs.indices.contains(index), allowedExtensions.contains(url.pathExtension.lowercased()) else {
            error = "Choose a \(allowedExtensions.first?.uppercased() ?? "supported") file."
            return
        }
        if operation == .bilingual, let other = inputs[1 - index],
           Self.sameFile(url, other) {
            error = "Choose a different EPUB for each edition."
            return
        }
        inputs[index] = url
        resetResult()
        status = inputs.allSatisfy { $0 != nil } ? "Ready" : "Select files"
    }

    func useExampleEditions(source: URL, translation: URL) {
        guard !running, operation == .bilingual else { return }
        guard source != translation,
              FileManager.default.fileExists(atPath: source.path),
              FileManager.default.fileExists(atPath: translation.path) else {
            inputs = [nil, nil]
            resetResult()
            error = "An example edition is unavailable."
            return
        }
        guard inputs != [source, translation] else { return }
        inputs = [source, translation]
        resetResult()
        status = "Ready"
    }

    private static func sameFile(_ first: URL, _ second: URL) -> Bool {
        if first.standardizedFileURL == second.standardizedFileURL { return true }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let lhs = try? first.resourceValues(forKeys: keys).fileResourceIdentifier,
              let rhs = try? second.resourceValues(forKeys: keys).fileResourceIdentifier else { return false }
        return lhs.isEqual(rhs)
    }

    func swapEditions() {
        guard operation == .bilingual, !running, inputs.contains(where: { $0 != nil }) else { return }
        inputs.swapAt(0, 1)
        resetResult()
        status = canRun ? "Ready" : "Select files"
    }

    func removeInput(at index: Int) {
        guard !running else { return }
        guard inputs.indices.contains(index) else { return }
        inputs[index] = nil
        resetResult()
        status = "Select files"
    }

    func requestRun() {
        guard canRun else { return }
        #if TAVU_STORE
        if previewOnly { showingFreeNotice = true; return }
        #endif
        run()
    }

    func run() {
        guard canRun else { return }
        pendingOutput = nil
        let runID = UUID()
        activeRunID = runID
        acceptsProgress = true
        startedAt = .now
        completion = nil
        presentingSavePanel = false
        running = true
        cancelRequested = false
        error = nil
        warning = nil
        resultURL = nil
        progress = 0.02
        status = "Preparing…"
        let selectedOperation = operation
        let selectedInputs = inputs.compactMap { $0 }
        let selectedOptions = options
        let limitToFreeWords = previewOnly
        let scopedInputs = selectedInputs.filter { $0.startAccessingSecurityScopedResource() }
        conversionTask?.cancel()
        conversionTask = Task { [weak self] in
            defer { scopedInputs.forEach { $0.stopAccessingSecurityScopedResource() } }
            guard let self else { return }
            let progressTarget = WorkshopProgressTarget(self)
            let worker = Task.detached(priority: .userInitiated) {
                let report: @Sendable (Double, String) -> Void = { value, message in
                    Task { @MainActor in
                        progressTarget.report(runID: runID, value: value, message: message)
                    }
                }
                let output = try await Self.convert(operation: selectedOperation, inputs: selectedInputs, options: selectedOptions, limitToFreeWords: limitToFreeWords, progress: report)
                try Task.checkCancellation()
                report(0.94, "Checking EPUB…")
                try NativeEPUBValidator.validate(output.data)
                try Task.checkCancellation()
                return output
            }
            do {
                let output = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard activeRunID == runID else { return }
                acceptsProgress = false
                warning = output.warning
                progress = 1
                let completion = BookCompletion(
                    startedAt: .now,
                    reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                )
                self.completion = completion
                status = "Your parallel book is ready."
                try await Task.sleep(for: .seconds(completion.presentationDelay))
                try Task.checkCancellation()
                guard activeRunID == runID else { return }
                pendingOutput = output
                savePreparedBook()
            } catch is CancellationError {
                guard activeRunID == runID else { return }
                self.progress = 0
                self.status = "Cancelled"
            } catch {
                guard activeRunID == runID else { return }
                self.error = error.localizedDescription
                self.progress = 0
                self.status = "Failed"
            }
            guard activeRunID == runID else { return }
            self.running = false
            self.acceptsProgress = false
            self.cancelRequested = false
            self.completion = nil
            self.presentingSavePanel = false
            self.activeRunID = nil
            self.conversionTask = nil
        }
    }

    func cancel() {
        guard running, !cancelRequested, !presentingSavePanel else { return }
        cancelRequested = true
        status = "Cancelling…"
        conversionTask?.cancel()
    }

    fileprivate func reportProgress(runID: UUID, value: Double, message: String) {
        guard activeRunID == runID, running, acceptsProgress, !cancelRequested, value.isFinite, value >= progress else { return }
        progress = max(progress, min(1, max(0, value)))
        status = message
    }

    func savePreparedBook() {
        guard let output = pendingOutput, let input = input(at: 0), !presentingSavePanel else { return }
        presentingSavePanel = true
        defer { presentingSavePanel = false }
        error = nil
        status = "Choose where to save your EPUB."
        do {
            let name = outputName(for: input)
            guard let saved = try save(data: output.data, suggestedName: name) else {
                status = "Save cancelled"
                return
            }
            resultURL = saved
            pendingOutput = nil
            status = "Done"
        } catch {
            self.error = error.localizedDescription
            status = "Save failed"
        }
    }

    func revealResult() {
        if let resultURL { NSWorkspace.shared.activateFileViewerSelecting([resultURL]) }
    }

    private var allowedExtensions: Set<String> {
        switch operation {
        case .bilingual: ["epub"]
        case .pdf: ["pdf"]
        case .fb2: ["fb2"]
        }
    }

    private var allowedTypes: [UTType] {
        allowedExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    private func outputName(for input: URL) -> String {
        let stem = input.deletingPathExtension().lastPathComponent
        return operation == .bilingual ? "\(stem)-bilingual.epub" : "\(stem).epub"
    }

    private static func showSavePanel(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "epub")!]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func save(data: Data, suggestedName: String) throws -> URL? {
        guard let url = chooseDestination(suggestedName) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard !inputs.compactMap({ $0 }).contains(where: { Self.sameFile(url, $0) }) else {
            throw NSError(domain: "Tavu", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Choose a new filename to keep both source books intact."
            ])
        }
        try data.write(to: url, options: .atomic)
        return url
    }

    private func resetResult() {
        pendingOutput = nil
        resultURL = nil
        error = nil
        warning = nil
        progress = 0
    }

    private struct PreparedOutput: Sendable {
        var data: Data
        var warning: String?
    }

    nonisolated private static func convert(
        operation: WorkshopOperation,
        inputs: [URL],
        options: ParallelBookOptions,
        limitToFreeWords: Bool,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedOutput {
        switch operation {
        case .pdf:
            progress(0.02, "Processing PDF…")
            let data = try await NativePDFConverter().convert(url: inputs[0], progress: progress)
            return .init(data: data, warning: nil)
        case .fb2:
            progress(0.08, "Processing FB2…")
            try Task.checkCancellation()
            let data = try NativeFB2Converter().convert(url: inputs[0])
            try Task.checkCancellation()
            return .init(data: data, warning: nil)
        case .bilingual:
            progress(0.02, "Preparing books…")
            let output = try await NativeBilingualConverter(options: options).convertWithReport(
                sourceURL: inputs[0], translationURL: inputs[1], limitToFreeWords: limitToFreeWords, progress: progress
            )
            return .init(data: output.data, warning: output.report.userFacingWarning)
        }
    }

}

@MainActor private final class WorkshopProgressTarget {
    private weak var model: WorkshopModel?

    init(_ model: WorkshopModel) {
        self.model = model
    }

    func report(runID: UUID, value: Double, message: String) {
        model?.reportProgress(runID: runID, value: value, message: message)
    }
}
