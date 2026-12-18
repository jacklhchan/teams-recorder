using System.Runtime.InteropServices;
using Microsoft.UI.Xaml.Media.Imaging;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Windowing;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;
using WinRT.Interop;

namespace TeamsRecorder.Windows.WinUI;

/// <summary>
/// An always-on-top auxiliary window shown without taking keyboard focus from
/// Teams. It has only lifecycle-specific actions: cancel, stop, and capture.
/// </summary>
public sealed partial class RecordingOverlayWindow : Window
{
    private const int DefaultWidthDips = 448;
    private const int DefaultHeightDips = 392;
    private const int MinimumWidthDips = 420;
    private const int MinimumHeightDips = 300;
    private const int CompactWidthDips = 436;
    private const int CompactHeightDips = 64;
    private const int GwlExStyle = -20;
    private const nint WsExToolWindow = 0x00000080;
    private const nint WsExNoActivate = 0x08000000;
    private const uint SwpNoSize = 0x0001;
    private const uint SwpNoMove = 0x0002;
    private const uint SwpNoActivate = 0x0010;
    private const uint SwpShowWindow = 0x0040;
    private const int SwHide = 0;
    private const uint WmNcLButtonDown = 0x00A1;
    private static readonly nint HtCaption = new(2);
    private static readonly nint HwndTopmost = new(-1);

    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer indicatorTimer;
    private readonly byte[] previewPixels = new byte[224 * 126 * 4];
    private WriteableBitmap? thumbnail;
    private Recorder.Core.VideoCaptureTarget? previewTarget;
    private bool previewVisible;
    private bool muteResultVisible;
    private bool indicatorVisible = true;

    [DllImport("Recorder.NativeBridge.dll", EntryPoint = "recorder_copy_video_preview")]
    private static extern int CopyPreview(nint window, int pid, long created, [Out] byte[] pixels, int length);

    private void ClearPreview()
    {
        PreviewImage.Source = null;
        thumbnail = null;
        Array.Clear(previewPixels);
    }

    private void RefreshPreview()
    {
        if (!previewVisible || !isShown || previewTarget is not { } target) return;
        try
        {
            if (CopyPreview(target.WindowHandle, target.ProcessId, target.ProcessCreationTimeFileTimeUtc,
                            previewPixels, previewPixels.Length) == 0)
            {
                ClearPreview();
                PreviewHint.Text = "未收到錄製畫面";
                return;
            }
            thumbnail ??= new WriteableBitmap(224, 126);
            using (var stream = thumbnail.PixelBuffer.AsStream()) stream.Write(previewPixels);
            thumbnail.Invalidate();
            PreviewImage.Source = thumbnail;
        }
        catch (Exception error) when (error is EntryPointNotFoundException or DllNotFoundException or COMException or IOException)
        {
            ClearPreview();
            PreviewHint.Text = "預覽暫時無法使用";
        }
    }
    private bool isClosing;
    private bool isApplyingPresentation;
    private bool isApplyingWindowSize;
    private bool isCompact;
    private RecordingOverlayMode currentMode = RecordingOverlayMode.Countdown;

    public RecordingOverlayWindow()
    {
        InitializeComponent();
        isCompact = RecorderPreferences.Current.Compact;
        OverlayRoot.RequestedTheme = (ElementTheme)RecorderPreferences.Current.Theme;
        _ = SetWindowDisplayAffinity(WindowNative.GetWindowHandle(this), 0x11);

        ResizeForCurrentDpi(resetToDefault: true);
        AppWindow.IsShownInSwitchers = false;
        var saved = RecorderPreferences.Load<int[]>("overlay");
        if (saved is { Length: 2 })
        {
            AppWindow.Move(new PointInt32(saved[0], saved[1]));
            SnapToWorkArea();
        }
        else MoveToWorkingAreaCorner();
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.IsAlwaysOnTop = true;
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
            presenter.SetBorderAndTitleBar(hasBorder: true, hasTitleBar: false);
        }

