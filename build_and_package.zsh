#!/bin/zsh
#
#  build_and_package.zsh
#
#  Builds the three patcher CLI tools, the PatcherMenu and PatcherNotifier app
#  bundles, and the Available Software app bundle, signs them, assembles a distribution pkg with
#  the LaunchDaemon plist, signs and notarizes the pkg, then staples the ticket.
#
#  Requirements:
#    - Xcode command-line tools installed
#    - Signing identities present in the login keychain
#    - Notarization credentials stored via:
#        xcrun notarytool store-credentials "apple-notary-profile" \
#            --apple-id <you@example.com> --team-id G4MQ57TVLE
#

set -euo pipefail

# ── Signing identities and notarization profile ───────────────────────────────

APP_SIGN_ID="Developer ID Application: Gil Burns (G4MQ57TVLE)"
INSTALLER_SIGN_ID="Developer ID Installer: Gil Burns (G4MQ57TVLE)"
NOTARY_PROFILE="apple-notary-profile"

# ── Derived paths (all relative to this script's directory) ───────────────────

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="$SCRIPT_DIR"
XCODEPROJ="$PROJECT_DIR/Third Party Patcher.xcodeproj"
BUILD_DIR="$PROJECT_DIR/build_output"
DERIVED_DATA="$BUILD_DIR/DerivedData"
RELEASE_DIR="$DERIVED_DATA/Build/Products/Release"
PAYLOAD_DIR="$BUILD_DIR/payload"
SCRIPTS_DIR="$BUILD_DIR/scripts"
RESOURCES_DIR="$BUILD_DIR/resources"
LICENSE_SRC="$PROJECT_DIR/LICENSE"

PKG_ID="com.gilburns.patcher"
MIN_MACOS="15.0"   # keep in step with MACOSX_DEPLOYMENT_TARGET in the Xcode project
COMPONENT_PKG_NAME="patcher-component.pkg"
COMPONENT_PKG="$BUILD_DIR/$COMPONENT_PKG_NAME"
DISTRIBUTION_XML="$BUILD_DIR/distribution.xml"

LAUNCHDAEMON_LABEL="com.gilburns.patcher.scheduler"
LAUNCHDAEMON_SRC="$PROJECT_DIR/LaunchDaemon/${LAUNCHDAEMON_LABEL}.plist"
UNINSTALLER_SRC="$PROJECT_DIR/Uninstaller/tpp-uninstall.zsh"
UNINSTALLER_NAME="tpp-uninstall"
INSTALL_BIN_DIR="/usr/local/bin/tpp"
APPLICATIONS_DIR="/Applications"
LAUNCHDAEMON_DIR="/Library/LaunchDaemons"

SCHEMES=(patcher patcherscheduler patcherreport)

# ── Extract version from Constants.swift ─────────────────────────────────────

