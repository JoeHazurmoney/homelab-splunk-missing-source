<#
.SYNOPSIS
  Shared config and helpers for Stop-Lab.ps1, Start-Lab.ps1 and Get-LabStatus.ps1 (dot-source this file).
.DESCRIPTION
  Edit the $LabConfig block to change a name, a timeout or a path. Everything below it is plumbing.
  Each helper is small and calls one outside thing (Hyper-V, docker, ssh), so tests can mock it.
  See docs/lab-start-stop.md for the design.
#>

$script:LabCommonDir = $PSScriptRoot

# ---- Config: the one place to edit ----------------------------------------------------------------
$LabConfig = [pscustomobject]@{
    # Hyper-V VMs, in START order. The stop order is the reverse.
    Vms = @(
        [pscustomobject]@{ Name = 'wd2l-recv'; StopTimeoutSec = 180 }
        [pscustomobject]@{ Name = 'wd2l-logsrv'; StopTimeoutSec = 180 }
    )
    # Linux hosts, in STOP order (ssh aliases). Vm is the Hyper-V VM behind the alias, if any.
    # Sends / Receives / Forwards say which wd2l pieces the host runs. lab-host.sh checks the real
    # units, so these flags only decide which hosts Start-Lab asks to start them.
    LinuxHosts = @(
        [pscustomobject]@{ Alias = 'wd2l-logsrv'; Vm = 'wd2l-logsrv'; Sends = $true; Receives = $false; Forwards = $true }
        [pscustomobject]@{ Alias = 'wd2l-recv'; Vm = 'wd2l-recv'; Sends = $false; Receives = $true; Forwards = $false }
        [pscustomobject]@{ Alias = 'pi5'; Vm = ''; Sends = $true; Receives = $true; Forwards = $true }
    )
    SplunkContainer = 'wd2l-splunk'
    CriblContainer = 'cribl'
    SplunkHealthTimeoutSec = 300
    SplunkStopTimeoutSec = 120
    CriblStopTimeoutSec = 60
    CriblReadyTimeoutSec = 120
    # Cribl's output sets pqPath: $CRIBL_HOME/state/queues. With CRIBL_VOLUME_DIR set, that is inside the volume.
    # Each output's queue is <path>/<worker>/<output id>.
    CriblQueuePath = '/opt/cribl/config-volume/state/queues'
    # The stop waits only for this one to drain. out_wd2l_relay can't drain then: its rsyslog input on
    # the log server was turned off first. Its leftover copy is deleted with the rest.
    CriblDrainOutput = 'out_splunk'
    CriblOutputs = @('out_splunk', 'out_wd2l_relay')
    CriblS2sPort = 9997
    # The forwarder on the PC (a Windows service) and its inventory name.
    PcService = 'SplunkForwarder'
    PcInventoryName = 'homepc'
    # Ansible runs on pi5, from a synced copy of this repo (scripts/sync-to-pi.ps1).
    Controller = 'pi5'
    AnsibleDir = '~/homelab-splunk-missing-source/ansible'
    AnsibleVenv = '~/.venvs/ansible/bin/activate'
    SshTimeoutSec = 300
    # Git Bash's ssh cannot reach pi5, so use the Windows one.
    SshPath = (Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe')
}

function Write-LabLine {
    # One output path for all messages, so tests can silence it and lint stays happy.
    param([string]$Text)
    Write-Information -MessageData $Text -InformationAction Continue
}

# ---- Hyper-V --------------------------------------------------------------------------------------
function Get-LabStopOrder {
    [OutputType([string[]])]
    param()
    $names = @($LabConfig.Vms | ForEach-Object { $_.Name })
    [array]::Reverse($names)
    $names
}

# True only for the error Get-VM raises when no VM has that name. Anything else (access denied, the
# Hyper-V service down) must not be read as "the VM is absent", so callers re-throw it.
function Test-LabVmNotFound {
    [OutputType([bool])]
    param([Parameter(Mandatory)]$ErrorRecord)
    $ErrorRecord.CategoryInfo.Category -eq 'InvalidArgument' -and
        $ErrorRecord.FullyQualifiedErrorId -like 'InvalidParameter,*GetVM'
}

function Get-LabVmState {
    # The VM's state as text, or 'absent' when it does not exist.
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    try {
        [string](Get-VM -Name $Name -ErrorAction Stop).State
    } catch {
        if (-not (Test-LabVmNotFound $_)) { throw }
        'absent'
    }
}

function Set-LabVmPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param([string[]]$Names = @($LabConfig.Vms | ForEach-Object { $_.Name }))
    foreach ($n in $Names) {
        try {
            $vm = Get-VM -Name $n -ErrorAction Stop
        } catch {
            if (-not (Test-LabVmNotFound $_)) { throw }
            Write-Warning "$n does not exist: leaving its power policy alone"
            continue
        }
        $startWas = [string]$vm.AutomaticStartAction
        $stopWas = [string]$vm.AutomaticStopAction
        $changed = $false
        # Never auto-start (a reboot must not bring a forwarder up) and always shut down with the PC (never save state).
        if ($startWas -ne 'Nothing' -or $stopWas -ne 'ShutDown') {
            if ($PSCmdlet.ShouldProcess($n, 'Set AutomaticStartAction=Nothing, AutomaticStopAction=ShutDown')) {
                Set-VM -Name $n -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
                $changed = $true
            }
        }
        [pscustomobject]@{ Name = $n; StartWas = $startWas; StopWas = $stopWas; Changed = $changed }
    }
}

