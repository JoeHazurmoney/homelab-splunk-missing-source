#!/usr/bin/env bash
# lab-host.sh <action> [args]: the per-host half of Stop-Lab.ps1 and Start-Lab.ps1.
#
# The PC pipes this file to `bash -s -- <action> [args]` over ssh, so nothing is installed on the host.
# It works out what the host has by looking for units and files, so one script serves pi5, wd2l-logsrv
# and wd2l-recv. Every action is safe to run twice. Output is key=value lines and the last line is
# `result=ok` or `result=failed reason=<text>` (exit code 0 or 1). Needs passwordless `sudo -n`.
#
# Never touched: /var/lib/wd2l/sender.json, /var/lib/wd2l/state.json, /var/lib/wd2l/pcap/,
# the spool's rejected/ and audit/ folders, rsyslog's imjournal.state, and the splunk CLI.
# The wd2l units are Quadlet-generated, so `systemctl disable` does nothing for them: use mask.
set -u

RSYSLOG_CONF=/etc/rsyslog.d/90-wd2l.conf
RSYSLOG_OFF=/etc/rsyslog.d/90-wd2l.conf.lab-off
RSYSLOG_DIR=/var/lib/rsyslog
RSYSLOG_QUEUE_NAME='wd2l_fwd*'
# The wd2l relay's input (the role's wd2l_relay tag): Cribl's copy of other hosts' events, forwarded
# to the same sender through its own queue. It moves with 90-wd2l.conf.
REMOTE_CONF=/etc/rsyslog.d/91-wd2l-remote.conf
REMOTE_OFF=/etc/rsyslog.d/91-wd2l-remote.conf.lab-off
REMOTE_QUEUE_NAME='wd2l_remote*'
SPOOL_DIR=/var/lib/wd2l/spool
UF_UNIT=SplunkForwarder.service
UF_HOME=/opt/splunkforwarder
UF_SINK_APP=$UF_HOME/etc/apps/000_hl_lab_sink
UF_SINK_PORT=19997
PROBE_TIMER=hl-devprobe.timer

# The forwarder folders are closed to other users, so even a test for one needs sudo.
# Privileged commands. stdin is closed so nothing can swallow the rest of a script read by `bash -s`.
priv() { sudo -n "$@" </dev/null; }

fail() {
    printf 'result=failed reason=%s\n' "$*"
    exit 1
}

done_ok() {
    printf 'result=ok\n'
    exit 0
}

# True if systemd knows the unit, including a masked one (a masked unit has no readable file).
have_unit() {
    systemctl cat "$1" >/dev/null 2>&1 && return 0
    [ "$(systemctl show -p LoadState --value "$1" 2>/dev/null)" = masked ]
}

unit_state() {
    local s
    s=$(systemctl is-active "$1" 2>/dev/null) || true
    printf '%s' "${s:-unknown}"
}

# Prints "<name>=<state>", or "<name>=absent" when the unit does not exist.
show_unit() {
    if have_unit "$2"; then
        printf '%s=%s\n' "$1" "$(unit_state "$2")"
    else
        printf '%s=absent\n' "$1"
    fi
}

# Sizes, one per line, of the regular files directly in a folder (never its subfolders).
file_sizes() {
    priv find "$1" -maxdepth 1 -type f -name "${2:-*}" -printf '%s\n' 2>/dev/null
}

file_count() { file_sizes "$@" | wc -l | tr -d ' '; }

file_bytes() { file_sizes "$@" | awk '{ s += $1 } END { print s + 0 }'; }

delete_files() {
    priv find "$1" -maxdepth 1 -type f -name "${2:-*}" -delete 2>/dev/null
}

