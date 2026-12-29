//
//  Constants.swift
//  patcher
//
//  Created by Gil Burns on 3/9/25.
//

import Foundation

nonisolated struct AppConstants {
    
    static let currentPid: Int32 = ProcessInfo.processInfo.processIdentifier
    static let randomGUID = UUID().uuidString

    static let patcherFullName = "Third Party Patcher"
    static let patcherVersion = "2.0.0"

    /// Exit code `patcher scan` returns when no label files are available (e.g. the
    /// Installomator download failed). EX_TEMPFAIL from sysexits.h — the scheduler
    /// treats it as "scan didn't happen" and retries on the next cycle.
    static let labelsUnavailableExitCode: Int32 = 75

    // MARK: - Binary paths

    #if DEBUG
    static let installPrefix = "/usr/local/bin/tpp_dev"
    #else
    static let installPrefix = "/usr/local/bin/tpp"
    #endif

    static let patcherBinaryURL    = URL(fileURLWithPath: "\(installPrefix)/patcher")
    static let schedulerBinaryURL  = URL(fileURLWithPath: "\(installPrefix)/patcherscheduler")
    static let reportBinaryURL     = URL(fileURLWithPath: "\(installPrefix)/patcherreport")
    static let patcherMenuAppURL             = URL(fileURLWithPath: "\(installPrefix)/PatcherMenu.app")
    static let availableSoftwareAppURL       = URL(fileURLWithPath: "/Applications/Available Software.app")
    static let availableSoftwareBundleID     = "com.gilburns.AvailableSoftware"

    static let patcherMenuLaunchAgentLabel = "com.gilburns.patcher.menu"
    static let patcherMenuLaunchAgentURL   = URL(fileURLWithPath: "/Library/LaunchAgents/com.gilburns.patcher.menu.plist")

    static let patcherNotifierAppURL           = URL(fileURLWithPath: "\(installPrefix)/PatcherNotifier.app")
    static let patcherNotifierLaunchAgentLabel = "com.gilburns.patcher.notifier"
    static let patcherNotifierLaunchAgentURL   = URL(fileURLWithPath: "/Library/LaunchAgents/com.gilburns.patcher.notifier.plist")

    static let patcherXPCServiceName = "com.gilburns.patcher.xpc"

    /// patcherscheduler's fixed timer cadence — shared so scheduling logic can reason
    /// about "next cycle" without duplicating the literal used to schedule the timer.
    static let schedulerCycleIntervalSeconds: TimeInterval = 600

    /// Shortest deferral an admin can configure through `DeferralTimerMenu` or
    /// `DeferralTimerDefault`. Shorter values re-prompt the user almost immediately,
    /// so they are discarded.
    static let minimumDeferralMinutes = 30

    /// `DeferralButtonDelaySeconds` is capped this many seconds short of
    /// `DeferralCountdownSeconds`, so the user always has time to defer.
    static let deferralButtonDelayMargin = 10

    static let applicationSupportURL: URL = {
        FileManager.default.urls(for: .libraryDirectory, in: .localDomainMask)
            .first?
            .appendingPathComponent("Application Support") ?? URL(fileURLWithPath: "/Library/Application Support")
    }()

    /// Base folder for all patcher data.
    /// When the environment variable PATCHER_DATA_DIR is set, that path is used
    /// instead — allowing tests to redirect all derived paths to a temp directory
    /// without requiring root access.
    static var patcherFolderURL: URL {
        if let override = ProcessInfo.processInfo.environment["PATCHER_DATA_DIR"] {
            return URL(fileURLWithPath: override)
        }
        return applicationSupportURL.appendingPathComponent("Patcher")
    }

    static let patcherCacheFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Cache")
    }()

    static let patcherConfigFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Config")
    }()

    /// The composed computer icon patcher's windows use when DialogIcon is unset.
    /// Created and owned by patcher (root); PatcherMenu and Available Software only read it.
    /// The version in the name is bumped whenever the composed design changes, so Macs
    /// holding an older render pick up the new one: patcher deletes older versions.
    static let composedDialogIconURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("dialog_icon_v2.png")
    }()

    /// Queue of user-facing notification events written by patcher (root) and
    /// delivered to Notification Center by PatcherNotifier (console user).
    static let patcherNotificationQueueFolderURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("Notifications")
    }()

    /// Responses to actionable notifications, written by patcherscheduler (relayed from
    /// PatcherNotifier over XPC) and consumed by the patcher process waiting on them.
    static let patcherNotificationResponseFolderURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("NotificationResponses")
    }()

    static let patcherDiscoveredFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Discovered")
    }()

    static let installomatorFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Installomator")
    }()

    static let installomatorMetadataFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Installomator-Metadata")
    }()

    static let installomatorLabelsFolderURL: URL = {
        installomatorFolderURL
            .appendingPathComponent("Labels")
    }()

    static let managedFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Managed")
    }()

    static let managedLabelsFolderURL: URL = {
        managedFolderURL
            .appendingPathComponent("Labels")
    }()

    static let managedIconsFolderURL: URL = {
        managedFolderURL
            .appendingPathComponent("Icons")
    }()

    static let managedMetadataFolderURL: URL = {
        managedFolderURL
            .appendingPathComponent("Metadata")
    }()

    static let patcherScannedFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Scanned")
    }()

    /// Rollback store (RollbackLabels): per-label installers kept for rolling back.
    /// Separate from Cache on purpose — see RollbackStore.
    static let rollbackFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Rollback")
    }()

    /// App removal (RemovalLabels): cached label identities, per-path state and history.
    static let removalFolderURL: URL = {
        patcherFolderURL
            .appendingPathComponent("Removal")
    }()

    static let removalIdentitiesFolderURL: URL = {
        removalFolderURL
            .appendingPathComponent("Identities")
    }()

    static let removalStateFileURL: URL = {
        removalFolderURL
            .appendingPathComponent("state.json")
    }()

    static let removalHistoryFileURL: URL = {
        removalFolderURL
            .appendingPathComponent("history.json")
    }()

    static let managedLabelsVersionFileURL: URL = {
        managedFolderURL
            .appendingPathComponent("Version.txt")
    }()

    static let patcherConfigFileURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("config.json")
    }()

    /// Cached copy of the duplicate label list (DuplicateLabelsURL), refreshed by patcher.
    static let duplicateLabelsCacheFileURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("duplicate_labels.json")
    }()

    /// The label files the last scan ran against (LabelManifest), for changed-labels scans.
    static let scanLabelManifestFileURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("scan_label_manifest.json")
    }()

    /// LabelValidation results: per label, the SHA-256 of the file checked and its problem.
    static let labelValidationFileURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("label_validation.json")
    }()

    /// Cached copy of Installomator-Tracker's label_status.json, refreshed by patcher.
    static let labelTrackerCacheFileURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("label_tracker.json")
    }()

    /// Accumulates stage/apply results between scheduled webhook notification sends.
    /// Cleared automatically after each successful sendReport run.
    static let webhookReportLogURL: URL = {
        patcherConfigFolderURL
            .appendingPathComponent("webhook_report.json")
    }()

    static let installomatorVersionFileURL: URL = {
        installomatorFolderURL
            .appendingPathComponent("Version.txt")
    }()

    /// What the last Installomator label download recorded: source, label fingerprint,
    /// time and the Installomator-Tracker fingerprint that prompted it.
    static let installomatorLabelsStateFileURL: URL = {
        installomatorFolderURL
            .appendingPathComponent("LabelsState.plist")
    }()
    
    static let patcherTempFolderURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("patcher_\(currentPid)_\((randomGUID)[(randomGUID).startIndex..<(randomGUID).index((randomGUID).startIndex, offsetBy: 8)])")
    
    static let csvFilePath = AppConstants.patcherTempFolderURL
        .appendingPathComponent("installomator_results.csv")

    
    static let processLabelZsh = """
#!/bin/zsh

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"
export LANG="en_US.UTF-8"

currentUser=$(scutil <<< "show State:/Users/ConsoleUser" | awk '/Name :/ { print $3 }')

################################
# FUNCTIONS FUNCTIONS FUNCTIONS
################################

# Unauthenticated api.github.com calls are capped at 60/hour per public IP,
# shared by every Mac behind the same NAT, which a full scan can exceed. When
# GH_TOKEN is set (from the GitHubToken preference), wrap curl so every
# api.github.com request - from downloadURLFromGit below or from a label's own
# curl call, since labels are eval'd in this shell - is authenticated. curl
# drops the Authorization header on redirects to other hosts, so the token
# isn't sent to release-asset CDNs.
#
# Labels rarely set their own curl timeouts, so default to a 10s connect /
# 30s total limit. curl uses the last value given, so a label that passes its
# own --connect-timeout or --max-time still wins.
#
# GitHub API rate limiting: when an api.github.com response says the limit is
# used up (HTTP 403/429 with x-ratelimit-remaining 0, or a retry-after), the
# reset time is recorded in $PATCHER_GITHUB_RATELIMIT_FILE as
# "<epoch> <token|anon>". Until then, api.github.com calls fail at once with
# exit 22 (what curl -f gives for an HTTP error) instead of spending a request,
# so downloadURLFromGit goes straight to its github.com release-page fallback,
# which the API limit doesn't cover. A recorded limit only applies to the same
# kind of caller: adding or dropping a token starts a different allowance.
# Every throttled or skipped call touches $PATCHER_GITHUB_THROTTLED_FILE so
# patcher knows this label's result may be incomplete and can retry it later.
gitHubAuthMode() {
    if [[ -n "${GH_TOKEN:-}" ]]; then echo token; else echo anon; fi
}

gitHubThrottled() {
    local file="${PATCHER_GITHUB_RATELIMIT_FILE:-}"
    [[ -n "$file" && -f "$file" ]] || return 1
    local reset mode
    read -r reset mode < "$file" 2>/dev/null || return 1
    [[ "$reset" == <-> && "$mode" == "$(gitHubAuthMode)" ]] || return 1
    (( reset > $(date +%s) ))
}

noteGitHubThrottled() {
    [[ -n "${PATCHER_GITHUB_THROTTLED_FILE:-}" ]] && : >> "$PATCHER_GITHUB_THROTTLED_FILE"
    return 0
}

recordGitHubRateLimit() { # $1 file holding the response headers (curl -D)
    [[ -s "$1" ]] || return 0
    local http_status remaining reset retry
    # Only the last header block counts when curl followed a redirect.
    read -r http_status remaining reset retry <<< "$(awk '
        { gsub(/\\r/, "") }
        tolower($1) ~ /^http/ { st = $2; rem = "-"; rst = "-"; ra = "-" }
        tolower($1) == "x-ratelimit-remaining:" { rem = $2 }
        tolower($1) == "x-ratelimit-reset:" { rst = $2 }
        tolower($1) == "retry-after:" { ra = $2 }
        END { printf "%s %s %s %s\\n", (st == "" ? "-" : st), rem, rst, ra }
    ' "$1")"
    [[ "$http_status" == 403 || "$http_status" == 429 ]] || return 0
    local until
    if [[ "$retry" == <-> ]]; then
        until=$(( $(date +%s) + retry ))
    elif [[ "$remaining" == 0 && "$reset" == <-> ]]; then
        until=$reset
    else
        return 0    # a 403 for some other reason (permissions, blocked repo)
    fi
    echo "$until $(gitHubAuthMode)" > "$PATCHER_GITHUB_RATELIMIT_FILE"
    noteGitHubThrottled
}

curl() {
    local -a defaults=(--connect-timeout 10 --max-time 30)
    if [[ "$*" != *api.github.com* ]]; then
        command curl "${defaults[@]}" "$@"
        return
    fi
    if gitHubThrottled; then
        noteGitHubThrottled
        return 22
    fi
    local -a auth=()
    [[ -n "${GH_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer $GH_TOKEN")
    if [[ -z "${PATCHER_GITHUB_RATELIMIT_FILE:-}" ]]; then
        command curl "${defaults[@]}" "${auth[@]}" "$@"
        return
    fi
    local headers rc
    headers=$(mktemp -t patcher-gh) || { command curl "${defaults[@]}" "${auth[@]}" "$@"; return; }
    # Our -D comes first, so a label that passes its own -D still gets it.
    command curl "${defaults[@]}" "${auth[@]}" -D "$headers" "$@"
    rc=$?
    recordGitHubRateLimit "$headers"
    rm -f "$headers"
    return $rc
}

downloadURLFromGit() { # $1 git user name, $2 git repo name
    gitusername=${1?:"no git user name"}
    gitreponame=${2?:"no git repo name"}

    if [[ $type == "pkgInDmg" ]]; then
        filetype="dmg"
    elif [[ $type == "pkgInZip" ]]; then
        filetype="zip"
    else
        filetype=$type
    fi

    if [ -n "$archiveName" ]; then
        downloadURL=$(curl -sfL "https://api.github.com/repos/$gitusername/$gitreponame/releases/latest" | awk -F '"' "/browser_download_url/ && /$archiveName\\"/ { print \\$4; exit }")
        if [[ "$(echo $downloadURL | grep -ioE "https.*$archiveName")" == "" ]]; then
            #downloadURL=https://github.com$(curl -sfL "https://github.com/$gitusername/$gitreponame/releases/latest" | tr '"' "\\n" | grep -i "^/.*\\/releases\\/download\\/.*$archiveName" | head -1)
            downloadURL="https://github.com$(curl -sfL "$(curl -sfL "https://github.com/$gitusername/$gitreponame/releases/latest" | tr '"' "\\n" | grep -i "expanded_assets" | head -1)" | tr '"' "\\n" | grep -i "^/.*\\/releases\\/download\\/.*$archiveName" | head -1)"
        fi
    else
        downloadURL=$(curl -sfL "https://api.github.com/repos/$gitusername/$gitreponame/releases/latest" | awk -F '"' "/browser_download_url/ && /$filetype\\"/ { print \\$4; exit }")
        if [[ "$(echo $downloadURL | grep -ioE "https.*.$filetype")" == "" ]]; then
            #downloadURL=https://github.com$(curl -sfL "https://github.com/$gitusername/$gitreponame/releases/latest" | tr '"' "\\n" | grep -i "^/.*\\/releases\\/download\\/.*\\.$filetype" | head -1)
            downloadURL="https://github.com$(curl -sfL "$(curl -sfL "https://github.com/$gitusername/$gitreponame/releases/latest" | tr '"' "\\n" | grep -i "expanded_assets" | head -1)" | tr '"' "\\n" | grep -i "^/.*\\/releases\\/download\\/.*\\.$filetype" | head -1)"
        fi
    fi
    if [ -z "$downloadURL" ]; then
        cleanupAndExit 14 "could not retrieve download URL for $gitusername/$gitreponame" ERROR
    else
        echo "$downloadURL"
        return 0
    fi
}


versionFromGit() {
    gitusername=${1?:"no git user name"}
    gitreponame=${2?:"no git repo name"}

    appNewVersion=$(curl -sLI "https://github.com/$gitusername/$gitreponame/releases/latest" | grep -i "^location" | tr "/" "\\n" | tail -1 | sed 's/[^0-9\\.]//g')
    if [ -z "$appNewVersion" ]; then
        printlog "could not retrieve version number for $gitusername/$gitreponame" WARN
        appNewVersion=""
    else
        echo "$appNewVersion"
        return 0
    fi
}


xpath() {
    if [[ $(sw_vers -buildVersion) > "20A" ]]; then
        /usr/bin/xpath -q -e $@
    else
        /usr/bin/xpath -q $@
    fi
}


getJSONValue() {
    printf '%s' "$1" | /usr/bin/osascript -l 'JavaScript' \
        -e "let json = $.NSString.alloc.initWithDataEncoding($.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile$(/usr/bin/uname -r | /usr/bin/awk -F '.' '($1 > 18) { print "AndReturnError(ObjC.wrap())" }'), $.NSUTF8StringEncoding)" \
        -e 'if ($.NSFileManager.defaultManager.fileExistsAtPath(json)) json = $.NSString.stringWithContentsOfFileEncodingError(json, $.NSUTF8StringEncoding, ObjC.wrap())' \
        -e "const value = JSON.parse(json.js)$([ -n "${2%%[.[]*}" ] && echo '.')$2" \
        -e 'if (typeof value === "object") { JSON.stringify(value, null, 4) } else { value }'
}


printlog() { :; }

# Installomator's runAsUser, verbatim. Labels use it to read the console
# user's settings (e.g. AppleLanguages in the *_intl and language pack labels).
# Without it the call fails, the value comes back empty, and
# libreofficelanguagepackintl loops forever trying shorter locale names.
runAsUser() {
    if [[ $currentUser != "loginwindow" ]]; then
        uid=$(id -u "$currentUser")
        launchctl asuser $uid sudo -u $currentUser "$@"
    fi
}

# Installomator's cleanupAndExit, reduced to what applies while a label is
# evaluated: log and exit. Its unmount, temp-folder, reopen and dialog steps
# only matter during an install. Labels call it to stop deliberately (e.g.
# nothing to install for this OS or language); exiting means no JSON output,
# so the label is not processed further.
cleanupAndExit() { # $1 exit code, $2 message, $3 log level
    printlog "$2" "$3"
    exit "${1:-1}"
}

################################
# MAIN  MAIN  MAIN  MAIN  MAIN
################################

if [[ -z "$1" ]]; then
    echo "Label file path required"
    exit 1
fi

fullPathToLabel="$1"

# Ensure the label file exists
if [[ ! -f "$fullPathToLabel" ]]; then
    echo "Label file does not exist: $fullPathToLabel"
    exit 1
fi

# get current user
currentUser=$(scutil <<< "show State:/Users/ConsoleUser" | awk '/Name :/ { print $3 }')

# Get the label from the full path for the eval
label=$fullPathToLabel:t:r

# Surpress helper tools from running when labels are evaluated
INSTALL="force"

# Set up as Installomator does in fragments/arguments.sh. Labels branch on
# installedOSversion (e.g. macports picks its per-OS pkg, amadeuspro2 refuses
# macOS 13+) and call the is-at-least zsh helper for OS checks.
autoload is-at-least
installedOSversion=$(sw_vers -productVersion)

# Set default key used for app version check
# some labels will override this.
versionKey="CFBundleShortVersionString"

# Read contents of the label into variable
labelFile=$(/bin/cat "${fullPathToLabel}")

# Load all values in label into respective variables. $(cat) drops the file's
# trailing newline, so "; esac" goes on its own line: a last line that is a comment
# would otherwise swallow it. (LabelValidation.evalText builds the same text.)
eval 'case "$label" in '"$labelFile"'
; esac' >/dev/null 2>&1

# If appCustomVersion is a function, call it to resolve the installed version.
# A non-empty result means the item is installed; blank or failed means not installed.
resolvedCustomVersion=""
if typeset -f appCustomVersion > /dev/null 2>&1; then
    resolvedCustomVersion=$(appCustomVersion 2>/dev/null) || resolvedCustomVersion=""
fi

# Some appCustomVersion functions still produce output when the app is missing
# (e.g. "." from string concatenation, "0" as a fallback, or a tool's error text
# on stdout). Discard those so the normal not-installed handling applies.
# This is deliberately a denylist: versions containing text are legitimate.
isBogusInstalledVersion() {
    local v="$1"
    # empty or whitespace only
    [[ -z "${v//[[:space:]]/}" ]] && return 0
    # nothing but zeros and separators, e.g. "0", ".", "0.0.0", "-"
    [[ -z "${v//[0._[:space:]-]/}" ]] && return 0
    # error text a tool wrote to stdout
    case "${v:l}" in
        *"does not exist"*|*"doesn't exist"*|*"will create"*|*"no such file"*|*"domain/default pair"*|*"could not"*|*"not found"*) return 0 ;;
    esac
    return 1
}
if [[ -n "$resolvedCustomVersion" ]] && isBogusInstalledVersion "$resolvedCustomVersion"; then
    resolvedCustomVersion=""
fi

# Labels that scrape HTTP headers (curl -I | grep location | cut ...) keep the
# header's trailing CR, e.g. appNewVersion="4.5\\r". Strip it from the values.
appNewVersion="${appNewVersion//$'\\r'/}"
downloadURL="${downloadURL//$'\\r'/}"

# A label whose version scrape is broken can leave multiple lines or leftover
# URL/query-string text in appNewVersion (e.g. "9.19.0" followed by a signed
# release-asset URL). Blank it so the label is handled as unknown-version
# instead of reporting garbage as a version.
if [[ "$appNewVersion" =~ $'\\n|://|[?&=]' ]]; then
    appNewVersion=""
fi

timeStamp=$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")

# Serialize blockingProcesses array as newline-separated string so each element
# is preserved as a distinct entry (zsh "$arrayVar" collapses all elements into one scalar)
blockingProcessesSerialized="${(j:\n:)blockingProcesses}"

# convert variable to json to pass back to Swift code
json_output=$(osascript -l JavaScript -e "
function run(argv) {
    return JSON.stringify({
        appCustomVersion: argv[0],
        appName: argv[1],
        appNewVersion: argv[2],
        archiveName: argv[3],
        blockingProcesses: argv[4].split('\\n').filter(function(s) { return s !== ''; }),
        CLIInstaller: argv[5],
        CLIArguments: argv[6],
        curlOptions: argv[7],
        downloadURL: argv[8],
        expectedTeamID: argv[9],
        installerTool: argv[10],
        label: argv[11],
        name: argv[12],
        packageID: argv[13],
        pkgName: argv[14],
        targetDir: argv[15],
        timeStamp: argv[16],
        type: argv[17],
        updateTool: argv[18],
        updateToolArguments: argv[19],
        updateToolRunAsCurrentUser: argv[20],
        versionKey: argv[21]
    });
}
" "$resolvedCustomVersion" "$appName" "$appNewVersion" "$archiveName" "$blockingProcessesSerialized" "$CLIInstaller" "$CLIArguments" "$curlOptions" "$downloadURL" "$expectedTeamID" "$installerTool" "$label" "$name" "$packageID" "$pkgName" "$targetDir" "$timeStamp" "$type" "$updateTool" "$updateToolArguments" "$updateToolRunAsCurrentUser" "$versionKey" )


# Check if JXA returned an error
if [[ "$json_output" == ERROR* ]]; then
    echo "JXA JSON error: $json_output"
    exit 1
fi

# Output JSON. Use printf, not echo: zsh's echo interprets backslash escapes,
# turning JSON's escaped "\\n", "\\r", "\\\\" etc. back into raw characters and
# producing invalid JSON.
printf '%s\\n' "$json_output" | LC_ALL=C.UTF-8 tr -d '\r'
"""

    /// Runs only a label's appCustomVersion function, for a scan that takes the label's
    /// other values from Installomator-Tracker instead of running the whole label.
    ///
    /// Argument: the label file. Environment: PATCHER_TRACKER_BODY, the function body the
    /// tracker recorded; PATCHER_LABEL_KEYS, the label variables passed as
    /// PATCHER_LABEL_<variable>. Prints the installed version (empty when not installed).
    ///
    /// The function comes from the local label file, never from the tracker's data, and
    /// runs only if zsh reads it the same as the tracker's copy. Exit statuses: 2 no label
    /// file, 3 no single appCustomVersion definition, 4 the definition could not be read,
    /// 5 it differs from the tracker's copy.
    static let customVersionZsh = #"""
