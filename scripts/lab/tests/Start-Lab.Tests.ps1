# Pester 3.4. Run: Invoke-Pester scripts/lab/tests
# Every outside call (Hyper-V, docker, ssh, lab-host.sh, Ansible, sleeping) is mocked: nothing real is touched.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here '..\LabCommon.ps1')
. (Join-Path $here '..\Start-Lab.ps1')   # dot-sourced: the main body does not run

foreach ($cmd in 'Get-VM', 'Set-VM', 'Stop-VM', 'Start-VM') {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$cmd" -Value { } }
}

function Add-Call([string]$Text) { [void]$script:calls.Add($Text) }

function Get-FakeSnapshot {
    param([hashtable]$Vm = @{}, [string[]]$Down = @(), [bool]$Docker = $true)
    $vms = @{ 'wd2l-recv' = 'Off'; 'wd2l-logsrv' = 'Off' }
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
            'wd2l-splunk' = [pscustomobject]@{ Name = 'wd2l-splunk'; State = 'exited'; Health = 'none'; Image = 'sha256:s' }
            'cribl' = [pscustomobject]@{ Name = 'cribl'; State = 'exited'; Health = 'none'; Image = 'sha256:c' }
        }
        Vms = $vms; Pc = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Manual' }; Hosts = $hosts; ReachableHosts = [string[]]$reach
    }
}

function Get-RowResult([string]$Step, [string]$Target) {
    @($script:rows | Where-Object { $_.Step -eq $Step -and $_.Target -eq $Target })[0].Result
}

