using Microsoft.UI.Xaml.Controls;
using TeamsRecorder.Windows.WinUI;

namespace TeamsRecorder.Windows.WinUI.Views;

/// <summary>
/// Production record-dashboard surface. Its DataContext is supplied by the host
/// and is expected to be the shared <see cref="RecordingViewModel"/> instance.
/// </summary>
public sealed partial class RecordDashboardView : UserControl
{
    public RecordDashboardView()
    {
        InitializeComponent();
        if (RecorderPreferences.Current.CheckUpdates) ShowRelease();
    }

    private static readonly Lazy<Task<string>> Release = new(DesktopOptions.CheckReleaseAsync);
    private async void ShowRelease()
    {
        ReleaseStatus.Text = await Release.Value;
        ReleaseStatus.Visibility = Microsoft.UI.Xaml.Visibility.Visible;
    }

    private async void KeepRecording(object sender, Microsoft.UI.Xaml.RoutedEventArgs args)
    {
        if (DataContext is RecordingViewModel vm) await vm.KeepRecordingAsync();
    }
}