function Wait-LabVmOff {
    # Returns 'off', 'timeout', or 'failed' (the Stop-VM job reached Failed).
    [OutputType([string])]
    param([string]$Name, [int]$TimeoutSec, $Job)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        if ([string](Get-VM -Name $Name -ErrorAction Stop).State -eq 'Off') { return 'off' }
        if ($Job -and [string]$Job.State -eq 'Failed') { return 'failed' }
        if ((Get-Date) -ge $deadline) { return 'timeout' }
        Start-Sleep -Seconds 5
    }
}

function Stop-LabVm {
    # Graceful shutdown only: never -Save. -TurnOff happens only with -Force, and only after a timeout.
    # Returns the action text: 'shut down', 'timed out', 'turned off (-Force)' or 'stop failed: <why>'.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$TimeoutSec, [switch]$Force)
    if (-not $PSCmdlet.ShouldProcess($Name, "Stop-VM (graceful, up to $TimeoutSec s)")) { return 'planned (-WhatIf)' }
    $job = Stop-VM -Name $Name -AsJob
    try {
        $wait = Wait-LabVmOff -Name $Name -TimeoutSec $TimeoutSec -Job $job
        if ($wait -eq 'off') { return 'shut down' }
        if ($wait -eq 'failed') {
            # A failed job is not a timeout: never -TurnOff for it, even with -Force.
            $err = @()
            if ($job) { Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable err | Out-Null }
            $reason = [string]$job.JobStateInfo.Reason
            if ($err.Count -gt 0) { $reason = (@($err) | ForEach-Object { "$_" }) -join '; ' }
            if (-not $reason) { $reason = 'unknown error' }
            return "stop failed: $reason"
        }
        if ($Force) {
            Write-Warning "$Name did not shut down in $TimeoutSec s; turning it off (-Force)"
            if ($job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
            Stop-VM -Name $Name -TurnOff
            return 'turned off (-Force)'
        }
        return 'timed out'
    } finally {
        if ($job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
    }
}

# ---- Waiting --------------------------------------------------------------------------------------
function Wait-Until {
    [OutputType([bool])]
    param([scriptblock]$Test, [int]$TimeoutSec, [int]$IntervalSec, [string]$What)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Write-LabLine "waiting for $What (up to $TimeoutSec s)..."
    while ($true) {
        if (& $Test) { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds $IntervalSec
    }
}

# ---- ssh ------------------------------------------------------------------------------------------
function ConvertTo-LabArgString {
    param([string]$Value)
    if ($Value -notmatch '[\s"]') { return $Value }
    '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Get-LabSshArgument {
    [OutputType([string[]])]
    param([Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]*$')][string]$HostAlias, [string]$Command)
    $a = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', $HostAlias)
    # PowerShell 5.1 drops inner double quotes in native arguments, so remote commands must not use them.
    if ($Command) {
        if ($Command.Contains('"')) { throw 'A remote command must not contain double quotes (PowerShell 5.1 drops them).' }
        $a += $Command
    }
    [string[]]$a
}

function ConvertTo-LabStdinBuffer {
    # UTF-8 bytes with no BOM and LF line endings. The remote end is `bash -s`, which breaks on CR.
    [OutputType([byte[]])]
    param([string]$Path, [string]$Text)
    if ($Path) { $Text = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).ProviderPath) }
    $Text = $Text.TrimStart([char]0xFEFF) -replace "`r`n", "`n"
    , ((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text))
}

function Invoke-LabSsh {
    # Returns [pscustomobject]@{ ExitCode; Output }. With -Stream the output goes to the console as it
    # arrives and Output stays empty (for long Ansible runs).
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [string]$Command,
        [string]$StdinFile,
        [string]$StdinText,
        [switch]$Stream
    )
    $all = @(Get-LabSshArgument -HostAlias $HostAlias -Command $Command)
    if ($Stream) {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $LabConfig.SshPath @all 2>&1 | ForEach-Object { Write-LabLine "$_" }
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = '' }
        } finally { $ErrorActionPreference = $old }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $LabConfig.SshPath
    $psi.Arguments = ($all | ForEach-Object { ConvertTo-LabArgString $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    # Process builds its stdin writer from Console.InputEncoding; under a UTF-8 console that writer puts a
    # BOM in front of our bytes. Only the raw stream is used, so start with a preamble-free encoding.
    $savedInputEncoding = $null
    try { $savedInputEncoding = [Console]::InputEncoding; [Console]::InputEncoding = [System.Text.Encoding]::ASCII } catch { $savedInputEncoding = $null }
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    finally { if ($savedInputEncoding) { try { [Console]::InputEncoding = $savedInputEncoding } catch { Write-Verbose 'could not restore Console.InputEncoding' } } }
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if ($StdinFile -or $StdinText) {
        if ($StdinFile) { $bytes = ConvertTo-LabStdinBuffer -Path $StdinFile } else { $bytes = ConvertTo-LabStdinBuffer -Text $StdinText }
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.BaseStream.Flush()
    }
    # Close the raw stream, not the StreamWriter, so the writer's encoding preamble is never emitted.
    $p.StandardInput.BaseStream.Close()
    $p.WaitForExit()
    [pscustomobject]@{ ExitCode = $p.ExitCode; Output = (($out.Result + $err.Result).TrimEnd()) }
}

function Test-LabHostReachable {
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$HostAlias)
    (Invoke-LabSsh -HostAlias $HostAlias -Command 'true').ExitCode -eq 0
}

# ---- lab-host.sh ----------------------------------------------------------------------------------
function ConvertFrom-LabHostOutput {
    # lab-host.sh prints key=value lines and ends with `result=ok` or `result=failed reason=<text>`.
    [OutputType([pscustomobject])]
    param([string]$Text, [int]$SshExitCode = 0)
    $values = @{}
    $result = 'none'
    $reason = ''
    foreach ($line in @(([string]$Text) -split "`r?`n")) {
        $l = $line.Trim()
        if ($l -match '^result=failed(?:\s+reason=(.*))?$') { $result = 'failed'; $reason = [string]$Matches[1] }
        elseif ($l -eq 'result=ok') { $result = 'ok' }
        elseif ($l -match '^([a-z][a-z0-9_-]*)=(.*)$') { $values[$Matches[1]] = $Matches[2] }
    }
    if ($result -eq 'none') {
        $first = (@(([string]$Text) -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -First 1)
        if (-not $first) { $first = 'no output' }
        $reason = "no result line (ssh exit $SshExitCode): $first"
    } elseif ($result -eq 'ok' -and $SshExitCode -ne 0) {
        $result = 'failed'
        $reason = "ssh exit $SshExitCode after result=ok"
    }
    [pscustomobject]@{
        Ok = ($result -eq 'ok'); Result = $result; Reason = $reason; Values = $values; ExitCode = $SshExitCode; Raw = [string]$Text
    }
}

function Invoke-LabHost {
    # Runs lab-host.sh <action> on the host: the script travels over stdin, so nothing is installed there.
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$HostAlias,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]+$')][string]$Action,
        [ValidatePattern('^[A-Za-z0-9._-]+$')][string[]]$ActionArgs = @()
    )
    $cmd = (@('bash -s --', $Action) + $ActionArgs) -join ' '
    $r = Invoke-LabSsh -HostAlias $HostAlias -Command $cmd -StdinFile (Join-Path $script:LabCommonDir 'lab-host.sh')
    ConvertFrom-LabHostOutput -Text $r.Output -SshExitCode $r.ExitCode
}

