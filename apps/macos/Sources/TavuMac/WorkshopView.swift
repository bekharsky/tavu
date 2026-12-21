import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum WorkshopLayout {
    static let windowWidth: CGFloat = 800
    static let minimumWidth: CGFloat = 720
    static let contentPadding: CGFloat = 24
    static let sectionSpacing: CGFloat = 20
    static let cardHeight: CGFloat = 244
    static let footerHeight: CGFloat = 56
    static let actionWidth: CGFloat = 176
    static let sourcePickerHeight: CGFloat = 30
    static let sourcePickerSpacing: CGFloat = 10
    static let windowHeight: CGFloat = 408

    static var fixedContentHeight: CGFloat {
        contentPadding * 2 + sourcePickerHeight + sourcePickerSpacing + cardHeight + sectionSpacing + footerHeight
    }
}

enum WorkshopTheme {
    static let ink = adaptive(0x17211f, 0xe3eee7)
    static let muted = adaptive(0x6e7d77, 0x9aada3)
    static let paper = adaptive(0xf5f6f2, 0x1a211d)
    static let card = adaptive(0xfffefa, 0x242e27)
    static let line = adaptive(0xdce3db, 0x3b4c40)
    static let soft = adaptive(0xe0f6e8, 0x273e30)
    static let wash = adaptive(0xf1faf4, 0x203428)
    static let green = Color(red: 0.40, green: 0.72, blue: 0.55)
    static let greenInk = adaptive(0x315c46, 0xb4ddc1)
    static let button = adaptive(0x315c46, 0x426d53)
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                red: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255,
                alpha: 1
            )
        })
    }
}

struct WorkshopView: View {
    static let windowTitle = "Tavu — Parallel Book Creator"

    @Bindable var model: WorkshopModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingSettings = false
    @State private var showingWarning = false
    @State private var useLibrary = false
    @State private var exampleSelection = ExampleLibrarySelection()
    @State private var showingKeyboardFocus = false
    @State private var inputEventMonitor: Any?
    @State private var titlebarInteraction = WorkshopTitlebarInteraction()

    var body: some View {
        VStack(spacing: WorkshopLayout.sectionSpacing) {
            inputArea
            footer
        }
        .padding(WorkshopLayout.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(WorkshopTheme.paper)
        .foregroundStyle(WorkshopTheme.ink)
        .tint(WorkshopTheme.button)
        .navigationTitle(Self.windowTitle)
        .toolbarBackground(WorkshopTheme.paper, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .toolbar {
            // Dictionaries can join these native toolbar actions when available.
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    settingsButton
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    settingsButton
                }
            }
        }
        .focusEffectDisabled(!showingKeyboardFocus)
        #if TAVU_STORE
        .task { await model.access.start() }
        .sheet(isPresented: $model.showingPurchase) {
            FullAccessSheet(access: model.access)
        }
        .alert("Free version", isPresented: $model.showingFreeNotice) {
            Button("Continue") { model.run() }
            Button("Unlock Full Books…") { model.showingPurchase = true }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Only the first 3,000 words of the original and the corresponding translation will be converted. Unlock Tavu Full to convert entire books.")
        }
        #endif
        .onAppear(perform: observeInputMethod)
        .onDisappear {
            if let inputEventMonitor { NSEvent.removeMonitor(inputEventMonitor) }
            inputEventMonitor = nil
        }
        .onChange(of: model.running) { _, running in
            if running { showingSettings = false }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.running)
    }

