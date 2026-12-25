import ServiceManagement
import SwiftUI

@main
struct ClaudeMeterApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// A gauge and the highest 5-hour or weekly percent among the accounts with live sessions, `–` when none of them has
/// numbers from the last 30 minutes, no text without live sessions. "!" when no account has room or all run out within
/// a day. Drawn as an image, because a menu bar label drops SwiftUI colors: a template that macOS tints, orange from
/// 80 %, red from 95 %.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let inUse = model.standings.filter { $0.sessions > 0 }
        let percent = inUse.filter(\.isFresh).flatMap { [$0.limit(.fiveHours).percent, $0.limit(.week).percent] }.max()
        let isAlert = !model.isWaiting && model.next.isEmpty || model.pool?.runsOut ?? .infinity < 86400
        let text = (inUse.isEmpty ? "" : percent.map(percentText) ?? "–") + (isAlert ? "!" : "")
        Image(nsImage: Self.render(percent: percent ?? 0, text: text)).accessibilityLabel("Claude usage " + text)
    }

    /// The image holds a 1x and a 2x bitmap; AppKit picks the one for each screen.
    static func render(percent: Double, text: String) -> NSImage {
        let step = [0, 33, 50, 67, 100].min { abs($0 - percent) < abs($1 - percent) } ?? 0
        let color = warningColor(percent)
        let label = HStack(spacing: 4) {
            Image(systemName: "gauge.with.dots.needle.\(Int(step))percent").font(.system(size: 14))
            if !text.isEmpty { Text(text).font(.system(size: 13).monospacedDigit()) }
        }
        let renderer = ImageRenderer(content: label.foregroundStyle(color ?? .black).fixedSize().padding(.vertical, 2))
        let image = NSImage()
        for scale in [1.0, 2.0] {
            renderer.scale = scale
            guard let bitmap = renderer.cgImage.map(NSBitmapImageRep.init(cgImage:)) else { continue }
            bitmap.size = NSSize(width: Double(bitmap.pixelsWide) / scale, height: Double(bitmap.pixelsHigh) / scale)
            image.addRepresentation(bitmap)
            image.size = bitmap.size
        }
        image.isTemplate = color == nil
        return image
    }
}

struct SettingsMenu: View {
    let model: AppModel
    @Binding var opensAtLogin: Bool

    var body: some View {
        Menu {
            Button("Add Account…", action: model.addAccount)
            Menu("Accounts") {
                ForEach(model.accounts) { account in
                    Menu(account.name) { AccountActions(model: model, account: account) }
                }
            }
            Toggle("Open at Login", isOn: Binding(get: { opensAtLogin }, set: { setOpensAtLogin($0) }))
        } label: {
            Label("Settings…", systemImage: "gearshape")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().foregroundStyle(.secondary)
    }

    private func setOpensAtLogin(_ on: Bool) {
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch {
            model.show(error)
        }
        // macOS can ask the user to approve the login item first.
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// The menu of one account, in the settings menu and on a right-click of its section.
struct AccountActions: View {
    let model: AppModel
    let account: Account

    var body: some View {
        Button("Copy “cl \(account.folder)”") { copy("cl " + account.folder) }
        Button("Sign In…") { model.signIn(account) }
        Button("Rename…") { model.rename(account) }
        Button("Move to Top") { model.moveToTop(account) }
        Button("Show Folder in Finder") { NSWorkspace.shared.open(URL(filePath: account.configDir)) }
    }
}

func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
