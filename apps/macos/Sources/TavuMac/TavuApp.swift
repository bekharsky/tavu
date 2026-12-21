import SwiftUI

@main
struct TavuApp: App {
    @State private var model = WorkshopModel()

    var body: some Scene {
        WindowGroup(WorkshopView.windowTitle) {
            WorkshopView(model: model)
                .frame(minWidth: WorkshopLayout.minimumWidth, minHeight: WorkshopLayout.windowHeight)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .defaultSize(width: WorkshopLayout.windowWidth, height: WorkshopLayout.windowHeight)
        .commands {
            CommandGroup(replacing: .newItem) { }
            CommandGroup(replacing: .help) {
                Link("Tavu Support", destination: URL(string: "https://bekharsky.github.io/tavu-site/#support")!)
                Link("Privacy Policy", destination: URL(string: "https://bekharsky.github.io/tavu-site/privacy/")!)
            }
            #if TAVU_STORE
            CommandGroup(after: .appInfo) {
                Button(model.access.unlocked ? "Tavu Full" : "Unlock Full Books…") {
                    model.showingPurchase = true
                }
                .disabled(model.running)
                Button("Restore Purchases…") {
                    model.showingPurchase = true
                    Task { await model.access.restore() }
                }
                .disabled(model.running || model.access.busy)
            }
            #endif
        }
    }
}
