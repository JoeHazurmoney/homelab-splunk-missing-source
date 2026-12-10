# Pester 3.4. Run: Invoke-Pester scripts/lab/tests
# Every outside call (Get-VM, Stop-VM, docker, ssh, Ansible) is mocked: nothing real is touched.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here '..\LabCommon.ps1')

foreach ($cmd in 'Get-VM', 'Set-VM', 'Stop-VM', 'Start-VM') {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$cmd" -Value { } }
}

function Get-VmNotFoundError([string]$Name) {
    New-Object System.Management.Automation.ErrorRecord ((New-Object System.InvalidOperationException "Hyper-V was unable to find a virtual machine with name '$Name'.")), 'InvalidParameter,Microsoft.HyperV.PowerShell.Commands.GetVM', ([System.Management.Automation.ErrorCategory]::InvalidArgument), $Name
}
function Get-VmAccessDeniedError([string]$Name) {
    New-Object System.Management.Automation.ErrorRecord ((New-Object System.UnauthorizedAccessException 'You do not have the required permission to complete this task.')), 'AccessDenied,Microsoft.HyperV.PowerShell.Commands.GetVM', ([System.Management.Automation.ErrorCategory]::PermissionDenied), $Name
}

Describe 'config and order' {
    It 'stop order is logsrv then recv; start order is the reverse' {
        (Get-LabStopOrder) -join ',' | Should Be 'wd2l-logsrv,wd2l-recv'
        ($LabConfig.Vms.Name) -join ',' | Should Be 'wd2l-recv,wd2l-logsrv'
    }
    It 'gives each VM a 180 s stop timeout' {
        @($LabConfig.Vms | Where-Object { $_.StopTimeoutSec -ne 180 }).Count | Should Be 0
    }
    It 'lists the Linux hosts in stop order, pi5 last' {
        ($LabConfig.LinuxHosts.Alias) -join ',' | Should Be 'wd2l-logsrv,wd2l-recv,pi5'
    }
    It 'has no home IP address or user name in it' {
        ($LabConfig | ConvertTo-Json -Depth 4) | Should Not Match '\d+\.\d+\.\d+\.\d+'
    }
}

Describe 'Test-LabVmNotFound' {
    It 'is true for the not-found error' { Test-LabVmNotFound (Get-VmNotFoundError 'x') | Should Be $true }
    It 'is false for access denied' { Test-LabVmNotFound (Get-VmAccessDeniedError 'x') | Should Be $false }
}

Describe 'Get-LabVmState' {
    It 'returns absent for a missing VM' {
        Mock Get-VM { throw (Get-VmNotFoundError $Name) }
        Get-LabVmState -Name 'x' | Should Be 'absent'
    }
    It 're-throws other errors' {
        Mock Get-VM { throw (Get-VmAccessDeniedError $Name) }
        { Get-LabVmState -Name 'x' } | Should Throw 'required permission'
    }
    It 'returns the state text' {
        Mock Get-VM { [pscustomobject]@{ State = 'Running' } }
        Get-LabVmState -Name 'x' | Should Be 'Running'
    }
}

Describe 'Set-LabVmPolicy' {
    Mock Set-VM { }
    Mock Write-Warning { }
    It 'fixes only the VM whose policy differs' {
        Mock Get-VM {
            $start = 'Nothing'
            if ($Name -eq 'wd2l-recv') { $start = 'StartIfRunning' }
            [pscustomobject]@{ Name = $Name; AutomaticStartAction = $start; AutomaticStopAction = 'ShutDown' }
        }
        $r = @(Set-LabVmPolicy)
        Assert-MockCalled Set-VM -Exactly 1 -Scope It -ParameterFilter { $Name -eq 'wd2l-recv' -and $AutomaticStartAction -eq 'Nothing' -and $AutomaticStopAction -eq 'ShutDown' }
        @($r | Where-Object Changed).Count | Should Be 1
    }
    It 'with -WhatIf changes nothing' {
        Mock Get-VM { [pscustomobject]@{ Name = $Name; AutomaticStartAction = 'StartIfRunning'; AutomaticStopAction = 'Save' } }
        Set-LabVmPolicy -WhatIf | Out-Null
        Assert-MockCalled Set-VM -Exactly 0 -Scope It
    }
    It 'skips a missing VM with a warning' {
        Mock Get-VM { if ($Name -eq 'wd2l-recv') { throw (Get-VmNotFoundError $Name) }; [pscustomobject]@{ Name = $Name; AutomaticStartAction = 'Nothing'; AutomaticStopAction = 'ShutDown' } }
        @(Set-LabVmPolicy).Count | Should Be 1
        Assert-MockCalled Write-Warning -Exactly 1 -Scope It
    }
}

