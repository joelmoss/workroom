#!/bin/sh
# Workroom run-command supervisor (issues #7, #522).
#
# Runs as a run session's pty child, exec'd by `workroomd run-supervisor`, for as long as the
# session lasts. It runs the user's command as a child IN THE TTY FOREGROUND so interactive dev
# servers can read the keyboard (Vite r/q, binding.pry, rails console), and the app drives it by
# asking the daemon to signal THIS process (the session's child) and reading the status file, which
# the daemon publishes. start/stop/restart are serialized here, so a relaunch only happens after the
# previous child has fully exited — the port + pidfile are released before the next instance binds
# ("A server is already running" can't happen), and the session is NEVER replaced for a restart.
#
# The screen is CLEARED before each (re)launch, so every start/restart begins fresh.
#
# argv: $1 = status file (we write transitions here, atomically; and each, numbered, to "$1.log")
#       $2.. = the child command in argv form, run in the foreground: `<workroom> run-supervisor
#              --child -- <shell> -lic 'exec <shell> -c <command>'`, the launcher putting the INT
#              and QUIT this script and its background jobs ignore back to their defaults.
#
# Signals (daemon -> our pid): USR1 = restart (relaunch in place), USR2 = stop (keep pane, park),
# TERM = quit (exit → the session ends). A typed Ctrl-C reaches the child via the foreground pgroup;
# we ignore INT so we survive it (the child's exit then reads as a user stop).

STATUS="$1"
shift 1

CHILD_PID=""
# The latest control a trap took (restart, stop or quit), and how many it has taken: the run loop
# acts on a control only when ASKED has passed TAKEN, and moves TAKEN up to what it acted on. A
# control is never cleared, so one taken anywhere (before the first launch, while a child starts,
# while a restart relaunches) waits for the loop rather than being lost (#796).
ACTION=""
ASKED=0
TAKEN=0
# Ends each outcome line ("exited <code> <launch>", "stopped <launch>"): a restart that fails at once
# the same way is over before the daemon next reads the file, and the same line would publish nothing.
LAUNCH=0
# Every transition, numbered, one a line ("<seq> <status>"), beside the status file: the daemon
# hands each to the waits on this run (`workroom wait --run`), so a state written and replaced
# between two of its reads (`stopping`, straight into `starting` on a restart) still reaches them.
# The status file keeps only the latest, for the app. Bounded: every 64th transition cuts the log
# to its last 32 lines (atomically, temp + rename), so the transitions the daemon hasn't read yet
# (a fast restart writes three between two of its reads) survive the cut; it keeps its place by
# number, not by offset, so the overlap is read once.
TRANSITIONS="$STATUS.log"
SEQ=0

write_status() {  # atomic: temp + rename, so a watcher never reads a half-written line
  SEQ=$((SEQ + 1))
  if [ $((SEQ % 64)) -eq 0 ]; then
    __l="$TRANSITIONS.tmp.$$"
    tail -n 32 "$TRANSITIONS" 2>/dev/null >"$__l" && mv -f "$__l" "$TRANSITIONS" 2>/dev/null
  fi
  # Before the status file, so a transition the daemon has read there is in the log already.
  # (stderr first, so a log that can't be written says nothing on the run's screen.)
  printf '%s %s\n' "$SEQ" "$1" 2>/dev/null >>"$TRANSITIONS"
  __t="$STATUS.tmp.$$"
  printf '%s\n' "$1" >"$__t" 2>/dev/null && mv -f "$__t" "$STATUS" 2>/dev/null
}

# Signal our OWN process group (`kill -INT 0`) = exactly what a typed Ctrl-C does: it reaches the
# child AND its grandchildren (a server forked through a shell), whatever the exec/fork shape, as
# long as they're in our foreground pgroup (they are — job control is off). We survive because we
# ignore INT below. A truly forked-free leaf in another pgroup escapes; when the run ends, the daemon
# ends whatever is left in its session (`sweep_run_session`). A child still starting when it is sent
# may lose it (`starting`, below): see_child_end sends it again once the command runs.
#
# The child's end is seen to in the background, not by the run loop: a trap runs between two of
# the loop's commands, and one that runs after the child is forked but before the loop blocks in
# `wait` (the daemon signals as soon as it reads `running`, which is logged before then) is followed
# by a `wait` nothing interrupts. Left to the loop, an INT lost to a child still starting was never
# sent again, and the restart, stop or quit waited for the command to exit by itself (#796).
end_child() {
  __lost=0
  if [ -n "$CHILD_PID" ] && starting "$CHILD_PID"; then __lost=1; fi
  kill -INT 0 2>/dev/null
  if [ -n "$CHILD_PID" ]; then see_child_end "$CHILD_PID" "$__lost" & fi
}
# A quit is final: a restart or stop after it changes nothing.
take() {
  [ "$ACTION" = quit ] || ACTION=$1
  ASKED=$((ASKED + 1))
  end_child
}
on_restart() { take restart; }
on_stop() { take stop; }
on_quit() { take quit; }
trap on_restart USR1
trap on_stop USR2
trap on_quit TERM
# SIGHUP = the session was killed without a graceful SIGTERM first (the daemon's Kill hangs up its
# processes). Treat it like quit: stop the child FIRST, then exit. Without this, SIGHUP's default
# action kills the supervisor untrapped and its server child orphans on the port → "A server is
# already running" next start.
trap on_quit HUP
trap '' INT