wait_active() {
    local unit=$1 limit=${2:-60} i=0
    while [ "$i" -lt "$limit" ]; do
        [ "$(unit_state "$unit")" = active ] && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# Unmask, start and wait for one unit. Does nothing if the host does not have it.
start_unit() {
    have_unit "$1" || { printf '%s=absent\n' "${1%.service}"; return 0; }
    priv systemctl unmask "$1" >/dev/null 2>&1 || fail "could not unmask $1"
    priv systemctl daemon-reload || fail 'daemon-reload failed'
    priv systemctl start "$1" || fail "could not start $1"
    wait_active "$1" 60 || fail "$1 did not become active within 60 s"
    printf '%s=active\n' "${1%.service}"
}

# Stop and mask one unit, so it cannot come back at boot. Does nothing if the host does not have it.
stop_and_mask() {
    have_unit "$1" || { printf '%s=absent\n' "${1%.service}"; return 0; }
    priv systemctl stop "$1" || fail "could not stop $1"
    priv systemctl mask "$1" >/dev/null 2>&1 || fail "could not mask $1"
    printf '%s=stopped\n' "${1%.service}"
}

check_rsyslog() {
    priv rsyslogd -N1 >/dev/null 2>&1
}

# ---- actions --------------------------------------------------------------------------------------

act_status() {
    if have_unit "$UF_UNIT"; then
        printf 'uf=%s\n' "$(unit_state "$UF_UNIT")"
        printf 'uf_enabled=%s\n' "$(systemctl is-enabled "$UF_UNIT" 2>/dev/null || true)"
    else
        printf 'uf=absent\nuf_enabled=absent\n'
    fi
    show_unit sender wd2l-sender.service
    show_unit receiver wd2l-receiver.service
    show_unit capture wd2l-capture.service
    show_unit probe_timer "$PROBE_TIMER"
    printf 'rsyslog_forward=%s\n' "$(conf_state "$RSYSLOG_CONF" "$RSYSLOG_OFF")"
    printf 'rsyslog_queue_bytes=%s\n' "$(file_bytes "$RSYSLOG_DIR" "$RSYSLOG_QUEUE_NAME")"
    printf 'rsyslog_remote=%s\n' "$(conf_state "$REMOTE_CONF" "$REMOTE_OFF")"
    printf 'rsyslog_remote_queue_bytes=%s\n' "$(file_bytes "$RSYSLOG_DIR" "$REMOTE_QUEUE_NAME")"
    printf 'spool_files=%s\n' "$(file_count "$SPOOL_DIR")"
    printf 'spool_bytes=%s\n' "$(file_bytes "$SPOOL_DIR")"
}

# on, off (moved aside by forward-off) or absent, for one rsyslog file.
conf_state() {
    if [ -f "$1" ]; then
        echo on
    elif [ -f "$2" ]; then
        echo off
    else
        echo absent
    fi
}

# Prints <key>=<bytes> and deletes one queue's files. Only call it while rsyslog does not use them.
discard_queue() {
    local bytes
    bytes=$(file_bytes "$RSYSLOG_DIR" "$2")
    delete_files "$RSYSLOG_DIR" "$2"
    printf '%s=%s\n' "$1" "$bytes"
}

# The forward files and their moved-aside names, in the same order.
RSYSLOG_LIVE=("$RSYSLOG_CONF" "$REMOTE_CONF")
RSYSLOG_ASIDE=("$RSYSLOG_OFF" "$REMOTE_OFF")

# Moves every forward file that is on (to=off) aside, or every one that is off (to=on) back, then
# checks the config and restarts rsyslog once. A rejected config undoes every move.
# Same folder, so the SELinux label stays. rsyslog only loads *.conf.
move_forward_files() {
    local to=$1 i from dest
    local -a moved=()
    for i in "${!RSYSLOG_LIVE[@]}"; do
        if [ -f "${RSYSLOG_LIVE[$i]}" ] && [ -e "${RSYSLOG_ASIDE[$i]}" ]; then
            fail "both ${RSYSLOG_LIVE[$i]} and ${RSYSLOG_ASIDE[$i]} exist: fix by hand"
        fi
        if [ -f "${RSYSLOG_ASIDE[$i]}" ] && [ -e "${RSYSLOG_LIVE[$i]}" ]; then
            fail "both ${RSYSLOG_LIVE[$i]} and ${RSYSLOG_ASIDE[$i]} exist: fix by hand"
        fi
    done
    for i in "${!RSYSLOG_LIVE[@]}"; do
        if [ "$to" = off ]; then from=${RSYSLOG_LIVE[$i]}; dest=${RSYSLOG_ASIDE[$i]}; else from=${RSYSLOG_ASIDE[$i]}; dest=${RSYSLOG_LIVE[$i]}; fi
        [ -f "$from" ] || continue
        if ! priv mv "$from" "$dest"; then
            undo_moves "$to" "${moved[@]}"
            fail "could not move $from"
        fi
        moved+=("$i")
    done
    [ "${#moved[@]}" -gt 0 ] || return 0
    if ! check_rsyslog; then
        undo_moves "$to" "${moved[@]}"
        if [ "$to" = off ]; then fail 'rsyslogd -N1 rejected the config after the move (moved back)'; fi
        fail 'rsyslogd -N1 rejected the config (moved aside again)'
    fi
    priv systemctl restart rsyslog || fail 'could not restart rsyslog'
}

undo_moves() {
    local to=$1 i
    shift
    for i in "$@"; do
        if [ "$to" = off ]; then
            priv mv "${RSYSLOG_ASIDE[$i]}" "${RSYSLOG_LIVE[$i]}"
        else
            priv mv "${RSYSLOG_LIVE[$i]}" "${RSYSLOG_ASIDE[$i]}"
        fi
    done
}

act_forward_off() {
    move_forward_files off
    local fwd remote
    fwd=$(conf_state "$RSYSLOG_CONF" "$RSYSLOG_OFF")
    remote=$(conf_state "$REMOTE_CONF" "$REMOTE_OFF")
    printf 'rsyslog_forward=%s\nrsyslog_remote=%s\n' "$fwd" "$remote"
    # rsyslog no longer has these queues open, so the files can go. imjournal.state stays.
    if [ "$fwd" = off ]; then discard_queue rsyslog_queue_discarded_bytes "$RSYSLOG_QUEUE_NAME"; fi
    if [ "$remote" = off ]; then discard_queue rsyslog_remote_queue_discarded_bytes "$REMOTE_QUEUE_NAME"; fi
}

act_forward_on() {
    # An old queue would replay events from before the stop: empty it before its file goes back.
    if [ "$(conf_state "$RSYSLOG_CONF" "$RSYSLOG_OFF")" = off ] && [ ! -e "$RSYSLOG_CONF" ]; then
        discard_queue rsyslog_queue_discarded_bytes "$RSYSLOG_QUEUE_NAME"
    fi
    if [ "$(conf_state "$REMOTE_CONF" "$REMOTE_OFF")" = off ] && [ ! -e "$REMOTE_CONF" ]; then
        discard_queue rsyslog_remote_queue_discarded_bytes "$REMOTE_QUEUE_NAME"
    fi
    move_forward_files on
    printf 'rsyslog_forward=%s\nrsyslog_remote=%s\n' "$(conf_state "$RSYSLOG_CONF" "$RSYSLOG_OFF")" \
        "$(conf_state "$REMOTE_CONF" "$REMOTE_OFF")"
}

act_wd2l_stop() {
    local drain=${1:-120} waited=0
    case "$drain" in '' | *[!0-9]*) fail "drain seconds must be a number, got: $drain" ;; esac

    stop_and_mask wd2l-sender.service

    if have_unit wd2l-receiver.service; then
        # Let the receiver hand its spool to the SIEM first. Only wait if it is running.
        if [ "$(unit_state wd2l-receiver.service)" = active ]; then
            while [ "$(file_count "$SPOOL_DIR")" -gt 0 ] && [ "$waited" -lt "$drain" ]; do
                sleep 2
                waited=$((waited + 2))
            done
        fi
        stop_and_mask wd2l-receiver.service
    else
        echo 'wd2l-receiver=absent'
    fi
    if have_unit wd2l-capture.service; then
        priv systemctl stop wd2l-capture.service || fail 'could not stop wd2l-capture.service'
        # A plain unit, so disable is enough. Left enabled, it would fill the pcap folder after a reboot.
        priv systemctl disable wd2l-capture.service >/dev/null 2>&1 || fail 'could not disable wd2l-capture.service'
        echo 'wd2l-capture=stopped'
    else
        echo 'wd2l-capture=absent'
    fi

    # Only files directly in the spool. rejected/ and audit/ stay.
    local files bytes
    files=$(file_count "$SPOOL_DIR")
    bytes=$(file_bytes "$SPOOL_DIR")
    delete_files "$SPOOL_DIR"
    printf 'spool_discarded_files=%s\n' "$files"
    printf 'spool_discarded_bytes=%s\n' "$bytes"
}

