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
- `-SkipSeconds <n>`: how long each forwarder gets to read past its old logs. The default is 60.

Each script ends with a table. It has one row per step: the step, the target, the result and the
seconds it took. The exit code is 1 if any row failed or was not reached.

## What "no backlog" means

While the lab is off, logs keep arriving in a few places. If nothing empties them, they all flow into
Splunk at the next start. That floods the indexes and confuses the data-health dashboards.

So the stop script empties those places, and the start script makes each forwarder read past its old
logs without sending them. The old logs are dropped on purpose. They are not sent late.

The cost is a gap. The data-health dashboards will show no data for the time the lab was off. That is
correct, because nothing was collected. The Ansible marker says the stop was planned, so it does not
raise a tamper alert.

## Where logs can wait

| Place | How the stop script empties it | What the start does |
|---|---|---|
| rsyslog forward queue on each Linux host | Turns off the forward rule, so nothing new is queued. | Turns the rule back on last. |
| rsyslog relay queue on `wd2l-logsrv` | Turns off the relay input with the forward rule, then deletes what is left in its queue. | Turns the input back on with the forward rule. |
| wd2l sender and receiver spool | Stops the sender first, lets the receiver drain, then stops it. | Starts the receiver first, then the sender. |
| Cribl persistent queues | Waits for `out_splunk` to drain, stops Cribl, then clears every output's queue. | Starts Cribl before any data flows. |
| Forwarder files on Linux (read position) | Nothing is dropped at stop. | Reads the old lines into a local sink that throws them away. |
| Windows event logs on the PC | Nothing is dropped at stop. | Reads the old events into a local sink that throws them away. |

## Stop order

| # | Step | Why |
|---|---|---|
| 1 | Preflight, read only | Fail early if a host does not answer. |
| 2 | rsyslog forward and relay input off | Stop new logs from entering the pipe. |
| 3 | wd2l stop, on each host | Let what is in flight drain. |
| 4 | Forwarders stop | The Ansible stop posts a marker first. It is tried twice, because a busy PC forwarder can be slow to stop. If Splunk is down, the script stops the Linux forwarders directly. |
| 5 | Forwarders off at boot | A rebooted host must not send old logs on its own. |
| 6 | PC forwarder start type set to manual | The same reason, for the PC. |
| 7 | Probe stop on pi5 | The probe makes test events. |
| 8 | Cribl drain, stop, queue clear | Cribl must hold nothing when it comes back. The drain waits only for `out_splunk`. The relay's input is already off, so its queue can't drain and is cleared. |
| 9 | Splunk stop | Splunk stops last of the software, so it receives every marker. |
| 10 | VM power policy, then graceful VM stop | A clean shutdown, not a saved state. |

## Start order

| # | Step | Why |
|---|---|---|
| 1 | Preflight, read only | Refuse a Saved or Paused VM, a dead Docker or a silent pi5. |
| 2 | Splunk start, wait for healthy, then Cribl start | Receivers must be ready before senders. |
| 3 | VM power policy, then VM start, receiver first | The receiver must listen before the sender sends. |
| 4 | Probe start on pi5 | The probe is back before the forwarders. |
| 5 | Forwarder skip on each host, then Ansible start | Skips the old logs, on the Linux hosts and the PC. A forwarder that already runs is left alone. |
| 6 | wd2l receive, then send, then rsyslog forward and relay input on | Same reason as step 3. The forward rule and the relay input go last. |
| 7 | Ansible verify | Proves the lab is healthy. It is tried up to four times, a minute apart, because the first data takes a while to arrive. `-SkipVerify` skips it. |

The start script does not turn the forwarders back on at boot. That is deliberate. Only
`Start-Lab.ps1` should start them, so a reboot cannot send old logs.

## How the skip works

A forwarder remembers how far it read in each file and each event log. Those saved positions are
kept. For a short time, the start script points the forwarder's output at a local sink. The sink
is a small listener on the same host that throws away what it receives.

The forwarder reads every source to the end and saves the new positions. Nothing reaches Splunk.
After `-SkipSeconds`, the script stops the forwarder and removes the temporary app. Then Ansible
starts the forwarder normally, and it sends only what is new.

- **Linux hosts:** `lab-host.sh uf-skip` adds the app `000_hl_lab_sink` and runs the sink with the
  host's own `python3`.
- **The PC:** `lab-pc.ps1 skip` does the same. It runs through Ansible from pi5, because the
  forwarder's files are admin-only on the PC.

The table shows `skipped_bytes` for each host. That is how much old data was thrown away.

The saved positions are never deleted. Without them, a forwarder reads quiet files again from the
first line, and months of old logs reach Splunk.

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
or mixed. `QUEUED:` says none, or lists what still waits. It lists each rsyslog queue and each Cribl
output's queue on its own line.

## Things to know

- **Hosts stay off at boot.** After a stop, the forwarders and the wd2l units are masked or disabled
  at boot. They stay down until `Start-Lab.ps1` runs. The start script turns the wd2l units back on.
- **pi5 runs a synced copy.** Ansible on pi5 uses the copy that `scripts/sync-to-pi.ps1` makes. Sync
  before you run a script that depends on a role change.
- **Ssh.** The scripts use Windows OpenSSH and the host aliases. They never use IP addresses. Each
  host needs `sudo -n` to work.
- **VM teardown is separate.** The testbed project builds and removes the VMs. These scripts only
  power them on and off.
- **An install run turns boot start back on.** The role's install tasks enable the forwarder at boot,
  on Linux and on the PC. After an install run, run `Stop-Lab.ps1` once to turn that off again.
- **The wd2l rsyslog rule moves.** While the lab is off, the stop script moves `90-wd2l.conf` aside on
  the hosts that send. The start script puts it back. Nothing else in wd2l's files is changed.
- **The relay input moves with it.** On `wd2l-logsrv`, the role's `91-wd2l-remote.conf` moves aside
  and back in the same step, with one rsyslog restart. If the new config fails rsyslog's check, both
  files go back where they were. Relay copies still in flight at a stop are dropped. Their originals
  already reached Splunk on the normal path. See
  [the wd2l relay copy](running-the-role.md#the-wd2l-relay-copy).

See also [Stop, start and restart](running-the-role.md#stop-start-and-restart) for the single-host
Ansible tags, and the [dashboards guide](data-health/dashboards.md) for how a gap looks.