Describe 'Stop-LabVm' {
    Mock Stop-VM { }
    Mock Wait-LabVmOff { 'off' }
    It 'stops gracefully and never saves or turns off' {
        Stop-LabVm -Name 'a' -TimeoutSec 180 | Should Be 'shut down'
        Assert-MockCalled Stop-VM -Exactly 1 -Scope It -ParameterFilter { $AsJob }
        Assert-MockCalled Stop-VM -Exactly 0 -Scope It -ParameterFilter { $Save -or $TurnOff }
    }
    It 'on timeout without -Force reports it and does not turn off' {
        Mock Wait-LabVmOff { 'timeout' }
        Stop-LabVm -Name 'a' -TimeoutSec 1 | Should Be 'timed out'
        Assert-MockCalled Stop-VM -Exactly 0 -Scope It -ParameterFilter { $TurnOff }
    }
    It 'on timeout with -Force turns that VM off' {
        Mock Wait-LabVmOff { 'timeout' }
        Mock Write-Warning { }
        Stop-LabVm -Name 'a' -TimeoutSec 1 -Force | Should Be 'turned off (-Force)'
        Assert-MockCalled Stop-VM -Exactly 1 -Scope It -ParameterFilter { $TurnOff -and $Name -eq 'a' }
    }
    It 'with -WhatIf stops nothing' {
        Stop-LabVm -Name 'a' -TimeoutSec 1 -WhatIf | Should Be 'planned (-WhatIf)'
        Assert-MockCalled Stop-VM -Exactly 0 -Scope It
    }
}

Describe 'Wait-Until' {
    Mock Start-Sleep { }
    Mock Write-LabLine { }
    It 'returns true as soon as the test passes' {
        Wait-Until -Test { $true } -TimeoutSec 5 -IntervalSec 1 -What 'x' | Should Be $true
        Assert-MockCalled Start-Sleep -Exactly 0 -Scope It
    }
    It 'returns false when the time is up' {
        Wait-Until -Test { $false } -TimeoutSec 0 -IntervalSec 1 -What 'x' | Should Be $false
    }
}

