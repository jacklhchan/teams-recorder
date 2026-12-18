using System.Diagnostics;
using Microsoft.Playwright;
using Microsoft.UI.Xaml;
using TeamsRecorder.Windows.Application.Library;

namespace TeamsRecorder.Windows.WinUI;

public sealed partial class RecordingViewModel
{
    private const string ConsentFile = "gemini-approved-account-v1";
    private const string LanguageFile = "gemini-summary-language-v1";
    private static readonly string GeminiProfile = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Teams Recorder", "GeminiProfile");
    private static readonly string SummaryDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "GeminiBridge");
    private static string EdgeExecutable => new[] { Environment.SpecialFolder.ProgramFilesX86,
        Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.LocalApplicationData }
        .Select(dir => Path.Combine(Environment.GetFolderPath(dir), "Microsoft", "Edge", "Application", "msedge.exe"))
        .FirstOrDefault(File.Exists) ?? throw new InvalidOperationException("請先安裝 Microsoft Edge 才能使用 Gemini 摘要。");

    private CancellationTokenSource? geminiCancellation;
    private IBrowserContext? geminiSession;
    private string? approvedAccount = RecorderPreferences.Load<string>(ConsentFile);
    private string geminiSummaryLanguage = RecorderPreferences.Load<string>(LanguageFile) == "en" ? "en" : "zh-HK";
    private readonly Dictionary<RecordingLibrarySessionIdentity, string> geminiSummariesBySession = [];
    private string geminiStatus = (RecorderPreferences.Load<string>(LanguageFile) == "en" ? "英文摘要" : "繁體中文摘要") +
        " · 僅上傳音訊 · 首次使用請先按「選項」登入 Gemini。";

    public string GeminiStatus
    {
        get => geminiStatus;
        private set => SetProperty(ref geminiStatus, value);
    }

    public string GeminiSummaryLanguage => geminiSummaryLanguage;
    public string GeminiSummaryLanguageLabel => geminiSummaryLanguage == "en" ? "英文摘要" : "繁體中文摘要";

    public bool CanSendToGemini => !isShuttingDown && geminiCancellation == null &&
        SelectedLibraryItem is { IsPlayable: true };
    public Visibility GeminiStopVisibility => geminiCancellation == null ? Visibility.Collapsed : Visibility.Visible;
    public Visibility GeminiSummaryVisibility => LastGeminiSummary == null ? Visibility.Collapsed : Visibility.Visible;
    internal string? LastGeminiSummary =>
        SelectedLibraryItem is { Identity: var identity } &&
        geminiSummariesBySession.TryGetValue(identity, out var summary)
            ? summary
            : null;

    private async Task RestoreGeminiSummaryAsync(LibraryRecording? item)
    {
        if (item is null || geminiSummariesBySession.ContainsKey(item.Identity)) return;
        try
        {
            var summary = await Task.Run(() => GeminiSummaryStore.FindSummary(item.Identity, SummaryDirectory));
            if (summary != null && !isShuttingDown && SelectedLibraryItem?.Identity == item.Identity &&
                geminiSummariesBySession.TryAdd(item.Identity, summary))
                OnPropertyChanged(nameof(GeminiSummaryVisibility));
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            if (SelectedLibraryItem?.Identity == item.Identity && geminiCancellation == null)
                GeminiStatus = "未能讀取文件資料夾內的 Gemini 摘要。";
        }
    }

    private void RefreshGeminiCommands()
    {
        OnPropertyChanged(nameof(CanSendToGemini));
        OnPropertyChanged(nameof(GeminiStopVisibility));
        OnPropertyChanged(nameof(GeminiSummaryVisibility));
        OnPropertyChanged(nameof(GeminiSummaryLanguage));
        OnPropertyChanged(nameof(GeminiSummaryLanguageLabel));
    }

    internal void SetGeminiSummaryLanguage(string language)
    {
        var normalized = language == "en" ? "en" : "zh-HK";
        if (geminiSummaryLanguage == normalized) return;
        geminiSummaryLanguage = normalized;
        _ = RecorderPreferences.Save(LanguageFile, normalized);
        GeminiStatus = $"{GeminiSummaryLanguageLabel} · 僅上傳音訊。";
        RefreshGeminiCommands();
    }

    internal void ForgetGeminiAccount()
    {
        approvedAccount = null;
        GeminiStatus = RecorderPreferences.Save(ConsentFile, "")
            ? "已重設：之後每次上傳前都會再次請您確認 Google 帳戶。"
            : "僅於本次工作階段啟用每次確認，未能寫入本機設定。";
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
            GeminiStatus = "請於專用 Edge 視窗登入 Google 帳戶，登入後關閉該視窗再傳送。";
        }
        catch (Exception) { GeminiStatus = folder ? "無法開啟「文件 → GeminiBridge」資料夾。" : "無法啟動 Microsoft Edge。"; }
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
        var language = geminiSummaryLanguage;
        var languageLabel = language == "en" ? "英文摘要" : "繁體中文摘要";
        using var cancellation = new CancellationTokenSource();
        var token = cancellation.Token;
        geminiCancellation = cancellation;
        RefreshGeminiCommands();
        DirectoryInfo? temp = null;
        bool attached = false;
        string title = target.DisplayName;
        string? remember = null;
        string? receivedSummary = null;
        try
        {
            GeminiStatus = $"正在本機準備音訊 · {title}";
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
                    throw new InvalidOperationException("錄音檔案已變更，請重新整理錄音庫後再試。");
                await Task.Run(() => WindowsAudio.ConvertAudio(item.MediaPath, audio, token), token);
            }
            token.ThrowIfCancellationRequested();
            if (!IsCurrentLibraryActionTarget(target)) throw new OperationCanceledException();
            GeminiStatus = $"正在確認 Gemini 帳戶 · {title}";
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
                GeminiStatus = $"請在 Teams Recorder 確認上傳 · {title}";
                var decision = await confirm(title, label, key != null);
                if (!decision.Send || token.IsCancellationRequested || !IsCurrentLibraryActionTarget(target)) return false;
                if (decision.Remember) remember = key;
                return true;
            }
            string notes = await flow.Send(audio, MeetingPrompt.Build("summary", language), approve: Approve, token: token,
                report: message =>
                {
                    if (!attached && !IsCurrentLibraryActionTarget(target)) throw new OperationCanceledException();
                    attached = true;
                    GeminiStatus = $"{message} · {title}";
                });
            receivedSummary = $"{title.ReplaceLineEndings(" ")}{Environment.NewLine}{Environment.NewLine}{notes}";
            geminiSummariesBySession[target.Identity] = notes.Trim();
            var path = Path.Combine(SummaryDirectory,
                $"summary-{DateTime.Now:yyyyMMdd-HHmmssfff}-{id[..10]}-{GeminiSummaryStore.SummaryKey(target.Identity)}.txt");
            var pending = path + ".pending";
            await File.WriteAllTextAsync(pending, receivedSummary);
            File.Move(pending, path);
            GeminiStatus = $"已儲存{languageLabel} · {title}";
            if (remember != null)
            {
                if (RecorderPreferences.Save(ConsentFile, remember))
                {
                    approvedAccount = remember;
                    GeminiStatus += " · 已啟用單鍵傳送";
                }
                else GeminiStatus += " · 未能儲存單鍵傳送偏好";
            }
        }
        catch (Exception) when (receivedSummary != null)
        { GeminiStatus = "已收到摘要，但寫入檔案失敗；請按「檢視摘要」複製內容。"; }
        catch (Exception) when (attached)
        { GeminiStatus = $"重試前請先檢查 Gemini 對話紀錄，音訊可能已經上傳 · {title}"; }
        catch (Exception ex) when (token.IsCancellationRequested || ex is OperationCanceledException)
        { GeminiStatus = "已在上傳前取消。"; }
        catch (InvalidOperationException ex) { GeminiStatus = ex.Message; }
        catch (Exception ex) when (ex is PlaywrightException or TimeoutException)
        { GeminiStatus = "請先關閉專用的 Edge 視窗，再透過「選項」確認 Gemini 登入狀態。"; }
        catch (Exception)
        { GeminiStatus = "請確認錄音可正常播放且「文件」資料夾可寫入。未上傳任何檔案。"; }
        finally
        {
            geminiSession = null;
            geminiCancellation = null;
            try { temp?.Delete(true); }
            catch (Exception) { GeminiStatus += $" 請手動清除暫存音訊：{temp?.FullName}"; }
            RefreshGeminiCommands();
        }
    }
}
