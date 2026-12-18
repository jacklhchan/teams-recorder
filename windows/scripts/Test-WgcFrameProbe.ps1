# Interactive desktop only. Each process starts without an existing WinRT
# apartment, or explicitly establishes an STA before the first WGC call.
[CmdletBinding()]
param([ValidateSet('Debug','Release')][string]$Configuration = 'Release')
$ErrorActionPreference = 'Stop'
$probe = Join-Path $PSScriptRoot "..\out\native\$Configuration\Recorder.WgcCaptureProbe.Tool.exe"
foreach ($mode in '--self-window', '--self-window-sta') {
    # A stationary window is only guaranteed to produce its initial frame.
    $output = & $probe $mode --frames 1
    if ($LASTEXITCODE -ne 0 -or "$output" -notmatch 'status=supported .*frames=[1-9]\d* firstFrame=[1-9]\d*x[1-9]\d*') {
        throw "$mode frame capture failed (exit $LASTEXITCODE): $output"
    }
    Write-Output "PASS $mode $output"
}
