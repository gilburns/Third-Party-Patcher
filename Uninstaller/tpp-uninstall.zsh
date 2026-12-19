#!/bin/zsh
#
#  tpp-uninstall
#
#  Removes Third Party Patcher from this Mac. Installed by the pkg as
#  /usr/local/bin/tpp/tpp-uninstall; run it as root:
#
#      sudo /usr/local/bin/tpp/tpp-uninstall
#
#  Options:
#      --keep-data   Keep settings, history and logs (Application Support/Patcher,
#                    /Library/Logs/Patcher, the local preferences file and each
#                    user's app preferences), so a later reinstall picks up where
#                    this one left off.
#      -y, --yes     Don't ask for confirmation. Only needed in Terminal: with no
#                    terminal attached (an MDM script, Jamf policy) it never asks.
#      -h, --help    Show this help.
#
#  Stopping the services mirrors the pkg's preinstall (see build_and_package.zsh):
#  keep the two in step when a new job, agent or app is added.
#
#  Not removed: the MDM-managed preferences (/Library/Managed Preferences) and any
#  PPPC or notification profiles, which belong to the MDM, and apps that Third Party
#  Patcher installed or updated.
#
#  Exit codes: 0 removed, 1 not run as root or bad option, 2 cancelled.
#

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

# Captured here: inside a function zsh sets $0 to the function's name.
SCRIPT_PATH="$0"

INSTALL_DIR="/usr/local/bin/tpp"
APP_PATH="/Applications/Available Software.app"
DATA_DIR="/Library/Application Support/Patcher"
LOG_DIR="/Library/Logs/Patcher"
LOCAL_PREFS="/Library/Preferences/com.gilburns.patcher.plist"
SCHEDULER_LOCK="/var/run/com.gilburns.patcherscheduler.lock"
PKG_ID="com.gilburns.patcher"

SCHEDULER_LABEL="com.gilburns.patcher.scheduler"
SELFUPDATE_LABEL="com.gilburns.patcher.selfupdate"
AGENT_LABELS=(com.gilburns.patcher.menu com.gilburns.patcher.notifier)

USER_BUNDLE_IDS=(com.gilburns.PatcherMenu com.gilburns.PatcherNotifier com.gilburns.AvailableSoftware)

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

KEEP_DATA=false
ASSUME_YES=false

usage() {
    /usr/bin/sed -n '3,26p' "$SCRIPT_PATH" | /usr/bin/sed -E 's/^# ? ?//'
}

for arg in "$@"; do
    case "$arg" in
        --keep-data) KEEP_DATA=true ;;
        -y|--yes)    ASSUME_YES=true ;;
        -h|--help)   usage; exit 0 ;;
        *)           print -u2 "Unknown option: $arg"; usage >&2; exit 1 ;;
    esac
done

if [[ $EUID -ne 0 ]]; then
    print -u2 "tpp-uninstall must be run as root (sudo $SCRIPT_PATH)."
    exit 1
fi

log() { print -- "$(/bin/date '+%Y-%m-%d %H:%M:%S') $*" }

# Remove a path if it exists, and say so.
remove() {
    local target
    for target in "$@"; do
        [[ -e "$target" || -L "$target" ]] || continue
        /bin/rm -rf -- "$target" && log "Removed $target"
    done
}

# UIDs of every logged-in GUI session (console plus Fast User Switching sessions).
# Same test as the pkg's preinstall: each GUI session has its own loginwindow
# running as that user; at the login window it runs as root, which is excluded.
gui_session_uids() {
    /bin/ps -axo uid=,comm= | /usr/bin/awk '$1 != 0 && $2 ~ /loginwindow$/ { print $1 }' | /usr/bin/sort -un
}

if ! $ASSUME_YES && [[ -t 0 ]]; then
    if $KEEP_DATA; then
        print "This removes Third Party Patcher and keeps its settings, history and logs."
    else
        print "This removes Third Party Patcher, with its settings, history and logs."
    fi
    read -q "REPLY?Continue? [y/N] " || { print; print "Cancelled."; exit 2 }
    print
fi

log "Uninstalling Third Party Patcher$($KEEP_DATA && print ' (keeping data)')"

# ── Stop services (as the pkg's preinstall does) ──────────────────────────────

# The scheduler first: launchd kills every process in its job, which includes any
# patcher run and the Installomator scripts it started.
if /bin/launchctl print "system/${SCHEDULER_LABEL}" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/${SCHEDULER_LABEL}" 2>/dev/null
    log "Stopped ${SCHEDULER_LABEL}"
fi

# A self-update handoff in progress runs as its own one-shot job.
if /bin/launchctl print "system/${SELFUPDATE_LABEL}" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/${SELFUPDATE_LABEL}" 2>/dev/null
    log "Stopped ${SELFUPDATE_LABEL}"
