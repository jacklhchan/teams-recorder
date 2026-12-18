# Send a recording to Gemini

This preview uses the Gemini website in a separate Microsoft Edge profile. No API key, command line or separate GeminiBridge app is needed. Windows N editions may require the Media Feature Pack.

1. In Recordings, select a finished recording and click **Send to Gemini**. On first use, sign in to Google in the Edge window, then close that window and click **Send to Gemini** again.
2. Check the recording and account. Only send audio you have permission to share with Google. To skip confirmation on future sends, select **Enable one-click sending for this Google account** and click **Send audio**. This option requires a single recognizable account email and takes effect after a successful summary.
3. Leave Edge open until the summary arrives. Click **View summary** or find the text file in **Documents → GeminiBridge**. The prompt requests English even if the recording uses another language.

Use **Options → Ask before each upload** to turn off one-click sending. This clears the remembered account hash. To sign out or change accounts, use **Options → Open Gemini / Sign in**. Edge stores its session in the GeminiProfile folder under Teams Recorder in Local App Data.

The app makes a temporary mono MP3 from the first audio track locally. It sends audio and a summary prompt to Google. Video stays on your PC. The app attempts to delete the MP3 when finished. Gemini history and files in synced Documents folders can persist. Stop cannot recall audio once upload starts. Check Gemini history before retrying an interrupted send.

Website changes, account restrictions and Gemini file limits can affect this preview. The local converter rejects recordings over three hours. Test with a short non-sensitive sample before using meeting audio.

## Developer checks

On Windows x64, run the existing scripts/Verify-Windows.ps1 from the Windows project using the prerequisites in the README. Keep the full out/publish/win-x64 folder including .playwright. For a local simulated website test, run `dotnet run --project src/GeminiBridge -- self-test` with the browser and audio tools described in the bridge README. This simulation does not test the live website or Windows audio conversion.
