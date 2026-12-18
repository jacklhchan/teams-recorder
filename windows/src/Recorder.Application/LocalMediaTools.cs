using System.Diagnostics;
using System.Globalization;

namespace TeamsRecorder.Windows.Application;

/// <summary>Local decoding and exports. Never edits the original session.</summary>
public sealed class LocalMediaTools(string executable)
{
    public static string Tracks(string session) => Path.Combine(session, "speech-tracks.s16le");

    private Process Start(IEnumerable<string> args, bool redirectStandardOutput)
    {
        if (!Path.IsPathFullyQualified(executable) || !File.Exists(executable))
            throw new FileNotFoundException("需要 FFmpeg，請將 ffmpeg.exe 放在程式旁或 Program Files\\ffmpeg\\bin。");
        var info = new ProcessStartInfo(executable)
        {
            CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = redirectStandardOutput,
            RedirectStandardError = true
        };
        foreach (string option in new[] { "-nostdin", "-v", "error", "-n", "-protocol_whitelist", "file,pipe" }.Concat(args))
            info.ArgumentList.Add(option);
        return Process.Start(info) ?? throw new IOException("未能啟動 FFmpeg。");
    }

    private static async Task Finish(Process process, Task<string> errors, CancellationToken token)
    {
        await process.WaitForExitAsync(CancellationToken.None).ConfigureAwait(false);
        var error = await errors.ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        if (process.ExitCode != 0 || error.Length != 0)
            throw new InvalidDataException("媒體解碼或匯出失敗，請檢查來源、編碼器及可用空間。");
    }

    private static void Stop(Process process)
    {
        try { if (!process.HasExited) process.Kill(); }
        catch (InvalidOperationException) { /* exited during cancellation */ }
        catch (System.ComponentModel.Win32Exception) when (process.HasExited) { }
    }

    public async Task<string> ExportAsync(string source, string destination, string format,
        double start, double end, bool remix, double computer, double microphone, CancellationToken token)
    {
        if (format is not ("mp3" or "m4a" or "wav" or "mp4") || (remix && format == "mp4") ||
            !double.IsFinite(start) || !double.IsFinite(end) || start < 0 || end < 0 || end > 0 && end <= start ||
            !double.IsFinite(computer) || !double.IsFinite(microphone) ||
            computer is < 0 or > 3 || microphone is < 0 or > 3)
            throw new ArgumentException("請檢查時間範圍及格式。分軌混音只支援音訊格式。");
        if (!File.Exists(source) || (File.GetAttributes(source) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("找不到可用的本機來源檔。");
        Directory.CreateDirectory(destination);
        var output = Path.Combine(destination, $"Meeting-{DateTime.Now:yyyyMMdd-HHmmss}-{Guid.NewGuid():N}.{format}");
        var pending = output + ".partial." + format;
        List<string> args = [];
        if (remix)
        {
            args.AddRange(["-f", "s16le", "-ar", "48000", "-ac", "2", "-i", Path.GetFullPath(source),
                "-ss", start.ToString("0.###", CultureInfo.InvariantCulture)]);
        }
        else
        {
            if (start > 0) args.AddRange(["-ss", start.ToString("0.###", CultureInfo.InvariantCulture)]);
            args.AddRange(["-i", Path.GetFullPath(source)]);
        }
        if (end > 0) args.AddRange(["-t", (end - start).ToString("0.###", CultureInfo.InvariantCulture)]);
        if (format == "mp4") args.AddRange(["-map", "0:v:0", "-c:v", "libx264", "-preset", "veryfast"]);
        args.AddRange(["-map", "0:a:0", "-map_metadata", "-1", "-map_chapters", "-1"]);
        if (remix)
            args.AddRange(["-af", FormattableString.Invariant($"pan=mono|c0={computer:0.###}*c0+{microphone:0.###}*c1,alimiter=limit=0.95:level=false:latency=true")]);
        args.AddRange(["-c:a", format switch { "wav" => "pcm_s16le", "mp3" => "libmp3lame", _ => "aac" },
            "-abort_on", "empty_output", pending]);
        try
        {
            using var process = Start(args, redirectStandardOutput: false);
            using var registration = token.Register(() => Stop(process));
            var errors = process.StandardError.ReadToEndAsync();
            await Finish(process, errors, token);
            token.ThrowIfCancellationRequested();
            File.Move(pending, output);
            return output;
        }
        finally { if (File.Exists(pending)) File.Delete(pending); }
    }

    public async Task<(byte[] Peaks, double Seconds)> InspectAsync(string source, CancellationToken token)
    {
        if (!File.Exists(source) || (File.GetAttributes(source) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("找不到可用的本機來源檔。");
        // Decode once. Keep only the peak of each 100ms bucket.
        using var process = Start(["-xerror", "-i", Path.GetFullPath(source), "-map", "0:a:0",
            "-ac", "1", "-ar", "8000", "-f", "u8", "pipe:1"], redirectStandardOutput: true);
        using var registration = token.Register(() => Stop(process));
        var errors = process.StandardError.ReadToEndAsync();
        byte[] buffer = new byte[800];
        List<byte> peaks = [];
        long total = 0;
        while (true)
        {
            int count = await process.StandardOutput.BaseStream.ReadAtLeastAsync(buffer, buffer.Length, false, token)
                .ConfigureAwait(false);
            if (count == 0) break;
            total += count;
            int peak = 0;
            for (int i = 0; i < count; ++i) peak = Math.Max(peak, Math.Abs(buffer[i] - 128));
            peaks.Add((byte)peak);
        }
        await Finish(process, errors, token);
        if (total == 0) throw new InvalidDataException("沒有音訊。");
        return (peaks.ToArray(), total / 8000d);
    }
}