fi

# PatcherMenu and PatcherNotifier LaunchAgents, in every GUI session.
for SESSION_UID in $(gui_session_uids); do
    for AGENT_LABEL in "${AGENT_LABELS[@]}"; do
        /bin/launchctl print "gui/${SESSION_UID}/${AGENT_LABEL}" >/dev/null 2>&1 || continue
        /bin/launchctl bootout "gui/${SESSION_UID}/${AGENT_LABEL}" 2>/dev/null
        log "Stopped ${AGENT_LABEL} for UID ${SESSION_UID}"
    done
done

# Quit Available Software in every session. SIGTERM first; force-kill anything
# still running after a few seconds.
if /usr/bin/pgrep -x "Available Software" >/dev/null 2>&1; then
    /usr/bin/pkill -TERM -x "Available Software" 2>/dev/null
    for _ in {1..10}; do
        /usr/bin/pgrep -x "Available Software" >/dev/null 2>&1 || break
        sleep 0.5
    done
    /usr/bin/pkill -KILL -x "Available Software" 2>/dev/null
    log "Quit Available Software"
fi

# Anything left running from the install folder: a patcher or patcherreport an
# admin started by hand, or an app bundle launched outside its LaunchAgent.
# Matched by full path, so other tools that happen to be named "patcher" are safe.
if /usr/bin/pgrep -f "^${INSTALL_DIR}/" >/dev/null 2>&1; then
    /usr/bin/pkill -TERM -f "^${INSTALL_DIR}/" 2>/dev/null
    for _ in {1..10}; do
        /usr/bin/pgrep -f "^${INSTALL_DIR}/" >/dev/null 2>&1 || break
        sleep 0.5
    done
    /usr/bin/pkill -KILL -f "^${INSTALL_DIR}/" 2>/dev/null
    log "Stopped remaining processes in ${INSTALL_DIR}"
fi

# ── Unregister Available Software (tpp:// links) ──────────────────────────────

# The Launch Services database is per user, so unregister as each signed-in user,
# while the bundle still exists.
if [[ -x "$LSREGISTER" && -d "$APP_PATH" ]]; then
    for SESSION_UID in $(gui_session_uids); do
        /bin/launchctl asuser "$SESSION_UID" /usr/bin/sudo -u "#${SESSION_UID}" \
            "$LSREGISTER" -u "$APP_PATH" 2>/dev/null
    done
fi

# ── Remove installed files ────────────────────────────────────────────────────

remove "/Library/LaunchDaemons/${SCHEDULER_LABEL}.plist"
for AGENT_LABEL in "${AGENT_LABELS[@]}"; do
    remove "/Library/LaunchAgents/${AGENT_LABEL}.plist"
done

remove "$APP_PATH"
remove "$SCHEDULER_LOCK"

# This script lives in INSTALL_DIR. Removing it is safe: zsh keeps the open file
# until the script ends.
remove "$INSTALL_DIR"

# ── Remove data ───────────────────────────────────────────────────────────────

if ! $KEEP_DATA; then
    remove "$DATA_DIR" "$LOG_DIR" "$LOCAL_PREFS"

    # Each user's app preferences (e.g. PatcherNotifier's dismissed dialogs), caches
    # and saved window state. Signed-in users have the preferences cached by their
    # cfprefsd, so delete those through `defaults` first, then remove the files for
    # every user.
    for SESSION_UID in $(gui_session_uids); do
        for BUNDLE_ID in "${USER_BUNDLE_IDS[@]}"; do
            /bin/launchctl asuser "$SESSION_UID" /usr/bin/sudo -u "#${SESSION_UID}" \
                /usr/bin/defaults delete "$BUNDLE_ID" >/dev/null 2>&1
        done
    done

    for HOME_DIR in /Users/*(N/); do
        [[ "${HOME_DIR:t}" == "Shared" ]] && continue
        for BUNDLE_ID in "${USER_BUNDLE_IDS[@]}"; do
            remove "${HOME_DIR}/Library/Preferences/${BUNDLE_ID}.plist" \
                   "${HOME_DIR}/Library/Caches/${BUNDLE_ID}" \
                   "${HOME_DIR}/Library/HTTPStorages/${BUNDLE_ID}" \
                   "${HOME_DIR}/Library/HTTPStorages/${BUNDLE_ID}.binarycookies" \
                   "${HOME_DIR}/Library/Saved Application State/${BUNDLE_ID}.savedState"
        done
    done
fi

# ── Forget the package receipt ────────────────────────────────────────────────

if /usr/sbin/pkgutil --pkg-info "$PKG_ID" >/dev/null 2>&1; then
    /usr/sbin/pkgutil --forget "$PKG_ID" >/dev/null && log "Forgot package receipt ${PKG_ID}"
fi

log "Third Party Patcher has been removed."
exit 0
