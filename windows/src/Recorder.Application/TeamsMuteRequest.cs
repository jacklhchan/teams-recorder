using Recorder.Core;
using System.Runtime.InteropServices;

namespace TeamsRecorder.Windows.Application;

public enum TeamsMuteRequestResult { Skipped, AlreadyMuted, Confirmed, Unconfirmed }

// Only an explicit Recorder button click can initiate this operation.
// Never retry an invocation: Teams exposes a toggle, not an idempotent setter.
public static class TeamsMuteRequest
{
    public static TeamsMuteRequestResult Send(Func<bool> stillRequested)
    {
        var probe = new WindowsTeamsMuteFollowProbe();
        (TeamsMuteFollowState, TeamsWindowIdentity?) Read()
        {
            var observation = probe.Observe(out var target);
            return (observation.State, target);
        }
        try
        {
            var deadline = Environment.TickCount64 + 2000;
            return Run(Read, target => Environment.TickCount64 < deadline && stillRequested() &&
                Request((ulong)target.WindowHandle, (uint)target.ProcessId,
                    (ulong)target.ProcessCreationTimeFileTimeUtc) == 0, () => Thread.Sleep(100));
        }
        catch (Exception) { return TeamsMuteRequestResult.Unconfirmed; }
    }

    public static TeamsMuteRequestResult Run(
        Func<(TeamsMuteFollowState State, TeamsWindowIdentity? Target)> read,
        Func<TeamsWindowIdentity, bool> request, Action wait)
    {
        var (state, target) = read();
        if (target is not { IsWellFormed: true } identity) return TeamsMuteRequestResult.Skipped;
        if (state == TeamsMuteFollowState.Muted) return TeamsMuteRequestResult.AlreadyMuted;
        if (state != TeamsMuteFollowState.Unmuted) return TeamsMuteRequestResult.Skipped;
        if (!request(identity)) return TeamsMuteRequestResult.Unconfirmed;
        for (var i = 0; i < 3; ++i)
        {
            wait();
            var current = read();
            if (current.Target != identity) break;
            if (current.State == TeamsMuteFollowState.Muted) return TeamsMuteRequestResult.Confirmed;
            if (current.State != TeamsMuteFollowState.Unmuted) break;
        }
        return TeamsMuteRequestResult.Unconfirmed;
    }

    [DllImport("Recorder.NativeBridge", EntryPoint = "recorder_native_request_teams_mute")]
    private static extern int Request(ulong windowHandle, uint pid, ulong created);
}