# ---- Ansible (runs on pi5) ------------------------------------------------------------------------
function Get-LabAnsiblePrefix {
    # cd into the repo copy and turn on the venv only if it exists.
    [OutputType([string])]
    param()
    "cd $($LabConfig.AnsibleDir) && if [ -f $($LabConfig.AnsibleVenv) ]; then . $($LabConfig.AnsibleVenv); fi"
}

function Invoke-LabAnsible {
    # The role's stop / start / restart / verify tags. The first three post an Ansible marker to Splunk
    # first, which is what keeps a planned stop from raising a tamper alert. Returns the exit code.
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_,]+$')][string]$Tags,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.,:-]+$')][string]$Limit,
        [string]$ExtraVars
    )
    $cmd = "$(Get-LabAnsiblePrefix) && ansible-playbook site.yml --tags $Tags --limit $Limit"
    if ($ExtraVars) { $cmd += " -e $ExtraVars" }
    [int](Invoke-LabSsh -HostAlias $LabConfig.Controller -Command $cmd -Stream).ExitCode
}

function Set-LabPcForwarderStartMode {
    # Sets the PC forwarder's start type through pi5's Ansible, so the PC needs no elevated shell.
    # A tiny script goes over stdin: quoting the module arguments on the command line would need
    # double quotes, and PowerShell 5.1 drops those.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][ValidateSet('manual', 'auto')][string]$Mode)
    if (-not $PSCmdlet.ShouldProcess($LabConfig.PcInventoryName, "Set $($LabConfig.PcService) start type to $Mode")) {
        return [pscustomobject]@{ ExitCode = 0; Output = 'planned (-WhatIf)' }
    }
    $body = @(
        "$(Get-LabAnsiblePrefix) || exit 1"
        "ansible $($LabConfig.PcInventoryName) -m ansible.windows.win_service -a 'name=$($LabConfig.PcService) start_mode=$Mode' < /dev/null"
    ) -join "`n"
    Invoke-LabSsh -HostAlias $LabConfig.Controller -Command 'bash -s' -StdinText ($body + "`n")
}