act_wd2l_start_receive() {
    if have_unit wd2l-capture.service; then
        priv systemctl enable wd2l-capture.service >/dev/null 2>&1 || fail 'could not enable wd2l-capture.service'
    fi
    start_unit wd2l-capture.service
    start_unit wd2l-receiver.service
}

act_wd2l_start_send() {
    start_unit wd2l-sender.service
}

act_uf_no_boot() {
    have_unit "$UF_UNIT" || { echo 'uf_enabled=absent'; return 0; }
    priv systemctl disable "$UF_UNIT" >/dev/null 2>&1 || fail 'could not disable the forwarder'
    printf 'uf_enabled=%s\n' "$(systemctl is-enabled "$UF_UNIT" 2>/dev/null || true)"
}

act_uf_boot() {
    have_unit "$UF_UNIT" || { echo 'uf_enabled=absent'; return 0; }
    priv systemctl enable "$UF_UNIT" >/dev/null 2>&1 || fail 'could not enable the forwarder'
    printf 'uf_enabled=%s\n' "$(systemctl is-enabled "$UF_UNIT" 2>/dev/null || true)"
}

# A local listener that reads and throws away whatever the forwarder sends. It runs until SIGTERM.
sink_program() {
    cat <<'LAB_SINK_EOF'
import selectors
import signal
import socket
import sys

stop = []
signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", int(sys.argv[1])))
srv.listen(8)
srv.setblocking(False)
sel = selectors.DefaultSelector()
sel.register(srv, selectors.EVENT_READ)
print("sink_listening=yes", flush=True)
total = 0
conns = 0
while not stop:
    for key, _ in sel.select(1):
        sock = key.fileobj
        if sock is srv:
            conn, _ = srv.accept()
            conn.setblocking(False)
            sel.register(conn, selectors.EVENT_READ)
            conns += 1
            continue
        try:
            data = sock.recv(1 << 20)
        except BlockingIOError:
            continue
        except OSError:
            data = b""
        if data:
            total += len(data)
        else:
            sel.unregister(sock)
            sock.close()
print("sink_connections=%d" % conns)
print("skipped_bytes=%d" % total)
LAB_SINK_EOF
}

