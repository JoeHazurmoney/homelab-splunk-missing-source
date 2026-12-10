#Requires -Modules Hyper-V
<#
.SYNOPSIS
  Stops the whole lab so that nothing runs and nothing waits to be sent.
.DESCRIPTION
  Order: rsyslog forward off (wd2l's file and the wd2l relay's input), wd2l sender/receiver/capture stop, forwarders stop (with an Ansible marker),
  device probe stop, Cribl drain and stop, Splunk stop, then the two VMs (graceful, never saved).
  Whatever is still queued after each wait is deleted and counted in the table. Logs written while
  the lab is off are never sent: that is the "skip the backlog" decision in issue #76.
  Each step is a row (Step, Target, Result, Seconds). After a failure the later steps are 'not reached',
  unless -Force. -WhatIf lists every step and changes nothing. Exit code 1 if any step failed.
  The testable core is Invoke-LabStopMain. The main body runs only when the file is executed, not when
  it is dot-sourced (guard: $MyInvocation.InvocationName -ne '.').
.PARAMETER Force
  Go on after a failed step, and turn off (-TurnOff) a VM whose graceful stop timed out.
.PARAMETER DrainSeconds
  How long to wait for each queue (wd2l spool, Cribl queue) to empty before deleting what is left.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Force,
    [ValidateRange(0, 3600)][int]$DrainSeconds = 120
)

. (Join-Path $PSScriptRoot 'LabCommon.ps1')

