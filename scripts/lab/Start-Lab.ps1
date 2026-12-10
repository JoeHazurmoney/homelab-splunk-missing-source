#Requires -Modules Hyper-V
<#
.SYNOPSIS
  Starts the whole lab so that each forwarder begins at "now" and no old log is sent.
.DESCRIPTION
  Order: Splunk (healthy), Cribl (ready), VM power policy, VMs (wd2l-recv first, each waits for ssh),
  the device probe timer, each forwarder's skip, the forwarders' start, then wd2l (receive, send,
  rsyslog forward on), then the role's verify check.
  The skip: each forwarder runs for SkipSeconds with its output pointed at a local sink that throws
  the data away. It reads every source to the end and saves its positions, so nothing old reaches
  Splunk. Then it stops, the temporary app is removed, and Ansible starts it normally.
  The forwarders stay disabled at boot on purpose, so a reboot while the lab is off never starts
  one. Only this script starts them.
  The PC forwarder gets the same treatment for its Windows event logs (lab-pc.ps1).
  Each step is a row (Step, Target, Result, Seconds). After a failure the later steps are 'not reached'.
  -WhatIf lists every step and changes nothing. Exit code 1 if any step failed.
  A VM that is Saved or Paused is refused: it would resume with a stale clock.
  The testable core is Invoke-LabStartMain. The main body runs only when the file is executed.
.PARAMETER SkipVerify
  Do not run the role's verify tag at the end.
.PARAMETER SkipSeconds
  How long each forwarder reads into the sink before it is started normally.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$SkipVerify,
    [ValidateRange(1, 3600)][int]$SkipSeconds = 60
)

. (Join-Path $PSScriptRoot 'LabCommon.ps1')

