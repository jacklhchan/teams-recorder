using System.Text.Json;
using System.Security.Cryptography;
using System.Text;
using TeamsRecorder.Windows.Application;

namespace TeamsRecorder.Windows.WinUI;

internal static class RecorderPreferences
{
    private static readonly string Root = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Teams Recorder", "Playback");
    public static RecordingProfile Current { get; private set; } = Load<RecordingProfile>("profile") ?? new();
    public static string Key(string path) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(Path.GetFullPath(path).ToUpperInvariant())));

    public static T? Load<T>(string name)
    {
        try { return JsonSerializer.Deserialize<T>(File.ReadAllText(Path.Combine(Root, name + ".json"))); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { return default; }
    }

    public static bool Save<T>(string name, T value)
    {
        try
        {
            Directory.CreateDirectory(Root);
            string file = Path.Combine(Root, name + ".json");
            File.WriteAllText(file + ".tmp", JsonSerializer.Serialize(value));
            File.Move(file + ".tmp", file, true);
            if (value is RecordingProfile profile) Current = profile;
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}