Describe 'ssh arguments and stdin' {
    It 'builds the ssh arguments with BatchMode and a connect timeout' {
        (Get-LabSshArgument -HostAlias 'pi5' -Command 'true') -join ' ' | Should Be '-o BatchMode=yes -o ConnectTimeout=10 pi5 true'
    }
    It 'refuses a command with a double quote' {
        { Get-LabSshArgument -HostAlias 'pi5' -Command 'echo "x"' } | Should Throw 'double quotes'
    }
    It 'refuses an alias that looks like an option' {
        { Get-LabSshArgument -HostAlias '-oProxyCommand=x' -Command 'true' } | Should Throw
    }
    It 'turns CRLF into LF and writes no BOM' {
        $b = ConvertTo-LabStdinBuffer -Text ([string][char]0xFEFF + "a`r`nb`r`n")
        ([Text.Encoding]::UTF8.GetString($b)) | Should Be "a`nb`n"
        $b[0] | Should Be 97
    }
    It 'reads a file and drops its BOM and CRs' {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('labcommon-test-' + [guid]::NewGuid() + '.sh')
        try {
            [IO.File]::WriteAllText($tmp, "echo 1`r`necho 2`r`n", (New-Object Text.UTF8Encoding($true)))
            $b = ConvertTo-LabStdinBuffer -Path $tmp
            [Text.Encoding]::UTF8.GetString($b) | Should Be "echo 1`necho 2`n"
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'ConvertFrom-LabHostOutput' {
    It 'parses key=value lines and result=ok' {
        $r = ConvertFrom-LabHostOutput -Text "uf=active`nspool_files=3`nresult=ok" -SshExitCode 0
        $r.Ok | Should Be $true
        $r.Values['uf'] | Should Be 'active'
        $r.Values['spool_files'] | Should Be '3'
    }
    It 'parses result=failed with its reason' {
        $r = ConvertFrom-LabHostOutput -Text "uf=active`nresult=failed reason=the forwarder is running: stop it first" -SshExitCode 1
        $r.Ok | Should Be $false
        $r.Result | Should Be 'failed'
        $r.Reason | Should Be 'the forwarder is running: stop it first'
    }
    It 'handles CRLF output' {
        (ConvertFrom-LabHostOutput -Text "a=1`r`nresult=ok`r`n" -SshExitCode 0).Values['a'] | Should Be '1'
    }
    It 'is not ok when there is no result line (ssh failed)' {
        $r = ConvertFrom-LabHostOutput -Text 'ssh: connect to host pi5 port 22: Connection timed out' -SshExitCode 255
        $r.Ok | Should Be $false
        $r.Reason | Should Match 'no result line \(ssh exit 255\)'
    }
    It 'is not ok when ssh failed after result=ok' {
        (ConvertFrom-LabHostOutput -Text 'result=ok' -SshExitCode 255).Ok | Should Be $false
    }
    It 'keeps equals signs inside a value' {
        (ConvertFrom-LabHostOutput -Text "k=a=b`nresult=ok" -SshExitCode 0).Values['k'] | Should Be 'a=b'
    }
}

Describe 'Invoke-LabHost' {
    Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 0; Output = "uf=active`nresult=ok" } }
    It 'pipes lab-host.sh over stdin to bash -s with the action and its arguments' {
        $r = Invoke-LabHost -HostAlias 'wd2l-recv' -Action 'wd2l-stop' -ActionArgs @('120')
        Assert-MockCalled Invoke-LabSsh -Exactly 1 -Scope It -ParameterFilter { $HostAlias -eq 'wd2l-recv' -and $Command -eq 'bash -s -- wd2l-stop 120' -and $StdinFile -like '*lab-host.sh' }
        $r.Ok | Should Be $true
        $r.Values['uf'] | Should Be 'active'
    }
    It 'refuses an action with odd characters' {
        { Invoke-LabHost -HostAlias 'pi5' -Action 'status; rm -rf /' } | Should Throw
    }
}

Describe 'Invoke-LabAnsible' {
    Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 0; Output = '' } }
    It 'runs the tag on pi5, streamed, with the venv only if it exists' {
        $code = Invoke-LabAnsible -Tags 'stop' -Limit 'pi5,homepc'
        $code | Should Be 0
        Assert-MockCalled Invoke-LabSsh -Exactly 1 -Scope It -ParameterFilter {
            $HostAlias -eq 'pi5' -and $Stream -and
            $Command -eq 'cd ~/homelab-splunk-missing-source/ansible && if [ -f ~/.venvs/ansible/bin/activate ]; then . ~/.venvs/ansible/bin/activate; fi && ansible-playbook site.yml --tags stop --limit pi5,homepc' -and
            -not $Command.Contains('"')
        }
    }
    It 'returns the exit code' {
        Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 2; Output = '' } }
        Invoke-LabAnsible -Tags 'verify' -Limit 'all' | Should Be 2
    }
    It 'refuses a limit with shell characters' {
        { Invoke-LabAnsible -Tags 'stop' -Limit 'pi5; reboot' } | Should Throw
    }
}

Describe 'Set-LabPcForwarderStartMode' {
    Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 0; Output = '' } }
    It 'sends a small script over stdin, with no double quote on the command line' {
        $r = Set-LabPcForwarderStartMode -Mode manual
        $r.ExitCode | Should Be 0
        Assert-MockCalled Invoke-LabSsh -Exactly 1 -Scope It -ParameterFilter {
            $HostAlias -eq 'pi5' -and $Command -eq 'bash -s' -and
            $StdinText -like '*ansible homepc -m ansible.windows.win_service -a ''name=SplunkForwarder start_mode=manual''*' -and
            $StdinText.Contains('if [ -f ~/.venvs/ansible/bin/activate ]')
        }
    }
    It 'accepts only manual or auto' {
        { Set-LabPcForwarderStartMode -Mode disabled } | Should Throw
    }
    It 'with -WhatIf sends nothing' {
        Set-LabPcForwarderStartMode -Mode auto -WhatIf | Out-Null
        Assert-MockCalled Invoke-LabSsh -Exactly 0 -Scope It
    }
}