function ConvertFrom-LabAnsibleScriptOutput {
    # An ad-hoc `ansible -m script` run prints "<host> | CHANGED => { json }". Returns the json's stdout,
    # or the text as it is when there is no json (an unreachable host, for example).
    [OutputType([string])]
    param([string]$Text)
    $from = $Text.IndexOf('{')
    $to = $Text.LastIndexOf('}')
    if ($from -ge 0 -and $to -gt $from) {
        try { return [string](($Text.Substring($from, $to - $from + 1) | ConvertFrom-Json).stdout) } catch { Write-Verbose 'the ansible output is not json' }
    }
    $Text
}

function Invoke-LabPc {
    # Runs lab-pc.ps1 <action> on the PC with admin rights, through the controller's Ansible. The
    # forwarder's folders are admin-only, and this shell is usually not elevated.
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('status', 'skip')][string]$Action,
        [ValidateRange(1, 3600)][int]$Seconds = 60
    )
    $run = $Action
    if ($Action -eq 'skip') { $run = "skip $Seconds" }
    $ps1 = [IO.File]::ReadAllText((Join-Path $script:LabCommonDir 'lab-pc.ps1'))
    $body = @(
        "$(Get-LabAnsiblePrefix) || exit 1"
        't=$(mktemp --suffix=.ps1) || exit 1'
        "trap 'rm -f `$t' EXIT"
        "cat > `$t <<'LAB_PC_EOF'"
        $ps1.TrimEnd()
        'LAB_PC_EOF'
        "ansible $($LabConfig.PcInventoryName) -m ansible.builtin.script -a `"`$t $run`" < /dev/null"
    ) -join "`n"
    $r = Invoke-LabSsh -HostAlias $LabConfig.Controller -Command 'bash -s' -StdinText ($body + "`n")
    ConvertFrom-LabHostOutput -Text (ConvertFrom-LabAnsibleScriptOutput -Text $r.Output) -SshExitCode $r.ExitCode
}