VERSION=$(grep 'patcherVersion' "$PROJECT_DIR/Shared/Constants.swift" \
    | grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' | tr -d '"')
if [[ -z "$VERSION" ]]; then
    print "❌  Could not extract version from Constants.swift" >&2
    exit 1
fi

PKG_OUTPUT="$BUILD_DIR/Third_Party_Patcher-${VERSION}.pkg"

# ── Preflight checks ──────────────────────────────────────────────────────────

print "🔍 Checking prerequisites..."

if ! security find-identity -v -p codesigning | grep -qF "$APP_SIGN_ID"; then
    print "❌  App signing identity not found in keychain: $APP_SIGN_ID" >&2
    exit 1
fi

if ! security find-identity -v | grep -qF "$INSTALLER_SIGN_ID"; then
    print "❌  Installer signing identity not found in keychain: $INSTALLER_SIGN_ID" >&2
    exit 1
fi

if [[ ! -f "$LAUNCHDAEMON_SRC" ]]; then
    print "❌  LaunchDaemon plist not found: $LAUNCHDAEMON_SRC" >&2
    exit 1
fi

if [[ ! -f "$UNINSTALLER_SRC" ]]; then
    print "❌  Uninstaller script not found: $UNINSTALLER_SRC" >&2
    exit 1
fi

if [[ ! -f "$LICENSE_SRC" ]]; then
    print "❌  License file not found: $LICENSE_SRC" >&2
    exit 1
fi

zsh -n "$UNINSTALLER_SRC" || {
    print "❌  Uninstaller script has a syntax error: $UNINSTALLER_SRC" >&2
    exit 1
}

print "✅  Prerequisites satisfied — building v${VERSION}"

# ── Clean build directory ─────────────────────────────────────────────────────

rm -rf "$BUILD_DIR"
mkdir -p "$DERIVED_DATA" "$SCRIPTS_DIR" "$RESOURCES_DIR"

# ── Build each tool ───────────────────────────────────────────────────────────
#
#  Code signing is disabled here; we sign the binaries ourselves below so we
#  have full control over the codesign flags (hardened runtime, timestamp).

for SCHEME in "${SCHEMES[@]}"; do
    print ""
    print "🔨 Building $SCHEME..."
    LOG="$BUILD_DIR/build_${SCHEME}.log"

    xcodebuild \
        -project    "$XCODEPROJ" \
        -scheme     "$SCHEME" \
        -configuration Release \
        -derivedDataPath "$DERIVED_DATA" \
        ARCHS="arm64 x86_64" \
        ONLY_ACTIVE_ARCH=NO \
        CODE_SIGN_IDENTITY="" \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGNING_ALLOWED=NO \
        build > "$LOG" 2>&1 || {
            print "❌  Build failed for $SCHEME — see $LOG" >&2
            tail -20 "$LOG" >&2
            exit 1
        }

    [[ -f "$RELEASE_DIR/$SCHEME" ]] || {
        print "❌  Expected binary not found: $RELEASE_DIR/$SCHEME" >&2
        exit 1
    }

    print "✅  $SCHEME built"
done

# ── Build PatcherMenu app bundle ──────────────────────────────────────────────

print ""
print "🔨 Building PatcherMenu..."
LOG="$BUILD_DIR/build_PatcherMenu.log"

xcodebuild \
    -project    "$XCODEPROJ" \
    -scheme     "PatcherMenu" \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build > "$LOG" 2>&1 || {
        print "❌  Build failed for PatcherMenu — see $LOG" >&2
        tail -20 "$LOG" >&2
        exit 1
    }

[[ -d "$RELEASE_DIR/PatcherMenu.app" ]] || {
    print "❌  Expected app bundle not found: $RELEASE_DIR/PatcherMenu.app" >&2
    exit 1
}

print "✅  PatcherMenu built"

# ── Build PatcherNotifier app bundle ─────────────────────────────────────────

print ""
print "🔨 Building PatcherNotifier..."
LOG="$BUILD_DIR/build_PatcherNotifier.log"

xcodebuild \
    -project    "$XCODEPROJ" \
    -scheme     "PatcherNotifier" \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build > "$LOG" 2>&1 || {
        print "❌  Build failed for PatcherNotifier — see $LOG" >&2
        tail -20 "$LOG" >&2
        exit 1
    }

[[ -d "$RELEASE_DIR/PatcherNotifier.app" ]] || {
    print "❌  Expected app bundle not found: $RELEASE_DIR/PatcherNotifier.app" >&2
    exit 1
}

print "✅  PatcherNotifier built"

# ── Build Available Software app bundle ──────────────────────────────────────

print ""
print "🔨 Building Available Software..."
LOG="$BUILD_DIR/build_AvailableSoftware.log"

xcodebuild \
    -project    "$XCODEPROJ" \
    -scheme     "Available Software" \
    -configuration Release \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build > "$LOG" 2>&1 || {
        print "❌  Build failed for Available Software — see $LOG" >&2
        tail -20 "$LOG" >&2
        exit 1
    }

[[ -d "$RELEASE_DIR/Available Software.app" ]] || {
    print "❌  Expected app bundle not found: $RELEASE_DIR/Available Software.app" >&2
    exit 1
}

print "✅  Available Software built"

# ── Sign binaries ─────────────────────────────────────────────────────────────
#
#  --options runtime  enables hardened runtime (required for notarization)
#  --timestamp        embeds a secure timestamp (required for notarization)
#  --force            replaces any existing ad-hoc signature from the build

print ""
print "✍️  Signing binaries..."

for SCHEME in "${SCHEMES[@]}"; do
    BINARY="$RELEASE_DIR/$SCHEME"
    codesign \
        --sign "$APP_SIGN_ID" \
        --options runtime \
        --timestamp \
        --force \
        "$BINARY"
    codesign --verify --strict --verbose=1 "$BINARY" 2>&1 \
        | grep -v "^$" || true
    print "✅  Signed $SCHEME"
done

# Sign PatcherMenu.app — binary first (inside-out), then the bundle seal
print ""
print "✍️  Signing PatcherMenu.app..."
APP_BUNDLE="$RELEASE_DIR/PatcherMenu.app"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$APP_BUNDLE/Contents/MacOS/PatcherMenu"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$APP_BUNDLE"

codesign --verify --strict --verbose=1 "$APP_BUNDLE" 2>&1 \
    | grep -v "^$" || true
print "✅  Signed PatcherMenu.app"

# Sign PatcherNotifier.app — binary first (inside-out), then the bundle seal
print ""
print "✍️  Signing PatcherNotifier.app..."
NOTIFIER_BUNDLE="$RELEASE_DIR/PatcherNotifier.app"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$NOTIFIER_BUNDLE/Contents/MacOS/PatcherNotifier"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$NOTIFIER_BUNDLE"

codesign --verify --strict --verbose=1 "$NOTIFIER_BUNDLE" 2>&1 \
    | grep -v "^$" || true
print "✅  Signed PatcherNotifier.app"

# Sign Available Software.app — binary first (inside-out), then the bundle seal
print ""
print "✍️  Signing Available Software.app..."
AS_BUNDLE="$RELEASE_DIR/Available Software.app"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$AS_BUNDLE/Contents/MacOS/Available Software"

codesign \
    --sign "$APP_SIGN_ID" \
    --options runtime \
    --timestamp \
    --force \
    "$AS_BUNDLE"

codesign --verify --strict --verbose=1 "$AS_BUNDLE" 2>&1 \
    | grep -v "^$" || true
print "✅  Signed Available Software.app"

# ── Assemble pkg payload ──────────────────────────────────────────────────────

print ""
print "📁 Assembling package payload..."

mkdir -p "$PAYLOAD_DIR${INSTALL_BIN_DIR}"
mkdir -p "$PAYLOAD_DIR${APPLICATIONS_DIR}"
mkdir -p "$PAYLOAD_DIR${LAUNCHDAEMON_DIR}"

for SCHEME in "${SCHEMES[@]}"; do
    install -m 0755 "$RELEASE_DIR/$SCHEME" "$PAYLOAD_DIR${INSTALL_BIN_DIR}/$SCHEME"
done

# Uninstaller script — kept in step with the preinstall below (both stop the same jobs)
install -m 0755 "$UNINSTALLER_SRC" "$PAYLOAD_DIR${INSTALL_BIN_DIR}/${UNINSTALLER_NAME}"

# ditto preserves bundle structure, extended attributes, and resource forks
ditto "$RELEASE_DIR/PatcherMenu.app"         "$PAYLOAD_DIR${INSTALL_BIN_DIR}/PatcherMenu.app"
ditto "$RELEASE_DIR/PatcherNotifier.app"     "$PAYLOAD_DIR${INSTALL_BIN_DIR}/PatcherNotifier.app"
ditto "$RELEASE_DIR/Available Software.app"  "$PAYLOAD_DIR${APPLICATIONS_DIR}/Available Software.app"

install -m 0644 "$LAUNCHDAEMON_SRC" "$PAYLOAD_DIR${LAUNCHDAEMON_DIR}/${LAUNCHDAEMON_LABEL}.plist"

# ── Pre/postinstall scripts ───────────────────────────────────────────────────
#
#  preinstall:  unloads the scheduler and the per-user agents, and quits
#               Available Software, before binaries are replaced (safe upgrade).
#               Uninstaller/tpp-uninstall.zsh stops the same things: keep the
#               two in step when a job, agent or app is added.
#  postinstall: loads the scheduler and the per-user agents after the new files
#               are in place
#
#  Per-user agents are handled for every GUI session, not just the console user:
#  with Fast User Switching, users in background sessions have them loaded too.

cat > "$SCRIPTS_DIR/preinstall" << 'PREINSTALL'
#!/bin/zsh
# UIDs of every logged-in GUI session (console plus Fast User Switching sessions).
# Each GUI session has its own loginwindow running as that user; at the login
# window it runs as root, which is excluded.
gui_session_uids() {
    /bin/ps -axo uid=,comm= | /usr/bin/awk '$1 != 0 && $2 ~ /loginwindow$/ { print $1 }' | /usr/bin/sort -un
}

# Unload the scheduler if it is currently running (handles upgrades).
/bin/launchctl bootout system/com.gilburns.patcher.scheduler 2>/dev/null

# Unload the PatcherMenu and PatcherNotifier LaunchAgents in every GUI session.
for SESSION_UID in $(gui_session_uids); do
    for AGENT_LABEL in com.gilburns.patcher.menu com.gilburns.patcher.notifier; do
        /bin/launchctl print "gui/${SESSION_UID}/${AGENT_LABEL}" >/dev/null 2>&1 || continue
        /bin/launchctl bootout "gui/${SESSION_UID}/${AGENT_LABEL}" 2>/dev/null
    done
done

# Quit Available Software in every session so its bundle isn't replaced underneath it.
# SIGTERM first; force-kill anything still running after a few seconds.
if /usr/bin/pgrep -x "Available Software" >/dev/null 2>&1; then
    /usr/bin/pkill -TERM -x "Available Software" 2>/dev/null
    for _ in {1..10}; do
        /usr/bin/pgrep -x "Available Software" >/dev/null 2>&1 || break
        sleep 0.5
    done
    /usr/bin/pkill -KILL -x "Available Software" 2>/dev/null
fi

exit 0
PREINSTALL

cat > "$SCRIPTS_DIR/postinstall" << 'POSTINSTALL'
#!/bin/zsh
# UIDs of every logged-in GUI session (see preinstall).
gui_session_uids() {
    /bin/ps -axo uid=,comm= | /usr/bin/awk '$1 != 0 && $2 ~ /loginwindow$/ { print $1 }' | /usr/bin/sort -un
}

# Create the log folder before the daemon loads. Otherwise launchd creates it
# (root-only, 0700) for StandardErrorPath, and standard users can't open it in Finder.
/bin/mkdir -p /Library/Logs/Patcher
/usr/sbin/chown root:wheel /Library/Logs/Patcher
/bin/chmod 755 /Library/Logs/Patcher

sleep 10
# Load (or reload) the scheduler daemon.
/bin/launchctl bootstrap system /Library/LaunchDaemons/com.gilburns.patcher.scheduler.plist

# Load the PatcherMenu and PatcherNotifier LaunchAgents in every GUI session.
for SESSION_UID in $(gui_session_uids); do
    for AGENT_PLIST in /Library/LaunchAgents/com.gilburns.patcher.menu.plist \
                       /Library/LaunchAgents/com.gilburns.patcher.notifier.plist; do
        [[ -f "$AGENT_PLIST" ]] || continue
        /bin/launchctl bootstrap "gui/${SESSION_UID}" "$AGENT_PLIST" 2>/dev/null
    done
done

# Register Available Software with Launch Services in every GUI session so tpp://
# links open it right away. The database is per user, so run it as each user.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ -x "$LSREGISTER" && -d "/Applications/Available Software.app" ]]; then
    for SESSION_UID in $(gui_session_uids); do
        /bin/launchctl asuser "$SESSION_UID" /usr/bin/sudo -u "#${SESSION_UID}" \
            "$LSREGISTER" -f "/Applications/Available Software.app" 2>/dev/null
    done
fi

exit 0
POSTINSTALL

chmod +x "$SCRIPTS_DIR/preinstall" "$SCRIPTS_DIR/postinstall"

# ── Installer resources ───────────────────────────────────────────────────────
#
#  Shown by Installer.app as the Read Me and License steps. Command-line and MDM
#  installs don't display them.

print ""
print "📄 Creating installer resources..."

install -m 0644 "$LICENSE_SRC" "$RESOURCES_DIR/license.txt"

cat > "$RESOURCES_DIR/readme.txt" << README
Third Party Patcher ${VERSION}

Third Party Patcher (TPP) keeps third-party Mac apps up to date. It finds the apps installed on this Mac, checks for new versions, downloads updates in the background and installs them, asking the user first when an app needs to quit. Updates are driven by Installomator labels, and IT administrators can manage all settings with MDM.

WHAT THIS PACKAGE INSTALLS

${INSTALL_BIN_DIR}
  - patcher: finds, downloads and installs updates
  - patcherscheduler: runs each patching phase on schedule
  - patcherreport: reports patching status and history
  - PatcherMenu.app: optional menu bar app showing update status
  - PatcherNotifier.app: shows notifications to users
  - ${UNINSTALLER_NAME}: removes Third Party Patcher

${APPLICATIONS_DIR}
  - Available Software.app: self-service catalog and update status

${LAUNCHDAEMON_DIR}
  - ${LAUNCHDAEMON_LABEL}.plist: starts the scheduler in the background

The scheduler starts when installation finishes. If Available Software is open, it is closed during installation.

TO UNINSTALL

Run this command in Terminal:

sudo ${INSTALL_BIN_DIR}/${UNINSTALLER_NAME}

MORE INFORMATION

https://thirdpartypatcher.org
README

# ── Build component pkg ───────────────────────────────────────────────────────
#
#  Left unsigned: it is only an input to productbuild, which signs the final pkg.

print ""
print "📦 Building component pkg..."

# Create the component plist
pkgbuild --analyze --root "$PAYLOAD_DIR" "$BUILD_DIR/patcher-component.plist"

# Change BundleIsRelocatable to false
plutil -replace BundleIsRelocatable -bool NO "$BUILD_DIR/patcher-component.plist"


pkgbuild \
    --root           "$PAYLOAD_DIR" \
    --scripts        "$SCRIPTS_DIR" \
    --identifier     "$PKG_ID" \
    --version        "$VERSION" \
    --install-location "/" \
    --component-plist "$BUILD_DIR/patcher-component.plist" \
    "$COMPONENT_PKG"

print "✅  Component pkg built"

# ── Build and sign distribution pkg ───────────────────────────────────────────
#
#  The distribution file is what makes Installer show the resources; passing
#  --resources alone only embeds them.
#  hostArchitectures lists arm64 so Apple silicon Macs don't ask for Rosetta.
#  allowed-os-versions blocks the install on macOS older than the apps support.
#  The pkg-ref id must stay equal to the component's identifier: SelfUpdater
#  looks for it to recognize Third Party Patcher's own pkg.

print ""
print "📦 Building and signing distribution pkg..."

cat > "$DISTRIBUTION_XML" << DISTRIBUTION
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Third Party Patcher</title>
    <readme file="readme.txt" mime-type="text/plain"/>
    <license file="license.txt" mime-type="text/plain"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="${MIN_MACOS}"/>
        </allowed-os-versions>
    </volume-check>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <choices-outline>
        <line choice="default">
            <line choice="${PKG_ID}"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="${PKG_ID}" visible="false">
        <pkg-ref id="${PKG_ID}"/>
    </choice>
    <pkg-ref id="${PKG_ID}" version="${VERSION}" onConclusion="none">${COMPONENT_PKG_NAME}</pkg-ref>
</installer-gui-script>
DISTRIBUTION

productbuild \
    --distribution   "$DISTRIBUTION_XML" \
    --resources      "$RESOURCES_DIR" \
    --package-path   "$BUILD_DIR" \
    --identifier     "$PKG_ID" \
    --version        "$VERSION" \
    --sign           "$INSTALLER_SIGN_ID" \
    --timestamp \
    "$PKG_OUTPUT"

print "✅  Signed pkg: $PKG_OUTPUT"

# ── Notarize pkg ──────────────────────────────────────────────────────────────
#
#  --wait polls until Apple returns a result (typically 1–3 minutes).
#  The command exits non-zero if notarization is rejected, which will
#  abort the script via set -e so the staple step is never reached.

print ""
print "🚀 Submitting pkg for notarization (this may take a few minutes)..."

xcrun notarytool submit \
    "$PKG_OUTPUT" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

# ── Staple notarization ticket ────────────────────────────────────────────────

print ""
print "📎 Stapling notarization ticket..."
xcrun stapler staple "$PKG_OUTPUT"

# ── Done ──────────────────────────────────────────────────────────────────────

print ""
print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
print "✅  Build complete"
print "    Version : $VERSION"
print "    Package : $PKG_OUTPUT"
print "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