#!/bin/zsh

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"
export LANG="en_US.UTF-8"
exec 2>/dev/null

printlog() { :; }

# Installomator's runAsUser and a reduced cleanupAndExit, as in process_label.sh.
runAsUser() {
    if [[ $currentUser != "loginwindow" ]]; then
        uid=$(id -u "$currentUser")
        launchctl asuser $uid sudo -u $currentUser "$@"
    fi
}
cleanupAndExit() { exit "${1:-1}"; }

labelFile="$1"
[[ -f "$labelFile" ]] || exit 2
expectedBody="$PATCHER_TRACKER_BODY"
unset PATCHER_TRACKER_BODY

# Find the one appCustomVersion definition in the label file.
content=$(<"$labelFile")
rest="${content#*appCustomVersion\(\)}"
[[ "$rest" != "$content" ]] || exit 3
[[ "${rest#*appCustomVersion\(\)}" == "$rest" ]] || exit 3
[[ "${rest#"${rest%%[![:space:]]*}"}" == "{"* ]] || exit 4

# The definition ends at the first closing brace where it parses as a whole. Defining
# the function doesn't run it; an eval that fails to parse runs nothing.
unfunction appCustomVersion 2>/dev/null
for (( i = 1; i <= ${#rest}; i++ )); do
    [[ "${rest[i]}" == "}" ]] || continue
    if eval "appCustomVersion()${rest[1,i]}" && (( $+functions[appCustomVersion] )); then
        break
    fi
done
(( $+functions[appCustomVersion] )) || exit 4
[[ "$functions[appCustomVersion]" == "$expectedBody" ]] || exit 5

# Set up as process_label.sh does, with the label's variables as the tracker resolved them.
currentUser=$(scutil <<< "show State:/Users/ConsoleUser" | awk '/Name :/ { print $3 }')
autoload is-at-least
installedOSversion=$(sw_vers -productVersion)
label=$labelFile:t:r
INSTALL="force"
for key in ${=PATCHER_LABEL_KEYS}; do
    variable="PATCHER_LABEL_$key"
    typeset -g -- "$key=${(P)variable}"
    unset -- "$variable"
done
blockingProcesses=( ${(f)blockingProcesses} )

resolvedCustomVersion=$(appCustomVersion) || resolvedCustomVersion=""
printf '%s' "$resolvedCustomVersion"
exit 0
"""#

    // MARK: - Ingnored Label Types

    static let googleDriveLabels: String = "googledrive googledrivebackupandsync"

    static let googleChromeLabels: String = "googlechrome googlechromeenterprise googlechromepkg"

    static let microsoftSuiteLabels: String = "microsoft365copilot microsoftautoupdate microsoftcompanyportal microsoftdefender microsoftexcel microsoftoffice365 microsoftofficebusinesspro microsoftonedrive-deferred microsoftonedrive-rollingout microsoftonedrive-rollingoutdeferred microsoftonedrive microsoftonedrivesuinsiders microsoftonedrivesuprod microsoftonenote microsoftoutlook microsoftpowerpoint microsoftremotehelp microsoftsharepointplugin microsoftskypeforbusiness microsoftteams-rollingout microsoftteams microsoftteamsnew microsoftwindowsapp microsoftword"

    static let microsoftEdgeLabels: String = "microsoftedge microsoftedgebeta microsoftedgedev"

}