function Get-LabPcService {
    [OutputType([pscustomobject])]
    param()
    try {
        $s = Get-Service -Name $LabConfig.PcService -ErrorAction Stop
        [pscustomobject]@{ Status = [string]$s.Status; StartType = [string]$s.StartType }
    } catch {
        # The service is admin-only locally: an access error means "cannot tell", not "stopped".
        $state = 'unknown'
        if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { $state = 'absent' }
        [pscustomobject]@{ Status = $state; StartType = $state }
    }
}

# ---- Docker ---------------------------------------------------------------------------------------
function Invoke-LabDocker {
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $o = & docker @Arguments 2>&1 | ForEach-Object { "$_" }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (@($o) -join "`n") }
    } finally { $ErrorActionPreference = $old }
}

function Test-LabDocker {
    [OutputType([bool])]
    param()
    (Invoke-LabDocker -Arguments @('info', '--format', '{{.ServerVersion}}')).ExitCode -eq 0
}

function Get-LabContainerState {
    # State is running / exited / created / ... or 'absent'. Health is healthy / starting / unhealthy / none.
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Name)
    $fmt = '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.Image}}'
    $r = Invoke-LabDocker -Arguments @('inspect', '--format', $fmt, $Name)
    if ($r.ExitCode -ne 0) { return [pscustomobject]@{ Name = $Name; State = 'absent'; Health = 'none'; Image = '' } }
    $p = ([string]$r.Output).Trim() -split '\|'
    [pscustomobject]@{ Name = $Name; State = $p[0]; Health = $p[1]; Image = $p[2] }
}

function Start-LabContainer {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Name)
    if (-not $PSCmdlet.ShouldProcess($Name, 'docker start')) { return [pscustomobject]@{ ExitCode = 0; Output = 'planned (-WhatIf)' } }
    Invoke-LabDocker -Arguments @('start', $Name)
}

function Stop-LabContainer {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$TimeoutSec)
    if (-not $PSCmdlet.ShouldProcess($Name, "docker stop -t $TimeoutSec")) { return [pscustomobject]@{ ExitCode = 0; Output = 'planned (-WhatIf)' } }
    Invoke-LabDocker -Arguments @('stop', '-t', [string]$TimeoutSec, $Name)
}

function Wait-LabContainerHealthy {
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int]$TimeoutSec)
    $test = { (Get-LabContainerState -Name $Name).Health -eq 'healthy' }
    Wait-Until -Test $test -TimeoutSec $TimeoutSec -IntervalSec 5 -What "$Name to be healthy"
}

function Test-LabTcpPort {
    [OutputType([bool])]
    param([Parameter(Mandatory)][int]$Port)
    [bool](Test-NetConnection -ComputerName '127.0.0.1' -Port $Port -InformationLevel Quiet -WarningAction SilentlyContinue)
}

function Get-LabCriblQueueCount {
    # Files left in Cribl's persistent queues, or -1 when the container cannot be asked.
    # -Output counts one output's queue only (in every worker's folder).
    [OutputType([int])]
    param([ValidatePattern('^[A-Za-z0-9_]*$')][string]$Output = '')
    $path = $LabConfig.CriblQueuePath
    if ($Output) { $path = "$path/*/$Output" }
    $sh = "find $path -type f 2>/dev/null | wc -l"
    $r = Invoke-LabDocker -Arguments @('exec', $LabConfig.CriblContainer, 'sh', '-c', $sh)
    $n = 0
    if ($r.ExitCode -ne 0 -or -not [int]::TryParse(([string]$r.Output).Trim(), [ref]$n)) { return -1 }
    $n
}

