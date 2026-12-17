using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TeamsRecorder.Windows.WinUI.Views;

/// <summary>
/// Settings surface for the existing recorder view model. The host owns the
/// view model and supplies it as this page's data context.
/// </summary>
public sealed partial class RecorderSettingsView : Page
{
    public RecorderSettingsView()
    {
        InitializeComponent();
        var p = RecorderPreferences.Current;
        SplitTracks.IsChecked = p.Split;
        VideoSize.SelectedIndex = p.Height switch { 720 => 1, 0 => 2, _ => 0 };
        FrameRate.SelectedIndex = p.Fps switch { 15 => 1, 5 => 2, _ => 0 };
        QuietTime.SelectedIndex = p.SilenceMinutes / 5;
        ThemeChoice.SelectedIndex = p.Theme;
        UpdateCheck.IsChecked = p.CheckUpdates;
        try { LaunchAtLogin.IsChecked = DesktopOptions.StartsWithWindows(); }
        catch (Exception) { LaunchAtLogin.IsEnabled = false; }
    }

    private void SaveDesktopOptions(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel vm || !vm.IsDeviceSelectionEnabled) return;
        var profile = RecorderPreferences.Current with
        {
            Split = SplitTracks.IsChecked == true,
            Height = VideoSize.SelectedIndex switch { 1 => 720, 2 => 0, _ => 1080 },
            Fps = FrameRate.SelectedIndex switch { 1 => 15, 2 => 5, _ => 30 },
            SilenceMinutes = QuietTime.SelectedIndex * 5,
            Theme = ThemeChoice.SelectedIndex,
            CheckUpdates = UpdateCheck.IsChecked == true
        };
        if (!RecorderPreferences.Save("profile", profile)) { ProfileStatus.Text = "設定未能儲存。"; return; }
        vm.ApplyProfile(profile);
        if (XamlRoot.Content is FrameworkElement root) root.RequestedTheme = (ElementTheme)profile.Theme;
        ProfileStatus.Text = "設定已儲存。";
        try
        {
            if (LaunchAtLogin.IsEnabled && DesktopOptions.StartsWithWindows() != (LaunchAtLogin.IsChecked == true))
                DesktopOptions.SetStartup(LaunchAtLogin.IsChecked == true);
        }
        catch (Exception) { ProfileStatus.Text = "錄音設定已儲存，但未能更改登入啟動設定。"; }
    }

    private async void OnSaveOpenAiProviderSettingsClick(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel viewModel)
        {
            return;
        }

        try
        {
            await viewModel.SaveOpenAiProviderSettingsAsync(OpenAiApiKeyPasswordBox.Password);
        }
        finally
        {
            // An empty value means keep the existing DPAPI-protected key.
            OpenAiApiKeyPasswordBox.Password = string.Empty;
        }
    }

    private async void OnClearOpenAiApiKeyClick(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel viewModel || Content.XamlRoot is null)
        {
            return;
        }

        var confirmation = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "移除本機 API Key",
            Content = "這會移除目前 Windows 使用者的本機加密 API Key。供應商設定會保留，但之後需要驗證時必須重新輸入金鑰。",
            PrimaryButtonText = "移除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
        };

        if (await confirmation.ShowAsync() == ContentDialogResult.Primary)
        {
            await viewModel.ClearOpenAiApiKeyAsync();
            OpenAiApiKeyPasswordBox.Password = string.Empty;
        }
    }
}
