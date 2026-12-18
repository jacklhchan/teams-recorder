using TeamsRecorder.Windows.Application;

internal static class TeamsMuteFollowTests
{
    public static void ManualMuteIsOneWay()
    {
        var target = new Recorder.Core.TeamsWindowIdentity(55, (nint)123, 456);
        foreach (var state in new[] { TeamsMuteFollowState.NotInCall, TeamsMuteFollowState.Muted, TeamsMuteFollowState.Unavailable })
            TeamsMuteRequest.Run(() => (state, target), _ => throw new Exception("Unexpected invocation"), () => {});

        foreach (var scenario in new[] { "success", "stale", "unchanged", "rejected" })
        {
            int calls = 0;
            var result = TeamsMuteRequest.Run(
                () => calls == 0 || scenario == "unchanged" ? (TeamsMuteFollowState.Unmuted, target) :
                    (TeamsMuteFollowState.Muted, scenario == "stale" ? target with { ProcessId = 56 } : target),
                id => { calls++; return id == target && scenario != "rejected"; }, () => {});
            if (calls != 1 || result != (scenario == "success" ? TeamsMuteRequestResult.Confirmed : TeamsMuteRequestResult.Unconfirmed))
                throw new InvalidOperationException("Unsafe Teams mute result: " + scenario);
        }
    }
    public static void ExactTeamsActionNamesMapToRecorderMute()
    {
        var unmuted = TeamsMuteFollowInterpreter.Interpret(["Mute mic"]);
        var muted = TeamsMuteFollowInterpreter.Interpret(["Unmute mic"]);
        if (unmuted.State != TeamsMuteFollowState.Unmuted || unmuted.ShouldMuteRecorder ||
            muted.State != TeamsMuteFollowState.Muted || !muted.ShouldMuteRecorder)
            throw new InvalidOperationException("Verified Teams action names were interpreted incorrectly.");
    }

    public static void MissingControlMeansNotInCallButAmbiguityFailsClosed()
    {
        var absent = TeamsMuteFollowInterpreter.Interpret([]);
        var ambiguous = TeamsMuteFollowInterpreter.Interpret(["Mute mic", "Mute mic"]);
        var unsupported = TeamsMuteFollowInterpreter.Interpret(["localized or changed label"]);
        if (absent.State != TeamsMuteFollowState.NotInCall || absent.ShouldMuteRecorder ||
            ambiguous.State != TeamsMuteFollowState.Unavailable || !ambiguous.ShouldMuteRecorder ||
            unsupported.State != TeamsMuteFollowState.Unavailable || !unsupported.ShouldMuteRecorder)
            throw new InvalidOperationException("Teams mute following did not apply its strict no-guess policy.");
    }
}
