namespace TeamsRecorder.Windows.Application.Library;

public static class GeminiSummaryStore
{
    // Title, tags and favourites can change independently of the recording.
    public static string SummaryKey(RecordingLibrarySessionIdentity id)
    {
        var value = FormattableString.Invariant(
            $"{id.MediaPath.ToUpperInvariant()}|{id.MediaLength}|{id.MediaCreationUtcTicks}|{id.MediaLastWriteUtcTicks}");
        return Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
            System.Text.Encoding.UTF8.GetBytes(value)))[..32];
    }

    public static string? FindSummary(RecordingLibrarySessionIdentity id, string directory)
    {
        if (!Directory.Exists(directory)) return null;
        var folder = Path.GetFileName(id.FolderPath);
        var key = SummaryKey(id);
        var legacy = id.IsManaged && Path.GetFileName(id.MediaPath) is ("recording.mp4" or "recording.m4a") && System.Text.RegularExpressions.Regex.IsMatch(folder,
            @"^(meeting|manual)-\d{8}-\d{9}$");
        foreach (var file in new DirectoryInfo(directory).EnumerateFiles("summary-*.txt")
                     .OrderByDescending(f => f.Name, StringComparer.Ordinal))
        {
            var linked = file.Name.EndsWith($"-{key}.txt", StringComparison.Ordinal);
            if (!linked && !(legacy && System.Text.RegularExpressions.Regex.IsMatch(file.Name,
                    @"^summary-\d{8}-\d{6}-[a-f0-9]{10}\.txt$"))) continue;
            try
            {
                if ((file.Attributes & FileAttributes.ReparsePoint) != 0 || file.Length > 4_000_000 ||
                    file.LastWriteTimeUtc.Ticks < id.MediaLastWriteUtcTicks) continue;
                using var reader = file.OpenText();
                var header = reader.ReadLine();
                if (!linked && header != folder) continue;
                var body = reader.ReadToEnd().Trim();
                if (body.Length > 0) return body;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
        return null;
    }
}