function Clear-LabCriblQueue {
    # For a STOPPED Cribl: a throwaway container with the same volumes counts and deletes the queue files.
    # Returns [pscustomobject]@{ Ok; Removed; Note }.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param()
    $c = Get-LabContainerState -Name $LabConfig.CriblContainer
    if ($c.State -eq 'absent') { return [pscustomobject]@{ Ok = $true; Removed = 0; Note = 'no Cribl container' } }
    if ($c.State -eq 'running') { return [pscustomobject]@{ Ok = $false; Removed = 0; Note = 'Cribl is still running' } }
    if (-not $PSCmdlet.ShouldProcess($LabConfig.CriblContainer, 'Delete leftover queue files')) {
        return [pscustomobject]@{ Ok = $true; Removed = 0; Note = 'planned (-WhatIf)' }
    }
    $q = $LabConfig.CriblQueuePath
    $sh = "n=`$(find $q -type f 2>/dev/null | wc -l); find $q -type f -delete 2>/dev/null; echo `$n"
    $r = Invoke-LabDocker -Arguments @('run', '--rm', '--entrypoint', 'sh', '--volumes-from', $LabConfig.CriblContainer, $c.Image, '-c', $sh)
    $n = 0
    $last = (([string]$r.Output) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    if ($r.ExitCode -ne 0 -or -not [int]::TryParse([string]$last, [ref]$n)) {
        return [pscustomobject]@{ Ok = $false; Removed = 0; Note = "could not clear the queue: $($r.Output)" }
    }
    [pscustomobject]@{ Ok = $true; Removed = $n; Note = '' }
}

# ---- Snapshot (read only) -------------------------------------------------------------------------
function Get-LabSnapshot {
    # What is running now. Reads only. With -WithHostStatus it also runs lab-host.sh status on each host
    # that answers ssh. A host whose VM is not Running is not asked.
    [OutputType([pscustomobject])]
    param([switch]$WithHostStatus)
    $docker = Test-LabDocker
    $containers = @{}
    foreach ($n in @($LabConfig.SplunkContainer, $LabConfig.CriblContainer)) {
        if ($docker) { $containers[$n] = Get-LabContainerState -Name $n }
        else { $containers[$n] = [pscustomobject]@{ Name = $n; State = 'unknown'; Health = 'none'; Image = '' } }
    }
    $vms = @{}
    foreach ($v in $LabConfig.Vms) { $vms[$v.Name] = Get-LabVmState -Name $v.Name }
    $hosts = @{}
    $reachable = @()
    foreach ($h in $LabConfig.LinuxHosts) {
        $up = $true
        if ($h.Vm -and $vms[$h.Vm] -ne 'Running') { $up = $false }
        if ($up) { $up = Test-LabHostReachable -HostAlias $h.Alias }
        $st = $null
        if ($up -and $WithHostStatus) { $st = Invoke-LabHost -HostAlias $h.Alias -Action 'status' }
        $hosts[$h.Alias] = [pscustomobject]@{ Alias = $h.Alias; Reachable = $up; Status = $st }
        if ($up) { $reachable += $h.Alias }
    }
    [pscustomobject]@{
        Docker = $docker; Containers = $containers; Vms = $vms; Pc = (Get-LabPcService); Hosts = $hosts; ReachableHosts = [string[]]$reachable
    }
}

# ---- Run steps and the result table ---------------------------------------------------------------
function Initialize-LabRun {
    [OutputType([pscustomobject])]
    param([switch]$Force)
    [pscustomobject]@{ Rows = (New-Object System.Collections.ArrayList); Halted = $false; Force = [bool]$Force; Info = $null }
}

function Get-LabOutcome {
    # What a step's script block returns. -Skipped and -Warn do not fail the run.
    [OutputType([pscustomobject])]
    param([bool]$Ok = $true, [string]$Note = '', [switch]$Skipped, [switch]$Warn)
    [pscustomobject]@{ Ok = $Ok; Note = $Note; Skipped = [bool]$Skipped; Warn = [bool]$Warn }
}

function Invoke-LabStep {
    # Runs one step and records one row. A step is "not reached" after an earlier failure (unless -Force).
    # Steps that change something ask ShouldProcess, so -WhatIf shows them and runs none.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Run,
        [Parameter(Mandatory)][string]$Step,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][scriptblock]$Action,
        [object[]]$ActionArgs = @(),
        [string]$Describe,
        [string]$SkipReason,
        [switch]$ReadOnly
    )
    if (-not $Describe) { $Describe = $Step }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if ($Run.Halted) {
        $result = 'not reached'
    } elseif ($SkipReason) {
        $result = "skipped: $SkipReason"
    } elseif (-not $ReadOnly -and -not $PSCmdlet.ShouldProcess($Target, $Describe)) {
        $result = 'planned (-WhatIf)'
    } else {
        try {
            $o = @(& $Action @ActionArgs) | Where-Object { $_ -and $_.PSObject.Properties['Ok'] -and $_.PSObject.Properties['Note'] } | Select-Object -Last 1
        } catch {
            $o = Get-LabOutcome -Ok $false -Note $_.Exception.Message
        }
        if (-not $o) { $o = Get-LabOutcome -Ok $false -Note 'the step returned no result' }
        if ($o.Skipped) { $result = "skipped: $($o.Note)" }
        elseif ($o.Warn) { $result = "warning: $($o.Note)" }
        elseif ($o.Ok) { $result = 'ok'; if ($o.Note) { $result = "ok: $($o.Note)" } }
        else {
            $result = "failed: $($o.Note)"
            if (-not $Run.Force) { $Run.Halted = $true }
        }
    }
    $row = [pscustomobject]@{ Step = $Step; Target = $Target; Result = $result; Seconds = [int]$sw.Elapsed.TotalSeconds }
    [void]$Run.Rows.Add($row)
    Write-LabLine "[$Step] $Target -> $result"
}

