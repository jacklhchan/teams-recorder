using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TeamsRecorder.Windows.WinUI.Views;

public sealed partial class RecordingLibraryView
{
    private void StopGemini(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.CancelGemini();
    private void SignInGemini(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.OpenGemini(false);
    private void ShowGeminiFolder(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.OpenGemini(true);
    private void ResetGeminiConsent(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.ForgetGeminiAccount();
    private void UseGeminiTraditionalChinese(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.SetGeminiSummaryLanguage("zh-HK");
    private void UseGeminiEnglish(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.SetGeminiSummaryLanguage("en");

    private async void SendToGemini(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel vm) return;
        await vm.SendGeminiAsync(async (title, account, identifiable) =>
        {
            if (!IsLoaded || XamlRoot == null || DataContext != vm) return (false, false);
            var panel = new StackPanel { Spacing = 12 };
            panel.Children.Add(new TextBlock { Text = title, TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { Text = account ?? "請在 Edge 右上角確認已登入的 Google 帳戶。", TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = $"只會將音訊上傳至 Google 以產生{vm.GeminiSummaryLanguageLabel}。請確認您有權分享這段錄音內容。" });
            var remember = new CheckBox { Content = "為這個 Google 帳戶啟用單鍵傳送" };
            if (identifiable) panel.Children.Add(remember);
            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot, Title = "傳送至 Gemini？", Content = panel,
                PrimaryButtonText = "上傳音訊", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close
            };
            return (await dialog.ShowAsync() == ContentDialogResult.Primary, remember.IsChecked == true);
        });
    }

    private async void ReadGeminiSummary(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel { LastGeminiSummary: { } text }) return;
        await new ContentDialog
        {
            XamlRoot = XamlRoot, Title = "會議摘要", CloseButtonText = "關閉",
            Content = new ScrollViewer
            {
                MaxHeight = 420,
                HorizontalScrollMode = ScrollMode.Disabled,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = new TextBlock
                {
                    Text = text.ReplaceLineEndings("\n").Trim(),
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true
                }
            }
        }.ShowAsync();
    }
}