    private var settingsButton: some View {
        Button {
            showingSettings.toggle()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 16, weight: .medium))
                .frame(width: 26, height: 26)
        }
        .settingsGlassStyle()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .background(TitlebarControlAnchor(interaction: titlebarInteraction))
        .disabled(model.running)
        .focusEffectDisabled(!showingKeyboardFocus)
        .keyboardShortcut(",", modifiers: .command)
        .accessibilityLabel("Settings")
        .help("Settings — applies to the next EPUB")
        .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
            BookSettingsPopover(options: model.options, save: { updated in
                try model.saveOptions(updated)
            }, close: { showingSettings = false })
                .focusEffectDisabled(!showingKeyboardFocus)
        }
    }

    private func observeInputMethod() {
        guard inputEventMonitor == nil else { return }
        let focusVisibility = $showingKeyboardFocus
        let titlebarInteraction = titlebarInteraction
        // Keep keyboard navigation intact, but hide its focus ring after a mouse
        // click or on initial launch. This also covers the settings popover.
        inputEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            let keyboardFocus = event.type == .keyDown
            if focusVisibility.wrappedValue != keyboardFocus {
                focusVisibility.wrappedValue = keyboardFocus
            }
            if titlebarInteraction.beginDrag(with: event) { return nil }
            return event
        }
    }

    @ViewBuilder private var inputArea: some View {
        if model.running {
            WorkingBooksCard(
                progress: model.progress,
                status: model.status,
                startedAt: model.startedAt ?? .now,
                cancelling: model.cancelRequested,
                completion: model.completion,
                settled: model.presentingSavePanel
            )
            .frame(maxWidth: .infinity, minHeight: WorkshopLayout.cardHeight, maxHeight: .infinity)
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
        } else {
            VStack(spacing: WorkshopLayout.sourcePickerSpacing) {
                Picker("Book source", selection: Binding(
                    get: { useLibrary },
                    set: { value in
                        guard value != useLibrary else { return }
                        model.removeInput(at: 0)
                        model.removeInput(at: 1)
                        useLibrary = value
                    }
                )) {
                    Text("Choose files").tag(false)
                    Text("Examples").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 290, minHeight: WorkshopLayout.sourcePickerHeight)

                if useLibrary {
                    ExampleLibraryView(selection: $exampleSelection) { source, translation in
                        model.useExampleEditions(source: source, translation: translation)
                    }
                } else {
                    HStack(spacing: WorkshopLayout.sectionSpacing) {
                        dropZone(title: "Edition", index: 0)
                        dropZone(title: "Translation", index: 1)
                    }
                    .overlay {
                        if model.inputs.contains(where: { $0 != nil }) {
                            Button(action: model.swapEditions) {
                                Image(systemName: "arrow.left.arrow.right")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(WorkshopTheme.greenInk)
                                    .frame(width: 34, height: 34)
                                    .background(WorkshopTheme.card, in: Circle())
                                    .overlay(Circle().strokeBorder(WorkshopTheme.line))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Swap editions")
                            .help("Swap original and translation")
                        }
                    }
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
        }
    }

    private func dropZone(title: String, index: Int) -> some View {
        FileDropZone(
            title: title,
            file: model.input(at: index),
            choose: { model.chooseFile(for: index) },
            accept: { model.accept($0, at: index) }
        )
    }

    private var footer: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(WorkshopTheme.line)
                    Capsule().fill(WorkshopTheme.green)
                        .frame(width: geometry.size.width * model.progress)
                }
            }
            .frame(height: 3)
            .opacity(model.running ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: model.progress)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Book generation progress")
            .accessibilityValue("\(Int(model.progress * 100)) percent")
            .accessibilityHidden(!model.running)

            HStack(spacing: 16) {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .help(error)
                }
                if !model.running, let warning = model.warning {
                    Button { showingWarning = true } label: {
                        Label("Alignment warning", systemImage: "exclamationmark.triangle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                    .font(.system(size: 12))
                    .alert("Alignment warning", isPresented: $showingWarning) {
                        Button("OK", role: .cancel) { }
                    } message: { Text(warning) }
                }
                Spacer(minLength: 0)

                if model.canSave {
                    Button(action: model.requestRun) {
                        Label("Make again", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button, subdued: true))
                    .frame(width: 128)
                    .disabled(!model.canRun)
                    .keyboardShortcut("r", modifiers: .command)
                    Button(action: model.savePreparedBook) {
                        Label("Save EPUB…", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button))
                    .frame(width: WorkshopLayout.actionWidth)
                    .keyboardShortcut("s", modifiers: .command)
                } else if !model.running && model.resultURL != nil {
                    HStack(spacing: 8) {
                        Button(action: model.requestRun) {
                            Label("Make again", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button, subdued: true))
                        .frame(width: 128)
                        .disabled(!model.canRun)
                        .keyboardShortcut("r", modifiers: .command)
                        .help("Create another EPUB with these books and the current settings")

                        Button(action: model.revealResult) {
                            Label("Show in Finder", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button))
                        .frame(width: WorkshopLayout.actionWidth)
                    }
                } else {
                    Button(action: model.running ? model.cancel : model.requestRun) {
                        HStack(spacing: 7) {
                            Text(model.cancelRequested ? "Cancelling…" : (model.presentingSavePanel ? "Save EPUB…" : (model.running ? "Cancel" : "Create EPUB")))
                            if model.cancelRequested {
                                ProgressView().controlSize(.small).tint(WorkshopTheme.greenInk)
                            } else if !model.running {
                                Image(systemName: "arrow.right")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button, subdued: model.running))
                    .disabled(model.presentingSavePanel || model.cancelRequested || (!model.running && !model.canRun))
                    .frame(width: WorkshopLayout.actionWidth)
                }
            }
            .frame(height: 38)
        }
        .frame(height: WorkshopLayout.footerHeight)
    }

}

