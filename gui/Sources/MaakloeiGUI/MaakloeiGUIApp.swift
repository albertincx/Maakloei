import AppKit
import SwiftUI

@main
struct MaakloeiGUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var engine = AgentEngine()
    @State private var proxyManager = ProxyServerManager.shared

    var body: some Scene {
        WindowGroup("Maakloei") {
            ContentView(engine: engine, proxyManager: proxyManager)
                .frame(minWidth: 720, minHeight: 520)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Chat") {
                    engine.clearChat()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Agent") {
                Button(proxyManager.state.isRunningOrStarting ? "Stop Server" : "Start Server") {
                    proxyManager.toggle(baseURL: engine.baseURL, apiKey: engine.apiKey) {
                        await engine.fetchModels()
                    }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Toggle(
                    "Run server on Start this app",
                    isOn: Binding(
                        get: { proxyManager.autoStart },
                        set: { proxyManager.autoStart = $0 }
                    )
                )

                Toggle(
                    "Full offline",
                    isOn: Binding(
                        get: { proxyManager.fullOffline },
                        set: { proxyManager.fullOffline = $0 }
                    )
                )

                Divider()

                Button("Stop Generation") {
                    engine.cancel()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!engine.isRunning)

                Button("Refresh Models") {
                    Task { await engine.fetchModels() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProxyServerManager.shared.stopSynchronously()
    }
}