function Get-LabExitCode {
    [OutputType([int])]
    param($Rows)
    if (@($Rows | Where-Object { $_.Result -like 'failed*' -or $_.Result -eq 'not reached' }).Count -gt 0) { return 1 }
    0
}

function Write-LabTable {
    param($Rows)
    Write-LabLine ''
    Write-LabLine (($Rows | Format-Table Step, Target, Result, Seconds -AutoSize -Wrap | Out-String).TrimEnd())
}

function Get-LabHostSkipReason {
    # Empty when the host answered the preflight, else why a host step is skipped.
    [OutputType([string])]
    param([Parameter(Mandatory)]$Run, [Parameter(Mandatory)][string]$Alias)
    if ($Run.Info -and $Run.Info.Hosts.ContainsKey($Alias) -and -not $Run.Info.Hosts[$Alias].Reachable) {
        return 'not reachable (its VM is off, or ssh does not answer)'
    }
    ''
}

function ConvertTo-LabHostOutcome {
    # Turns a lab-host.sh result into a step outcome. -Keys names the output values worth showing.
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)]$HostResult, [string[]]$Keys = @())
    if (-not $HostResult.Ok) { return Get-LabOutcome -Ok $false -Note ([string]$HostResult.Reason) }
    $parts = @(foreach ($k in $Keys) { if ($HostResult.Values.ContainsKey($k)) { "$k=$($HostResult.Values[$k])" } })
    Get-LabOutcome -Note ($parts -join ', ')
}

function Write-LabSnapshot {
    # Prints what the preflight found, one line per thing.
    param([Parameter(Mandatory)]$Snapshot)
    Write-LabLine "docker: $(if ($Snapshot.Docker) { 'answers' } else { 'does NOT answer' })"
    foreach ($n in @($LabConfig.SplunkContainer, $LabConfig.CriblContainer)) {
        $c = $Snapshot.Containers[$n]
        Write-LabLine "container $n : $($c.State), health $($c.Health)"
    }
    foreach ($v in $LabConfig.Vms) { Write-LabLine "VM $($v.Name) : $($Snapshot.Vms[$v.Name])" }
    Write-LabLine "service $($LabConfig.PcService) (PC): $($Snapshot.Pc.Status), start type $($Snapshot.Pc.StartType)"
    foreach ($h in $LabConfig.LinuxHosts) {
        $answer = 'no answer'
        if ($Snapshot.Hosts[$h.Alias].Reachable) { $answer = 'answers ssh' }
        Write-LabLine "host $($h.Alias) : $answer"
    }
}
