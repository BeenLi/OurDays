import SwiftUI

/// Launch and foreground check for the DMG build, with a one-time alert per new
/// build. A no-op in every other build (`DirectDistribution.isEnabled`).
struct DirectDistributionUpdatePrompt: ViewModifier {
    let strings: ShareCalStrings
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var updater = DirectDistributionUpdater.shared
    @State private var isPresented = false

    func body(content: Content) -> some View {
        if DirectDistribution.isEnabled {
            content
                .task { await checkAndPrompt() }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task { await checkAndPrompt() }
                }
                .alert(
                    updater.availableUpdate.map { strings.updateAvailableTitle($0.version) } ?? "",
                    isPresented: $isPresented
                ) {
                    Button(strings.updateDownloadButton) {
                        if let url = updater.availableUpdate?.downloadURL { openURL(url) }
                    }
                    Button(strings.updateLaterButton, role: .cancel) {
                        updater.dismissPrompt()
                    }
                } message: {
                    Text(alertMessage)
                }
        } else {
            content
        }
    }

    private var alertMessage: String {
        guard let update = updater.availableUpdate else { return "" }
        let notes = DirectDistributionUpdatePolicy.notes(update, language: strings.language)
        return [notes, strings.updateAvailableHint].compactMap { $0 }.joined(separator: "\n\n")
    }

    private func checkAndPrompt() async {
        await updater.check()
        if updater.shouldPrompt { isPresented = true }
    }
}

/// The Settings row under Version: "Check for Updates", or the new version with a
/// download link. Only shown in the DMG build.
struct DirectDistributionUpdateRow: View {
    let strings: ShareCalStrings
    @State private var updater = DirectDistributionUpdater.shared
    @State private var didManualCheck = false

    var body: some View {
        if let update = updater.availableUpdate {
            Link(destination: update.downloadURL) {
                LabeledContent(strings.updateAvailableRow(update.version), value: strings.updateDownloadButton)
            }
        } else {
            Button {
                didManualCheck = true
                Task { await updater.check(force: true) }
            } label: {
                LabeledContent(strings.updateCheckButton, value: statusText)
            }
            .disabled(updater.isChecking)
        }
    }

    private var statusText: String {
        if updater.isChecking { return strings.updateChecking }
        guard didManualCheck else { return "" }
        return updater.lastSuccessfulCheck == nil ? strings.updateCheckFailed : strings.updateUpToDate
    }
}

extension View {
    func directDistributionUpdatePrompt(strings: ShareCalStrings) -> some View {
        modifier(DirectDistributionUpdatePrompt(strings: strings))
    }
}
