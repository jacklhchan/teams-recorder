using System.IO;
using Microsoft.Playwright;
using System.Text.RegularExpressions;

sealed class BrowserFlow(IPage page)
{
    public const string Home = "https://gemini.google.com/app";
    private ILocator Editor => page.Locator("rich-textarea [contenteditable=true]:visible, [role=textbox][contenteditable=true]:visible, .ql-editor[contenteditable=true]:visible").First;
    private ILocator Responses => page.Locator("model-response:visible")
        .Or(page.GetByRole(AriaRole.Region, new() { Name = "Gemini", Exact = true }))
        .Filter(new() { HasTextRegex = new Regex(@"\S") });

    internal async Task<string?> ReadSummaryAsync(string marker)
    {
        if (new Uri(page.Url).GetLeftPart(UriPartial.Authority) != "https://gemini.google.com")
            return null;
        // Gemini may render several markdown fragments inside a single response.
        // Read the whole reply, excluding the prompt and any actions after the marker.
        var replies = Responses;
        int count = await replies.CountAsync();
        for (int i = 0; i < count; i++)
        {
            var reply = replies.Nth(i);
            if (!await reply.IsVisibleAsync()) continue;
            var text = await reply.InnerTextAsync(new() { Timeout = 3000 });
            var end = Regex.Match(text,
                @"(?m)(?:^|[\t \u200B]+)[`*""']*" + Regex.Escape(marker) + @"[`*""'。．.!！]*[\t \r\u200B]*$",
                RegexOptions.CultureInvariant);
            if (!end.Success) continue;
            var summary = Regex.Replace(text[..end.Index],
                @"(?m)^[ \t]*meeting-[a-f0-9]{10}\.mp3[ \t]*\r?\n?", "").Trim();
            if (summary.Length > 0 && !summary.Contains(marker, StringComparison.Ordinal)) return summary;
        }
        return null;
    }
    private ILocator Button(string pattern) => page.GetByRole(AriaRole.Button, new()
        { NameRegex = new Regex(pattern, RegexOptions.IgnoreCase) }).First;

    private void VerifyPage()
    {
        var url = new Uri(page.Url);
        if (url.GetLeftPart(UriPartial.Authority) != "https://gemini.google.com" ||
            !Regex.IsMatch(url.AbsolutePath, @"^/(u/\d+/)?app/?$"))
            throw new InvalidOperationException("Open Gemini and sign in, then close the dedicated window.");
    }

    public async Task Check()
    {
        VerifyPage();
        if (await page.Locator("a[href*='accounts.google.com']:visible").Filter(new() {
            HasTextRegex = new Regex("Sign in|登入|登录", RegexOptions.IgnoreCase) }).CountAsync() > 0)
            throw new InvalidOperationException("Select Open Gemini to sign in, then close the separate Edge window.");
        try { await Editor.WaitForAsync(new() { Timeout = 20000 }); }
        catch (TimeoutException) { throw new InvalidOperationException("Gemini is not ready. Check your sign-in in Edge."); }
        if (await page.Locator("a[href*='accounts.google.com/ServiceLogin']:visible, a[href*='accounts.google.com/InteractiveLogin']:visible").CountAsync() > 0 ||
            await Button("^(Sign in|登入|登录)$").IsVisibleAsync())
            throw new InvalidOperationException("Select Open Gemini to sign in, then close the separate Edge window.");
        if (await Responses.CountAsync() > 0 || !string.IsNullOrWhiteSpace(await Editor.InnerTextAsync()))
            throw new InvalidOperationException("This chat is not empty. Start a new chat and try again.");
    }