SINK_PID=''
SINK_OUT=''

# Always leaves the host clean: forwarder stopped, sink gone, temporary app removed.
skip_cleanup() {
    priv systemctl stop "$UF_UNIT" >/dev/null 2>&1
    if [ -n "$SINK_PID" ]; then
        kill -TERM "$SINK_PID" 2>/dev/null
        wait "$SINK_PID" 2>/dev/null
        SINK_PID=''
    fi
    priv rm -rf -- "$UF_SINK_APP"
}

# Skips the old logs without losing the read positions. The forwarder runs for a short time with its
# output pointed at a local sink. It reads every file to the end and saves the new positions, and
# nothing reaches Splunk. Deleting the positions instead would make it re-read quiet files in full.
act_uf_skip() {
    local seconds=${1:-60} conns
    have_unit "$UF_UNIT" || fail 'no forwarder on this host'
    priv test -d "$UF_HOME/etc/apps" || fail "$UF_HOME/etc/apps not found"
    [ "$(unit_state "$UF_UNIT")" = active ] && fail 'the forwarder is running: stop it first'
    command -v python3 >/dev/null 2>&1 || fail 'python3 not found'
    SINK_OUT=$(mktemp) || fail 'mktemp failed'
    trap 'skip_cleanup; rm -f "$SINK_OUT"' EXIT

    python3 -c "$(sink_program)" "$UF_SINK_PORT" >"$SINK_OUT" 2>&1 </dev/null &
    SINK_PID=$!
    sleep 2
    grep -q '^sink_listening=yes' "$SINK_OUT" || fail "the sink did not start on port $UF_SINK_PORT"

    priv mkdir -p -- "$UF_SINK_APP/local" || fail 'could not create the sink app'
    # local/ beats every app's default/, so this wins over the role's outputs app.
    printf '[tcpout]\ndefaultGroup = hl_lab_sink\n\n[tcpout:hl_lab_sink]\nserver = 127.0.0.1:%s\nuseACK = false\nsendCookedData = false\n' "$UF_SINK_PORT" \
        | sudo -n tee "$UF_SINK_APP/local/outputs.conf" >/dev/null || fail 'could not write outputs.conf'
    printf '[thruput]\nmaxKBps = 0\n' | sudo -n tee "$UF_SINK_APP/local/limits.conf" >/dev/null \
        || fail 'could not write limits.conf'
    # Same owner as the other apps. The splunk CLI is never run here (not as root, on a forwarder).
    priv chown -R --reference="$UF_HOME/etc/apps" -- "$UF_SINK_APP" || fail 'could not set the owner'
    priv restorecon -R "$UF_SINK_APP" >/dev/null 2>&1 || true

    priv systemctl start "$UF_UNIT" || fail 'could not start the forwarder'
    sleep "$seconds"
    skip_cleanup
    grep -E '^(sink_connections|skipped_bytes)=' "$SINK_OUT"
    conns=$(sed -n 's/^sink_connections=//p' "$SINK_OUT")
    [ "${conns:-0}" -gt 0 ] || fail 'the forwarder never connected to the sink, so nothing was skipped'
    priv test -d "$UF_SINK_APP" && fail 'could not remove the sink app'
    echo 'sink_app=removed'
}

