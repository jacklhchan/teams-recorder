using System.Diagnostics;
using System.IO;
using System.Windows;
using Microsoft.Playwright;
using Microsoft.Win32;

namespace BridgeDesktop;

public partial class MainWindow : Window
{
    private string? input, result;
    private CancellationTokenSource? running;
    private IBrowserContext? session;
    private static readonly string Profile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Teams Recorder", "GeminiProfile");
    private static readonly string Output = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "GeminiBridge");
    private static string Edge => new[] { Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.ProgramFiles,
        Environment.SpecialFolder.LocalApplicationData }.Select(d => Path.Combine(Environment.GetFolderPath(d),
        "Microsoft", "Edge", "Application", "msedge.exe")).FirstOrDefault(File.Exists)
        ?? throw new InvalidOperationException("Please install Microsoft Edge, then reopen this app.");

    public MainWindow()
    {
        InitializeComponent();
        var args = Environment.GetCommandLineArgs();
        if (args.Length == 2) Choose(args[1]);
    }

    private void Login(object sender, RoutedEventArgs e)
    {
        try
        {
            var launch = new ProcessStartInfo(Edge) { UseShellExecute = false };
            launch.ArgumentList.Add("--user-data-dir=" + Profile);
            launch.ArgumentList.Add("--no-first-run");
            launch.ArgumentList.Add("--disable-background-mode");
            launch.ArgumentList.Add(BrowserFlow.Home);
            Process.Start(launch);
            Status.Text = "Sign in to Gemini in Edge. Close that window before using Send to Gemini.";
        }
        catch { Status.Text = "Could not start Microsoft Edge. Check that it is installed."; }
    }

    private void Choose(string path)
    {
        if (running != null) return;
        result = input = null;
        Preview.Text = "";
        Open.Visibility = Folder.Visibility = Preview.Visibility = Visibility.Collapsed;
        Manual.IsEnabled = Send.IsEnabled = false;
        FileLabel.Text = "Drop a recording or video here";
        Details.Text = "MP4, M4A, MP3 or WAV  ·  Up to 3 hours";
        if (!File.Exists(path) || !new[] { ".mp4", ".m4a", ".mp3", ".wav" }.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase))
        {
            Status.Text = "Select one MP4, M4A, MP3 or WAV file.";
            return;
        }
        input = path;
        FileLabel.Text = Path.GetFileName(path);
        FileLabel.ToolTip = path;
        Details.Text = "Audio only  ·  Original file stays unchanged";
        Manual.IsEnabled = Send.IsEnabled = true;
        Status.Text = "Ready. Nothing has been uploaded.";
    }

    private void Pick(object sender, RoutedEventArgs e)
    {
        var picker = new OpenFileDialog { Filter = "Audio and video|*.mp4;*.m4a;*.mp3;*.wav" };
        if (picker.ShowDialog(this) == true) Choose(picker.FileName);
    }

    private void Drag(object sender, DragEventArgs e)
    {
        e.Effects = running == null && e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    private void DropRecording(object sender, DragEventArgs e)
    {
        if (e.Data.GetData(DataFormats.FileDrop) is string[] { Length: 1 } files) Choose(files[0]);
        else Status.Text = "Drop one file at a time.";
    }

    private void ClosingWindow(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        if (running == null) return;
        e.Cancel = true;
        Stop(this, new RoutedEventArgs());
    }

    private async void Stop(object sender, RoutedEventArgs e)
    {
        running?.Cancel();
        Cancel.IsEnabled = false;
        Status.Text = "Stopping… This cannot recall a file already sent.";
        try { if (session != null) await session.CloseAsync(); }
        catch (PlaywrightException) { }
    }

    private void CopyText(object sender, RoutedEventArgs e)
    {
        try { Clipboard.SetText(Preview.Text); Copy.Content = "Copied"; }
        catch { Status.Text = "Select the text below and press Ctrl+C."; }
    }

    private void Read(object sender, RoutedEventArgs e)
    {
        try { Process.Start(new ProcessStartInfo("notepad.exe") { ArgumentList = { result! } }); }
        catch { Status.Text = "Select Show in folder to view your notes."; }
    }

    private void ShowFolder(object sender, RoutedEventArgs e)
    {
        try { Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{result}\"") { UseShellExecute = true }); }
        catch { Status.Text = $"Saved to {result}"; }
    }

    private async void SendRecording(object sender, RoutedEventArgs e) => await ProcessRecording(false);
    private async void PrepareManual(object sender, RoutedEventArgs e) => await ProcessRecording(true);

    private async Task ProcessRecording(bool manual)
    {
        if (running != null || input is not string source) return;
        string format = Kind.SelectedIndex switch { 1 => "meeting-minutes", 2 => "actions", _ => "summary" };
        var prompt = MeetingPrompt.Build(format, LanguageChoice.SelectedIndex == 1 ? "zh-HK" : "en");
        using var cts = new CancellationTokenSource();
        running = cts;
        Controls.IsEnabled = false;
        Copy.Content = "Copy text";
        Progress.IsIndeterminate = Cancel.IsEnabled = true;
        Progress.Visibility = Cancel.Visibility = Visibility.Visible;
        Preview.Visibility = Open.Visibility = Folder.Visibility = Visibility.Collapsed;
        result = null;
        DirectoryInfo? temp = null;
        bool uploadStarted = false;
        string? notes = null;
        Status.Text = "Preparing audio on this computer…";
        try
        {
            temp = Directory.CreateTempSubdirectory("Bridge-");
            string id = $"{DateTime.Now:yyyyMMdd-HHmmss}-{Guid.NewGuid().ToString("N")[..8]}";
            string mp3 = Path.Combine(temp.FullName, $"meeting-{id}.mp3");
            await Task.Run(() => WindowsAudio.ConvertAudio(source, mp3, cts.Token));
            cts.Token.ThrowIfCancellationRequested();
            Directory.CreateDirectory(Output);
            if (manual)
            {
                result = Path.Combine(Output, Path.GetFileName(mp3));
                File.Copy(mp3, result);
                Folder.Visibility = Visibility.Visible;
                Preview.Text = prompt;
                Preview.Visibility = Visibility.Visible;
                Login(this, new RoutedEventArgs());
                ShowFolder(this, new RoutedEventArgs());
                Status.Text = "Drag the selected MP3 into Gemini. Use Copy text to paste the prompt and send it. The MP3 stays in Documents until you delete it.";
                return;
            }
            var destination = Path.Combine(Output, $"{format}-{id}.txt");
            Status.Text = "Opening your separate Edge window…";
            using var pw = await Playwright.CreateAsync();
            cts.Token.ThrowIfCancellationRequested();
            await using var context = await pw.Chromium.LaunchPersistentContextAsync(Profile, new()
            {
                ExecutablePath = Edge, Headless = false, ServiceWorkers = ServiceWorkerPolicy.Block,
                AcceptDownloads = false, Args = ["--disable-background-mode"]
            });
            session = context;
            cts.Token.ThrowIfCancellationRequested();
            var page = context.Pages.FirstOrDefault() ?? await context.NewPageAsync();
            await page.GotoAsync(BrowserFlow.Home, new() { WaitUntil = WaitUntilState.DOMContentLoaded, Timeout = 45000 });
            var flow = new BrowserFlow(page);
            notes = await flow.Send(mp3, prompt, account => Dispatcher.Invoke(() =>
            {
                if (cts.IsCancellationRequested) return false;
                Activate();
                return MessageBox.Show(this,
                    $"Send audio from “{Path.GetFileName(source)}” to Gemini?\n\n{account}\n\n{Kind.Text} · {LanguageChoice.Text}\n\nOnly continue if you have permission to share this recording.",
                    "Confirm upload", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;
            }), message => Dispatcher.Invoke(() => { uploadStarted = true; Status.Text = message; }));
            Preview.Text = notes;
            Preview.Visibility = Visibility.Visible;
            await File.WriteAllTextAsync(destination, notes);
            result = destination;
            Open.Visibility = Folder.Visibility = Visibility.Visible;
            Status.Text = "Your notes are ready. Check names and decisions against the recording.";
        }
        catch (Exception) when (notes != null)
        { Status.Text = "Your notes are below. If the file did not save, copy the text now."; }
        catch (Exception ex) when (cts.IsCancellationRequested || ex is OperationCanceledException)
        { Status.Text = uploadStarted ? "Stopped. Check Gemini before resending. Uploaded data cannot be recalled." : "Cancelled. Nothing was uploaded."; }
        catch (Exception ex) when (ex is PlaywrightException or TimeoutException)
        { Status.Text = uploadStarted ? "Check your Gemini history before retrying. You can also use Manual upload." :
            "Close the dedicated Edge window, check your sign-in and try again, or use Manual upload."; }
        catch (InvalidOperationException ex) { Status.Text = ex.Message; }
        catch (Exception)
        { Status.Text = "Check that Windows can play the file and save to Documents. Windows N editions need the Media Feature Pack."; }
        finally
        {
            session = null;
            running = null;
            Progress.IsIndeterminate = false;
            Controls.IsEnabled = true;
            Progress.Visibility = Cancel.Visibility = Visibility.Collapsed;
            try { temp?.Delete(true); }
            catch { Status.Text += " Temporary audio could not be removed. Check " + temp?.FullName; }
        }
    }
}
