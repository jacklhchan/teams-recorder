using System.Diagnostics;
using Microsoft.Playwright;
using Microsoft.UI.Xaml;

namespace TeamsRecorder.Windows.WinUI;

public sealed partial class RecordingViewModel
{
    private const string ConsentFile = "gemini-approved-account-v1";
    private static readonly string GeminiProfile = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Teams Recorder", "GeminiProfile");
    private static readonly string SummaryDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "GeminiBridge");
    private static string EdgeExecutable => new[] { Environment.SpecialFolder.ProgramFilesX86,
        Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.LocalApplicationData }
        .Select(dir => Path.Combine(Environment.GetFolderPath(dir), "Microsoft", "Edge", "Application", "msedge.exe"))
        .FirstOrDefault(File.Exists) ?? throw new InvalidOperationException("Install Microsoft Edge to use Gemini.");

    private CancellationTokenSource? geminiCancellation;
    private IBrowserContext? geminiSession;
    private string? approvedAccount = RecorderPreferences.Load<string>(ConsentFile);
    private string? lastSummary;
    private string geminiStatus = "English summary · Audio only · First time? Select Options to sign in.";

    public string GeminiStatus
    {
        get => geminiStatus;
        private set => SetProperty(ref geminiStatus, value);
    }

    public bool CanSendToGemini => !isShuttingDown && geminiCancellation == null &&
        SelectedLibraryItem is { IsPlayable: true };
    public Visibility GeminiStopVisibility => geminiCancellation == null ? Visibility.Collapsed : Visibility.Visible;
    public Visibility GeminiSummaryVisibility => lastSummary == null ? Visibility.Collapsed : Visibility.Visible;
    internal string? LastGeminiSummary => lastSummary;

    private void RefreshGeminiCommands()
    {
        OnPropertyChanged(nameof(CanSendToGemini));
        OnPropertyChanged(nameof(GeminiStopVisibility));
        OnPropertyChanged(nameof(GeminiSummaryVisibility));
    }

    internal void ForgetGeminiAccount()
    {
        approvedAccount = null;
        GeminiStatus = RecorderPreferences.Save(ConsentFile, "")
            ? "You’ll be asked to confirm the account before each upload."
            : "Confirmation enabled for this session only. Could not update settings on disk.";
    }

    internal void OpenGemini(bool folder)
    {
        try
        {
            if (folder)
            {
                Directory.CreateDirectory(SummaryDirectory);
                Process.Start(new ProcessStartInfo(SummaryDirectory) { UseShellExecute = true });
                return;
            }
            if (geminiCancellation != null) return;
            var start = new ProcessStartInfo(EdgeExecutable) { UseShellExecute = false };
            start.ArgumentList.Add("--user-data-dir=" + GeminiProfile);
            start.ArgumentList.Add("--no-first-run");
            start.ArgumentList.Add("--disable-background-mode");
            start.ArgumentList.Add(BrowserFlow.Home);
            Process.Start(start);
            GeminiStatus = "Sign in with your Google account, then close that Edge window before sending.";
        }
        catch (Exception) { GeminiStatus = folder ? "Could not open Documents → GeminiBridge." : "Could not open Microsoft Edge."; }
    }

    internal void CancelGemini()
    {
        geminiCancellation?.Cancel();
        if (geminiSession is { } browser) _ = CloseGeminiAsync(browser);
    }

    private static async Task CloseGeminiAsync(IBrowserContext browser)
    {
        try { await browser.CloseAsync(); }
        catch (Exception) { /* A parallel shutdown may already have closed this dedicated context. */ }
    }

    internal async Task SendGeminiAsync(Func<string, string?, bool, Task<(bool Send, bool Remember)>> confirm)
    {
        if (!CanSendToGemini) return;
        if (!File.Exists(Path.Combine(GeminiProfile, "Local State")))
        {
            OpenGemini(false);
            return;
        }
        var target = CaptureLibraryActionTarget(requireManaged: false);
        using var cancellation = new CancellationTokenSource();
        var token = cancellation.Token;
        geminiCancellation = cancellation;
        lastSummary = null;
        RefreshGeminiCommands();
        DirectoryInfo? temp = null;
        bool attached = false;
        string title = target.DisplayName;
        string? remember = null;
        try
        {
            GeminiStatus = $"Preparing audio locally · {title}";
            var item = await ResolveCanonicalLibraryActionAsync(target);
            if (!IsCurrentLibraryActionTarget(target)) throw new OperationCanceledException();
            token.ThrowIfCancellationRequested();
            Directory.CreateDirectory(SummaryDirectory);
            temp = Directory.CreateTempSubdirectory("GeminiBridge-");
            var id = Guid.NewGuid().ToString("N");
            string audio = Path.Combine(temp.FullName, $"meeting-{id[..10]}.mp3");
            using (var guard = File.Open(item.MediaPath, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (guard.Length != item.MediaBytes || File.GetAttributes(item.MediaPath).HasFlag(FileAttributes.ReparsePoint))
                    throw new InvalidOperationException("The recording changed. Refresh the library and try again.");
                await Task.Run(() => WindowsAudio.ConvertAudio(item.MediaPath, audio, token), token);
            }
            token.ThrowIfCancellationRequested();
            if (!IsCurrentLibraryActionTarget(target)) throw new OperationCanceledException();
            GeminiStatus = $"Checking your Gemini account · {title}";
            using var playwright = await Playwright.CreateAsync();
            token.ThrowIfCancellationRequested();
            await using var browser = await playwright.Chromium.LaunchPersistentContextAsync(GeminiProfile, new()
            {
                ExecutablePath = EdgeExecutable, Headless = false, AcceptDownloads = false,
                ServiceWorkers = ServiceWorkerPolicy.Block, Args = ["--disable-background-mode"]
            });
            geminiSession = browser;
            token.ThrowIfCancellationRequested();
            var page = browser.Pages.FirstOrDefault() ?? await browser.NewPageAsync();
            await page.GotoAsync(BrowserFlow.Home, new() { WaitUntil = WaitUntilState.DOMContentLoaded, Timeout = 45000 });
            var flow = new BrowserFlow(page);
            async Task<bool> Approve(string? label)
            {
                if (token.IsCancellationRequested || !IsCurrentLibraryActionTarget(target)) return false;
                if (AccountConsent.Matches(approvedAccount, label)) return true;
                var key = AccountConsent.Fingerprint(label);
                GeminiStatus = $"Confirm the upload in Teams Recorder · {title}";
                var decision = await confirm(title, label, key != null);
                if (!decision.Send || token.IsCancellationRequested || !IsCurrentLibraryActionTarget(target)) return false;
                if (decision.Remember) remember = key;
                return true;
            }
            string notes = await flow.Send(audio, MeetingPrompt.Build(), approve: Approve, token: token,
                report: message =>
                {
                    if (!attached && !IsCurrentLibraryActionTarget(target)) throw new OperationCanceledException();
                    attached = true;
                    GeminiStatus = $"{message} · {title}";
                });
            lastSummary = $"{title}{Environment.NewLine}{Environment.NewLine}{notes}";
            var path = Path.Combine(SummaryDirectory, $"summary-{DateTime.Now:yyyyMMdd-HHmmss}-{id[..10]}.txt");
            await File.WriteAllTextAsync(path, lastSummary);
            GeminiStatus = $"Saved English summary · {title}";
            if (remember != null)
            {
                if (RecorderPreferences.Save(ConsentFile, remember))
                {
                    approvedAccount = remember;
                    GeminiStatus += " · One-click sending enabled";
                }
                else GeminiStatus += " · Could not save one-click preference";
            }
        }
        catch (Exception) when (lastSummary != null)
        { GeminiStatus = "Summary received. Use View summary to copy it if saving failed."; }
        catch (Exception) when (attached)
        { GeminiStatus = $"Check Gemini history before retrying. The audio may already have been sent · {title}"; }
        catch (Exception ex) when (token.IsCancellationRequested || ex is OperationCanceledException)
        { GeminiStatus = "Cancelled before upload."; }
        catch (InvalidOperationException ex) { GeminiStatus = ex.Message; }
        catch (Exception ex) when (ex is PlaywrightException or TimeoutException)
        { GeminiStatus = "Close the dedicated Edge window, then use Options to check your Gemini sign-in."; }
        catch (Exception)
        { GeminiStatus = "Check that the recording is playable and Documents is writable. Nothing was uploaded."; }
        finally
        {
            geminiSession = null;
            geminiCancellation = null;
            try { temp?.Delete(true); }
            catch (Exception) { GeminiStatus += $" Remove temporary audio in {temp?.FullName}."; }
            RefreshGeminiCommands();
        }
    }
}