# A process's command line, one line: /proc where there is one (every Linux host, whatever its ps),
# else ps.
args_of() {
  if [ -r "/proc/$1/cmdline" ]; then
    tr '\000' ' ' <"/proc/$1/cmdline" 2>/dev/null
  else
    ps -o args= -p "$1" 2>/dev/null
  fi
}
SUPERVISOR_ARGS="$(args_of $$)"

# Whether the child is still starting: not yet exec'd (still a copy of this supervisor), still its
# launcher, or still its login shell, which has not yet exec'd the command (the prefixes
# start_child sets). An INT then is lost: until the launcher runs the child has INT ignored (a
# background job's, and this supervisor's own `trap '' INT`), and a login shell that has taken INT
# over only cuts its rc files short and runs the command anyway. A Stop pressed as a run starts was
# then the 6s SIGKILL's to end (#681).
starting() {
  __a="$(args_of "$1")"
  [ -n "$__a" ] || return 1
  [ "$__a" = "$SUPERVISOR_ARGS" ] && return 0
  case "$__a" in "$LAUNCHER_ARGS"* | "$LOGIN_ARGS"*) return 0 ;; esac
  return 1
}

# In the background, `$1` the child and `$2` 1 when the INT it was sent was lost: polls until the
# child is gone; SIGKILL after ~6s for an INT-ignorer. A lost INT is sent again once the child runs
# the command, which then gets its own ~6s.
see_child_end() {
  __lost=$2
  __i=0
  while kill -0 "$1" 2>/dev/null; do
    if [ "$__lost" = 1 ] && ! starting "$1"; then
      __lost=0
      kill -INT 0 2>/dev/null
      __i=0
    fi
    __i=$((__i + 1))
    [ "$__i" -ge 60 ] && kill -KILL "$1" 2>/dev/null
    sleep 0.1
  done
}

start_child() {
  printf '\033[3J\033[H\033[2J'  # clear scrollback + screen so each (re)launch starts fresh
  LAUNCH=$((LAUNCH + 1))
  LAUNCHER_ARGS="$1 $2 $3 $4 "
  LOGIN_ARGS="$5 $6 exec "
  write_status "starting"
  # (a) job control is OFF (non-interactive /bin/sh), so `&` keeps the child in OUR pgroup = the tty
  #     foreground group (no SIGTTIN). (b) `< /dev/tty` overrides the POSIX async-stdin-from-/dev/null
  #     rule so the child actually receives keystrokes. BOTH are required for interactivity.
  # Without its launcher (the daemon's copy this ran from, removed once an update's daemon took the
  # session over and no daemon holds it), the shell runs as it did before the launcher: a restart
  # still runs the command, though in bash or sh a Stop then ends it only by the SIGKILL.
  if [ "${2:-} ${3:-} ${4:-}" = "run-supervisor --child --" ] && [ ! -x "$1" ]; then shift 4; fi
  # Empty until `$!` is read, so a trap in between starts no background job, which would change it.
  CHILD_PID=""
  "$@" </dev/tty &
  CHILD_PID=$!
  # A control taken while this started reached no child: it ends this one.
  if [ "$ASKED" != "$TAKEN" ]; then end_child; fi
  write_status "running $CHILD_PID"
}

while :; do
  # ---- run phase ----
  # A quit taken before this launch (its daemon gone as the run began) ends the run without one.
  if [ "$ACTION" = quit ]; then
    write_status "exited 0 $LAUNCH"
    exit 0
  fi
  start_child "$@"
  # Until the child is gone: a trapped control signal interrupts `wait`, and its own end is seen
  # to in the background. Its code is only read when no control was taken, so `wait` ran whole.
  while :; do
    wait "$CHILD_PID"
    code=$?
    kill -0 "$CHILD_PID" 2>/dev/null || break
  done
  CHILD_PID=""
  wait  # for the background end, gone with the child
  # ASKED before ACTION: a control taken between the two is acted on now and again later, never lost.
  asked=$ASKED
  action=""
  if [ "$asked" != "$TAKEN" ]; then action=$ACTION; fi
  TAKEN=$asked
  case "$action" in
    restart)
      write_status "stopping"
      continue  # relaunch in place (start_child clears)
      ;;
    quit)
      write_status "exited 0 $LAUNCH"
      exit 0  # surface frees
      ;;
    stop)
      write_status "stopped $LAUNCH"
      ;;
    *)
      write_status "exited $code $LAUNCH"  # child self-exited (130 = a typed Ctrl-C)
      ;;
  esac

  # ---- parked phase (no child alive; supervisor stays so the pane stays + restart is in-place) ----
  # Show the familiar prompt. The supervisor itself stays alive (so restart is in-place + race-free);
  # the APP closes this tab when a key is pressed while stopped (GhosttySurfaceView.runStoppedAwaitingClose).
  printf '\r\nProcess exited. Press any key to close the terminal.\r\n'
  while :; do
    # A control taken since the run parked: a restart leaves, taken; anything else stays parked.
    asked=$ASKED
    if [ "$asked" != "$TAKEN" ]; then
      case "$ACTION" in
        restart)
          TAKEN=$asked
          break  # leave parked -> relaunch via the outer loop
          ;;
        quit)
          write_status "exited 0 $LAUNCH"
          exit 0
          ;;
        *) : ;;  # a stop while stopped -> stay parked, wait for the next signal
      esac
    fi
    # Bound the wait: a shell can defer a trap across entry into a blocking builtin. A foreground
    # sleep returns on its own, so a deferred Restart or Quit cannot leave this pane parked forever.
    sleep 0.2
  done
done