act_probe_stop() {
    if have_unit "$PROBE_TIMER"; then
        priv systemctl disable --now "$PROBE_TIMER" >/dev/null 2>&1 || fail 'could not stop the probe timer'
    fi
    show_unit probe_timer "$PROBE_TIMER"
}

act_probe_start() {
    if have_unit "$PROBE_TIMER"; then
        priv systemctl enable --now "$PROBE_TIMER" >/dev/null 2>&1 || fail 'could not start the probe timer'
    fi
    show_unit probe_timer "$PROBE_TIMER"
}

main() {
    local action=${1:-}
    [ -n "$action" ] || fail 'usage: lab-host.sh <action> [args]'
    shift
    priv true 2>/dev/null || fail 'sudo -n is not available for this user'
    case "$action" in
        status) act_status ;;
        forward-off) act_forward_off ;;
        forward-on) act_forward_on ;;
        wd2l-stop) act_wd2l_stop "$@" ;;
        wd2l-start-receive) act_wd2l_start_receive ;;
        wd2l-start-send) act_wd2l_start_send ;;
        uf-no-boot) act_uf_no_boot ;;
        uf-boot) act_uf_boot ;;
        uf-skip) act_uf_skip "$@" ;;
        probe-stop) act_probe_stop ;;
        probe-start) act_probe_start ;;
        *) fail "unknown action: $action" ;;
    esac
    done_ok
}

main "$@"
