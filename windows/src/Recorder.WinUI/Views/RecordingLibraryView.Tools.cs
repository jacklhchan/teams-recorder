using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using TeamsRecorder.Windows.Application;
using Path = System.IO.Path;

namespace TeamsRecorder.Windows.WinUI.Views;

public sealed partial class RecordingLibraryView
{
    private async void OpenRecovery(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel vm) return;
        var report = new TextBlock { TextWrapping = TextWrapping.Wrap,
            Text = vm.RecoverySummary.Length > 0 ? vm.RecoverySummary : "可重新檢查中斷的錄音，原有檔案會保留。" };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "復原中心", CloseButtonText = "關閉",
            PrimaryButtonText = "檢查並嘗試復原", Content = new ScrollViewer { Content = report, MaxHeight = 380 } };
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            var deferral = e.GetDeferral();
            e.Cancel = true;
            try
            {
                await vm.RetryRecoveryAsync();
                report.Text = vm.RecoverySummary;
            }
            finally { deferral.Complete(); }
        };
        await dialog.ShowAsync();
    }

    private async void OpenMediaTools(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel { SelectedLibraryItem: { } item }) return;
        var exe = Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe");
        if (!File.Exists(exe)) exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            "ffmpeg", "bin", "ffmpeg.exe");
        var tools = new LocalMediaTools(exe);
        using var cancel = new CancellationTokenSource();
        var panel = new StackPanel { Spacing = 10, Width = 390 };
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        var health = RecorderPreferences.Load<string[]>(RecorderPreferences.Key(item.MediaPath) + "-health");
        panel.Children.Add(new TextBlock { Text = health == null ? "沒有錄音狀況紀錄" : string.Join("\n", health),
            TextWrapping = TextWrapping.Wrap });
        var waveform = new StackPanel { Orientation = Orientation.Horizontal, Height = 64 };
        panel.Children.Add(waveform);
        var inspect = new Button { Content = "檢查音訊及顯示波形" };
        panel.Children.Add(inspect);
        var times = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        var start = new NumberBox { Header = "開始（秒）", Minimum = 0, Value = 0, Width = 160 };
        var end = new NumberBox { Header = "結束（0 代表片尾）", Minimum = 0, Value = 0, Width = 192 };
        times.Children.Add(start);
        times.Children.Add(end);
        panel.Children.Add(times);
        var format = new ComboBox { Header = "匯出新檔案", ItemsSource = new[] { "m4a", "mp3", "wav", "mp4" }, SelectedIndex = 0 };
        panel.Children.Add(format);
        var tracks = LocalMediaTools.Tracks(item.SessionPath);
        var remix = new CheckBox { Content = "從分軌重新混音（只限音訊）", IsEnabled = item.IsManaged && File.Exists(tracks) };
        var computer = new Slider { Header = "電腦音量 (%)", Maximum = 300, Value = 100, IsEnabled = false };
        var mic = new Slider { Header = "麥克風音量 (%)", Maximum = 300, Value = 100, IsEnabled = false };
        remix.Click += (_, _) => computer.IsEnabled = mic.IsEnabled = remix.IsChecked == true;
        panel.Children.Add(remix);
        panel.Children.Add(computer);
        panel.Children.Add(mic);
        var export = new Button { Content = "另存至音樂資料夾" };
        panel.Children.Add(export);
        panel.Children.Add(status);
        async Task Run(Func<Task> operation)
        {
            inspect.IsEnabled = export.IsEnabled = false;
            status.Text = "正在本機處理，關閉視窗可取消。";
            try { await operation(); }
            catch (OperationCanceledException) { }
            catch (Exception e) { status.Text = e.Message; }
            finally { inspect.IsEnabled = export.IsEnabled = true; }
        }
        inspect.Click += async (_, _) => await Run(async () =>
        {
            var (peaks, seconds) = await tools.InspectAsync(item.MediaPath, cancel.Token);
            waveform.Children.Clear();
            for (int i = 0; i < 128; i++)
            {
                int first = (int)((long)i * peaks.Length / 128);
                int last = (int)((long)(i + 1) * peaks.Length / 128);
                int level = peaks[first];
                for (int j = first + 1; j < last; j++) level = Math.Max(level, peaks[j]);
                waveform.Children.Add(new Rectangle { Height = Math.Max(1, level / 2d), Width = 2,
                    Margin = new Thickness(0,0,1,0), VerticalAlignment = VerticalAlignment.Center,
                    Fill = new SolidColorBrush(Microsoft.UI.Colors.DodgerBlue) });
            }
            status.Text = $"成功解碼 {seconds:0.0} 秒，{(peaks.Max() == 0 ? "全段靜音" : "有聲音")}。";
        });
        export.Click += async (_, _) => await Run(async () =>
        {
            var folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyMusic), "Teams Recorder");
            bool mix = remix.IsChecked == true;
            var path = await tools.ExportAsync(mix ? tracks : item.MediaPath, folder, (string)format.SelectedItem,
                start.Value, end.Value, mix, computer.Value / 100, mic.Value / 100, cancel.Token);
            status.Text = $"已儲存至 {path}";
        });
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = item.DisplayName, CloseButtonText = "關閉",
            Content = new ScrollViewer { Content = panel, MaxHeight = 460 } };
        try { await dialog.ShowAsync(); }
        finally { cancel.Cancel(); }
    }
}