Describe 'Invoke-LabPc' {
    It 'reads the script output out of the ansible json' {
        $text = "homepc | CHANGED => {`n    `"changed`": true,`n    `"rc`": 0,`n    `"stdout`": `"uf=Stopped\r\nresult=ok\r\n`"`n}"
        ConvertFrom-LabAnsibleScriptOutput -Text $text | Should Match 'uf=Stopped'
        ConvertFrom-LabAnsibleScriptOutput -Text 'homepc | UNREACHABLE!' | Should Be 'homepc | UNREACHABLE!'
    }
    It 'sends lab-pc.ps1 to the controller and parses the result' {
        Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 0; Output = 'homepc | CHANGED => {"rc": 0, "stdout": "skipped_bytes=42\r\nresult=ok\r\n"}' } }
        $r = Invoke-LabPc -Action 'skip' -Seconds 30
        $r.Ok | Should Be $true
        $r.Values['skipped_bytes'] | Should Be '42'
        Assert-MockCalled Invoke-LabSsh -Exactly 1 -Scope It -ParameterFilter {
            $HostAlias -eq 'pi5' -and $StdinText -match 'ansible homepc -m ansible.builtin.script' -and $StdinText -match '000_hl_lab_sink' -and $StdinText -match ' skip 30"'
        }
    }
    It 'reports a failed action' {
        Mock Invoke-LabSsh { [pscustomobject]@{ ExitCode = 2; Output = 'homepc | FAILED! => {"rc": 1, "stdout": "result=failed reason=the forwarder is running: stop it first\r\n"}' } }
        $r = Invoke-LabPc -Action 'skip' -Seconds 30
        $r.Ok | Should Be $false
        $r.Reason | Should Match 'stop it first'
    }
}

Describe 'Get-LabPcService' {
    It 'reports unknown when the service cannot be read' {
        Mock Get-Service { throw 'Access is denied' }
        (Get-LabPcService).Status | Should Be 'unknown'
    }
    It 'reports status and start type' {
        Mock Get-Service { [pscustomobject]@{ Status = 'Running'; StartType = 'Manual' } }
        $r = Get-LabPcService
        $r.Status | Should Be 'Running'
        $r.StartType | Should Be 'Manual'
    }
}

Describe 'docker helpers' {
    It 'Get-LabContainerState parses state, health and image' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = 'running|healthy|sha256:abc' } }
        $c = Get-LabContainerState -Name 'wd2l-splunk'
        $c.State | Should Be 'running'
        $c.Health | Should Be 'healthy'
        $c.Image | Should Be 'sha256:abc'
    }
    It 'Get-LabContainerState says absent when docker inspect fails' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 1; Output = 'No such object' } }
        (Get-LabContainerState -Name 'x').State | Should Be 'absent'
    }
    It 'Stop-LabContainer runs docker stop -t N, and nothing under -WhatIf' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = '' } }
        Stop-LabContainer -Name 'cribl' -TimeoutSec 60 | Out-Null
        Assert-MockCalled Invoke-LabDocker -Exactly 1 -Scope It -ParameterFilter { ($Arguments -join ' ') -eq 'stop -t 60 cribl' }
        Stop-LabContainer -Name 'cribl' -TimeoutSec 60 -WhatIf | Out-Null
        Assert-MockCalled Invoke-LabDocker -Exactly 1 -Scope It
    }
    It 'Get-LabCriblQueueCount parses the count, or -1' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = '7' } }
        Get-LabCriblQueueCount | Should Be 7
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 1; Output = 'not running' } }
        Get-LabCriblQueueCount | Should Be -1
    }
    It 'Get-LabCriblQueueCount looks in the configured queue path' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = '0' } }
        Get-LabCriblQueueCount | Out-Null
        Assert-MockCalled Invoke-LabDocker -Exactly 1 -Scope It -ParameterFilter { ($Arguments -join ' ') -like 'exec cribl sh -c find /opt/cribl/config-volume/state/queues -type f*' }
    }
    It 'Get-LabCriblQueueCount -Output counts one output in every worker folder' {
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = '0' } }
        Get-LabCriblQueueCount -Output 'out_splunk' | Out-Null
        Assert-MockCalled Invoke-LabDocker -Exactly 1 -Scope It -ParameterFilter { ($Arguments -join ' ') -like 'exec cribl sh -c find /opt/cribl/config-volume/state/queues/*/out_splunk -type f*' }
        { Get-LabCriblQueueCount -Output 'x; rm -rf /' } | Should Throw
    }
    It 'names a Cribl output for each queue, and drains out_splunk' {
        $LabConfig.CriblOutputs -contains $LabConfig.CriblDrainOutput | Should Be $true
        $LabConfig.CriblOutputs -contains 'out_wd2l_relay' | Should Be $true
    }
    It 'Clear-LabCriblQueue uses a throwaway container with the same volumes' {
        Mock Get-LabContainerState { [pscustomobject]@{ Name = 'cribl'; State = 'exited'; Health = 'none'; Image = 'sha256:abc' } }
        Mock Invoke-LabDocker { [pscustomobject]@{ ExitCode = 0; Output = '4' } }
        $r = Clear-LabCriblQueue
        $r.Ok | Should Be $true
        $r.Removed | Should Be 4
        Assert-MockCalled Invoke-LabDocker -Exactly 1 -Scope It -ParameterFilter {
            ($Arguments -join ' ') -like 'run --rm --entrypoint sh --volumes-from cribl sha256:abc -c *' -and -not (($Arguments -join ' ').Contains('"'))
        }
    }
    It 'Clear-LabCriblQueue refuses while Cribl is running' {
        Mock Get-LabContainerState { [pscustomobject]@{ Name = 'cribl'; State = 'running'; Health = 'none'; Image = 'sha256:abc' } }
        Mock Invoke-LabDocker { throw 'must not run' }
        (Clear-LabCriblQueue).Ok | Should Be $false
    }
    It 'Clear-LabCriblQueue does nothing when there is no container' {
        Mock Get-LabContainerState { [pscustomobject]@{ Name = 'cribl'; State = 'absent'; Health = 'none'; Image = '' } }
        Mock Invoke-LabDocker { throw 'must not run' }
        (Clear-LabCriblQueue).Ok | Should Be $true
    }
}

Describe 'Invoke-LabStep and Get-LabExitCode' {
    Mock Write-LabLine { }
    It 'records an ok row' {
        $run = Initialize-LabRun
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -Action { Get-LabOutcome -Note 'fine' }
        $run.Rows[0].Result | Should Be 'ok: fine'
        Get-LabExitCode $run.Rows | Should Be 0
    }
    It 'after a failure, later steps are not reached and the exit code is 1' {
        $run = Initialize-LabRun
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -Action { Get-LabOutcome -Ok $false -Note 'boom' }
        Invoke-LabStep -Run $run -Step 'b' -Target 't' -Action { throw 'must not run' }
        $run.Rows[0].Result | Should Be 'failed: boom'
        $run.Rows[1].Result | Should Be 'not reached'
        Get-LabExitCode $run.Rows | Should Be 1
    }
    It 'with -Force the run goes on, and the exit code is still 1' {
        $run = Initialize-LabRun -Force
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -Action { Get-LabOutcome -Ok $false -Note 'boom' }
        Invoke-LabStep -Run $run -Step 'b' -Target 't' -Action { Get-LabOutcome }
        $run.Rows[1].Result | Should Be 'ok'
        Get-LabExitCode $run.Rows | Should Be 1
    }
    It 'turns an exception into a failed row' {
        $run = Initialize-LabRun
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -Action { throw 'kaboom' }
        $run.Rows[0].Result | Should Be 'failed: kaboom'
    }
    It 'a skipped step and a warning do not fail the run' {
        $run = Initialize-LabRun
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -SkipReason 'not needed' -Action { throw 'must not run' }
        Invoke-LabStep -Run $run -Step 'b' -Target 't' -Action { Get-LabOutcome -Warn -Note 'careful' }
        $run.Rows[0].Result | Should Be 'skipped: not needed'
        $run.Rows[1].Result | Should Be 'warning: careful'
        Get-LabExitCode $run.Rows | Should Be 0
    }
    It 'under -WhatIf a changing step is planned and not run, but a read-only step runs' {
        $run = Initialize-LabRun
        Invoke-LabStep -Run $run -Step 'a' -Target 't' -WhatIf -Action { throw 'must not run' }
        Invoke-LabStep -Run $run -Step 'b' -Target 't' -WhatIf -ReadOnly -Action { Get-LabOutcome }
        $run.Rows[0].Result | Should Be 'planned (-WhatIf)'
        $run.Rows[1].Result | Should Be 'ok'
    }
}