function Invoke-LabStartMain {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$SkipVerify, [int]$SkipSeconds = 60)

    $run = Initialize-LabRun
    $s = @{ Run = $run; WhatIf = [bool]$WhatIfPreference }
    $skipped = New-Object System.Collections.ArrayList

    # 1. Preflight (read only). Refuses a Saved or Paused VM, a missing VM, and a controller that does not answer.
    Invoke-LabStep @s -Step 'Preflight' -Target 'docker, VMs, pi5' -ReadOnly -ActionArgs @($run) -Action {
        param($Run)
        $snap = Get-LabSnapshot
        $Run.Info = $snap
        Write-LabSnapshot -Snapshot $snap
        $problems = @()
        if (-not $snap.Docker) { $problems += 'docker does not answer (start Docker Desktop)' }
        foreach ($v in $LabConfig.Vms) {
            $st = $snap.Vms[$v.Name]
            if ($st -eq 'absent') { $problems += "$($v.Name) does not exist" }
            elseif ($st -ne 'Running' -and $st -ne 'Off') { $problems += "$($v.Name) is $st" }
        }
        if ($problems.Count -gt 0) {
            $odd = @($problems | Where-Object { $_ -match ' is (?!Running|Off)' })
            if ($odd.Count -gt 0) {
                Write-LabLine 'Only Running and Off VMs are handled. A saved or paused VM resumes with a stale clock, which breaks TLS and confuses the forwarder.'
                Write-LabLine 'Decide for each: Start-VM it on purpose and check its clock, or remove its saved state (Remove-VMSavedState -VMName <vm>), then run this again.'
            }
            return Get-LabOutcome -Ok $false -Note "Not starting anything: $($problems -join '; ')"
        }
        # A VM that is Off is expected here. pi5 is not a VM and must already be up: it runs Ansible.
        if (-not $snap.Hosts[$LabConfig.Controller].Reachable) {
            return Get-LabOutcome -Ok $false -Note "$($LabConfig.Controller) does not answer ssh. It runs Ansible, so start it first."
        }
        Get-LabOutcome
    }

    # 2. Splunk first (Cribl sends to it, and the Ansible markers go to its HEC), then Cribl.
    $splunkName = $LabConfig.SplunkContainer
    Invoke-LabStep @s -Step 'Splunk start' -Target $splunkName -Describe "docker start $splunkName, wait for healthy" -Action {
        $c = Get-LabContainerState -Name $splunkName
        if ($c.State -eq 'absent') { return Get-LabOutcome -Ok $false -Note "container $splunkName does not exist" }
        if ($c.State -ne 'running') {
            $r = Start-LabContainer -Name $splunkName
            if ($r.ExitCode -ne 0) { return Get-LabOutcome -Ok $false -Note "docker start exited with $($r.ExitCode): $($r.Output)" }
        }
        if (Wait-LabContainerHealthy -Name $splunkName -TimeoutSec $LabConfig.SplunkHealthTimeoutSec) { return Get-LabOutcome -Note 'healthy' }
        Get-LabOutcome -Ok $false -Note "not healthy after $($LabConfig.SplunkHealthTimeoutSec) s: check docker logs $splunkName"
    }
    $criblName = $LabConfig.CriblContainer
    Invoke-LabStep @s -Step 'Cribl start' -Target $criblName -Describe "docker start $criblName, wait for port $($LabConfig.CriblS2sPort)" -Action {
        $c = Get-LabContainerState -Name $criblName
        if ($c.State -eq 'absent') { return Get-LabOutcome -Ok $false -Note "container $criblName does not exist" }
        if ($c.State -ne 'running') {
            $r = Start-LabContainer -Name $criblName
            if ($r.ExitCode -ne 0) { return Get-LabOutcome -Ok $false -Note "docker start exited with $($r.ExitCode): $($r.Output)" }
        }
        $test = { ((Get-LabContainerState -Name $criblName).State -eq 'running') -and (Test-LabTcpPort -Port $LabConfig.CriblS2sPort) }
        if (Wait-Until -Test $test -TimeoutSec $LabConfig.CriblReadyTimeoutSec -IntervalSec 5 -What "Cribl to answer on port $($LabConfig.CriblS2sPort)") { return Get-LabOutcome -Note 'answers' }
        Get-LabOutcome -Ok $false -Note "no answer on port $($LabConfig.CriblS2sPort) after $($LabConfig.CriblReadyTimeoutSec) s: check docker logs $criblName"
    }

    # 3. VMs. Policy first, so a reboot never starts a forwarder and a PC shutdown never saves state.
    Invoke-LabStep @s -Step 'VM power policy' -Target (($LabConfig.Vms | ForEach-Object { $_.Name }) -join ', ') -Describe 'Set AutomaticStartAction=Nothing, AutomaticStopAction=ShutDown' -Action {
        $rows = @(Set-LabVmPolicy)
        Get-LabOutcome -Note "$(@($rows | Where-Object { $_.Changed }).Count) changed"
    }
    foreach ($v in $LabConfig.Vms) {
        $alias = ($LabConfig.LinuxHosts | Where-Object { $_.Vm -eq $v.Name } | Select-Object -First 1).Alias
        Invoke-LabStep @s -Step 'VM start' -Target $v.Name -Describe "Start-VM, wait for ssh (up to $($LabConfig.SshTimeoutSec) s)" -ActionArgs @($v.Name, $alias) -Action {
            param($name, $hostAlias)
            if ((Get-LabVmState -Name $name) -eq 'Off') { Start-VM -Name $name -ErrorAction Stop }
            $test = { Test-LabHostReachable -HostAlias $hostAlias }
            if (Wait-Until -Test $test -TimeoutSec $LabConfig.SshTimeoutSec -IntervalSec 5 -What "ssh to $hostAlias") { return Get-LabOutcome -Note 'answers ssh' }
            Get-LabOutcome -Ok $false -Note "no ssh answer from $hostAlias after $($LabConfig.SshTimeoutSec) s"
        }
    }

    # 4. Device probe timer.
    Invoke-LabStep @s -Step 'Probe timer start' -Target $LabConfig.Controller -Describe "lab-host.sh probe-start on $($LabConfig.Controller)" -Action {
        ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $LabConfig.Controller -Action 'probe-start') @('probe_timer')
    }

    # 5. Forwarders. The skip needs a stopped forwarder, so a host whose forwarder already runs is left alone.
    foreach ($h in $LabConfig.LinuxHosts) {
        Invoke-LabStep @s -Step 'Forwarder skip old logs' -Target $h.Alias -Describe "lab-host.sh uf-skip $SkipSeconds on $($h.Alias)" -ActionArgs @($h.Alias, $skipped, $SkipSeconds) -Action {
            param($a, $list, $seconds)
            $st = Invoke-LabHost -HostAlias $a -Action 'status'
            if (-not $st.Ok) { return Get-LabOutcome -Ok $false -Note $st.Reason }
            $uf = [string]$st.Values['uf']
            if ($uf -eq 'absent') { return Get-LabOutcome -Skipped -Note 'no forwarder on this host' }
            if ($uf -eq 'active') { return Get-LabOutcome -Skipped -Note 'the forwarder is already running: left alone' }
            $r = ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'uf-skip' -ActionArgs @([string]$seconds)) @('skipped_bytes')
            if ($r.Ok) { [void]$list.Add($a) }
            $r
        }
    }
    # The PC forwarder gets the same treatment, through the controller (its folders are admin-only).
    Invoke-LabStep @s -Step 'Forwarder skip old logs' -Target $LabConfig.PcInventoryName -Describe "lab-pc.ps1 skip $SkipSeconds on the PC, through the controller" -ActionArgs @($skipped, $SkipSeconds) -Action {
        param($list, $seconds)
        if ((Get-LabPcService).Status -eq 'Running') { return Get-LabOutcome -Skipped -Note 'the forwarder is already running: left alone' }
        $r = ConvertTo-LabHostOutcome (Invoke-LabPc -Action 'skip' -Seconds $seconds) @('skipped_bytes')
        if ($r.Ok) { [void]$list.Add($LabConfig.PcInventoryName) }
        $r
    }
    Invoke-LabStep @s -Step 'Forwarders start (Ansible, with marker)' -Target 'hosts that skipped' -Describe 'ansible-playbook site.yml --tags start, limited to the hosts that skipped their old logs' -ActionArgs @(, $skipped) -Action {
        param($list)
        if ($list.Count -eq 0) { return Get-LabOutcome -Skipped -Note 'no forwarder was stopped' }
        $code = Invoke-LabAnsible -Tags 'start' -Limit (@($list) -join ',')
        if ($code -eq 0) { Get-LabOutcome -Note (@($list) -join ',') } else { Get-LabOutcome -Ok $false -Note "ansible-playbook exited with $code" }
    }
    # The forwarders stay disabled at boot on purpose: there is no uf-boot step here.

    # 6. wd2l: receivers first, then senders, then rsyslog forwards to the sender.
    foreach ($h in @($LabConfig.LinuxHosts | Where-Object { $_.Receives })) {
        Invoke-LabStep @s -Step 'wd2l start receive' -Target $h.Alias -Describe "lab-host.sh wd2l-start-receive on $($h.Alias)" -ActionArgs @($h.Alias) -Action {
            param($a)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'wd2l-start-receive') @('wd2l-capture', 'wd2l-receiver')
        }
    }
    foreach ($h in @($LabConfig.LinuxHosts | Where-Object { $_.Sends })) {
        Invoke-LabStep @s -Step 'wd2l start send' -Target $h.Alias -Describe "lab-host.sh wd2l-start-send on $($h.Alias)" -ActionArgs @($h.Alias) -Action {
            param($a)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'wd2l-start-send') @('wd2l-sender')
        }
    }
    foreach ($h in @($LabConfig.LinuxHosts | Where-Object { $_.Forwards })) {
        Invoke-LabStep @s -Step 'rsyslog forward on' -Target $h.Alias -Describe "lab-host.sh forward-on on $($h.Alias)" -ActionArgs @($h.Alias) -Action {
            param($a)
            ConvertTo-LabHostOutcome (Invoke-LabHost -HostAlias $a -Action 'forward-on') @('rsyslog_forward', 'rsyslog_remote')
        }
    }

    # 7. The role's own check. A failure here is a row of its own and does not undo anything above.
    if (-not $SkipVerify) {
        Invoke-LabStep @s -Step 'Verify (Ansible)' -Target 'all' -Describe 'ansible-playbook site.yml --tags verify --limit all' -Action {
            # Right after a start, some data has not reached Splunk yet. Give it a few minutes.
            $code = 1
            for ($try = 1; $try -le 4 -and $code -ne 0; $try++) {
                if ($try -gt 1) {
                    Write-LabLine "verify did not pass yet: try $try of 4 in 60 s"
                    Start-Sleep -Seconds 60
                }
                $code = Invoke-LabAnsible -Tags 'verify' -Limit 'all'
            }
            if ($code -eq 0) { Get-LabOutcome -Note "exit 0 on try $($try - 1)" } else { Get-LabOutcome -Ok $false -Note "ansible-playbook exited with $code after 4 tries" }
        }
    }

    Write-LabTable -Rows $run.Rows
    Get-LabExitCode -Rows $run.Rows
}

if ($MyInvocation.InvocationName -ne '.') {
    $code = Invoke-LabStartMain -SkipVerify:$SkipVerify -SkipSeconds $SkipSeconds -WhatIf:$WhatIfPreference
    exit $code
}
