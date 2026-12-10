# Pester 3.4. Run: Invoke-Pester scripts/lab/tests
# Every outside call (Hyper-V, docker, ssh, lab-host.sh, Ansible, sleeping) is mocked: nothing real is touched.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here '..\LabCommon.ps1')
. (Join-Path $here '..\Stop-Lab.ps1')   # dot-sourced: the main body does not run

foreach ($cmd in 'Get-VM', 'Set-VM', 'Stop-VM', 'Start-VM') {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$cmd" -Value { } }
}

function Add-Call([string]$Text) { [void]$script:calls.Add($Text) }

function Get-FakeSnapshot {
    param(
        [string]$Splunk = 'running', [string]$Cribl = 'running', [string]$Pc = 'Running',
        [hashtable]$Vm = @{}, [string[]]$Down = @(), [bool]$Docker = $true
    )
    $vms = @{ 'wd2l-recv' = 'Running'; 'wd2l-logsrv' = 'Running' }
    foreach ($k in $Vm.Keys) { $vms[$k] = $Vm[$k] }
    $hosts = @{}
    $reach = @()
    foreach ($h in $LabConfig.LinuxHosts) {
        $up = -not ($Down -contains $h.Alias)
        $hosts[$h.Alias] = [pscustomobject]@{ Alias = $h.Alias; Reachable = $up; Status = $null }
        if ($up) { $reach += $h.Alias }
    }
    [pscustomobject]@{
        Docker = $Docker
        Containers = @{
            'wd2l-splunk' = [pscustomobject]@{ Name = 'wd2l-splunk'; State = $Splunk; Health = 'healthy'; Image = 'sha256:s' }
            'cribl' = [pscustomobject]@{ Name = 'cribl'; State = $Cribl; Health = 'none'; Image = 'sha256:c' }
        }
        Vms = $vms; Pc = [pscustomobject]@{ Status = $Pc; StartType = 'Automatic' }; Hosts = $hosts; ReachableHosts = [string[]]$reach
    }
}

function Get-RowResult([string]$Step, [string]$Target) {
    @($script:rows | Where-Object { $_.Step -eq $Step -and $_.Target -eq $Target })[0].Result
}

