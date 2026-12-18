using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using Recorder.Core;
using TeamsRecorder.Windows.Application;

namespace TeamsRecorder.Windows.WinUI;

public sealed partial class RecordingViewModel
{
    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint flags);

    private long? silenceStart;
    private long? frozenStart;
    private ulong lastFrames, lastGaps;
    private bool protecting;
    private bool heardAudio;
    private string alert = "";
    private readonly List<string> history = [];
    private int lastSavedPosition = -1;

    public Visibility KeepRecordingVisibility =>
        teamsAutomaticSnapshot.State is TeamsAutoMeetingState.StopCountdown &&
        !teamsAutomaticSnapshot.SuppressesStopUntilEndDebounce ? Visibility.Visible : Visibility.Collapsed;
    public Task KeepRecordingAsync() => teamsAutomaticRecorder?.KeepRecordingAsync() ?? Task.CompletedTask;

    public string ProtectionText => alert.Length > 0 ? alert :
        storageCapacity?.AvailableBytes is long available
        ? $"按錄影設定估算尚可錄製約 {RecorderPreferences.Current.HoursRemaining(available):0.0} 小時（預留 1 GiB）。"
        : StorageReadinessText;

    internal void ApplyProfile(RecordingProfile profile)
    {
        if (recordingLifecycle != null) recordingLifecycle.Profile = profile;
        if (nativeRecorderBridge?.SetSplitTracks(profile.Split) is { IsSuccess: false } && profile.Split)
            ErrorText = "無法啟用分軌，請更新錄音元件。";
        OnPropertyChanged(nameof(ProtectionText));
    }

    public bool RecordingPaused { get; private set; }
    private VideoCaptureTarget? restoreWindow;

    public async Task TogglePauseAsync()
    {
        if (!await recordingLifecycleActionGate.WaitAsync(0)) return;
        VideoCaptureTarget? resumeVideo = null;
        try
        {
            if (snapshot.State != RecordingCoordinatorState.Recording || nativeRecorderBridge == null) return;
            var result = nativeRecorderBridge.SetRecordingPaused(!RecordingPaused);
            if (!result.IsSuccess) { ErrorText = "無法切換暫停狀態。"; return; }
            RecordingPaused = !RecordingPaused;
            OnPropertyChanged(nameof(RecordingPaused));
            if (RecordingPaused)
            {
                restoreWindow = isTeamsWindowCaptureEnabled ? activeTeamsVideoTarget : null;
                isTeamsWindowCaptureEnabled = false;
                activeTeamsVideoTarget = null;
            }
            else resumeVideo = restoreWindow;
            NotifyRecordingOverlayStateChanged();
        }
        finally { recordingLifecycleActionGate.Release(); }
        if (resumeVideo is not null) await SetTeamsWindowCaptureDuringRecordingAsync(true, resumeVideo);
    }

    private void UpdateProtection()
    {
        bool recording = snapshot.State == RecordingCoordinatorState.Recording;
        if (recording && !protecting)
        {
            protecting = true;
            history.Clear();
            lastFrames = lastGaps = 0;
            heardAudio = false;
            silenceStart = frozenStart = null;
        }
        if (!recording)
        {
            if (RecordingPaused)
            {
                RecordingPaused = false;
                OnPropertyChanged(nameof(RecordingPaused));
            }
            restoreWindow = null;
        }
        if (!recording && !protecting) return;
        // Renew the idle timer on telemetry ticks. Keep the display awake while
        // exact-window WGC capture is active so lock/sleep does not freeze video.
        if (recording) SetThreadExecutionState(isTeamsWindowCaptureEnabled ? 3u : 1u);
        var stats = snapshot.Stats;
        long now = Environment.TickCount64;
        bool sound = stats.PrimaryLevelRms > .0001 || stats.MicrophoneLevelRms > .0001;
        heardAudio |= sound;
        silenceStart = sound || RecordingPaused ? null : silenceStart ?? now;
        frozenStart = !isTeamsWindowCaptureEnabled || stats.CapturedWindowFrames != lastFrames
            ? null : frozenStart ?? now;
        lastFrames = stats.CapturedWindowFrames;
        int minutes = RecorderPreferences.Current.SilenceMinutes;
        var mismatch = SelectedCaptureSource?.Kind == CaptureSourceKind.SystemAudio &&
            teamsPlaybackEndpointObservation.IsKnown && HasTeamsPlaybackEndpointWarning;
        string warning = !recording ? "" : RecordingPaused ? "已暫停，期間只保留靜音與黑畫面。" :
            mismatch ? "Teams 播放裝置可能已改變，請檢查喇叭及錄音音量。" :
            frozenStart is long freeze && now - freeze > 30000 ? "30 秒未收到新畫格，可能是靜態畫面，請檢查視窗。" :
            minutes > 0 && silenceStart is long quiet && now - quiet >= minutes * 60000L ?
            $"兩個音源已靜音 {minutes} 分鐘，請檢查裝置。錄音會繼續。" : "";
        var time = TimeSpan.FromSeconds(stats.OutputFrames / 48000d).ToString(@"hh\:mm\:ss");
        if (stats.Discontinuities > lastGaps && history.Count < 500)
            history.Add($"{time} 音訊不連續（累計 {stats.Discontinuities} 次）");
        lastGaps = stats.Discontinuities;
        if (warning != alert && history.Count < 500 && recording)
            history.Add($"{time} {(warning.Length == 0 ? "訊號恢復" : warning)}");
        alert = warning;
        protecting = recording;
        OnPropertyChanged(nameof(ProtectionText));
    }

    private void SaveHealth(string path)
    {
        var report = new List<string> { heardAudio ? "曾偵測到音訊訊號" : "未偵測到有效音量，請檢查錄音。" };
        report.AddRange(history);
        var tracks = Path.Combine(Path.GetDirectoryName(path)!, "speech-tracks.s16le");
        if (RecorderPreferences.Current.Split)
        {
            try { report.Add($"分軌長度 {new FileInfo(tracks).Length / 192000d:0.0} 秒"); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { report.Add("未能讀取分軌備份。"); }
        }
        RecorderPreferences.Save(RecorderPreferences.Key(path) + "-health", report);
    }

    private void SaveResume(double position)
    {
        if (loadedPlaybackPath == null || PlaybackDurationSeconds <= 0 || !double.IsFinite(position)) return;
        int seconds = position >= PlaybackDurationSeconds - 2 ? 0 : (int)position;
        if (seconds / 5 == lastSavedPosition) return;
        lastSavedPosition = seconds / 5;
        RecorderPreferences.Save(RecorderPreferences.Key(loadedPlaybackPath), seconds);
    }
}
