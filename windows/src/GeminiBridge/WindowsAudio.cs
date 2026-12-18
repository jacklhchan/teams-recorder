using System.IO;
using NAudio.Wave;

internal static class WindowsAudio
{
    internal static void ConvertAudio(string source, string target, CancellationToken cancel)
    {
        using var reader = new MediaFoundationReader(source);
        if (reader.TotalTime > TimeSpan.FromHours(3))
            throw new InvalidOperationException("This recording is longer than three hours. Split it into shorter clips first.");
        using var mono = new MediaFoundationResampler(reader, new WaveFormat(44100, 16, 1));
        MediaFoundationEncoder.EncodeToMp3(new CancellableAudio(mono, cancel), target, 64000);
        cancel.ThrowIfCancellationRequested();
        var size = new FileInfo(target).Length;
        if (size is < 512 or > 100000000) throw new InvalidOperationException("The audio is empty or too large. Try a shorter clip.");
        using var check = new MediaFoundationReader(target);
        if (Math.Abs((reader.TotalTime - check.TotalTime).TotalSeconds) > 2)
            throw new InvalidOperationException("The converted audio length differs from the original. Nothing was uploaded.");
    }

    private sealed class CancellableAudio(IWaveProvider source, CancellationToken token) : IWaveProvider
    {
        public WaveFormat WaveFormat => source.WaveFormat;
        public int Read(byte[] buffer, int offset, int count)
        {
            token.ThrowIfCancellationRequested();
            return source.Read(buffer, offset, count);
        }
    }

}
