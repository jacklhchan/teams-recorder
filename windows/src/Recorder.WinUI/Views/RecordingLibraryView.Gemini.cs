using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TeamsRecorder.Windows.WinUI.Views;

public sealed partial class RecordingLibraryView
{
    private void StopGemini(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.CancelGemini();
    private void SignInGemini(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.OpenGemini(false);
    private void ShowGeminiFolder(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.OpenGemini(true);
    private void ResetGeminiConsent(object sender, RoutedEventArgs args) => (DataContext as RecordingViewModel)?.ForgetGeminiAccount();

    private async void SendToGemini(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel vm) return;
        await vm.SendGeminiAsync(async (title, account, identifiable) =>
        {
            if (!IsLoaded || XamlRoot == null || DataContext != vm) return (false, false);
            var panel = new StackPanel { Spacing = 12 };
            panel.Children.Add(new TextBlock { Text = title, TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { Text = account ?? "Check the signed-in account in Edge.", TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = "Only audio will be uploaded to Google for an English summary. Make sure you have permission to share it." });
            var remember = new CheckBox { Content = "Enable one-click sending for this Google account" };
            if (identifiable) panel.Children.Add(remember);
            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot, Title = "Send to Gemini?", Content = panel,
                PrimaryButtonText = "Send audio", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close
            };
            return (await dialog.ShowAsync() == ContentDialogResult.Primary, remember.IsChecked == true);
        });
    }

    private async void ReadGeminiSummary(object sender, RoutedEventArgs args)
    {
        if (DataContext is not RecordingViewModel { LastGeminiSummary: { } text }) return;
        await new ContentDialog
        {
            XamlRoot = XamlRoot, Title = "Meeting summary", CloseButtonText = "Close",
            Content = new TextBox { Text = text, IsReadOnly = true, TextWrapping = TextWrapping.Wrap,
                AcceptsReturn = true, MaxHeight = 420 }
        }.ShowAsync();
    }
}