Describe 'Invoke-LabStopMain' {
    # SAFETY: every function that could reach a real host, container or VM is mocked here.
    Mock Write-LabLine { }
    Mock Write-Warning { }
    Mock Write-LabTable { $script:rows = @($Rows) }
    Mock Get-LabSnapshot { $script:snap }
    Mock Write-LabSnapshot { }
    Mock Invoke-LabHost {
        Add-Call (("host $HostAlias $Action " + ($ActionArgs -join ' ')).Trim())
        if ($script:failHost -and $script:failHost -eq "$HostAlias $Action") {
            return [pscustomobject]@{ Ok = $false; Result = 'failed'; Reason = 'boom'; Values = @{}; ExitCode = 1; Raw = '' }
        }
        [pscustomobject]@{ Ok = $true; Result = 'ok'; Reason = ''; Values = @{ spool_discarded_files = '0'; rsyslog_queue_discarded_bytes = '0' }; ExitCode = 0; Raw = '' }
    }
    Mock Invoke-LabAnsible { Add-Call "ansible $Tags $Limit"; 0 }
    Mock Invoke-LabSsh { Add-Call "ssh $HostAlias $Command"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
    Mock Set-LabPcForwarderStartMode { Add-Call "pc start type $Mode"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
    Mock Stop-LabContainer { Add-Call "docker stop $Name $TimeoutSec"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
    Mock Set-LabVmPolicy { Add-Call 'vm policy'; [pscustomobject]@{ Name = 'x'; StartWas = 'Nothing'; StopWas = 'ShutDown'; Changed = $false } }
    Mock Stop-LabVm { Add-Call "vm stop $Name $TimeoutSec$(if ($Force) { ' force' })"; $script:vmStopResult }
    Mock Start-Sleep { }

    BeforeEach {
        # Mocks made inside an It leak to later tests in Pester 3.4, so the ones some tests override are reset here.
        Mock Wait-Until { Add-Call "wait $What"; $true }
        Mock Get-LabCriblQueueCount { 0 }
        Mock Clear-LabCriblQueue { Add-Call 'cribl queue clear'; [pscustomobject]@{ Ok = $true; Removed = 3; Note = '' } }
        $script:calls = New-Object System.Collections.ArrayList
        $script:rows = @()
        $script:failHost = $null
        $script:vmStopResult = 'shut down'
        $script:snap = Get-FakeSnapshot
    }
    function Run([hashtable]$p = @{}) { @(Invoke-LabStopMain @p) | Select-Object -Last 1 }

    It 'stops everything in the planned order and exits 0' {
        $code = Run
        $code | Should Be 0
        ($script:calls -join "`n") | Should Be (@(
            'host wd2l-logsrv forward-off', 'host wd2l-recv forward-off', 'host pi5 forward-off',
            'host wd2l-logsrv wd2l-stop 120', 'host wd2l-recv wd2l-stop 120', 'host pi5 wd2l-stop 120',
            'ansible stop wd2l-logsrv,wd2l-recv,pi5,homepc',
            'host wd2l-logsrv uf-no-boot', 'host wd2l-recv uf-no-boot', 'host pi5 uf-no-boot',
            'pc start type manual',
            'host pi5 probe-stop',
            'wait the Cribl queue to empty', 'docker stop cribl 60', 'cribl queue clear',
            'docker stop wd2l-splunk 120',
            'vm policy', 'vm stop wd2l-logsrv 180', 'vm stop wd2l-recv 180'
        ) -join "`n")
        @($script:rows | Where-Object { $_.Result -like 'failed*' -or $_.Result -eq 'not reached' }).Count | Should Be 0
    }
    It 'passes -DrainSeconds to the wd2l stop' {
        Run @{ DrainSeconds = 45 } | Out-Null
        $script:calls -contains 'host pi5 wd2l-stop 45' | Should Be $true
    }
    It 'stops the forwarders with the Ansible stop tag, which posts the marker' {
        Run | Out-Null
        Assert-MockCalled Invoke-LabAnsible -Exactly 1 -Scope It -ParameterFilter { $Tags -eq 'stop' }
        Assert-MockCalled Invoke-LabSsh -Exactly 0 -Scope It
    }
    It 'never runs a start, an unmask, or a boot-enable' {
        Run | Out-Null
        @($script:calls | Where-Object { $_ -match 'start-|uf-boot|forward-on|uf-skip|docker start|Start-VM' }).Count | Should Be 0
    }
    It 'with -WhatIf makes no changing call' {
        $code = Run @{ WhatIf = $true }
        $code | Should Be 0
        $script:calls.Count | Should Be 0
        Assert-MockCalled Stop-LabContainer -Exactly 0 -Scope It
        Assert-MockCalled Stop-LabVm -Exactly 0 -Scope It
        Assert-MockCalled Invoke-LabAnsible -Exactly 0 -Scope It
        Assert-MockCalled Set-LabVmPolicy -Exactly 0 -Scope It
        @($script:rows | Where-Object { $_.Result -eq 'planned (-WhatIf)' }).Count | Should BeGreaterThan 10
        (Get-RowResult 'VM stop' 'wd2l-recv') | Should Be 'planned (-WhatIf)'
    }
    It 'after a failed host step, later steps are not reached and the exit code is 1' {
        $script:failHost = 'wd2l-recv wd2l-stop'
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'wd2l stop' 'wd2l-recv') | Should Be 'failed: boom'
        (Get-RowResult 'wd2l stop' 'pi5') | Should Be 'not reached'
        (Get-RowResult 'Splunk stop' 'wd2l-splunk') | Should Be 'not reached'
        Assert-MockCalled Stop-LabContainer -Exactly 0 -Scope It
        Assert-MockCalled Stop-LabVm -Exactly 0 -Scope It
    }
    It 'with -Force the run goes on after a failure, and the exit code is still 1' {
        $script:failHost = 'wd2l-recv wd2l-stop'
        $code = Run @{ Force = $true }
        $code | Should Be 1
        (Get-RowResult 'wd2l stop' 'pi5') | Should Match '^ok'
        Assert-MockCalled Stop-LabContainer -Exactly 2 -Scope It
        Assert-MockCalled Stop-LabVm -Exactly 2 -Scope It -ParameterFilter { $Force }
    }
    It 'skips host steps for a VM that is off, and does not stop it again' {
        $script:snap = Get-FakeSnapshot -Vm @{ 'wd2l-logsrv' = 'Off' } -Down @('wd2l-logsrv')
        $code = Run
        $code | Should Be 0
        @($script:calls | Where-Object { $_ -like 'host wd2l-logsrv*' }).Count | Should Be 0
        $script:calls -contains 'ansible stop wd2l-recv,pi5,homepc' | Should Be $true
        (Get-RowResult 'wd2l stop' 'wd2l-logsrv') | Should Match '^skipped: not reachable'
        (Get-RowResult 'VM stop' 'wd2l-logsrv') | Should Be 'skipped: already off'
        Assert-MockCalled Stop-LabVm -Exactly 1 -Scope It -ParameterFilter { $Name -eq 'wd2l-recv' }
    }
    It 'when Splunk is stopped, takes the no-marker path and fails the PC row unless it is stopped' {
        $script:snap = Get-FakeSnapshot -Splunk 'exited' -Pc 'Running'
        $code = Run
        $code | Should Be 1
        Assert-MockCalled Invoke-LabAnsible -Exactly 0 -Scope It
        Assert-MockCalled Invoke-LabSsh -Exactly 1 -Scope It -ParameterFilter { $HostAlias -eq 'wd2l-recv' -and $Command -eq 'sudo -n systemctl stop SplunkForwarder' }
        Assert-MockCalled Invoke-LabSsh -Exactly 3 -Scope It
        (Get-RowResult 'PC forwarder stop (no marker)' 'homepc') | Should Match 'Stop-Service SplunkForwarder'
        (Get-RowResult 'PC forwarder start type manual' 'homepc') | Should Be 'not reached'
        Assert-MockCalled Stop-LabContainer -Exactly 0 -Scope It
        Assert-MockCalled Write-Warning -Scope It -ParameterFilter { $Message -like '*no Ansible marker*' }
    }
    It 'when Splunk is stopped and the PC forwarder is already stopped, the run finishes' {
        $script:snap = Get-FakeSnapshot -Splunk 'exited' -Pc 'Stopped'
        $code = Run
        $code | Should Be 0
        (Get-RowResult 'PC forwarder stop (no marker)' 'homepc') | Should Be 'ok: already stopped'
        Assert-MockCalled Stop-LabContainer -Exactly 1 -Scope It -ParameterFilter { $Name -eq 'cribl' }
        Assert-MockCalled Stop-LabContainer -Exactly 0 -Scope It -ParameterFilter { $Name -eq 'wd2l-splunk' }
        (Get-RowResult 'Cribl queue drain' 'cribl') | Should Match '^warning: Splunk is not running'
    }
    It 'when the PC service state is unknown, the no-marker path fails the PC row' {
        $script:snap = Get-FakeSnapshot -Splunk 'exited' -Pc 'unknown'
        Run | Should Be 1
    }
    It 'skips the Cribl wait and stop when Cribl is already stopped, but still clears leftovers' {
        $script:snap = Get-FakeSnapshot -Cribl 'exited'
        $code = Run
        $code | Should Be 0
        (Get-RowResult 'Cribl queue drain' 'cribl') | Should Be 'skipped: Cribl is not running'
        (Get-RowResult 'Cribl stop' 'cribl') | Should Be 'skipped: Cribl is exited'
        Assert-MockCalled Clear-LabCriblQueue -Exactly 1 -Scope It
        Assert-MockCalled Stop-LabContainer -Exactly 0 -Scope It -ParameterFilter { $Name -eq 'cribl' }
    }
    It 'drains Cribl before it stops it, and Cribl before Splunk' {
        Run | Out-Null
        $c = @($script:calls)
        $c.IndexOf('wait the Cribl queue to empty') | Should BeLessThan $c.IndexOf('docker stop cribl 60')
        $c.IndexOf('docker stop cribl 60') | Should BeLessThan $c.IndexOf('cribl queue clear')
        $c.IndexOf('cribl queue clear') | Should BeLessThan $c.IndexOf('docker stop wd2l-splunk 120')
        $c.IndexOf('docker stop wd2l-splunk 120') | Should BeLessThan $c.IndexOf('vm stop wd2l-logsrv 180')
    }
    It 'warns, and does not fail, when the Cribl queue does not empty in time' {
        Mock Wait-Until { $false }
        Mock Get-LabCriblQueueCount { 9 }
        $code = Run
        $code | Should Be 0
        (Get-RowResult 'Cribl queue drain' 'cribl') | Should Match '^warning: 9 queue files left'
        # Only out_splunk is waited for: the wd2l relay's rsyslog input is already off
        Assert-MockCalled Get-LabCriblQueueCount -Scope It -ParameterFilter { $Output -eq 'out_splunk' }
        Assert-MockCalled Get-LabCriblQueueCount -Exactly 0 -Scope It -ParameterFilter { $Output -ne 'out_splunk' }
    }
    It 'shows the wd2l relay input in the rsyslog forward off row' {
        Mock Invoke-LabHost {
            [pscustomobject]@{ Ok = $true; Result = 'ok'; Reason = ''; ExitCode = 0; Raw = ''; Values = @{
                    rsyslog_forward = 'off'; rsyslog_queue_discarded_bytes = '0'; rsyslog_remote = 'off'; rsyslog_remote_queue_discarded_bytes = '512'
                }
            }
        }
        Run | Out-Null
        (Get-RowResult 'rsyslog forward off' 'wd2l-logsrv') | Should Be 'ok: rsyslog_forward=off, rsyslog_queue_discarded_bytes=0, rsyslog_remote=off, rsyslog_remote_queue_discarded_bytes=512'
    }
    It 'fails the Cribl clear step when the leftovers cannot be deleted' {
        Mock Clear-LabCriblQueue { [pscustomobject]@{ Ok = $false; Removed = 0; Note = 'docker run failed' } }
        Run | Should Be 1
        (Get-RowResult 'Cribl queue clear' 'cribl') | Should Be 'failed: docker run failed'
    }
    It 'stops with exit 1 and starts nothing when docker does not answer' {
        $script:snap = Get-FakeSnapshot -Docker $false
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'Preflight' 'docker, containers, VMs, hosts') | Should Match '^failed: docker'
        (Get-RowResult 'Splunk stop' 'wd2l-splunk') | Should Be 'not reached'
        $script:calls.Count | Should Be 0
    }
    It 'a VM that times out stops the run; the next VM is not reached' {
        $script:vmStopResult = 'timed out'
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'VM stop' 'wd2l-logsrv') | Should Be 'failed: timed out'
        (Get-RowResult 'VM stop' 'wd2l-recv') | Should Be 'not reached'
    }
    It 'with -Force passes -Force on to the VM stop (turn off only after a timeout)' {
        Run @{ Force = $true } | Out-Null
        Assert-MockCalled Stop-LabVm -Exactly 2 -Scope It -ParameterFilter { $Force }
    }
    It 'never touches the wd2l state files or the receiver spool folders itself' {
        # These are lab-host.sh's job. Stop-Lab only names actions, never a path.
        $text = Get-Content -LiteralPath (Join-Path $here '..\Stop-Lab.ps1') -Raw
        $text | Should Not Match 'sender\.json|state\.json|pcap'
    }
}
