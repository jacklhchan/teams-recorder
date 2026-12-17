using Recorder.Core;
using TeamsRecorder.Windows.Application;

internal static class RecordingProtectionTests
{
    public static void Profile()
    {
        var config = new RecordingProfile(720, 15, true);
        var request = config.Apply(new NativeSelectedWindowAvRequest(NativeSelectedAudioSource.SystemLoopback, "a", "v"));
        Check(request.VideoWidth == 1280 && request.VideoHeight == 720 && request.VideoFrameRate == 15);
        Check(config.HoursRemaining(100) == 0);
        Check(config.HoursRemaining(8L << 30) < (config with { Split = false }).HoursRemaining(8L << 30));
        Check((config with { Fps = -1 }).Apply(request).VideoFrameRate == 30);
    }

    public static void Meeting()
    {
        var machine = new TeamsAutoMeetingMachine(stopDebounceSeconds: 30);
        var state = new TeamsAutoMeetingSnapshot(true, false, RecordingOwner.TeamsAutomatic,
            new TeamsAutoMeetingState.StopCountdown(1));
        var kept = machine.Reduce(state, new TeamsAutoMeetingEvent.KeepRecording());
        Check(kept.Snapshot.RecordingOwner == RecordingOwner.Manual);
        Check(kept.Commands.Single() is TeamsAutoMeetingCommand.TransferAutomaticRecordingToManual);
        Check(machine.Reduce(kept.Snapshot, new TeamsAutoMeetingEvent.StopDebounceTicked()).Commands.Count == 0);
        Check(machine.Reduce(kept.Snapshot, new TeamsAutoMeetingEvent.MeetingPresenceChanged(true))
            .Snapshot.State is not TeamsAutoMeetingState.StartCountdown);
        var filter = new TeamsLocalMeetingHeuristic();
        var signal = new TeamsLocalHeuristicObservation(DateTimeOffset.UtcNow, true, true, ["endpoint"]);
        for (int i = 1; i <= 6; ++i)
            Check(filter.Observe(signal, new(true, true)).ShouldTriggerAutomaticStart == (i == 6));
    }

    public static async Task Exports(string exe, string source, string folder)
    {
        var tools = new LocalMediaTools(exe);
        var token = CancellationToken.None;
        var original = File.ReadAllBytes(source);
        foreach (string format in new[] { "mp3", "wav", "m4a", "mp4" })
        {
            string file = await tools.ExportAsync(source, folder, format, .25, 1.25, false, 1, 1, token);
            var (peaks, duration) = await tools.InspectAsync(file, token);
            Check(peaks.Max() > 0 && Math.Abs(duration - 1) < .06);
        }
        Check(original.SequenceEqual(File.ReadAllBytes(source)));
        string tracks = LocalMediaTools.Tracks(folder);
        using (var writer = new BinaryWriter(File.Create(tracks)))
            for (int i = 0; i < 48000; ++i)
            {
                writer.Write((short)(12000 * Math.Sin(i * .1)));
                writer.Write((short)0);
            }
        foreach (int gain in new[] { 0, 1 })
        {
            var wave = await tools.ExportAsync(tracks, folder, "wav", 0, 0, true, gain, 1, token);
            var (peaks, duration) = await tools.InspectAsync(wave, token);
            Check((peaks.Max() > 0) == (gain > 0) && Math.Abs(duration - 1) < .01);
        }
        try { await tools.ExportAsync(source, folder, "wav", 3, 2, false, 1, 1, token); }
        catch (ArgumentException) { return; }
        throw new InvalidOperationException("Reversed range accepted");
    }

    private static void Check(bool passed)
    {
        if (!passed) throw new InvalidOperationException("Recording protection assertion failed");
    }
}
