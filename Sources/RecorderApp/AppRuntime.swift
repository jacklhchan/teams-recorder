import Combine
import Foundation

@MainActor
protocol RecorderControlServerRunning: AnyObject {
    func start() throws
    func stop()
}

@MainActor
final class AppRuntime {
    let model: AppModel
    private let recordingController: RecordingControllerCoordinator
    private let countdownPanel: any TeamsAutoMeetingCountdownPresenting
    private let silencePanel = RecordingSilenceReminderPanel()
    private let playbackWindow: any PlaybackWindowPresenting
    private var windowObservations: Set<AnyCancellable> = []
    private var isShutdown = false
    private let controlServerRuntime: any RecorderControlServerRunning
    private var isControlServerRunning = false

    init(
        model: AppModel? = nil,
        recordingControllerFactory:
            (any RecordingControllerPresenterFactory)? = nil,
        autoMeetingPanelFactory: any TeamsAutoMeetingCountdownPresenterFactory =
            TeamsAutoMeetingCountdownPanelFactory(),
        playbackWindowPresenterFactory: any PlaybackWindowPresenterFactory =
            PlaybackWindowControllerFactory(),
        controlServerRuntimeFactory:
            ((AppModel) -> any RecorderControlServerRunning)? = nil
    ) {
        let model = model ?? AppModel()
        self.model = model
        recordingController = RecordingControllerCoordinator(
            model: model,
            presenterFactory: recordingControllerFactory
                ?? RecordingControllerPanelPresenterFactory()
        )
        countdownPanel = autoMeetingPanelFactory.makePresenter()
        playbackWindow = playbackWindowPresenterFactory.makePresenter()
        controlServerRuntime = controlServerRuntimeFactory?(model)
            ?? RecorderControlServerRuntime(
                model: model,
                bundleIdentifier: Bundle.main.bundleIdentifier
                    ?? "local.meeting.recorder"
            )
        model.localRecorderControlPolicy.onChange = { [weak self] _ in
            self?.reconcileControlServer()
        }
        observeAuxiliaryWindows()
        reconcileControlServer()
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        windowObservations.removeAll()
        countdownPanel.dismiss()
        silencePanel.dismiss()
        model.isSilenceReminderVisible = nil
        playbackWindow.dismiss()
        model.localRecorderControlPolicy.onChange = nil
        stopControlServerIfNeeded()
        recordingController.shutdown()
        model.shutdown()
    }

    private func observeAuxiliaryWindows() {
        model.$teamsAutoMeetingState
            .map { state -> Int? in
                if case let .startCountdown(seconds) = state { return seconds }
                return nil
            }
            .removeDuplicates()
            .sink { [weak self] seconds in
                guard let self else { return }
                if let seconds {
                    countdownPanel.present(seconds: seconds, startNow: model.startTeamsCountdownNow,
                                           cancel: model.cancelTeamsAutoMeetingCountdown)
                } else {
                    countdownPanel.dismiss()
                }
            }
            .store(in: &windowObservations)

        model.isSilenceReminderVisible = { [weak self] reminder in
            guard let self else { return false }
            return silencePanel.present(reminder, keep: model.continueFromSilenceReminder,
                                        stop: model.stopFromSilenceReminder)
        }
        model.$silenceReminder
            .removeDuplicates()
            .sink { [weak self] reminder in
                guard let self else { return }
                guard let reminder else { silencePanel.dismiss(); return }
                _ = model.isSilenceReminderVisible?(reminder)
            }
            .store(in: &windowObservations)

        model.playbackFeature.$activeSessionID
            .removeDuplicates()
            .sink { [weak self] sessionID in
                guard let self else { return }
                let presentation = model.playbackFeature.presentation
                guard let sessionID, let session = presentation.session, session.id == sessionID else {
                    playbackWindow.dismiss()
                    return
                }
                playbackWindow.present(
                    presentation: presentation,
                    togglePlayback: model.playbackToggle,
                    stopPlayback: { [model] in model.stopPlayback() },
                    seekPlayback: model.seekPlayback,
                    revealRecording: { [model] in model.revealRecording(session) },
                    setVolume: model.setPlaybackVolume,
                    setRate: model.setPlaybackRate
                )
            }
            .store(in: &windowObservations)
    }

    private func reconcileControlServer() {
        if model.localRecorderControlPolicy.isEnabled {
            guard !isControlServerRunning else { return }
            do {
                try controlServerRuntime.start()
                isControlServerRunning = true
            } catch {}
        } else {
            stopControlServerIfNeeded()
        }
    }

    private func stopControlServerIfNeeded() {
        guard isControlServerRunning else { return }
        controlServerRuntime.stop()
        isControlServerRunning = false
    }
}
