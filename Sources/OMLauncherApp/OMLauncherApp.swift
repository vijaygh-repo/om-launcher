import SwiftUI
import AppKit
import Darwin
import OMLauncherCore

@main
enum OMLauncherEntrypoint {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--export-iconset"), idx + 1 < args.count {
            let outputDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            do {
                try AppIconRenderer.exportIconset(to: outputDir)
                exit(0)
            } catch {
                fputs("Failed to export iconset: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        // Ignore SIGHUP so closing a launching terminal does not terminate the GUI process.
        signal(SIGHUP, SIG_IGN)
        OMLauncherApp.main()
    }
}

final class OMLauncherAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.applicationIconImage = AppIconRenderer.makeNSImage(pixelSize: 512)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

struct OMLauncherApp: App {
    @NSApplicationDelegateAdaptor(OMLauncherAppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup("MongoDB Ops Manager Launcher") {
            MainWindowView(store: store)
                .frame(minWidth: 1080, minHeight: 700)
                .task {
                    await store.bootstrapInitialLoad()
                }
        }
        .defaultSize(width: 1220, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Provision Ops Manager Instance...") {
                    store.isProvisioningSheetPresented = true
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
            CommandMenu("Fleet") {
                Button("Refresh Owned Instances") {
                    Task { await store.refreshOwnedInstances() }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Refresh Ops Manager Release Catalog") {
                    Task { await store.refreshReleasesFromMongoDB() }
                }
            }
        }

        Settings {
            SettingsKeyVaultView(store: store)
                .frame(width: 660, height: 560)
        }
    }
}
