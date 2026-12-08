<#
.SYNOPSIS
  lab-pc.ps1 <action> [seconds]: the PC half of Stop-Lab.ps1 and Start-Lab.ps1, for the Windows forwarder.
.DESCRIPTION
  The forwarder's folders are admin-only, so Start-Lab.ps1 does not run this file itself. It sends
  it to the Ansible controller, which runs it on the PC with admin rights (Invoke-LabPc).
  Output is key=value lines, and the last line is `result=ok` or `result=failed reason=<text>`.

  status   what the forwarder has now
  skip     skip the old logs: run the forwarder for <seconds> with its output pointed at a local
           sink, then stop it. It reads every event log to the end and saves its positions, and
           nothing reaches Splunk. The caller then starts the forwarder normally.

  The saved positions are kept on purpose. Deleting them makes the forwarder re-read quiet event
  logs from the oldest event. The splunk CLI is never run here.
#>
param(
    [Parameter(Position = 0)][string]$Action = 'status',
    [Parameter(Position = 1)][int]$Seconds = 60
)

$ErrorActionPreference = 'Stop'
$service = 'SplunkForwarder'
$ufHome = Join-Path $env:ProgramFiles 'SplunkUniversalForwarder'
$apps = Join-Path $ufHome 'etc\apps'
$sinkApp = Join-Path $apps '000_hl_lab_sink'
$sinkPort = 19997

function Read-Sink {
    # Accepts new connections and throws away whatever has arrived. Returns the bytes read.
    param($Listener, [System.Collections.ArrayList]$Clients, [byte[]]$Buffer)
    $read = 0
    while ($Listener.Pending()) { [void]$Clients.Add($Listener.AcceptTcpClient()) }
    foreach ($c in @($Clients)) {
        try {
            while ($c.Available -gt 0) { $read += $c.GetStream().Read($Buffer, 0, $Buffer.Length) }
        } catch {
            [void]$Clients.Remove($c)
        }
    }
    $read
}

try {
    $svc = Get-Service -Name $service
    switch ($Action) {
        'status' {
            "uf=$($svc.Status)"
            "uf_start_type=$($svc.StartType)"
            "sink_app=$(if (Test-Path -LiteralPath $sinkApp) { 'present' } else { 'absent' })"
        }
        'skip' {
            if ($svc.Status -ne 'Stopped') { throw 'the forwarder is running: stop it first' }
            $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), $sinkPort
            $clients = New-Object System.Collections.ArrayList
            $buffer = New-Object byte[] 1048576
            $total = [long]0
            $seen = 0
            try {
                $listener.Start()
                # local\ beats every app's default\, so this wins over the role's outputs app.
                New-Item -ItemType Directory -Force -Path (Join-Path $sinkApp 'local') | Out-Null
                $ascii = New-Object System.Text.ASCIIEncoding
                [IO.File]::WriteAllLines((Join-Path $sinkApp 'local\outputs.conf'), [string[]]@(
                        '[tcpout]', 'defaultGroup = hl_lab_sink', '',
                        '[tcpout:hl_lab_sink]', "server = 127.0.0.1:$sinkPort", 'useACK = false', 'sendCookedData = false'), $ascii)
                [IO.File]::WriteAllLines((Join-Path $sinkApp 'local\limits.conf'), [string[]]@('[thruput]', 'maxKBps = 0'), $ascii)
                $svc.Start()
                $until = (Get-Date).AddSeconds($Seconds)
                while ((Get-Date) -lt $until) {
                    $n = Read-Sink -Listener $listener -Clients $clients -Buffer $buffer
                    $total += $n
                    if ($clients.Count -gt $seen) { $seen = $clients.Count }
                    if ($n -eq 0) { Start-Sleep -Milliseconds 100 }
                }
            } finally {
                # Always leave the PC clean: forwarder stopped, sink closed, temporary app removed.
                $svc.Refresh()
                if ($svc.Status -ne 'Stopped') {
                    try { $svc.Stop() } catch { Write-Verbose 'the service was already stopping' }
                    $limit = (Get-Date).AddSeconds(180)
                    do {
                        $total += (Read-Sink -Listener $listener -Clients $clients -Buffer $buffer)
                        Start-Sleep -Milliseconds 100
                        $svc.Refresh()
                    } while ($svc.Status -ne 'Stopped' -and (Get-Date) -lt $limit)
                }
                foreach ($c in @($clients)) { $c.Close() }
                $listener.Stop()
                if (Test-Path -LiteralPath $sinkApp) { Remove-Item -LiteralPath $sinkApp -Recurse -Force }
            }
            $svc.Refresh()
            "sink_connections=$seen"
            "skipped_bytes=$total"
            if ($svc.Status -ne 'Stopped') { throw "the forwarder did not stop (it is $($svc.Status))" }
            if ($seen -eq 0) { throw 'the forwarder never connected to the sink, so nothing was skipped' }
            'sink_app=removed'
        }
        default { throw "unknown action: $Action" }
    }
    'result=ok'
} catch {
    "result=failed reason=$($_.Exception.Message)"
    exit 1
}