private extension View {
    @ViewBuilder func settingsGlassStyle() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}

/// Hand titlebar mouse-down events to the window server before SwiftUI's
/// toolbar background can consume them. The content and controls pass through.
private final class WorkshopTitlebarInteraction {
    private let controls = NSHashTable<NSView>.weakObjects()

    func register(_ view: NSView) {
        controls.add(view)
        view.window?.isMovable = true
    }

    func beginDrag(with event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1,
              let window = event.window,
              window.styleMask.contains(.titled),
              !window.styleMask.contains(.fullScreen) else { return false }

        // Anchor to this workshop's actual toolbar. File panels and popovers
        // have their own windows and must keep their native event handling.
        let windowControls = controls.allObjects.filter { $0.window === window }
        guard !windowControls.isEmpty else { return false }

        let point = event.locationInWindow
        guard point.y >= window.contentLayoutRect.maxY,
              point.y < window.frame.height - 3,
              point.x > 6, point.x < window.frame.width - 6 else { return false }

        for view in windowControls {
            if view.bounds.insetBy(dx: -4, dy: -4).contains(view.convert(point, from: nil)) {
                return false
            }
        }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), !button.isHidden,
               button.bounds.insetBy(dx: -4, dy: -4).contains(button.convert(point, from: nil)) {
                return false
            }
        }

        // Preserve native double-click behavior by handling only single clicks.
        window.isMovable = true
        window.performDrag(with: event)
        return true
    }
}

/// Measures a toolbar control without adding a hit target over it. Additional
/// toolbar actions can use the same anchor when dictionaries are introduced.
private struct TitlebarControlAnchor: NSViewRepresentable {
    let interaction: WorkshopTitlebarInteraction

    func makeNSView(context: Context) -> AnchorView {
        AnchorView(interaction: interaction)
    }

    func updateNSView(_ view: AnchorView, context: Context) { }

    final class AnchorView: NSView {
        private let interaction: WorkshopTitlebarInteraction

