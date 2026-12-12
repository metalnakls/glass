#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${1:-debug}"
INSTALL_DIR="/Applications/Glass.app"
BACKUP_ROOT="$ROOT_DIR/.app-backups"
BACKUP_APP="$BACKUP_ROOT/Glass.app.backup"
SIGN_IDENTITY_FILE="$ROOT_DIR/.signing-identity"
SIGN_IDENTITY="${GLASS_CODESIGN_IDENTITY:-}"
INSTALL_BACKUP=""
INSTALL_STARTED=0
BACKUP_STAGE_DIR=""

case "$CONFIGURATION" in
    debug|release) ;;
    cleanup-backups)
        if [[ -d "$BACKUP_ROOT" ]]; then
            find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -name 'Glass.app.backup*' -exec rm -rf -- {} +
            find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -name '.glass-backup.*' -exec rm -rf -- {} +
        fi
        exit 0
        ;;
    *)
        echo "usage: $0 [debug|release|cleanup-backups]" >&2
        exit 64
        ;;
esac

python3 "$ROOT_DIR/Scripts/check-motion-policy.py"
python3 "$ROOT_DIR/Scripts/check-regressions.py" "$CONFIGURATION"

# Remembers the chosen identity in .signing-identity so later builds do not ask
# again. The file is machine-local and gitignored.
remember_sign_identity() {
    if [ -w "$ROOT_DIR" ]; then
        printf '%s\n' "$SIGN_IDENTITY" > "$SIGN_IDENTITY_FILE"
    fi
}

# Asks which Apple Development identity to use the first time, then reuses the
# remembered one. Re-asks only when that identity is no longer usable.
choose_sign_identity() {
    local available="$1"
    local candidates=()
    local line sha name choice index

    while IFS= read -r line; do
        if [[ "$line" == *"Apple Development"* ]]; then
            sha="$(grep -Eo '[0-9A-F]{40}' <<< "$line" || true)"
            if [ -n "$sha" ]; then candidates+=("$sha"); fi
        fi
    done <<< "$available"

    if [ "${#candidates[@]}" -eq 0 ]; then
        echo "No Apple Development signing identity was found in the signing keychain." >&2
        echo "Open Xcode > Settings > Accounts to add one, then run this again." >&2
        exit 65
    fi

    if [ "${#candidates[@]}" -eq 1 ]; then
        SIGN_IDENTITY="${candidates[0]}"
        remember_sign_identity
        return 0
    fi

    printf 'Choose the Apple Development identity to sign with:\n' >&2
    index=1
    for sha in "${candidates[@]}"; do
        name="$(grep -F "$sha" <<< "$available" | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-F]{40}[[:space:]]+"(.*)"[[:space:]]*$/\1/')"
        printf '  %d) %s  %s\n' "$index" "$sha" "$name" >&2
        index=$((index + 1))
    done
    printf 'Selection [1]: ' >&2

    if [ ! -r /dev/tty ]; then
        printf '\nCannot ask which identity to use without an interactive terminal.\n' >&2
        printf 'Re-run this from a terminal, or set GLASS_CODESIGN_IDENTITY to the SHA-1 you want.\n' >&2
        exit 65
    fi

    read -r choice </dev/tty || choice=""
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#candidates[@]}" ]; then
        printf '\nInvalid selection. Set GLASS_CODESIGN_IDENTITY to the SHA-1 you want.\n' >&2
        exit 65
    fi

    SIGN_IDENTITY="${candidates[$((choice - 1))]}"
    remember_sign_identity
}

resolve_sign_identity() {
    local available="$1"
    local remembered

    if [ -n "$SIGN_IDENTITY" ]; then
        return 0
    fi

    if [ -f "$SIGN_IDENTITY_FILE" ]; then
        remembered="$(tr -d '[:space:]' < "$SIGN_IDENTITY_FILE")"
        if [ -n "$remembered" ] && grep -Fq "$remembered " <<< "$available"; then
            SIGN_IDENTITY="$remembered"
            return 0
        fi
        echo "Remembered signing identity $remembered is no longer available." >&2
        rm -f -- "$SIGN_IDENTITY_FILE"
    fi

    choose_sign_identity "$available"
}

# Push reminder
#
# Local work is committed automatically, but pushes wait for explicit approval.
# This counts build/install runs since the last push and prints a nudge once the
# count passes GLASS_PUSH_REMINDER_AFTER, then every GLASS_PUSH_REMINDER_EVERY
# runs after that. The agent should then ask the user whether to push.
PUSH_REMINDER_AFTER="${GLASS_PUSH_REMINDER_AFTER:-4}"
PUSH_REMINDER_EVERY="${GLASS_PUSH_REMINDER_EVERY:-3}"
PUSH_COUNTER_FILE="$ROOT_DIR/.push-reminder-count"

