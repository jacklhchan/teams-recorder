using System.Runtime.InteropServices;

namespace TeamsRecorder.Windows.Application;

public sealed record RecordingProfile(int Height = 1080, int Fps = 30, bool Split = false,
    int SilenceMinutes = 5, bool Compact = false, int Theme = 0, bool CheckUpdates = false)
{
    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(nint handle, out Rect rect);
    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    public NativeSelectedWindowAvRequest Apply(NativeSelectedWindowAvRequest request)
    {
        int width = Height == 720 ? 1280 : 1920;
        int height = Height == 720 ? 720 : 1080;
        if (Height == 0 && request.WindowTarget is { } window && OperatingSystem.IsWindows() &&
            GetWindowRect(window.WindowHandle, out var rect))
        {
            width = Math.Clamp(rect.Right - rect.Left, 2, width) & ~1;
            height = Math.Clamp(rect.Bottom - rect.Top, 2, height) & ~1;
        }
        return request with { VideoWidth = (uint)width, VideoHeight = (uint)height,
            VideoFrameRate = Fps is 5 or 15 ? (uint)Fps : 30u,
            VideoBitRate = height <= 720 ? 2500000u : 5000000u };
    }

    public double HoursRemaining(long bytes) =>
        Math.Max(0, bytes - 1024L * 1024 * 1024) / 3600d /
        ((Height == 720 ? 2500000 : 5000000) / 8 + 32000 + (Split ? 192000 : 0));
}
