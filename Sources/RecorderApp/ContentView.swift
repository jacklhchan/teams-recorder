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
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 860, minHeight: 680)
    }

    private var selection: Binding<RecorderDestination> {
        Binding(
            get: { navigation.selection },
            set: { navigation.select($0, hasUnsavedChanges: false) }
        )
    }

    @ViewBuilder
    private var destinationContent: some View {
        switch navigation.selection {
        case .record:
            RecordDashboardView(model: model) {
                navigation.select(.settings, hasUnsavedChanges: false)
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