    public async Task<string> Send(string audio, string prompt, Func<string, bool>? confirm = null, Action<string>? report = null,
        Func<string?, Task<bool>>? approve = null, CancellationToken token = default)
    {
        await Check();
        // The account menu loads independently of the editor. Hidden mobile/desktop
        // duplicates must not mask the active control.
        var account = page.Locator("[aria-label*='Google Account' i], [aria-label*='Google 帳戶'], [aria-label*='Google 帳號'], [aria-label*='Google 账号'], [aria-label*='Google 帐号'], a[href*='accounts.google.com/SignOutOptions'][aria-label]")
            .Filter(new() { Visible = true }).First;
        try { await account.WaitForAsync(new() { State = WaitForSelectorState.Visible, Timeout = 20000 }); }
        catch (TimeoutException)
        {
            throw new InvalidOperationException("Google account menu not found after 20 seconds. Check your profile in the dedicated Edge window. Nothing uploaded.");
        }
        VerifyPage();
        string? label = await account.GetAttributeAsync("aria-label");
        if (string.IsNullOrWhiteSpace(label))
            throw new InvalidOperationException("Google account label unavailable. Nothing uploaded.");
        if (confirm != null && !confirm(label ?? "Check the account in the upper right corner of Edge."))
            throw new OperationCanceledException();
        if (approve != null && !await approve(label)) throw new OperationCanceledException();
        async Task VerifyRecipient()
        {
            token.ThrowIfCancellationRequested();
            VerifyPage();
            if (!await account.IsVisibleAsync() || await account.GetAttributeAsync("aria-label") != label)
                throw new InvalidOperationException("The Google account changed. Check Gemini before trying again.");
            VerifyPage();
            token.ThrowIfCancellationRequested();
        }
        await VerifyRecipient();
        var file = page.Locator("input[type=file]:not([webkitdirectory]):not([accept^='image/'])");
        if (await file.CountAsync() == 1)
        {
            await VerifyRecipient();
            report?.Invoke("Uploading audio. Keep the Edge window open.");
            await file.SetInputFilesAsync(audio);
        }
        else
        {
            await Button("Upload files and images|Add files|Add attachment|Open upload|新增檔案|上傳檔案|上传文件|加入檔案|新增附件")
                .ClickAsync(new() { Timeout = 8000 });
            var local = page.GetByText(new Regex("^(Upload files?|Upload from computer|上傳檔案|上传文件|從電腦上傳)$", RegexOptions.IgnoreCase)).First;
            var chooser = await page.RunAndWaitForFileChooserAsync(
                () => local.ClickAsync(new() { Timeout = 8000 }), new() { Timeout = 10000 });
            await VerifyRecipient();
            report?.Invoke("Uploading audio. Keep the Edge window open.");
            await chooser.SetFilesAsync(audio);
        }
        Console.WriteLine("Checking the attachment…");
        string name = Path.GetFileNameWithoutExtension(audio);
        var chip = page.GetByText(name).Or(page.Locator($"[aria-label*='{name}'],[title*='{name}']")).First;
        await chip.WaitForAsync(new() { State = WaitForSelectorState.Attached, Timeout = 60000 });
        string marker = "END-" + Guid.NewGuid().ToString("N")[..12];
        await VerifyRecipient();
        await Editor.FillAsync(prompt + " On the final line write only " + marker);
        var send = Button("^(Send( message| prompt)?|Submit|傳送(訊息|提示)?|送出|提交|发送(消息)?)$");
        await send.ClickAsync(new() { Trial = true, Timeout = 120000 });
        VerifyPage();
        if (await chip.CountAsync() == 0 || await Responses.CountAsync() != 0)
            throw new InvalidOperationException("Could not verify the attachment. Check the chat before retrying.");
        await VerifyRecipient();
        await send.ClickAsync(new() { Timeout = 5000 });
        report?.Invoke("Waiting for Gemini. Long meetings can take several minutes.");
        Console.WriteLine("Sent. Waiting for the full response.");
        var clock = System.Diagnostics.Stopwatch.StartNew();
        while (clock.Elapsed < TimeSpan.FromMinutes(10))
        {
            await Task.Delay(1000, token);
            if (page.IsClosed) break;
            if (await ReadSummaryAsync(marker) is { } summary) return summary;
        }
        throw new TimeoutException("Could not confirm a complete response. Open Gemini and check your chat history before retrying.");
    }
}