        ApplyNoActivateStyle();
        captionSource = InputNonClientPointerSource.GetForWindowId(AppWindow.Id);
        OverlayRoot.LayoutUpdated += UpdateCaption;
        AppWindow.Changed += OnAppWindowChanged;
        AppWindow.Closing += OnAppWindowClosing;
        indicatorTimer = DispatcherQueue.CreateTimer();
        indicatorTimer.Interval = TimeSpan.FromMilliseconds(550);
        indicatorTimer.Tick += OnIndicatorTimerTick;
        ApplyPresentation(RecordingOverlayPresentation.Countdown(0));
    }

    public event EventHandler? CancelRequested;
    public event EventHandler? StopRequested;
    public event EventHandler<TeamsWindowCaptureToggleRequestedEventArgs>? TeamsWindowCaptureToggleRequested;
    public event EventHandler<TeamsWindowCaptureTargetRequestedEventArgs>? TeamsWindowCaptureTargetRequested;
    public event EventHandler? TeamsWindowCaptureRefreshRequested;

    internal void ApplyPresentation(RecordingOverlayPresentation presentation)
    {
        currentMode = presentation.Mode;
        var isRecording = presentation.Mode == RecordingOverlayMode.Recording;
        var isFinalizing = presentation.Mode == RecordingOverlayMode.Finalizing;
        isApplyingPresentation = true;
        try
        {
            PauseRecording.Content = controls?.RecordingPaused == true ? "繼續" : "暫停";
            PauseRecording.IsEnabled = isRecording;
            StatusText.Text = isRecording && controls?.RecordingPaused == true ? "已暫停" : isFinalizing ? "正在完成錄音" : isRecording ? "錄音中" : "自動錄音即將開始";
            StatusDetailText.Text = isFinalizing
                ? presentation.FinalizingStatus ?? "正在安全寫入檔案；完成後會自動關閉。"
                : isRecording ? controls?.ProtectionText ?? "正在擷取 Teams／系統輸出與麥克風。" : "錄音控制器不會取得 Teams 焦點";
            CountdownCard.Visibility = isRecording || isFinalizing ? Visibility.Collapsed : Visibility.Visible;
            CountdownText.Text = $"倒數 {presentation.RemainingSeconds} 秒";
            ElapsedText.Visibility = isRecording && presentation.Elapsed is not null ? Visibility.Visible : Visibility.Collapsed;
            ElapsedText.Text = presentation.Elapsed is { } elapsed ? elapsed.ToString(@"hh\:mm\:ss") : string.Empty;
            ActionButton.Visibility = isFinalizing ? Visibility.Collapsed : Visibility.Visible;
            ActionButton.IsEnabled = !isFinalizing;
            ActionButton.Content = isRecording ? "停止錄音" : "取消";
            AutomationProperties.SetName(ActionButton, isRecording ? "停止錄音" : "取消自動錄音");

            SourcesPanel.Visibility = isRecording || isFinalizing ? Visibility.Visible : Visibility.Collapsed;
            SystemAudioStatusText.Text = InputStatusText(presentation.SystemAudioStatus);
            MicrophoneScopeText.Text = presentation.IsRecorderMicrophoneMuted
                ? "Recorder 與虛擬麥克風已靜音"
                : presentation.IsVirtualMicrophoneReady
                    ? "同步輸入 Recorder 與虛擬麥克風"
                    : "輸入 Recorder；虛擬麥克風未就緒";
            if (controls?.MuteTeamsOnRecorderClick == true)
                MicrophoneScopeText.Text = "按靜音同步 Teams";
            MuteResult.Text = controls?.MuteRequestStatus ?? string.Empty;
            var showMuteResult = isRecording && MuteResult.Text.Length > 0;
            MuteResult.Visibility = showMuteResult ? Visibility.Visible : Visibility.Collapsed;
            if (muteResultVisible != showMuteResult)
            {
                muteResultVisible = showMuteResult;
                if (!isCompact)
                {
                    ResizeForCurrentDpi(resetToDefault: false);
                    SnapToWorkArea();
                }
            }
            MicrophoneIcon.Glyph = presentation.IsRecorderMicrophoneMuted ? "\uE74F" : "\uE720";
            QuickMicIcon.Glyph = MicrophoneIcon.Glyph;
            var paused = controls?.RecordingPaused == true;
            QuickPauseIcon.Glyph = paused ? "\uE768" : "\uE769";
            QuickPause.IsEnabled = controls is not null && isRecording;
            QuickVideo.IsEnabled = isRecording && presentation.CanToggleTeamsWindowCapture;
            VideoOffSlash.Visibility = presentation.IsTeamsWindowCaptureEnabled ? Visibility.Collapsed : Visibility.Visible;
            Describe(QuickMute, presentation.IsRecorderMicrophoneMuted ? "取消錄音器靜音" : "將錄音器靜音");
            Describe(QuickPause, paused ? "繼續錄製" : "暫停錄製");
            Describe(QuickVideo, presentation.IsTeamsWindowCaptureEnabled ? "停止錄製 Teams 畫面" : "開始錄製 Teams 畫面");
            SystemWaveform.Value = presentation.SystemAudioLevelPercent;
            MicrophoneWaveform.Value = presentation.IsRecorderMicrophoneMuted ? 0 : presentation.MicrophoneLevelPercent;
            ToolTipService.SetToolTip(MicrophoneScopeText, presentation.VirtualMicrophoneStatus);

            // Finalizing is deliberately inert: it is neither dismissible nor
            // able to change the active A/V target while the file is written.
            ScreenCaptureCard.Visibility = isRecording ? Visibility.Visible : Visibility.Collapsed;
            TeamsWindowCaptureToggle.IsEnabled = isRecording && presentation.CanToggleTeamsWindowCapture;
            TeamsWindowCaptureToggle.IsOn = presentation.IsTeamsWindowCaptureEnabled;
            TeamsWindowCaptureStatusText.Text = presentation.TeamsWindowCaptureStatus ?? "可在錄音期間切換";
            var choices = presentation.TeamsWindowChoices ?? Array.Empty<VideoCaptureWindowChoice>();
            if (!ReferenceEquals(TeamsWindowCaptureTargetSelector.ItemsSource, choices))
            {
                TeamsWindowCaptureTargetSelector.ItemsSource = choices;
            }
            TeamsWindowCaptureTargetSelector.IsEnabled =
                isRecording && presentation.CanToggleTeamsWindowCapture && choices.Count > 0;
            TeamsWindowCaptureTargetSelector.SelectedItem = presentation.SelectedTeamsWindow;
            TeamsWindowCaptureRefreshButton.IsEnabled =
                isRecording && presentation.CanToggleTeamsWindowCapture;
            var next = presentation.SelectedTeamsWindow?.Target;
            if (next != previewTarget)
            {
                ClearPreview();
                previewTarget = next;
            }
            ApplyCompactVisibility(isRecording, isFinalizing);
        }
        finally
        {
            // Setting IsOn raises Toggled in WinUI. A presentation update is
            // not a user request, so it must not start another transition.
            isApplyingPresentation = false;
        }

        if (isRecording && !indicatorTimer.IsRunning)
        {
            indicatorVisible = true;
            RecordingIndicator.Opacity = 1;
            indicatorTimer.Start();
        }
        else if (!isRecording)
        {
            indicatorTimer.Stop();
            indicatorVisible = true;
            RecordingIndicator.Opacity = 1;
        }
    }

    internal void ShowNonActivating()
    {
        OverlayRoot.RequestedTheme = (ElementTheme)RecorderPreferences.Current.Theme;
        if (isShown) return;
        var hwnd = WindowNative.GetWindowHandle(this);
        isShown = SetWindowPos(hwnd, HwndTopmost, 0, 0, 0, 0,
            SwpNoSize | SwpNoMove | SwpNoActivate | SwpShowWindow);
    }

    private bool positionDirty;
    private bool isShown;
    private readonly InputNonClientPointerSource captionSource;
    private RectInt32 lastCaption;

    // Reserve the grip, status and elapsed time before the very first press.
    // XAML still handles all buttons and the non-header drag fallback.
    private void UpdateCaption(object? sender, object args)
    {
        if (isClosing || OverlayRoot.XamlRoot is not { } root || HeaderActions.ActualWidth <= 0) return;
        var origin = HeaderActions.TransformToVisual(OverlayRoot).TransformPoint(default);
        var header = HeaderDragSurface.TransformToVisual(OverlayRoot).TransformPoint(default);
        var width = (int)Math.Floor((origin.X - 3) * root.RasterizationScale);
        var height = (int)Math.Floor((header.Y + HeaderDragSurface.ActualHeight) * root.RasterizationScale);
        if (width <= 0 || height <= 0 || (lastCaption.Width == width && lastCaption.Height == height)) return;
        var caption = new RectInt32(0, 0, width, height);
        captionSource.SetRegionRects(NonClientRegionKind.Caption, new[] { caption });
        lastCaption = caption;
    }

    private static void Describe(Button button, string name)
    {
        if (AutomationProperties.GetName(button) == name) return;
        AutomationProperties.SetName(button, name);
        ToolTipService.SetToolTip(button, name);
    }

    private void OnQuickVideo(object sender, RoutedEventArgs args) =>
        TeamsWindowCaptureToggleRequested?.Invoke(this,
            new TeamsWindowCaptureToggleRequestedEventArgs(!TeamsWindowCaptureToggle.IsOn));

    private RecordingViewModel? controls;
    private async void OnPauseRecording(object sender, RoutedEventArgs args)
    {
        if (controls != null) await controls.TogglePauseAsync();
    }

    internal void AttachControls(RecordingViewModel owner)
    {
        controls = owner;
        MuteRecorder.Command = owner.ToggleLocalMicrophoneMuteCommand;
        QuickMute.Command = owner.ToggleLocalMicrophoneMuteCommand;
    }

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int key);

    [DllImport("user32.dll")]
    private static extern bool SetWindowDisplayAffinity(nint hwnd, uint affinity);

    private void SnapToWorkArea()
    {
        var work = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        var pos = AppWindow.Position;
        static int Snap(int n, int low, int high) => n < low + 16 ? low :
            n > high - 16 ? Math.Max(low, high) : n;
        int x = Snap(pos.X, work.X, work.X + work.Width - AppWindow.Size.Width);
        int y = Snap(pos.Y, work.Y, work.Y + work.Height - AppWindow.Size.Height);
        if (pos.X != x || pos.Y != y) AppWindow.Move(new PointInt32(x, y));
    }

    private void MoveToWorkingAreaCorner()
    {
        var displayArea = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest);
        var workArea = displayArea.WorkArea;
        const int margin = 20;
        AppWindow.Move(new PointInt32(
            Math.Max(workArea.X + margin, workArea.X + workArea.Width - AppWindow.Size.Width - margin),
            Math.Max(workArea.Y + margin, workArea.Y + workArea.Height - AppWindow.Size.Height - margin)));
    }

    private void OnAppWindowChanged(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if (args.DidPositionChange || args.DidSizeChange) positionDirty = true;
        if (isApplyingWindowSize || (!args.DidSizeChange && !args.DidPositionChange))
        {
            return;
        }

        // AppWindow sizes are physical pixels while XAML measures in DIPs.
        // Re-evaluate the minimum after either a user resize or a move to a
        // monitor with a different scale factor.
        ResizeForCurrentDpi(resetToDefault: false);
    }

    private void ResizeForCurrentDpi(bool resetToDefault)
    {
        var dpi = GetDpiForWindow(WindowNative.GetWindowHandle(this));
        if (dpi == 0)
        {
            dpi = 96;
        }

        var extraDips = (previewVisible ? 133 : 0) + (muteResultVisible ? 26 : 0);
        var width = ScaleForDpi(isCompact ? CompactWidthDips : DefaultWidthDips, dpi);
        var height = ScaleForDpi(isCompact ? CompactHeightDips : DefaultHeightDips + extraDips, dpi);
        var workArea = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        if (workArea.Height > 48)
        {
            height = Math.Min(height, workArea.Height - 24);
        }

        if (AppWindow.Size.Width == width && AppWindow.Size.Height == height)
        {
            return;
        }

        isApplyingWindowSize = true;
        try
        {
            AppWindow.Resize(new SizeInt32(width, height));
        }
        finally
        {
            isApplyingWindowSize = false;
        }
    }

    internal static int ScaleForDpi(int dips, uint dpi) =>
        Math.Max(1, (int)Math.Ceiling(dips * dpi / 96d));

    internal void HideNonActivating()
    {
        isShown = false;
        ClearPreview();
        indicatorTimer.Stop();
        _ = ShowWindow(WindowNative.GetWindowHandle(this), SwHide);
    }

    internal void CloseNonActivating()
    {
        isClosing = true;
        indicatorTimer.Stop();
        Close();
    }

    private void OnActionButtonClick(object sender, RoutedEventArgs e)
    {
        if (currentMode == RecordingOverlayMode.Recording)
        {
            // Disable synchronously so a double click cannot enqueue two safe
            // finalization requests before the ViewModel reaches Stopping.
            ActionButton.IsEnabled = false;
            StopRequested?.Invoke(this, EventArgs.Empty);
            return;
        }

        if (currentMode == RecordingOverlayMode.Countdown)
        {
            ActionButton.IsEnabled = false;
            CancelRequested?.Invoke(this, EventArgs.Empty);
        }
    }

    private void OnHeaderPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (e.Handled || !e.GetCurrentPoint(OverlayRoot).Properties.IsLeftButtonPressed ||
            IsInteractiveHeaderElement(e.OriginalSource as DependencyObject))
        {
            return;
        }

        // Fallback for non-interactive areas below the native caption.
        e.Handled = true;
        _ = ReleaseCapture();
        _ = PostMessage(
            WindowNative.GetWindowHandle(this),
            WmNcLButtonDown,
            HtCaption,
            unchecked((int)GetMessagePos()));
    }

    private bool IsInteractiveHeaderElement(DependencyObject? source)
    {
        for (var current = source; current is not null && current != OverlayRoot; current = VisualTreeHelper.GetParent(current))
        {
            if (current is ButtonBase or Selector or Slider or ToggleSwitch or ComboBoxItem)
            {
                return true;
            }
        }

        return false;
    }

    private void OnCompactButtonClick(object sender, RoutedEventArgs e)
    {
        isCompact = !isCompact;
        RecorderPreferences.Save("profile", RecorderPreferences.Current with { Compact = isCompact });
        ApplyCompactVisibility(
            currentMode == RecordingOverlayMode.Recording,
            currentMode == RecordingOverlayMode.Finalizing);
        ResizeForCurrentDpi(resetToDefault: true);
        SnapToWorkArea();
    }

    private void ApplyCompactVisibility(bool isRecording, bool isFinalizing)
    {
        StatusDetailText.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        CountdownCard.Visibility = isCompact || isRecording || isFinalizing ? Visibility.Collapsed : Visibility.Visible;
        SourcesPanel.Visibility = isCompact || (!isRecording && !isFinalizing) ? Visibility.Collapsed : Visibility.Visible;
        ScreenCaptureCard.Visibility = isCompact || !isRecording ? Visibility.Collapsed : Visibility.Visible;
        var showPreview = !isCompact && isRecording && TeamsWindowCaptureToggle.IsOn && controls?.RecordingPaused != true;
        if (previewVisible != showPreview)
        {
            previewVisible = showPreview;
            PreviewPanel.Visibility = showPreview ? Visibility.Visible : Visibility.Collapsed;
            ClearPreview();
            ResizeForCurrentDpi(resetToDefault: true);
            SnapToWorkArea();
        }
        CompactControls.Visibility = isCompact && isRecording ? Visibility.Visible : Visibility.Collapsed;
        ActionButton.Visibility = isFinalizing ? Visibility.Collapsed : Visibility.Visible;
        ActionButton.MinWidth = isCompact ? 58 : 96;
        if (isCompact && isRecording) ActionButton.Content = "停止";
        if (!isCompact && isRecording) ActionButton.Content = "停止錄音";
        CompactChevron.Glyph = isCompact ? "\uE70D" : "\uE70E";
        Describe(CompactButton, isCompact ? "展開錄音控制器" : "收起錄音控制器");
    }

    private void OnTeamsWindowCaptureToggleToggled(object sender, RoutedEventArgs e)
    {
        if (isApplyingPresentation)
        {
            return;
        }

        TeamsWindowCaptureToggleRequested?.Invoke(
            this,
            new TeamsWindowCaptureToggleRequestedEventArgs(TeamsWindowCaptureToggle.IsOn));
    }

    private void OnTeamsWindowCaptureTargetSelectionChanged(
        object sender,
        SelectionChangedEventArgs e)
    {
        if (isApplyingPresentation ||
            TeamsWindowCaptureTargetSelector.SelectedItem is not VideoCaptureWindowChoice choice)
        {
            return;
        }

        TeamsWindowCaptureTargetRequested?.Invoke(
            this,
            new TeamsWindowCaptureTargetRequestedEventArgs(choice.Target));
    }

    private void OnTeamsWindowCaptureRefreshClick(object sender, RoutedEventArgs e) =>
        TeamsWindowCaptureRefreshRequested?.Invoke(this, EventArgs.Empty);

    private void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (isClosing)
        {
            OverlayRoot.LayoutUpdated -= UpdateCaption;
            AppWindow.Changed -= OnAppWindowChanged;
            return;
        }

        // Never expose a generic close route while the recording lifecycle owns this window.
        args.Cancel = true;
    }

    private void OnIndicatorTimerTick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args)
    {
        RefreshPreview();
        if (positionDirty && (GetAsyncKeyState(1) & 0x8000) == 0)
        {
            SnapToWorkArea();
            RecorderPreferences.Save("overlay", new[] { AppWindow.Position.X, AppWindow.Position.Y });
            positionDirty = false;
        }
        indicatorVisible = !indicatorVisible;
        RecordingIndicator.Opacity = indicatorVisible ? 1 : 0.25;
    }

    private static string InputStatusText(RecordingOverlayInputStatus status) => status switch
    {
        RecordingOverlayInputStatus.Signal => "有訊號",
        RecordingOverlayInputStatus.Quiet => "安靜",
        RecordingOverlayInputStatus.Muted => "已靜音",
        RecordingOverlayInputStatus.Disconnected => "已中斷",
        _ => "未知",
    };

    private void ApplyNoActivateStyle()
    {
        var hwnd = WindowNative.GetWindowHandle(this);
        var existingStyle = GetWindowLongPtr(hwnd, GwlExStyle);
        _ = SetWindowLongPtr(hwnd, GwlExStyle, existingStyle | WsExToolWindow | WsExNoActivate);
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint GetWindowLongPtr(nint hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint SetWindowLongPtr(nint hWnd, int nIndex, nint dwNewLong);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(nint hWnd, nint hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindow(nint hWnd, int nCmdShow);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ReleaseCapture();

    [DllImport("user32.dll")]
    private static extern uint GetMessagePos();

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostMessage(nint hWnd, uint message, nint wParam, nint lParam);
}
