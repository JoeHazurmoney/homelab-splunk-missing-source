# Pester 3.4. Run: Invoke-Pester scripts/lab/tests
# Read-only script, but every outside call is still mocked so the tests never touch the lab.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here '..\LabCommon.ps1')
. (Join-Path $here '..\Get-LabStatus.ps1')   # dot-sourced: the main body does not run

if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { Set-Item -Path 'function:global:Get-VM' -Value { } }

function Get-StatusSnapshotFake {
    param([bool]$Up, [hashtable]$Extra = @{})
    $state = 'exited'; $vm = 'Off'; $svc = 'Stopped'; $uf = 'inactive'; $unit = 'inactive'
    if ($Up) { $state = 'running'; $vm = 'Running'; $svc = 'Running'; $uf = 'active'; $unit = 'active' }
    $vals = @{
        uf = $uf; uf_enabled = 'disabled'; sender = $unit; receiver = $unit; capture = 'absent'; probe_timer = 'absent'
        rsyslog_forward = 'absent'; rsyslog_queue_bytes = '0'; spool_files = '0'; spool_bytes = '0'
    }
    foreach ($k in $Extra.Keys) { $vals[$k] = $Extra[$k] }
    $hosts = @{}
    foreach ($h in $LabConfig.LinuxHosts) {
        $hosts[$h.Alias] = [pscustomobject]@{
            Alias = $h.Alias; Reachable = $true
            Status = [pscustomobject]@{ Ok = $true; Result = 'ok'; Reason = ''; Values = $vals }
        }
    }
    [pscustomobject]@{
        Docker = $true
        Containers = @{
            'wd2l-splunk' = [pscustomobject]@{ Name = 'wd2l-splunk'; State = $state; Health = 'none'; Image = 'x' }
            'cribl' = [pscustomobject]@{ Name = 'cribl'; State = $state; Health = 'none'; Image = 'x' }
        }
        Vms = @{ 'wd2l-recv' = $vm; 'wd2l-logsrv' = $vm }
        Pc = [pscustomobject]@{ Status = $svc; StartType = 'Manual' }
        Hosts = $hosts
        ReachableHosts = [string[]]@($LabConfig.LinuxHosts | ForEach-Object { $_.Alias })
    }
}

Describe 'Invoke-LabStatusMain' {
    BeforeEach {
        $script:lines = New-Object System.Collections.ArrayList
        Mock Write-LabLine { [void]$script:lines.Add($Text) }
        Mock Get-VM { [pscustomobject]@{ AutomaticStartAction = 'Nothing'; AutomaticStopAction = 'ShutDown' } }
        Mock Get-LabCriblQueueCount { 0 }
        $script:snap = Get-StatusSnapshotFake -Up $true
        Mock Get-LabSnapshot { $script:snap }
    }

    It 'reports LAB: running and QUEUED: none when everything is up and nothing waits' {
        Invoke-LabStatusMain | Should Be 0
        $script:lines -contains 'LAB: running' | Should Be $true
        $script:lines -contains 'QUEUED: none' | Should Be $true
    }
    It 'reports LAB: stopped when everything is down' {
        $script:snap = Get-StatusSnapshotFake -Up $false
        Invoke-LabStatusMain | Out-Null
        $script:lines -contains 'LAB: stopped' | Should Be $true
    }
    It 'reports LAB: mixed when only some parts run' {
        $script:snap = Get-StatusSnapshotFake -Up $true
        $script:snap.Vms['wd2l-logsrv'] = 'Off'
        Invoke-LabStatusMain | Out-Null
        $script:lines -contains 'LAB: mixed' | Should Be $true
    }
    It 'lists rsyslog and spool data under QUEUED' {
        $script:snap = Get-StatusSnapshotFake -Up $false -Extra @{ rsyslog_queue_bytes = '4096'; spool_files = '3'; spool_bytes = '900' }
        Invoke-LabStatusMain | Out-Null
        $q = @($script:lines | Where-Object { $_ -like 'QUEUED:*' })[0]
        $q | Should Match 'pi5 rsyslog queue 4096 bytes'
        $q | Should Match 'wd2l-recv wd2l spool 3 files \(900 bytes\)'
    }
    It 'counts each Cribl output queue only while Cribl runs' {
        Mock Get-LabCriblQueueCount { if ($Output -eq 'out_splunk') { 7 } else { 2 } }
        Invoke-LabStatusMain | Out-Null
        $q = @($script:lines | Where-Object { $_ -like 'QUEUED:*' })[0]
        $q | Should Match 'cribl queue out_splunk 7 files'
        $q | Should Match 'cribl queue out_wd2l_relay 2 files'
        $script:snap = Get-StatusSnapshotFake -Up $false
        $script:lines.Clear()
        Invoke-LabStatusMain | Out-Null
        $script:lines -contains 'QUEUED: none' | Should Be $true
        Assert-MockCalled Get-LabCriblQueueCount -Exactly 2 -Scope It
        Assert-MockCalled Get-LabCriblQueueCount -Exactly 1 -Scope It -ParameterFilter { $Output -eq 'out_wd2l_relay' }
    }
    It 'lists the wd2l relay input and its rsyslog queue' {
        $script:snap = Get-StatusSnapshotFake -Up $false -Extra @{ rsyslog_remote = 'off'; rsyslog_remote_queue_bytes = '2048' }
        Invoke-LabStatusMain | Out-Null
        @($script:lines | Where-Object { $_ -like 'QUEUED:*' })[0] | Should Match 'pi5 rsyslog wd2l relay queue 2048 bytes'
        ($script:lines -join "`n") | Should Match 'wd2l relay input'
    }
    It 'shows an unreachable host as down and does not read its queue' {
        $script:snap = Get-StatusSnapshotFake -Up $false
        $script:snap.Hosts['pi5'].Reachable = $false
        Invoke-LabStatusMain | Out-Null
        ($script:lines -join "`n") | Should Match 'no ssh'
        $script:lines -contains 'LAB: stopped' | Should Be $true
    }
    It 'gives no opinion for a host whose status failed' {
        $script:snap = Get-StatusSnapshotFake -Up $true
        $script:snap.Hosts['pi5'].Status = [pscustomobject]@{ Ok = $false; Result = 'failed'; Reason = 'boom'; Values = @{} }
        Invoke-LabStatusMain | Out-Null
        ($script:lines -join "`n") | Should Match 'unknown'
        $script:lines -contains 'LAB: running' | Should Be $true
    }
    It 'changes nothing' {
        Mock Start-VM { throw 'no' }
        Mock Stop-VM { throw 'no' }
        Mock Invoke-LabHost { throw 'status must not call lab-host directly' }
        { Invoke-LabStatusMain | Out-Null } | Should Not Throw
    }
}