Describe 'Invoke-LabStartMain' {
    # SAFETY: every function that could reach a real host, container or VM is mocked here.
    Mock Write-LabLine { }
    Mock Write-Warning { }
    Mock Write-LabTable { $script:rows = @($Rows) }
    Mock Get-LabSnapshot { $script:snap }
    Mock Write-LabSnapshot { }
    Mock Get-LabContainerState { [pscustomobject]@{ Name = $Name; State = 'exited'; Health = 'none'; Image = 'sha256:x' } }
    Mock Start-LabContainer { Add-Call "docker start $Name"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
    Mock Test-LabTcpPort { $true }
    Mock Get-LabVmState { 'Off' }
    Mock Start-VM { Add-Call "Start-VM $Name" }
    Mock Stop-VM { throw 'Stop-VM must never be called by Start-Lab' }
    Mock Set-VM { throw 'Set-VM must never be called for real' }
    Mock Set-LabVmPolicy { Add-Call 'vm policy'; [pscustomobject]@{ Name = 'x'; StartWas = 'Nothing'; StopWas = 'ShutDown'; Changed = $false } }
    Mock Test-LabHostReachable { $true }
    Mock Invoke-LabHost {
        Add-Call (("host $HostAlias $Action " + ($ActionArgs -join ' ')).Trim())
        if ($script:failHost -and $script:failHost -eq "$HostAlias $Action") {
            return [pscustomobject]@{ Ok = $false; Result = 'failed'; Reason = 'boom'; Values = @{}; ExitCode = 1; Raw = '' }
        }
        $uf = 'inactive'
        if ($script:activeUf -contains $HostAlias) { $uf = 'active' }
        [pscustomobject]@{ Ok = $true; Result = 'ok'; Reason = ''; Values = @{ uf = $uf; fishbucket = 'removed' }; ExitCode = 0; Raw = '' }
    }
    Mock Start-LabPcForwarder { Add-Call 'pc forwarder start'; 0 }
    Mock Set-LabPcForwarderStartMode { throw 'Start-Lab must leave the PC start type alone' }
    Mock Start-Sleep { Add-Call "sleep $Seconds" }

    BeforeEach {
        # Mocks made inside an It leak to later tests in Pester 3.4, so the ones some tests override are reset here.
        Mock Wait-LabContainerHealthy { Add-Call "healthy $Name"; $true }
        Mock Wait-Until { $true }
        Mock Invoke-LabAnsible { Add-Call "ansible $Tags $Limit"; $script:ansibleCode[$Tags] }
        $script:calls = New-Object System.Collections.ArrayList
        $script:rows = @()
        $script:failHost = $null
        $script:activeUf = @()
        $script:ansibleCode = @{ start = 0; restart = 0; verify = 0 }
        $script:snap = Get-FakeSnapshot
    }
    function Run([hashtable]$p = @{}) { @(Invoke-LabStartMain @p) | Select-Object -Last 1 }

    It 'starts everything in the planned order and exits 0' {
        $code = Run
        $code | Should Be 0
        ($script:calls -join "`n") | Should Be (@(
            'docker start wd2l-splunk', 'healthy wd2l-splunk', 'docker start cribl',
            'vm policy', 'Start-VM wd2l-recv', 'Start-VM wd2l-logsrv',
            'host pi5 probe-start',
            'host wd2l-logsrv status', 'host wd2l-logsrv uf-tail-on',
            'host wd2l-recv status', 'host wd2l-recv uf-tail-on',
            'host pi5 status', 'host pi5 uf-tail-on',
            'ansible start wd2l-logsrv,wd2l-recv,pi5', 'sleep 90',
            'host wd2l-logsrv uf-tail-off', 'host wd2l-recv uf-tail-off', 'host pi5 uf-tail-off',
            'ansible restart wd2l-logsrv,wd2l-recv,pi5',
            'pc forwarder start',
            'host wd2l-recv wd2l-start-receive', 'host pi5 wd2l-start-receive',
            'host wd2l-logsrv wd2l-start-send', 'host pi5 wd2l-start-send',
            'host wd2l-logsrv forward-on', 'host pi5 forward-on',
            'ansible verify all'
        ) -join "`n")
        @($script:rows | Where-Object { $_.Result -like 'failed*' -or $_.Result -eq 'not reached' }).Count | Should Be 0
    }
    It 'waits for Splunk to be healthy before it starts Cribl, and for ssh after each VM' {
        Run | Out-Null
        $c = @($script:calls)
        $c.IndexOf('healthy wd2l-splunk') | Should BeLessThan $c.IndexOf('docker start cribl')
        Assert-MockCalled Wait-Until -Scope It -ParameterFilter { $What -eq 'ssh to wd2l-recv' }
        Assert-MockCalled Wait-Until -Scope It -ParameterFilter { $What -eq 'ssh to wd2l-logsrv' }
    }
    It 'starts the VMs with recv first' {
        Run | Out-Null
        $c = @($script:calls)
        $c.IndexOf('Start-VM wd2l-recv') | Should BeLessThan $c.IndexOf('Start-VM wd2l-logsrv')
    }
    It 'leaves the forwarders disabled at boot and never changes the PC start type' {
        Run | Out-Null
        @($script:calls | Where-Object { $_ -match 'uf-boot|uf-no-boot' }).Count | Should Be 0
        Assert-MockCalled Set-LabPcForwarderStartMode -Exactly 0 -Scope It
    }
    It 'with -SkipVerify runs no verify' {
        Run @{ SkipVerify = $true } | Out-Null
        Assert-MockCalled Invoke-LabAnsible -Exactly 0 -Scope It -ParameterFilter { $Tags -eq 'verify' }
    }
    It 'passes -TailSeconds to the wait' {
        Run @{ TailSeconds = 30 } | Out-Null
        $script:calls -contains 'sleep 30' | Should Be $true
    }
    It 'with -WhatIf makes no changing call' {
        $code = Run @{ WhatIf = $true }
        $code | Should Be 0
        $script:calls.Count | Should Be 0
        Assert-MockCalled Start-LabContainer -Exactly 0 -Scope It
        Assert-MockCalled Start-VM -Exactly 0 -Scope It
        Assert-MockCalled Invoke-LabAnsible -Exactly 0 -Scope It
        Assert-MockCalled Start-LabPcForwarder -Exactly 0 -Scope It
        Assert-MockCalled Set-LabVmPolicy -Exactly 0 -Scope It
        @($script:rows | Where-Object { $_.Result -eq 'planned (-WhatIf)' }).Count | Should BeGreaterThan 15
    }
    It 'refuses a Saved VM, starts nothing, and exits 1' {
        $script:snap = Get-FakeSnapshot -Vm @{ 'wd2l-recv' = 'Saved' }
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'Preflight' 'docker, VMs, pi5') | Should Match 'wd2l-recv is Saved'
        (Get-RowResult 'Splunk start' 'wd2l-splunk') | Should Be 'not reached'
        $script:calls.Count | Should Be 0
        Assert-MockCalled Start-LabContainer -Exactly 0 -Scope It
        Assert-MockCalled Start-VM -Exactly 0 -Scope It
    }
    It 'refuses a Paused VM' {
        $script:snap = Get-FakeSnapshot -Vm @{ 'wd2l-logsrv' = 'Paused' }
        Run | Should Be 1
        (Get-RowResult 'Preflight' 'docker, VMs, pi5') | Should Match 'wd2l-logsrv is Paused'
    }
    It 'fails the preflight when a VM does not exist' {
        $script:snap = Get-FakeSnapshot -Vm @{ 'wd2l-logsrv' = 'absent' }
        Run | Should Be 1
        (Get-RowResult 'Preflight' 'docker, VMs, pi5') | Should Match 'wd2l-logsrv does not exist'
    }
    It 'fails the preflight when pi5 does not answer' {
        $script:snap = Get-FakeSnapshot -Down @('pi5')
        Run | Should Be 1
        (Get-RowResult 'Preflight' 'docker, VMs, pi5') | Should Match 'pi5 does not answer ssh'
    }
    It 'fails the preflight when docker does not answer' {
        $script:snap = Get-FakeSnapshot -Docker $false
        Run | Should Be 1
        (Get-RowResult 'Preflight' 'docker, VMs, pi5') | Should Match 'docker does not answer'
    }
    It 'a forwarder that is already running is left alone: no tail mode, no restart' {
        $script:activeUf = @('pi5')
        $code = Run
        $code | Should Be 0
        $script:calls -contains 'host pi5 uf-tail-on' | Should Be $false
        $script:calls -contains 'host pi5 uf-tail-off' | Should Be $false
        $script:calls -contains 'ansible start wd2l-logsrv,wd2l-recv' | Should Be $true
        $script:calls -contains 'ansible restart wd2l-logsrv,wd2l-recv' | Should Be $true
        (Get-RowResult 'Forwarder tail mode on' 'pi5') | Should Match '^skipped: the forwarder is already running'
        (Get-RowResult 'Forwarder tail mode off' 'pi5') | Should Be 'skipped: was not in tail mode'
    }
    It 'when every forwarder already runs, there is no Ansible start, wait or restart' {
        $script:activeUf = @('pi5', 'wd2l-logsrv', 'wd2l-recv')
        Run | Should Be 0
        Assert-MockCalled Invoke-LabAnsible -Exactly 0 -Scope It -ParameterFilter { $Tags -eq 'start' -or $Tags -eq 'restart' }
        $script:calls -contains 'sleep 90' | Should Be $false
    }
    It 'stops the run when Splunk does not become healthy' {
        Mock Wait-LabContainerHealthy { $false }
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'Splunk start' 'wd2l-splunk') | Should Match '^failed: not healthy after 300 s'
        (Get-RowResult 'Cribl start' 'cribl') | Should Be 'not reached'
        Assert-MockCalled Start-VM -Exactly 0 -Scope It
    }
    It 'does not start a container that is already running' {
        Mock Get-LabContainerState { [pscustomobject]@{ Name = $Name; State = 'running'; Health = 'healthy'; Image = 'sha256:x' } }
        Run | Should Be 0
        Assert-MockCalled Start-LabContainer -Exactly 0 -Scope It
    }
    It 'does not start a VM that is already running, but still waits for ssh' {
        Mock Get-LabVmState { 'Running' }
        $script:snap = Get-FakeSnapshot -Vm @{ 'wd2l-recv' = 'Running'; 'wd2l-logsrv' = 'Running' }
        Run | Should Be 0
        Assert-MockCalled Start-VM -Exactly 0 -Scope It
        Assert-MockCalled Wait-Until -Scope It -ParameterFilter { $What -eq 'ssh to wd2l-recv' }
    }
    It 'fails a VM step when ssh never answers, and later steps are not reached' {
        Mock Wait-Until { if ($What -like 'ssh to*') { return $false }; $true }
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'VM start' 'wd2l-recv') | Should Match '^failed: no ssh answer from wd2l-recv'
        (Get-RowResult 'VM start' 'wd2l-logsrv') | Should Be 'not reached'
        $script:calls -contains 'host pi5 probe-start' | Should Be $false
    }
    It 'a failed tail-on halts the run' {
        $script:failHost = 'wd2l-recv uf-tail-on'
        Run | Should Be 1
        (Get-RowResult 'Forwarder tail mode on' 'wd2l-recv') | Should Be 'failed: boom'
        (Get-RowResult 'Forwarder tail mode on' 'pi5') | Should Be 'not reached'
    }
    It 'with a PC start that works, prints the backlog warning row and still exits 0' {
        $code = Run
        $code | Should Be 0
        (Get-RowResult 'PC forwarder backlog' 'homepc') | Should Match '^warning: WARNING: the PC will send its stored events since the last stop'
        (Get-RowResult 'PC forwarder backlog' 'homepc') | Should Match 'issue #76'
        Assert-MockCalled Start-LabPcForwarder -Exactly 1 -Scope It
    }
    It 'a failed verify is its own failed row and exits 1, with the earlier rows ok' {
        $script:ansibleCode['verify'] = 2
        $code = Run
        $code | Should Be 1
        (Get-RowResult 'Verify (Ansible)' 'all') | Should Be 'failed: ansible-playbook exited with 2'
        (Get-RowResult 'rsyslog forward on' 'pi5') | Should Match '^ok'
    }
    It 'a failed PC start halts the wd2l steps' {
        Mock Start-LabPcForwarder { 4 }
        Run | Should Be 1
        (Get-RowResult 'wd2l start receive' 'pi5') | Should Be 'not reached'
    }
}
