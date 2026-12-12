import SwiftUI

struct ContentView: View {
    @ObservedObject private var model: AppModel
    @State private var navigation = RecorderNavigationState(selection: .record)
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    private let navigationOverride: Binding<RecorderNavigationState>?

    @MainActor
    init(
        model: AppModel,
        navigationOverride: Binding<RecorderNavigationState>? = nil
    ) {
        self.model = model
        self.navigationOverride = navigationOverride
    }

    var body: some View {
        RecorderWorkspaceContent(
            model: model,
            navigation: workspaceNavigation,
            columnVisibility: $columnVisibility
        )
    }

    private var workspaceNavigation: Binding<RecorderNavigationState> {
        navigationOverride ?? $navigation
    }
}

struct RecorderWorkspaceContent: View {
    @ObservedObject var model: AppModel
    @Binding var navigation: RecorderNavigationState
    @Binding var columnVisibility: NavigationSplitViewVisibility

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            RecorderSidebar(
                selection: selection,
                outputFolder: model.outputFolder,
                storageWarning: model.storageWarningMessage
            )
                .navigationSplitViewColumnWidth(
                    min: 185,
                    ideal: 232,
                    max: 278
                )
        } detail: {
            destinationContent
                .recorderPageChange(on: navigation.selection)
                .safeAreaInset(edge: .top, spacing: 0) { PostMeetingInbox(model: model) }
        }
        .onPreferenceChange(TranscriptDraftChangedKey.self) { changed in
            navigation.hasUnsavedTranscript = changed
        }
        .alert("Discard transcript changes?", isPresented: Binding(
            get: { navigation.pendingDestination != nil },
            set: { if !$0 { navigation.keepEditing() } }
        )) {
            Button("Keep Editing", role: .cancel) { navigation.keepEditing() }
            Button("Discard Changes", role: .destructive) { navigation.discardAndNavigate() }
        } message: {
            Text("Save your transcript before leaving Recordings to keep your edits.")
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 860, minHeight: 680)
    }

    private var selection: Binding<RecorderDestination> {
        Binding(
            get: { navigation.selection },
            set: { navigation.select($0) }
        )
    }

    @ViewBuilder
    private var destinationContent: some View {
        switch navigation.selection {
        case .record:
            RecordDashboardView(model: model) {
                navigation.select(.settings)
            }
        case .recordings:
            RecordingsLibraryView(model: model)
        case .health:
            RecordingHealthView(model: model)
        case .recovery:
            RecoveryCenterView(model: model)
        case .settings:
            RecorderSettingsView(model: model)
        }
    }
}
