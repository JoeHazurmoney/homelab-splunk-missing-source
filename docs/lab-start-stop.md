# Stop and start the lab

Two scripts stop and start the whole lab in the right order. The goal is simple. After a start, the
lab should not flood Splunk with old logs that piled up while it was off.

The scripts live in `scripts/lab/`. Run them from the lab owner's Windows PC, in PowerShell, from the
repo root. They need the Hyper-V module, Docker Desktop and Windows OpenSSH.

## The three commands

| Command | What it does |
|---|---|
| `.\scripts\lab\Stop-Lab.ps1` | Stops everything, and empties the places where logs wait. |
| `.\scripts\lab\Start-Lab.ps1` | Starts everything, skips the old logs, then checks the result. |
| `.\scripts\lab\Get-LabStatus.ps1` | Shows what runs now. It changes nothing. |

Both scripts take `-WhatIf`. It prints each step and does nothing. Try it first.

`Stop-Lab.ps1` also takes:

- `-Force`: keep going after a failed step. Without it, the first failure ends the run.
- `-DrainSeconds <n>`: how long to let the data drain before the stop. The default is 120.

`Start-Lab.ps1` also takes:

- `-SkipVerify`: skip the Ansible check at the end.
- `-TailSeconds <n>`: how long to let each forwarder read to the end of its files. The default is 90.

Each script ends with a table. It has one row per step: the step, the target, the result and the
seconds it took. The exit code is 1 if any row failed or was not reached.

## What "no backlog" means

While the lab is off, logs keep arriving in a few places. If nothing empties them, they all flow into
Splunk at the next start. That floods the indexes and confuses the data-health dashboards.

So the stop script empties those places, and the start script makes each forwarder jump to the end of
its files. The old logs are dropped on purpose. They are not sent late.

The cost is a gap. The data-health dashboards will show no data for the time the lab was off. That is
correct, because nothing was collected. The Ansible marker says the stop was planned, so it does not
raise a tamper alert.

## Where logs can wait

| Place | How the stop script empties it | What the start does |
|---|---|---|
| rsyslog forward queue on each Linux host | Turns off the forward rule, so nothing new is queued. | Turns the rule back on last. |
| wd2l sender and receiver spool | Stops the sender first, lets the receiver drain, then stops it. | Starts the receiver first, then the sender. |
| Cribl persistent queue | Waits for the drain, stops Cribl, then clears the queue folder. | Starts Cribl before any data flows. |
| Forwarder files on Linux (read position) | Nothing is dropped at stop. | Removes the saved position and reads from the end of each file. |
| Windows event logs on the PC | See the known limit below. | See the known limit below. |

## Stop order

| # | Step | Why |
|---|---|---|
| 1 | Preflight, read only | Fail early if a host does not answer. |
| 2 | rsyslog forward off | Stop new logs from entering the pipe. |
| 3 | wd2l stop, on each host | Let what is in flight drain. |
| 4 | Forwarders stop | The Ansible stop posts a marker first. If Splunk is down, the script stops the Linux forwarders directly. |
| 5 | Forwarders off at boot | A rebooted host must not send old logs on its own. |
| 6 | PC forwarder start type set to manual | The same reason, for the PC. |
| 7 | Probe stop on pi5 | The probe makes test events. |
| 8 | Cribl drain, stop, queue clear | Cribl must hold nothing when it comes back. |
| 9 | Splunk stop | Splunk stops last of the software, so it receives every marker. |
| 10 | VM power policy, then graceful VM stop | A clean shutdown, not a saved state. |

## Start order

| # | Step | Why |
|---|---|---|
| 1 | Preflight, read only | Refuse a Saved or Paused VM, a dead Docker or a silent pi5. |
| 2 | Splunk start, wait for healthy, then Cribl start | Receivers must be ready before senders. |
| 3 | VM power policy, then VM start, receiver first | The receiver must listen before the sender sends. |
| 4 | Probe start on pi5 | The probe is back before the forwarders. |
| 5 | Forwarder tail mode, Ansible start, wait, tail off, Ansible restart | Skips the old logs. A forwarder that already runs is left alone. |
| 6 | PC forwarder start | See the known limit below. |
| 7 | wd2l receive, then send, then rsyslog forward on | Same reason as step 3. The forward rule goes last. |
| 8 | Ansible verify | Proves the lab is healthy. `-SkipVerify` skips it. |

The start script does not turn the forwarders back on at boot. That is deliberate. Only
`Start-Lab.ps1` should start them, so a reboot cannot send old logs.

## Known limit: the PC's event logs

The PC forwarder reads Windows event logs. Windows keeps those logs while the lab is off. When the
forwarder starts, it can send everything since the last stop.

The script cannot skip that backlog yet. Issue #76 tracks the choice of method. Until it is settled,
`Start-Lab.ps1` starts the PC forwarder and adds a warning row to the table. The warning names issue
\#76. The exit code stays 0.

## If a step fails

1. Read the table. The first `failed` row is the cause. Later rows say `not reached`.
2. Fix the cause, then run the same script again. The steps check the current state, so repeating
   them is safe.
3. To finish a stop in spite of a failure, run `Stop-Lab.ps1 -Force`.
4. A Saved or Paused VM stops the start script on purpose. Starting it would replay old state. Remove
   the saved state by hand when you are sure, then run the script again.
5. If the PC forwarder row fails on a stop, run `Stop-Service SplunkForwarder` in an admin shell. The
   service is admin-only on the PC.

Run `Get-LabStatus.ps1` at any time. Its last two lines are the answer. `LAB:` says running, stopped
or mixed. `QUEUED:` says none, or lists what still waits.

## Things to know

- **Hosts stay off at boot.** After a stop, the forwarders and the wd2l units are masked or disabled
  at boot. They stay down until `Start-Lab.ps1` runs. The start script turns the wd2l units back on.
- **pi5 runs a synced copy.** Ansible on pi5 uses the copy that `scripts/sync-to-pi.ps1` makes. Sync
  before you run a script that depends on a role change.
- **Ssh.** The scripts use Windows OpenSSH and the host aliases. They never use IP addresses. Each
  host needs `sudo -n` to work.
- **VM teardown is separate.** The testbed project builds and removes the VMs. These scripts only
  power them on and off.
- **Approval needed.** The backlog skip may move aside the rsyslog rule `90-wd2l.conf`. The lab owner
  must approve that first. It is item 1 in issue #76.

See also [Stop, start and restart](running-the-role.md#stop-start-and-restart) for the single-host
Ansible tags, and the [dashboards guide](data-health/dashboards.md) for how a gap looks.
