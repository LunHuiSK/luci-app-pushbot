#!/bin/sh

# Atomically acquire the single-instance lock used only by the resident main
# loop.  noclobber redirection is O_EXCL, so two starts cannot both create the
# lock file.  A stale lock is moved aside before reclaiming it; if the moved
# lock turns out to belong to a live pushbot, it is restored with ln(1), which
# never overwrites a newly created lock.
pushbot_acquire_instance_lock() {
	local lockfile="$1"
	local stale="${lockfile}.stale.$$"
	local procroot="${PUSHBOT_PROC_DIR:-/proc}"
	local oldpid attempt

	for attempt in 1 2 3; do
		if ( set -C; printf '%s\n' "$$" >"$lockfile" ) 2>/dev/null; then
			[ "$(cat "$lockfile" 2>/dev/null)" = "$$" ] && return 0
			return 1
		fi

		oldpid=$(cat "$lockfile" 2>/dev/null)
		case "$oldpid" in ''|*[!0-9]*) oldpid="" ;; esac
		if [ -n "$oldpid" ] && [ -d "$procroot/$oldpid" ] &&
		   grep -q pushbot "$procroot/$oldpid/cmdline" 2>/dev/null; then
			return 1
		fi

		if mv "$lockfile" "$stale" 2>/dev/null; then
			oldpid=$(cat "$stale" 2>/dev/null)
			case "$oldpid" in ''|*[!0-9]*) oldpid="" ;; esac
			if [ -n "$oldpid" ] && [ -d "$procroot/$oldpid" ] &&
			   grep -q pushbot "$procroot/$oldpid/cmdline" 2>/dev/null; then
				[ -e "$lockfile" ] || ln "$stale" "$lockfile" 2>/dev/null
				rm -f "$stale"
				return 1
			fi
			rm -f "$stale"
		fi
	done
	return 1
}
