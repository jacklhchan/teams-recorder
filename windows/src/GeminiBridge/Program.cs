using Microsoft.Playwright;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

Console.OutputEncoding = Encoding.UTF8;
try { return await Run(args); }
catch (Exception e)
{
    Console.Error.WriteLine(e.Message.Split('\n')[0]);
    if (e is PlaywrightException || e is TimeoutException)
        Console.Error.WriteLine("Browser action failed. Close the dedicated Edge window and check your chat before retrying.");
    return 1;
}

static async Task<int> Run(string[] args)
{
    if (args.Length == 0 || args[0] is not ("login" or "check" or "send" or "self-test"))
    {
        Console.WriteLine("""
            GeminiBridge login
            GeminiBridge check
            GeminiBridge send --file "meeting.mp4" [--template meeting-minutes|actions|summary] [--language zh-HK|en] [--yes] [--background]
            GeminiBridge self-test
            """ );
        return args.Length == 0 ? 0 : 2;
    }
    string command = args[0];
    bool test = command == "self-test", automatic = false, background = false;
    string? input = null;
    string template = "summary", language = "en";
    for (int i = 1; i < args.Length; ++i)
    {
        switch (args[i])
        {
            case "--background": background = true; break;
            case "--yes" when command == "send": automatic = true; break;
            case "--file" when command == "send" && input == null && i+1 < args.Length: input = args[++i]; break;
            case "--template" when command == "send" && i+1 < args.Length: template = args[++i]; break;
            case "--language" when command == "send" && i+1 < args.Length: language = args[++i]; break;
            default: throw new ArgumentException("Unknown or incomplete option.");
        }
    }
    if (background && (command == "login" || command == "send" && !automatic))
        throw new ArgumentException("Background sending requires --yes. Use a visible window to sign in.");
    string prompt = MeetingPrompt.Build(template, language);
    var profile = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "Teams Recorder", "GeminiProfile");
    string browser = OperatingSystem.IsWindows()
        ? new[] { Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.LocalApplicationData }
            .Select(dir => Path.Combine(Environment.GetFolderPath(dir), "Microsoft", "Edge", "Application", "msedge.exe"))
            .FirstOrDefault(File.Exists) ?? throw new FileNotFoundException("Please install Microsoft Edge.")
        : "/usr/bin/chromium";
    if (command == "login")
    {
        var start = new ProcessStartInfo(browser) { UseShellExecute = false };
        start.ArgumentList.Add("--user-data-dir=" + profile);
        start.ArgumentList.Add("--no-first-run");
        start.ArgumentList.Add(BrowserFlow.Home);
        Process.Start(start);
        Console.WriteLine("Sign in to Gemini and close the dedicated Edge window. Then run check.");
        return 0;
    }
    var temp = Directory.CreateTempSubdirectory("gemini-bridge-");
    try
    {
        string mp3 = Path.Combine(temp.FullName, "meeting-" + Guid.NewGuid().ToString("N")[..10] + ".mp3");
        if (test) profile = Path.Combine(temp.FullName, "profile");
        if (test || command == "send")
        {
            if (!test && (!File.Exists(input) || !new[] { ".wav", ".mp4", ".m4a", ".mp3", ".mkv", ".webm" }
                    .Contains(Path.GetExtension(input), StringComparer.OrdinalIgnoreCase)))
                throw new ArgumentException("Use --file to choose one supported local recording.");
            await Audio.Prepare(test ? null : Path.GetFullPath(input!), mp3);
            Console.WriteLine($"Prepared {new FileInfo(mp3).Length / 1e6:0.00} MB of audio.");
        }

        using var pw = await Playwright.CreateAsync();
        // Playwright talks to its own Chromium instance by private pipe. No open TCP port.
        await using var context = await pw.Chromium.LaunchPersistentContextAsync(profile, new()
        {
            ExecutablePath = browser, Headless = test || background, ServiceWorkers = ServiceWorkerPolicy.Block,
            AcceptDownloads = false, Args = ["--disable-background-mode"]
        });
        if (test) await Fixture.Install(context);
        var page = context.Pages.FirstOrDefault() ?? await context.NewPageAsync();
        await page.GotoAsync(BrowserFlow.Home, new() { WaitUntil = WaitUntilState.DOMContentLoaded, Timeout = 45000 });
        var flow = new BrowserFlow(page);
        await flow.Check();
        if (command == "check") { Console.WriteLine("Gemini chat is ready. No upload performed."); return 0; }
        if (test)
        {
            try
            {
                await flow.Send(mp3, prompt, _ => false);
                throw new Exception("Declining an upload did not stop the operation.");
            }
            catch (OperationCanceledException) { }
            if (await page.Locator("input[type=file]").EvaluateAsync<int>("el => el.files.length") != 0)
                throw new Exception("File attached before confirmation.");
            Console.WriteLine("PASS cancelling leaves the attachment empty.");
            string? key = AccountConsent.Fingerprint("Google Account: Demo (demo@example.org)");
            if (!AccountConsent.Matches(key, "Demo (demo@example.org)") ||
                AccountConsent.Matches(key, null) || AccountConsent.Matches(key, "Google Account") ||
                AccountConsent.Matches(key, "demo@example.org staff@example.org") ||
                AccountConsent.Matches(key, "Test (someone@example.org)"))
                throw new Exception("Account consent matching failed.");
            try
            {
                await flow.Send(mp3, prompt, approve: async label =>
                {
                    await page.Locator("#profile").EvaluateAsync("a => a.setAttribute('aria-label','Google Account: Other (other@example.org)')");
                    return AccountConsent.Matches(key, label);
                });
                throw new Exception("Account changed during approval.");
            }
            catch (InvalidOperationException ex) when (ex.Message.Contains("account changed")) { }
            if (await page.Locator("input[type=file]").EvaluateAsync<int>("el => el.files.length") != 0)
                throw new Exception("Attachment exposed to a different account.");
            Console.WriteLine("PASS switching accounts after approval blocks the attachment.");
            await page.GotoAsync(BrowserFlow.Home);
        }
        if (!automatic && !test)
        {
            Console.WriteLine($"Check the browser account. Upload audio from {Path.GetFileName(input)} to Gemini for {template}? Type SEND to confirm.");
            if (Console.ReadLine() != "SEND") { Console.WriteLine("Cancelled."); return 2; }
        }
        string folder = test ? temp.FullName : Path.GetDirectoryName(Path.GetFullPath(input!))!;
        string output = Path.Combine(folder, $"gemini-{template}-{DateTime.Now:yyyyMMdd-HHmmss}-{Guid.NewGuid():N}.md");
        // Reserve the destination before uploading so a read-only folder fails locally.
        using (File.Create(output + ".pending")) { }
        string result;
        try
        {
            result = test
                ? await flow.Send(mp3, prompt, approve: label =>
                    Task.FromResult(AccountConsent.Matches(AccountConsent.Fingerprint("demo@example.org"), label)))
                : await flow.Send(mp3, prompt);
            await File.WriteAllTextAsync(output + ".pending", result);
            File.Move(output + ".pending", output);
        }
        finally
        {
            if (File.Exists(output + ".pending") && new FileInfo(output + ".pending").Length == 0)
                File.Delete(output + ".pending");
        }
        if (test)
        {
            if (await File.ReadAllTextAsync(output) != Fixture.Answer) throw new Exception("Unexpected test response.");
            await page.GotoAsync(BrowserFlow.Home + "?menu");
            if (await flow.Send(mp3, prompt) != Fixture.Answer) throw new Exception("File chooser test failed.");
            Console.WriteLine("PASS simulated audio, attachment, English summary prompt, submission, completion and save. Local fixture only.");
        }
        else Console.WriteLine($"Saved {output}");
        return 0;
    }
    finally
    {
        try { temp.Delete(true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        { Console.Error.WriteLine($"Could not clean up temporary files. Check {temp.FullName}"); }
    }
}

static class Audio
{
    public static async Task Prepare(string? input, string output)
    {
        string ffmpeg = OperatingSystem.IsWindows()
            ? new[] { Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "ffmpeg", "bin", "ffmpeg.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WinGet", "Links", "ffmpeg.exe") }
                .FirstOrDefault(File.Exists) ?? throw new FileNotFoundException("Place ffmpeg.exe next to GeminiBridge.exe.")
            : "/usr/bin/ffmpeg";
        var start = new ProcessStartInfo(ffmpeg) { UseShellExecute = false, CreateNoWindow = true };
        string[] source = input == null ? ["-f","lavfi","-i","sine=frequency=440:duration=2"]
            : ["-protocol_whitelist","file","-i",input];
        string[] options = ["-nostdin","-n","-v","error","-xerror",..source,"-map","0:a:0","-vn","-map_metadata","-1",
            "-map_chapters","-1","-t","10801","-ac","1","-ar","24000","-c:a","libmp3lame","-b:a","64k","-write_xing","0",output];
        foreach (var arg in options) start.ArgumentList.Add(arg);
        using var process = Process.Start(start) ?? throw new IOException("Could not start FFmpeg.");
        await process.WaitForExitAsync();
        if (process.ExitCode != 0 || !File.Exists(output) || new FileInfo(output).Length < 500)
            throw new IOException("Audio conversion failed. Check FFmpeg and your recording.");
        // CBR 64 kbps = 8000 bytes/s. Allow codec padding, never submit a truncated long meeting.
        if (new FileInfo(output).Length > 10800L * 8000 + 2048)
            throw new IOException("Split recordings longer than three hours. Nothing was uploaded.");
    }
}
