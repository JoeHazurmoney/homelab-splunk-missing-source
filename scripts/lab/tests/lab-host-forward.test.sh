#!/usr/bin/env bash
# Tests lab-host.sh forward-off / forward-on / status with both rsyslog files (wd2l's 90-wd2l.conf
# and the wd2l relay's 91-wd2l-remote.conf). It writes to /etc/rsyslog.d and /var/lib/rsyslog, so
# it refuses to run anywhere but a throwaway container. sudo, systemctl and rsyslogd are stubs.
# From the repo root, in Git Bash on the PC:
#   MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W):/repo:ro" python:3.14.10-slim \
#     bash /repo/scripts/lab/tests/lab-host-forward.test.sh
set -u
[ -f /.dockerenv ] || { echo 'refusing: run this only in a throwaway container' >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
script=$here/../lab-host.sh
stubs=$(mktemp -d)
trap 'rm -rf "$stubs"' EXIT
cat >"$stubs/sudo" <<'EOF'
#!/bin/sh
[ "$1" = -n ] && shift
exec "$@"
EOF
cat >"$stubs/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>/tmp/lab-calls
EOF
# rsyslogd -N1 fails while /tmp/rsyslogd-fail exists
cat >"$stubs/rsyslogd" <<'EOF'
#!/bin/sh
echo "rsyslogd $*" >>/tmp/lab-calls
[ ! -e /tmp/rsyslogd-fail ]
EOF
chmod +x "$stubs"/*
export PATH=$stubs:$PATH

D=/etc/rsyslog.d
Q=/var/lib/rsyslog
fails=0
check() {
    local name=$1
    shift
    if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
}
has() { printf '%s\n' "$1" | grep -qx -- "$2"; }
reset() {
    rm -rf "$D" "$Q" /tmp/lab-calls /tmp/rsyslogd-fail
    mkdir -p "$D" "$Q"
}
run() { bash "$script" "$@" 2>&1; }

# 1. Both files on, both queues hold data: off moves both aside, restarts once, empties both queues
reset
echo a >"$D/90-wd2l.conf"
echo b >"$D/91-wd2l-remote.conf"
printf 1234 >"$Q/wd2l_fwd.00000001"
printf 12 >"$Q/wd2l_remote.00000001"
echo keep >"$Q/imjournal.state"
out=$(run forward-off)
check 'off: ok' has "$out" 'result=ok'
check 'off: wd2l file aside' test -f "$D/90-wd2l.conf.lab-off" -a ! -e "$D/90-wd2l.conf"
check 'off: relay file aside' test -f "$D/91-wd2l-remote.conf.lab-off" -a ! -e "$D/91-wd2l-remote.conf"
check 'off: reports both off' has "$out" 'rsyslog_remote=off'
check 'off: wd2l queue bytes' has "$out" 'rsyslog_queue_discarded_bytes=4'
check 'off: relay queue bytes' has "$out" 'rsyslog_remote_queue_discarded_bytes=2'
check 'off: queues emptied' test ! -e "$Q/wd2l_fwd.00000001" -a ! -e "$Q/wd2l_remote.00000001"
check 'off: imjournal.state kept' test -f "$Q/imjournal.state"
check 'off: one restart' test "$(grep -c 'systemctl restart rsyslog' /tmp/lab-calls)" = 1

# 2. Again: nothing to move, no restart, still ok
: >/tmp/lab-calls
out=$(run forward-off)
check 'off twice: ok' has "$out" 'result=ok'
check 'off twice: no restart' test "$(grep -c 'restart' /tmp/lab-calls)" = 0

# 3. status while off
out=$(run status)
check 'status: forward off' has "$out" 'rsyslog_forward=off'
check 'status: relay off' has "$out" 'rsyslog_remote=off'
check 'status: relay queue bytes' has "$out" 'rsyslog_remote_queue_bytes=0'

# 4. on: a stale queue is emptied before the files go back
printf 99 >"$Q/wd2l_remote.00000002"
: >/tmp/lab-calls
out=$(run forward-on)
check 'on: ok' has "$out" 'result=ok'
check 'on: both back' test -f "$D/90-wd2l.conf" -a -f "$D/91-wd2l-remote.conf"
check 'on: stale relay queue emptied' test ! -e "$Q/wd2l_remote.00000002"
check 'on: reports relay on' has "$out" 'rsyslog_remote=on'
check 'on: one restart' test "$(grep -c 'systemctl restart rsyslog' /tmp/lab-calls)" = 1

# 5. A rejected config undoes every move
echo x >/tmp/rsyslogd-fail
out=$(run forward-off)
check 'rejected: failed' has "$out" 'result=failed reason=rsyslogd -N1 rejected the config after the move (moved back)'
check 'rejected: both back in place' test -f "$D/90-wd2l.conf" -a -f "$D/91-wd2l-remote.conf"
check 'rejected: nothing left aside' test ! -e "$D/90-wd2l.conf.lab-off" -a ! -e "$D/91-wd2l-remote.conf.lab-off"
rm -f /tmp/rsyslogd-fail

# 6. Both a file and its aside copy: refuse and touch nothing
echo c >"$D/91-wd2l-remote.conf.lab-off"
out=$(run forward-off)
check 'both exist: failed' has "$out" "result=failed reason=both $D/91-wd2l-remote.conf and $D/91-wd2l-remote.conf.lab-off exist: fix by hand"
check 'both exist: wd2l file not moved' test -f "$D/90-wd2l.conf" -a ! -e "$D/90-wd2l.conf.lab-off"

# 7. A host with only wd2l's file (no relay): as before
reset
echo a >"$D/90-wd2l.conf"
out=$(run forward-off)
check 'wd2l only: ok' has "$out" 'result=ok'
check 'wd2l only: relay absent' has "$out" 'rsyslog_remote=absent'
out=$(run forward-on)
check 'wd2l only: back on' has "$out" 'rsyslog_forward=on'

# 8. A host with neither (wd2l-recv): nothing to do
reset
out=$(run forward-off)
check 'neither: ok' has "$out" 'result=ok'
check 'neither: forward absent' has "$out" 'rsyslog_forward=absent'
check 'neither: no restart' test ! -e /tmp/lab-calls

echo "$fails failure(s)"
[ "$fails" -eq 0 ]
