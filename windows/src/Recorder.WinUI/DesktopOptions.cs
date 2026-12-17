using Microsoft.Win32;
using System.Text.Json;
using System.Net.Http;
using System.Reflection;

namespace TeamsRecorder.Windows.WinUI;

internal static class DesktopOptions
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string Name = "Teams Recorder";
    public static bool StartsWithWindows()
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(Name) != null;
    }

    public static void SetStartup(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (enabled && Environment.ProcessPath is string path) key.SetValue(Name, $"\"{path}\"");
        else key.DeleteValue(Name, false);
    }

    public static async Task<string> CheckReleaseAsync()
    {
        try
        {
            using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(8) };
            client.DefaultRequestHeaders.UserAgent.ParseAdd("TeamsRecorder-Windows");
            using var releases = JsonDocument.Parse(await client.GetStringAsync(
                "https://api.github.com/repos/jacklhchan/teams-recorder/releases"));
            var current = Assembly.GetExecutingAssembly().GetName().Version!;
            foreach (var entry in releases.RootElement.EnumerateArray())
            {
                if (entry.GetProperty("prerelease").GetBoolean() || entry.GetProperty("draft").GetBoolean()) continue;
                var tag = entry.GetProperty("tag_name").GetString() ?? "";
                if (!tag.Contains("win", StringComparison.OrdinalIgnoreCase) &&
                    !entry.GetProperty("assets").EnumerateArray().Any(a =>
                        a.GetProperty("name").GetString()?.Contains("win", StringComparison.OrdinalIgnoreCase) == true)) continue;
                var match = System.Text.RegularExpressions.Regex.Match(tag, @"\d+\.\d+\.\d+(?:\.\d+)?");
                if (Version.TryParse(match.Value, out var available))
                    return available > current ? $"有 Windows 新版本 {available}，請到 GitHub 查看。" : "已是最新發行版。";
            }
            return "未找到可比較的 Windows 發行版。";
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or JsonException or InvalidOperationException or KeyNotFoundException)
        { return "未能檢查更新。"; }
    }
}
