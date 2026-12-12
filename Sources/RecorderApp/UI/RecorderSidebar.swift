import SwiftUI

private struct RecorderColorSchemeContrastOverrideKey: EnvironmentKey {
    static let defaultValue: ColorSchemeContrast? = nil
}

extension EnvironmentValues {
    var recorderColorSchemeContrastOverride: ColorSchemeContrast? {
        get { self[RecorderColorSchemeContrastOverrideKey.self] }
        set { self[RecorderColorSchemeContrastOverrideKey.self] = newValue }
    }
}

struct RecorderSidebar: View {
    @Binding var selection: RecorderDestination
    let outputFolder: URL
    let storageWarning: String?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var motionOverride
    private var reduceMotion: Bool { motionOverride ?? systemReduceMotion }
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.recorderColorSchemeContrastOverride)
    private var contrastOverride

    private var contrast: ColorSchemeContrast {
        contrastOverride ?? colorSchemeContrast
    }

    var body: some View {
        VStack(spacing: 0) {
            brandHeader
                .background(
                    RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.sidebar.brand"
                    )
                )
            Divider().padding(.horizontal, 12)
            List(RecorderDestination.allCases, selection: $selection) { destination in
                Label {
                    Text(destination.title)
                        .fontWeight(selection == destination ? .semibold : .regular)
                } icon: {
                    Image(systemName: destination.systemImage)
                        .symbolVariant(selection == destination ? .fill : .none)
                        .imageScale(.large)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selection == destination)
                }
                    .padding(.vertical, 4)
                    .tag(destination)
                    .accessibilityIdentifier(
                        "recorder.navigation.\(destination.rawValue)"
                    )
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: "recorder.navigation.\(destination.rawValue)"
                        )
                    )
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            storageCard
                .background(
                    RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.sidebar.storage"
                    )
                )
        }
        .background(.bar)
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: RecorderVisualStyle
                    .contrastAppearance(for: contrast)
                    .accessibilityIdentifier
            )
        )
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: "recorder.workspace.sidebar"
            )
        )
        .accessibilityIdentifier("recorder.workspace.sidebar")
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(sidebarGradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Local Meeting Recorder")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let version {
                    Text(verbatim: version)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Version and build " + version)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
    }

    private var storageCard: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: storageWarning == nil ? "folder" : "exclamationmark.triangle")
                .foregroundStyle(storageWarning == nil ? Color.secondary : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Recording location").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: outputFolder.lastPathComponent)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let storageWarning {
                    Text(verbatim: storageWarning)
                        .font(.caption).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .recorderGlassSurface(.navigation)
        .overlay {
            RoundedRectangle(cornerRadius: RecorderGlassRole.navigation.cornerRadius, style: .continuous)
                .stroke(.separator.opacity(RecorderVisualStyle.hairlineOpacity(for: contrast)))
        }
        .padding(10)
        .help(outputFolder.path)
        .accessibilityElement(children: .combine)
    }

    private var sidebarGradient: some ShapeStyle {
        LinearGradient(
            stops: [
                .init(color: RecorderVisualStyle.sidebarGradientStops[0].color, location: 0),
                .init(color: RecorderVisualStyle.sidebarGradientStops[1].color, location: 0.5),
                .init(color: RecorderVisualStyle.sidebarGradientStops[2].color, location: 1)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var version: String? {
        let info = Bundle.main.infoDictionary
        return Self.versionLabel(executable: info?["CFBundleExecutable"] as? String,
                                 version: info?["CFBundleShortVersionString"] as? String,
                                 build: info?["CFBundleVersion"] as? String)
    }

    static func versionLabel(executable: String?, version: String?, build: String?) -> String? {
        guard executable == "LocalMeetingRecorder", let version, !version.isEmpty else { return nil }
        guard let build, !build.isEmpty else { return version }
        return version + " · " + build
    }
}