function Invoke-LabStopMain {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$Force, [int]$DrainSeconds = 120)

    $run = Initialize-LabRun -Force:$Force
    $s = @{ Run = $run; WhatIf = [bool]$WhatIfPreference }

    # 1. Preflight: read only, so it also runs under -WhatIf and the plan matches the real state.
    Invoke-LabStep @s -Step 'Preflight' -Target 'docker, containers, VMs, hosts' -ReadOnly -ActionArgs @($run) -Action {
        param($Run)
        $snap = Get-LabSnapshot
        $Run.Info = $snap
        Write-LabSnapshot -Snapshot $snap
        if (-not $snap.Docker) { return Get-LabOutcome -Ok $false -Note 'docker does not answer: start Docker Desktop first' }
        Get-LabOutcome -Note "$(@($snap.ReachableHosts).Count) of $(@($LabConfig.LinuxHosts).Count) Linux hosts answer ssh"
    }
    $info = $run.Info
    $splunkUp = $false
    $criblState = 'absent'
    if ($info -and $info.Docker) {
        $splunkUp = ($info.Containers[$LabConfig.SplunkContainer].State -eq 'running')
        $criblState = $info.Containers[$LabConfig.CriblContainer].State
    }
    $linux = @()
    if ($info) { $linux = @($info.ReachableHosts) }

    # 2. rsyslog stops forwarding to the wd2l sender, and its disk queue is emptied.
    foreach ($h in $LabConfig.LinuxHosts) {
        Invoke-LabStep @s -Step 'rsyslog forward off' -Target $h.Alias -SkipReason (Get-LabHostSkipReason -Run $run -Alias $h.Alias) `
            -Describe "lab-host.sh forward-off on $($h.Alias)" -ActionArgs @($h.Alias) -Action {
            param($a)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'forward-off') @(
                'rsyslog_forward', 'rsyslog_queue_discarded_bytes', 'rsyslog_remote', 'rsyslog_remote_queue_discarded_bytes')
        }
    }

    # 3. wd2l: sender first, then the receiver (after its spool drains), then the capture.
    foreach ($h in $LabConfig.LinuxHosts) {
        Invoke-LabStep @s -Step 'wd2l stop' -Target $h.Alias -SkipReason (Get-LabHostSkipReason -Run $run -Alias $h.Alias) `
            -Describe "lab-host.sh wd2l-stop $DrainSeconds on $($h.Alias)" -ActionArgs @($h.Alias, $DrainSeconds) -Action {
            param($a, $drain)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'wd2l-stop' -ActionArgs @([string]$drain)) @('spool_discarded_files', 'spool_discarded_bytes')
        }
    }

    # 4. Forwarders. The Ansible stop tag posts a marker to Splunk's HEC first, so the stop is not a tamper alert.
    $limit = (@($linux) + $LabConfig.PcInventoryName) -join ','
    if ($splunkUp) {
        Invoke-LabStep @s -Step 'Forwarders stop (Ansible, with marker)' -Target $limit -Describe "ansible-playbook site.yml --tags stop --limit $limit" `
            -ActionArgs @($limit) -Action {
            param($l)
            $code = Invoke-LabAnsible -Tags 'stop' -Limit $l
            if ($code -ne 0) {
                # A forwarder with a full queue can take longer to stop than the service call waits.
                # It still stops, so one more try settles it.
                Write-Warning 'the forwarder stop failed once: trying again in 20 s'
                Start-Sleep -Seconds 20
                $code = Invoke-LabAnsible -Tags 'stop' -Limit $l
            }
            if ($code -eq 0) { Get-LabOutcome } else { Get-LabOutcome -Ok $false -Note "ansible-playbook exited with $code" }
        }
    } else {
        Write-Warning "$($LabConfig.SplunkContainer) is not running, so no Ansible marker can be posted. The forwarders are stopped without one, and Splunk may show a tamper finding."
        foreach ($a in $linux) {
            Invoke-LabStep @s -Step 'Forwarder stop (no marker)' -Target $a -Describe "sudo systemctl stop SplunkForwarder on $a" -ActionArgs @($a) -Action {
                param($alias)
                $r = Invoke-LabSsh -HostAlias $alias -Command 'sudo -n systemctl stop SplunkForwarder'
                if ($r.ExitCode -eq 0) { Get-LabOutcome } else { Get-LabOutcome -Ok $false -Note "systemctl stop exited with $($r.ExitCode): $($r.Output)" }
            }
        }
        # The PC's service is admin-only here, so the user stops it. Read only: it checks, it does not change.
        Invoke-LabStep @s -Step 'PC forwarder stop (no marker)' -Target $LabConfig.PcInventoryName -ReadOnly -ActionArgs @($run) -Action {
            param($Run)
            if ($Run.Info -and $Run.Info.Pc.Status -eq 'Stopped') { return Get-LabOutcome -Note 'already stopped' }
            Get-LabOutcome -Ok $false -Note "stop it yourself, then run this again. In an elevated PowerShell: Stop-Service $($LabConfig.PcService)"
        }
    }
    foreach ($a in $linux) {
        Invoke-LabStep @s -Step 'Forwarder off at boot' -Target $a -Describe "lab-host.sh uf-no-boot on $a" -ActionArgs @($a) -Action {
            param($alias)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $alias -Action 'uf-no-boot') @('uf_enabled')
        }
    }
    Invoke-LabStep @s -Step 'PC forwarder start type manual' -Target $LabConfig.PcInventoryName -Describe "win_service start_mode=manual on $($LabConfig.PcInventoryName), through $($LabConfig.Controller)" -Action {
        $r = Set-LabPcForwarderStartMode -Mode manual
        if ($r.ExitCode -eq 0) { Get-LabOutcome } else { Get-LabOutcome -Ok $false -Note "ansible exited with $($r.ExitCode): $($r.Output)" }
    }

    # 5. The device probe timer on the controller.
    Invoke-LabStep @s -Step 'Probe timer stop' -Target $LabConfig.Controller -SkipReason (Get-LabHostSkipReason -Run $run -Alias $LabConfig.Controller) `
        -Describe "lab-host.sh probe-stop on $($LabConfig.Controller)" -Action {
        ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $LabConfig.Controller -Action 'probe-stop') @('probe_timer')
    }

    # 6. Cribl: let its Splunk queue drain, stop it, then delete what is left in every queue. The wd2l
    #    relay's queue can't drain (step 2 turned its rsyslog input off), so it is not waited for.
    $drainSkip = ''
    if ($criblState -ne 'running') { $drainSkip = 'Cribl is not running' }
    $drainOut = $LabConfig.CriblDrainOutput
    Invoke-LabStep @s -Step 'Cribl queue drain' -Target $LabConfig.CriblContainer -SkipReason $drainSkip -Describe "wait up to $DrainSeconds s for the Cribl queue ($drainOut) to empty" `
        -ActionArgs @($DrainSeconds, $splunkUp, $drainOut) -Action {
        param($drain, $splunkRunning, $out)
        if (-not $splunkRunning) {
            return Get-LabOutcome -Warn -Note 'Splunk is not running, so the queue cannot drain; what is left is deleted'
        }
        $test = { (Get-LabCriblQueueCount -Output $out) -eq 0 }
        if (Wait-Until -Test $test -TimeoutSec $drain -IntervalSec 5 -What 'the Cribl queue to empty') { return Get-LabOutcome -Note 'queue empty' }
        Get-LabOutcome -Warn -Note "$(Get-LabCriblQueueCount -Output $out) queue files left after $drain s; they are deleted below"
    }
    $stopSkip = ''
    if ($criblState -ne 'running') { $stopSkip = "Cribl is $criblState" }
    Invoke-LabStep @s -Step 'Cribl stop' -Target $LabConfig.CriblContainer -SkipReason $stopSkip -Describe "docker stop -t $($LabConfig.CriblStopTimeoutSec) $($LabConfig.CriblContainer)" -Action {
        $r = Stop-LabContainer -Name $LabConfig.CriblContainer -TimeoutSec $LabConfig.CriblStopTimeoutSec
        if ($r.ExitCode -eq 0) { Get-LabOutcome } else { Get-LabOutcome -Ok $false -Note "docker stop exited with $($r.ExitCode): $($r.Output)" }
    }
    $clearSkip = ''
    if ($criblState -eq 'absent') { $clearSkip = 'no Cribl container' }
    Invoke-LabStep @s -Step 'Cribl queue clear' -Target $LabConfig.CriblContainer -SkipReason $clearSkip -Describe 'delete leftover Cribl queue files (throwaway container)' -Action {
        $r = Clear-LabCriblQueue
        if (-not $r.Ok) { return Get-LabOutcome -Ok $false -Note $r.Note }
        Get-LabOutcome -Note "removed $($r.Removed) queue files"
    }

    # 7. Splunk.
    $splunkSkip = ''
    if (-not $splunkUp) { $splunkSkip = 'not running' }
    Invoke-LabStep @s -Step 'Splunk stop' -Target $LabConfig.SplunkContainer -SkipReason $splunkSkip -Describe "docker stop -t $($LabConfig.SplunkStopTimeoutSec) $($LabConfig.SplunkContainer)" -Action {
        $r = Stop-LabContainer -Name $LabConfig.SplunkContainer -TimeoutSec $LabConfig.SplunkStopTimeoutSec
        if ($r.ExitCode -eq 0) { Get-LabOutcome } else { Get-LabOutcome -Ok $false -Note "docker stop exited with $($r.ExitCode): $($r.Output)" }
    }

    # 8. VMs: power policy first (no saved state, no auto start), then a graceful stop in order.
    Invoke-LabStep @s -Step 'VM power policy' -Target (($LabConfig.Vms | ForEach-Object { $_.Name }) -join ', ') -Describe 'Set AutomaticStartAction=Nothing, AutomaticStopAction=ShutDown' -Action {
        $rows = @(Set-LabVmPolicy)
        Get-LabOutcome -Note "$(@($rows | Where-Object { $_.Changed }).Count) changed"
    }
    foreach ($n in @(Get-LabStopOrder)) {
        $vm = $LabConfig.Vms | Where-Object { $_.Name -eq $n }
        $vmSkip = ''
        if ($info) {
            $st = $info.Vms[$n]
            if ($st -eq 'absent') { $vmSkip = 'the VM does not exist' }
            elseif ($st -eq 'Off') { $vmSkip = 'already off' }
        }
        Invoke-LabStep @s -Step 'VM stop' -Target $n -SkipReason $vmSkip -Describe "Stop-VM (graceful, up to $($vm.StopTimeoutSec) s)" -ActionArgs @($n, $vm.StopTimeoutSec, [bool]$Force) -Action {
            param($name, $timeout, $force)
            $act = Stop-LabVm -Name $name -TimeoutSec $timeout -Force:$force
            if ($act -eq 'shut down' -or $act -eq 'turned off (-Force)') { Get-LabOutcome -Note $act } else { Get-LabOutcome -Ok $false -Note $act }
        }
    }

    Write-LabTable -Rows $run.Rows
    Get-LabExitCode -Rows $run.Rows
}

if ($MyInvocation.InvocationName -ne '.') {
    $code = Invoke-LabStopMain -Force:$Force -DrainSeconds $DrainSeconds -WhatIf:$WhatIfPreference
    exit $code
}