remind_about_push() {
    local pending count

    pending="$(git -C "$ROOT_DIR" log --branches --not --remotes --oneline 2>/dev/null || true)"
    if [ -z "$pending" ]; then
        rm -f -- "$PUSH_COUNTER_FILE"
        return 0
    fi

    count=0
    if [ -f "$PUSH_COUNTER_FILE" ]; then
        count="$(tr -d '[:space:]' < "$PUSH_COUNTER_FILE" 2>/dev/null || echo 0)"
    fi
    count=$((count + 1))
    printf '%s' "$count" > "$PUSH_COUNTER_FILE" 2>/dev/null || true

    if [ "$count" -ge "$PUSH_REMINDER_AFTER" ] \
        && [ $(((count - PUSH_REMINDER_AFTER) % PUSH_REMINDER_EVERY)) -eq 0 ]; then
        {
            echo ""
            echo "Push reminder: $count build/install runs since the last push."
            echo "Unpushed commits:"
            printf '%s\n' "$pending" | sed 's/^/  /'
            echo "Ask the user whether to push now. Never push without an explicit yes."
        } >&2
    fi
}

restore_install() {
    if [[ "$INSTALL_STARTED" -eq 1 ]]; then
        if [[ -n "$INSTALL_BACKUP" && -d "$INSTALL_BACKUP" ]]; then
            echo "Install failed; restoring the previous app from $INSTALL_BACKUP" >&2
            find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
            ditto "$INSTALL_BACKUP" "$INSTALL_DIR"
            codesign --verify --deep --strict --verbose=2 "$INSTALL_DIR"
        elif [[ -d "$INSTALL_DIR" ]]; then
            echo "Install failed; removing the incomplete first install at $INSTALL_DIR" >&2
            rm -rf -- "$INSTALL_DIR"
        fi
    fi
}

cleanup_backup_stage() {
    if [[ -n "$BACKUP_STAGE_DIR" && -d "$BACKUP_STAGE_DIR" ]]; then
        rm -rf -- "$BACKUP_STAGE_DIR"
    fi
}

on_exit() {
    local status=$?

    trap - EXIT
    if [[ "$status" -ne 0 ]]; then
        restore_install || echo "Could not fully restore $INSTALL_DIR; preserved backup: $INSTALL_BACKUP" >&2
    fi
    cleanup_backup_stage || {
        echo "Could not remove temporary backup staging directory: $BACKUP_STAGE_DIR" >&2
        status=1
    }
    exit "$status"
}
trap on_exit EXIT

# Releases are unsigned: no Developer ID certificate, no notarization, no
# stapling. They therefore need no signing identity at all and sign ad-hoc, so a
# release never depends on a certificate that is absent, expired, or paid.
# Every local install uses the saved Apple Development identity, including an
# optimized Release build. Only distribution builds that skip installation are
# ad-hoc signed; release.sh always sets GLASS_SKIP_INSTALL=1.
if [[ "$CONFIGURATION" = "release" && "${GLASS_SKIP_INSTALL:-0}" == "1" ]]; then
    SIGN_IDENTITY="-"
    echo "Signing identity: ad-hoc (unsigned release)"
else
    AVAILABLE_IDENTITIES="$(security find-identity -v -p codesigning)"
    resolve_sign_identity "$AVAILABLE_IDENTITIES"
    if ! grep -Fq "$SIGN_IDENTITY " <<< "$AVAILABLE_IDENTITIES"; then
        printf 'Signing identity is unavailable: %s\n' "$SIGN_IDENTITY" >&2
        printf 'Available codesigning identities:\n%s\n' "$AVAILABLE_IDENTITIES" >&2
        exit 65
    fi
    echo "Signing identity: $SIGN_IDENTITY"
fi

cd "$ROOT_DIR"
XCODE_CONFIGURATION="$(tr '[:lower:]' '[:upper:]' <<< "${CONFIGURATION:0:1}")${CONFIGURATION:1}"
DERIVED_DATA="$ROOT_DIR/.build/Xcode"

# Glass uses one version number for CFBundleVersion and CFBundleShortVersionString.
# Sparkle compares CFBundleVersion, so it must rise for every release. Local builds
# derive a date-based build so debugging never dirties the tree; releases set
# GLASS_VERSION explicitly. See AGENTS.md for the bump rule.
if [ -n "${GLASS_VERSION:-}" ]; then
    BUILD_VERSION="$GLASS_VERSION"
else
    BUILD_VERSION="$(date -u +%Y%m%d%H%M)"
fi

SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-vKl2Nb7sR021uAXfeWPvh/naGAsQuLPKh/2FsMWYkV0=}"

xcodebuild \
    -project "$ROOT_DIR/Apps/Glass/Glass.xcodeproj" \
    -scheme Glass \
    -configuration "$XCODE_CONFIGURATION" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    GLASS_VERSION="$BUILD_VERSION" \
    SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" \
    build