        init(interaction: WorkshopTitlebarInteraction) {
            self.interaction = interaction
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { interaction.register(self) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct BookSettingsPopover: View {
    @State private var options: ParallelBookOptions
    @State private var saveError: String?
    let save: (ParallelBookOptions) throws -> Void
    let close: () -> Void

    init(options: ParallelBookOptions, save: @escaping (ParallelBookOptions) throws -> Void, close: @escaping () -> Void) {
        _options = State(initialValue: options)
        self.save = save
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("EPUB appearance")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(WorkshopTheme.muted)
                .accessibilityLabel("Close settings")
            }

            section("Paragraph length", detail: options.readingBlocks.detail) {
                AppearanceSegments(
                    label: "Paragraph length", selection: $options.readingBlocks,
                    values: ParallelBookOptions.ReadingBlocks.allCases, title: { $0.title }
                )
            }

            section("Font size", detail: "\(options.fontSize.percentage)% of your reader’s text size.") {
                AppearanceSegments(
                    label: "Font size", selection: $options.fontSize,
                    values: ParallelBookOptions.FontSize.allCases, title: { $0.title }
                )
            }

            section("Layout", detail: options.layout.detail) {
                AppearanceSegments(
                    label: "Layout", selection: Binding(
                        get: { options.layout },
                        set: { layout in
                            guard options.layout != layout else { return }
                            var updated = options
                            updated.layout = layout
                            updated.translationStyle = layout == .table ? .equal : .subtle
                            options = updated
                        }
                    ),
                    values: ParallelBookOptions.Layout.allCases, title: { $0.title }
                )
            }

            section("Translation style", detail: options.translationStyle.detail) {
                AppearanceSegments(
                    label: "Translation style", selection: $options.translationStyle,
                    values: ParallelBookOptions.TranslationStyle.allCases, title: { $0.title }
                )
            }

            if let saveError {
                Text(saveError)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .accessibilityLabel("Settings error: " + saveError)
            }
            Divider()
            HStack {
                Button("Use defaults") { options = .init(); saveError = nil }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .disabled(options == .init())
                Spacer()
                Button("Save") {
                    do { try save(options); close() }
                    catch { saveError = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
        .foregroundStyle(WorkshopTheme.ink)
        .background(WorkshopTheme.card)
        .presentationBackground(WorkshopTheme.card)
        .tint(WorkshopTheme.button)
        .onChange(of: options) { _, updated in
            do { try save(updated); saveError = nil }
            catch { saveError = error.localizedDescription }
        }
    }

    private func section<Content: View>(
        _ title: String, detail: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
            content()
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(WorkshopTheme.ink.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AppearanceSegments<Value: Hashable & Identifiable>: View {
    let label: String
    @Binding var selection: Value
    let values: [Value]
    let title: (Value) -> String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values) { value in
                Button { selection = value } label: {
                    Text(title(value))
                        .font(.system(size: 12, weight: selection == value ? .semibold : .regular))
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .foregroundStyle(selection == value ? Color.white : WorkshopTheme.ink)
                        .background {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(selection == value ? WorkshopTheme.button : Color.clear)
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(WorkshopTheme.line, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(values) { value in Text(title(value)).tag(value) }
            }
            .pickerStyle(.segmented)
        }
    }
}

private struct WorkingBooksCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let status: String
    let startedAt: Date
    let cancelling: Bool
    let completion: BookCompletion?
    let settled: Bool

    private var heading: String {
        if cancelling { return "Stopping\nsafely…" }
        if completion != nil { return "Ready to read\ntogether." }
        switch progress {
        case ..<0.34: return "Opening both\neditions…"
        case ..<0.82: return "Reading both\neditions…"
        case ..<0.90: return "Matching\npassages…"
        default: return "Binding your\nparallel book…"
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 11) {
                    Text(heading)
                        .font(.system(size: 30, weight: .bold))
                        .tracking(-1.3)
                        .lineSpacing(-3)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(WorkshopTheme.muted)
                        .lineLimit(2)
                        .frame(height: 30, alignment: .topLeading)
                }
                .frame(width: 218, alignment: .leading)

                BookBinding(startedAt: startedAt, paused: cancelling, completion: completion, settled: settled)
                    .frame(maxWidth: .infinity)
                    .frame(height: 174)
                    .accessibilityHidden(true)
            }
            .frame(maxHeight: .infinity)

            HStack(spacing: 12) {
                Spacer()
                Text("\(Int(progress * 100))%")
                    .monospacedDigit()
                Rectangle().fill(WorkshopTheme.greenInk.opacity(0.25))
                    .frame(width: 1, height: 10)
                if let completion {
                    elapsedTime(at: completion.startedAt)
                } else {
                    TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                        elapsedTime(at: timeline.date)
                    }
                }
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(WorkshopTheme.greenInk)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(LinearGradient(
                    colors: [WorkshopTheme.card, WorkshopTheme.soft],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .clipShape(RoundedRectangle(cornerRadius: 20))
        }
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(WorkshopTheme.line, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: completion)
    }

    private func elapsedTime(at date: Date) -> some View {
        let seconds = max(0, Int(date.timeIntervalSince(startedAt)))
        return Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
            .monospacedDigit()
    }
}

private struct FileDropZone: View {
    let title: String
    let file: URL?
    let choose: () -> Void
    let accept: (URL) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(WorkshopTheme.soft).frame(width: 48, height: 48)
                Image(systemName: file == nil ? "arrow.down.doc" : "doc.fill")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(WorkshopTheme.greenInk)
            }
            VStack(spacing: 8) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(file?.lastPathComponent ?? "Drop an EPUB here")
                    .font(.system(size: 12))
                    .foregroundStyle(WorkshopTheme.muted)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .help(file?.lastPathComponent ?? "Drop an EPUB here or choose a file")
            }
            Button(file == nil ? "Choose EPUB" : "Replace", action: choose)
                .buttonStyle(FileActionButtonStyle())
                .frame(height: 30)
        }
        .padding(WorkshopLayout.contentPadding)
        .frame(maxWidth: .infinity, minHeight: WorkshopLayout.cardHeight, maxHeight: .infinity)
        .background(
            targeted ? WorkshopTheme.soft : WorkshopTheme.card,
            in: RoundedRectangle(cornerRadius: 20)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(targeted ? WorkshopTheme.green : WorkshopTheme.line, style: StrokeStyle(lineWidth: 1, dash: file == nil ? [5, 4] : []))
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            Task {
                if let data = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    await MainActor.run { accept(url) }
                }
            }
            return true
        }
    }
}

private struct FileActionButtonStyle: ButtonStyle {
    var quiet = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: quiet ? .regular : .medium))
            .foregroundStyle(quiet ? WorkshopTheme.muted : WorkshopTheme.greenInk)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                quiet ? Color.clear : WorkshopTheme.wash.opacity(configuration.isPressed ? 0.6 : 1),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct PrimaryActionButtonStyle: ButtonStyle {
    let color: Color
    var subdued = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(subdued ? WorkshopTheme.greenInk : .white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(
                subdued ? WorkshopTheme.card.opacity(configuration.isPressed ? 0.65 : 1) : color.opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.32),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(subdued ? WorkshopTheme.line : .clear, lineWidth: 1))
            .shadow(color: isEnabled && !subdued ? color.opacity(0.12) : .clear, radius: 5, y: 2)
    }
}

#if TAVU_STORE
private struct FullAccessSheet: View {
    let access: FullAccess
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "book.pages")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(WorkshopTheme.greenInk)
                .frame(width: 64, height: 64)
                .background(WorkshopTheme.soft, in: Circle())
            Text(access.unlocked ? "Tavu Full is unlocked" : "Unlock full books")
                .font(.system(size: 24, weight: .bold))
            Text(access.unlocked
                 ? "You can now export full books of any length."
                 : "Export unlimited bilingual EPUBs of any length. One purchase, no subscription.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let message = access.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(WorkshopTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !access.unlocked {
                Button {
                    Task {
                        if access.price == nil { await access.loadPrice() }
                        else { await access.purchase() }
                    }
                } label: {
                    HStack {
                        if access.busy { ProgressView().controlSize(.small) }
                        else { Text(access.price.map { "Buy Tavu Full · \($0)" } ?? "Retry App Store") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle(color: WorkshopTheme.button))
                .disabled(access.busy)
                Button("Restore Purchases") { Task { await access.restore() } }
                    .buttonStyle(.link)
                    .disabled(access.busy)
            }
            Button(access.unlocked ? "Done" : "Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(28)
        .frame(width: 376)
        .foregroundStyle(WorkshopTheme.ink)
        .background(WorkshopTheme.paper)
        .task { await access.loadPrice() }
    }
}

#endif
