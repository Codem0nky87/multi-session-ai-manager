# msam-outbox-watch -- tell the iPad which files this host has queued for it (AI Manager).
#
# The Windows counterpart of `tail -n 0 -F ~/.msam/outbox`. AI Manager runs it over
# SSH, one for each open tab, with $identity set on the line before. It writes
# what is added to the outbox after it started, as the bytes that were added:
# one path on a line, in UTF-8.
#
# Comment lines and indentation are removed before it is sent, because the whole
# script travels on one command line. Keep it free of here-strings.
$ErrorActionPreference = 'Stop'
$folder = Join-Path $env:USERPROFILE '.msam'
[void][System.IO.Directory]::CreateDirectory($folder)
$outbox = Join-Path $folder 'outbox'
$record = Join-Path $folder "watch-$identity.pid"
# Stop the watcher an earlier run of this tab left behind. An app that is
# force-quit closes nothing, so that one still waits for a reader that is gone.
# The start time is compared as well: Windows gives a finished process's number
# to a later one.
try {
    $old = [System.IO.File]::ReadAllText($record).Trim().Split(' ')
    $process = Get-Process -Id ([int]$old[0])
    if ($process.StartTime.ToFileTimeUtc() -eq [long]$old[1]) { Stop-Process -Id $process.Id -Force }
} catch {}
try {
    [System.IO.File]::WriteAllText($record, "$PID " + (Get-Process -Id $PID).StartTime.ToFileTimeUtc())
} catch {}
$output = [Console]::OpenStandardOutput()
# The console's own stream, and a file stream too, report a write to a closed
# pipe as done, so a watch nobody reads would never learn of it. A pipe stream on
# the same handle does fail. Where the handle cannot be had, the watch still works.
try {
    $handle = $output.GetType().GetField('_handle', 'NonPublic,Instance').GetValue($output)
    $pipe = New-Object Microsoft.Win32.SafeHandles.SafePipeHandle($handle.DangerousGetHandle(), $false)
    $output = New-Object System.IO.Pipes.AnonymousPipeClientStream([System.IO.Pipes.PipeDirection]::Out, $pipe)
} catch {}
$position = 0
if ([System.IO.File]::Exists($outbox)) { $position = (New-Object System.IO.FileInfo $outbox).Length }
$round = 0
while ($true) {
    Start-Sleep -Milliseconds 500
    $round++
    # An empty line every 20 seconds. The app ignores it, and a watcher whose
    # reader has gone learns of it when the write fails, which ends the script.
    if ($round % 40 -eq 0) { $output.WriteByte(10); $output.Flush() }
    $end = -1
    try {
        if (-not [System.IO.File]::Exists($outbox)) { $position = 0; continue }
        $length = (New-Object System.IO.FileInfo $outbox).Length
        # A file that became shorter is a new one: start at its top, as tail -F does.
        if ($length -lt $position) { $position = 0 }
        if ($length -eq $position) { continue }
        $stream = [System.IO.File]::Open($outbox, 'Open', 'Read', 'ReadWrite, Delete')
        try {
            [void]$stream.Seek($position, 'Begin')
            $bytes = New-Object byte[] ($length - $position)
            $read = $stream.Read($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        # Whole lines only: the rest of a half-written one comes next time.
        if ($read -gt 0) { $end = [Array]::LastIndexOf($bytes, [byte]10, $read - 1) }
    } catch { continue }
    if ($end -ge 0) { $output.Write($bytes, 0, $end + 1); $output.Flush(); $position += $end + 1 }
}