APP_DIR="$DERIVED_DATA/Build/Products/$XCODE_CONFIGURATION/Glass.app"
if [[ ! -d "$APP_DIR" ]]; then
    echo "Build completed without the expected app bundle: $APP_DIR" >&2
    exit 1
fi
# actool emits a legacy app-icon fallback alongside the Icon Composer asset.
# Keep the dynamic asset as the sole source for the app and its document badge.
app_plist="$APP_DIR/Contents/Info.plist"
resources="$APP_DIR/Contents/Resources"
icon_name="$(plutil -extract CFBundleIconName raw -o - "$app_plist")"
[[ "$icon_name" == Transmission && -s "$resources/Assets.car" ]]
if plutil -extract CFBundleIconFile raw -o /dev/null "$app_plist" 2>/dev/null ||
   [[ -f "$resources/Transmission.icns" || -f "$resources/TransmissionDocument.icns" ]]; then
    if plutil -extract CFBundleIconFile raw -o /dev/null "$app_plist" 2>/dev/null; then
        plutil -remove CFBundleIconFile "$app_plist"
    fi
    rm -f "$resources/Transmission.icns" "$resources/TransmissionDocument.icns"
    codesign --force --sign "$SIGN_IDENTITY" --preserve-metadata=identifier,entitlements,flags,runtime "$APP_DIR"
fi
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
codesign --display --verbose=4 "$APP_DIR" 2>&1

if [[ "${GLASS_SKIP_INSTALL:-0}" == "1" ]]; then
    echo "$APP_DIR"
    exit 0
fi

if [[ -L "$INSTALL_DIR" || ( -e "$INSTALL_DIR" && ! -d "$INSTALL_DIR" ) ]]; then
    echo "Install destination exists but is not an app directory: $INSTALL_DIR" >&2
    exit 1
fi

if [[ -d "$INSTALL_DIR" ]]; then
    if [[ -L "$BACKUP_APP" || ( -e "$BACKUP_APP" && ! -d "$BACKUP_APP" ) ]]; then
        echo "Backup destination exists but is not an app directory: $BACKUP_APP" >&2
        exit 1
    fi
    mkdir -p "$BACKUP_ROOT"
    BACKUP_STAGE_DIR="$(mktemp -d "$BACKUP_ROOT/.glass-backup.XXXXXX")"
    ditto "$INSTALL_DIR" "$BACKUP_STAGE_DIR/Glass.app"

    if [[ -d "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$BACKUP_STAGE_DIR/Previous-Glass.app"
    fi
    if ! mv "$BACKUP_STAGE_DIR/Glass.app" "$BACKUP_APP"; then
        if [[ -d "$BACKUP_STAGE_DIR/Previous-Glass.app" ]]; then
            if ! mv "$BACKUP_STAGE_DIR/Previous-Glass.app" "$BACKUP_APP"; then
                echo "Could not restore the prior retained backup; preserved it under $BACKUP_STAGE_DIR" >&2
                BACKUP_STAGE_DIR=""
            fi
        fi
        echo "Could not update the retained backup at $BACKUP_APP" >&2
        exit 1
    fi
    INSTALL_BACKUP="$BACKUP_APP"
    echo "Previous installation backed up to $BACKUP_APP"
fi

INSTALL_STARTED=1
mkdir -p "$INSTALL_DIR"
# Keep the app wrapper stable, but replace its contents exactly. A merge leaves
# removed resources behind and invalidates the new bundle's sealed signature.
find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
ditto "$APP_DIR" "$INSTALL_DIR"
codesign --verify --deep --strict --verbose=2 "$INSTALL_DIR"
codesign --display --verbose=4 "$INSTALL_DIR" 2>&1
INSTALL_STARTED=0

# Restore the existing independent worker after replacing the app, while
# preserving an explicitly disabled job and any unrelated LaunchAgent path.
WORKER_PLIST="$HOME/Library/LaunchAgents/tsmc.glass.downloads.plist"
WORKER_DOMAIN="gui/$(id -u)"
if [[ -f "$WORKER_PLIST" ]] &&
   [[ "$(plutil -extract ProgramArguments.0 raw -o - "$WORKER_PLIST" 2>/dev/null || true)" == "$INSTALL_DIR/Contents/Library/LoginItems/GlassWorker.app/Contents/MacOS/GlassWorker" ]]; then
    DISABLED_JOBS="$(launchctl print-disabled "$WORKER_DOMAIN")"
    if ! grep -Eq '"tsmc\.glass\.downloads"[[:space:]]*=>[[:space:]]*(true|disabled)' <<< "$DISABLED_JOBS"; then
        bash "$ROOT_DIR/Scripts/install-background-worker.sh" repair "$INSTALL_DIR"
    fi
fi

remind_about_push

echo "$APP_DIR"
