# GeminiBridge

The Windows desktop edition starts in English and requests English meeting summaries regardless of the language spoken. See [the user guide](Desktop/START-HERE.txt).

Build with .NET 10 using `dotnet publish Desktop/Desktop.csproj -c Release`. The self-contained Windows x64 executable bundles Playwright and NAudio. Include the user guide and third-party notices with the executable.

The separate command-line test harness uses FFmpeg. Run `dotnet run --project GeminiBridge.csproj -- self-test` with Edge on Windows or Chromium on Linux. This checks cancellation before attachment, two simulated file upload controls, the default English prompt, the response completion marker and local output. It does not test Windows Media Foundation, WPF or an authenticated Gemini session.

CLI examples

~~~powershell
.\GeminiBridge.exe login
.\GeminiBridge.exe check
.\GeminiBridge.exe send --file "meeting.mp4" --template summary --language en
~~~

The CLI accepts summary, meeting-minutes and actions, and en or zh-HK. The --yes option skips consent and --background requires --yes. The desktop app always asks before attaching audio.
