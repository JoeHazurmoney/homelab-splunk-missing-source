#Requires -Modules Hyper-V
<#
.SYNOPSIS
  Shows what is running in the lab, and whether anything is queued. Changes nothing.
.DESCRIPTION
  One table of containers, VMs, the PC forwarder service and each reachable Linux host. The last two
  lines are the roll-up:
    LAB: running | stopped | mixed
    QUEUED: none | what is waiting (rsyslog queues, wd2l spool, each Cribl output's queue)
  The testable core is Invoke-LabStatusMain. The main body runs only when the file is executed.
#>
[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot 'LabCommon.ps1')

function Get-LabStatusRow {
    # Flattens a snapshot into rows: Kind, Name, State, Detail, Up (true / false / $null for "no opinion").
    param([Parameter(Mandatory)]$Snapshot)
    $rows = @()
    foreach ($n in @($LabConfig.SplunkContainer, $LabConfig.CriblContainer)) {
        $c = $Snapshot.Containers[$n]
        $rows += [pscustomobject]@{ Kind = 'container'; Name = $n; State = $c.State; Detail = "health $($c.Health)"; Up = ($c.State -eq 'running') }
    }
    foreach ($v in $LabConfig.Vms) {
        $st = $Snapshot.Vms[$v.Name]
        $policy = ''
        if ($st -ne 'absent') {
            $vm = Get-VM -Name $v.Name -ErrorAction SilentlyContinue
            if ($vm) { $policy = "start $($vm.AutomaticStartAction), stop $($vm.AutomaticStopAction)" }
        }
        $rows += [pscustomobject]@{ Kind = 'vm'; Name = $v.Name; State = $st; Detail = $policy; Up = ($st -eq 'Running') }
    }
    $pc = $Snapshot.Pc
    $rows += [pscustomobject]@{ Kind = 'service'; Name = "$($LabConfig.PcService) (PC)"; State = $pc.Status; Detail = "start type $($pc.StartType)"; Up = ($pc.Status -eq 'Running') }
    foreach ($h in $LabConfig.LinuxHosts) {
        $e = $Snapshot.Hosts[$h.Alias]
        if (-not $e.Reachable) {
            $rows += [pscustomobject]@{ Kind = 'host'; Name = $h.Alias; State = 'no ssh'; Detail = ''; Up = $false }
            continue
        }
        if (-not $e.Status -or -not $e.Status.Ok) {
            $why = 'status failed'
            if ($e.Status) { $why = $e.Status.Reason }
            $rows += [pscustomobject]@{ Kind = 'host'; Name = $h.Alias; State = 'unknown'; Detail = $why; Up = $null }
            continue
        }
        $v = $e.Status.Values
        $rows += [pscustomobject]@{ Kind = 'forwarder'; Name = $h.Alias; State = $v['uf']; Detail = "enabled at boot: $($v['uf_enabled'])"; Up = ($v['uf'] -eq 'active') }
        foreach ($k in 'sender', 'receiver', 'capture', 'probe_timer') {
            if ($v[$k] -and $v[$k] -ne 'absent') {
                $rows += [pscustomobject]@{ Kind = 'unit'; Name = "$($h.Alias) $k"; State = $v[$k]; Detail = ''; Up = ($v[$k] -eq 'active') }
            }
        }
        if ($v['rsyslog_forward'] -and $v['rsyslog_forward'] -ne 'absent') {
            $rows += [pscustomobject]@{ Kind = 'rsyslog'; Name = "$($h.Alias) forward"; State = $v['rsyslog_forward']; Detail = "queue $($v['rsyslog_queue_bytes']) bytes"; Up = $null }
        }
        if ($v['rsyslog_remote'] -and $v['rsyslog_remote'] -ne 'absent') {
            $rows += [pscustomobject]@{ Kind = 'rsyslog'; Name = "$($h.Alias) wd2l relay input"; State = $v['rsyslog_remote']; Detail = "queue $($v['rsyslog_remote_queue_bytes']) bytes"; Up = $null }
        }
    }
    $rows
}

function Get-LabQueued {
    # What is waiting to be sent. An empty array means nothing is.
    # -CriblQueueCounts: files per Cribl output (output id -> count).
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Snapshot, [hashtable]$CriblQueueCounts = @{})
    $q = @()
    foreach ($h in $LabConfig.LinuxHosts) {
        $e = $Snapshot.Hosts[$h.Alias]
        if (-not $e.Reachable -or -not $e.Status -or -not $e.Status.Ok) { continue }
        $v = $e.Status.Values
        if ([int64]$v['rsyslog_queue_bytes'] -gt 0) { $q += "$($h.Alias) rsyslog queue $($v['rsyslog_queue_bytes']) bytes" }
        if ([int64]$v['rsyslog_remote_queue_bytes'] -gt 0) { $q += "$($h.Alias) rsyslog wd2l relay queue $($v['rsyslog_remote_queue_bytes']) bytes" }
        if ([int64]$v['spool_files'] -gt 0) { $q += "$($h.Alias) wd2l spool $($v['spool_files']) files ($($v['spool_bytes']) bytes)" }
    }
    foreach ($o in $LabConfig.CriblOutputs) {
        if ([int]$CriblQueueCounts[$o] -gt 0) { $q += "$($LabConfig.CriblContainer) queue $o $($CriblQueueCounts[$o]) files" }
    }
    [string[]]$q
}

function Invoke-LabStatusMain {
    [OutputType([int])]
    param()
    $snap = Get-LabSnapshot -WithHostStatus
    $rows = @(Get-LabStatusRow -Snapshot $snap)
    $criblQueue = @{}
    # Cribl's queues can only be counted while it runs. A stopped Cribl is covered by the stop script's clear step.
    if ($snap.Containers[$LabConfig.CriblContainer].State -eq 'running') {
        foreach ($o in $LabConfig.CriblOutputs) { $criblQueue[$o] = [Math]::Max(0, (Get-LabCriblQueueCount -Output $o)) }
    }
    Write-LabLine (($rows | Format-Table Kind, Name, State, Detail -AutoSize -Wrap | Out-String).TrimEnd())

    $opinions = @($rows | Where-Object { $null -ne $_.Up })
    $up = @($opinions | Where-Object { $_.Up }).Count
    $lab = 'mixed'
    if ($opinions.Count -gt 0 -and $up -eq $opinions.Count) { $lab = 'running' }
    elseif ($up -eq 0) { $lab = 'stopped' }
    $queued = @(Get-LabQueued -Snapshot $snap -CriblQueueCounts $criblQueue)
    $queuedText = 'none'
    if ($queued.Count -gt 0) { $queuedText = $queued -join '; ' }
    Write-LabLine ''
    Write-LabLine "LAB: $lab"
    Write-LabLine "QUEUED: $queuedText"
    0
}

if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-LabStatusMain)
}
