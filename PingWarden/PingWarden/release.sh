#!/bin/bash
#
#  release.sh
#  Complete release automation: notarize + create DMG + update appcast +
#  GitHub release + Sentry publish + appcast deploy + Gumroad deliverable
#
#  Usage: ./release.sh [version] [release-notes-file]
#  Example: ./release.sh 2.1.1 release_notes_2.1.1.txt
#
#  Beta: BETA_CHANNEL=1 ./release.sh 2.4.0-beta.1 release_notes_2.4.0-beta.1.md
#
#  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
#  Licensed under the MIT License.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$PROJECT_ROOT/.." && pwd)"
VALIDATION_SCRIPT="$REPO_ROOT/scripts/release_validation.sh"
if [ ! -f "$VALIDATION_SCRIPT" ]; then
    echo "Error: release validation library not found at $VALIDATION_SCRIPT" >&2
    exit 1
fi
# shellcheck disable=SC1090,SC1091
source "$VALIDATION_SCRIPT"

VERSION="${1:-}"
RELEASE_NOTES="${2:-RELEASE_NOTES.md}"
APP_NAME="Ping Warden"
DMG_BASENAME="PingWarden-${VERSION}.dmg"
DMG_PATH="$PROJECT_ROOT/$DMG_BASENAME"
BUILD_DIR="$PROJECT_ROOT/build"
ARCHIVE_PATH="/tmp/PingWarden-${VERSION}.xcarchive"
ARCHIVED_APP_PATH="$ARCHIVE_PATH/Products/Applications/$APP_NAME.app"
SPARKLE_KEYCHAIN_ACCOUNT="${SPARKLE_KEYCHAIN_ACCOUNT:-ed25519}"
KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-notarytool-profile}"
SENTRY_TOKEN_REFERENCE="${SENTRY_TOKEN_REFERENCE:-op://Development/PingWarden Sentry API Token/credential}"
GITHUB_USER="oliverames"
REPO_NAME="ping-warden"
GUMROAD_PRODUCT_ID="${GUMROAD_PRODUCT_ID:-qthvm}"
NOTARIZE_SCRIPT="$SCRIPT_DIR/notarize.sh"
PYTHON_BIN="${PYTHON_BIN:-/opt/homebrew/bin/python3}"
STABLE_APPCAST="$REPO_ROOT/appcast.xml"
BETA_APPCAST="$REPO_ROOT/appcast-beta.xml"
APPCAST_UPDATER="$REPO_ROOT/scripts/update_appcast.py"
GUMROAD_PUBLISHER="$REPO_ROOT/scripts/publish_gumroad.py"


if [ "${BETA_CHANNEL:-0}" = "1" ]; then
    APPCAST_BASENAME="appcast-beta.xml"
    APPCAST_CHANNEL_TITLE="Ping Warden Beta Updates"
    APPCAST_CHANNEL_DESCRIPTION="Pre-release updates for Ping Warden"
else
    APPCAST_BASENAME="appcast.xml"
    APPCAST_CHANNEL_TITLE="Ping Warden Updates"
    APPCAST_CHANNEL_DESCRIPTION="Updates for Ping Warden"
fi
APPCAST_FILE="$REPO_ROOT/$APPCAST_BASENAME"
NOTARYTOOL_ARGS=()

if [ -z "$VERSION" ]; then
    echo "Error: version is required" >&2
    echo "Usage: ./release.sh X.Y.Z [release-notes-file]" >&2
    exit 1
fi
validate_release_version "$VERSION"

if [[ "$VERSION" == *-* ]] && [ "${BETA_CHANNEL:-0}" != "1" ]; then
    echo "Error: prerelease version '$VERSION' requires BETA_CHANNEL=1" >&2
    exit 1
fi
if [[ "$VERSION" != *-* ]] && [ "${BETA_CHANNEL:-0}" = "1" ]; then
    echo "Error: BETA_CHANNEL=1 requires an alpha, beta, or rc version" >&2
    exit 1
fi

command -v gh >/dev/null || { echo "Error: gh is required to publish release downloads" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Error: GitHub authentication is required" >&2; exit 1; }
REMOTE_TAG=$(git -C "$REPO_ROOT" ls-remote --tags origin "refs/tags/v$VERSION")
if [ -n "$REMOTE_TAG" ]; then
    echo "Error: v$VERSION already exists; a full release requires a new version and tag." >&2
    exit 1
fi
if [ "${SKIP_NOTARIZE:-0}" = "1" ]; then
    echo "Error: full releases must notarize their fresh archive; reusing a same-version DMG can publish stale code." >&2
    exit 1
fi
if [ "${SKIP_GH_PAGES:-0}" = "1" ]; then
    echo "SKIP_GH_PAGES=1 set; not comparing local appcasts with gh-pages."
elif ! verify_local_appcasts_cover_published "$REPO_ROOT" origin; then
    exit 1
fi
if [ "${BETA_CHANNEL:-0}" != "1" ] && [ "${SKIP_GUMROAD:-0}" != "1" ]; then
    "$PYTHON_BIN" "$GUMROAD_PUBLISHER" "$GUMROAD_PRODUCT_ID" --check
fi
BUILD_CHECK_ARGS=(--stable "$STABLE_APPCAST" --beta "$BETA_APPCAST" --check-build "$(plist_value "$SCRIPT_DIR/Info.plist" CFBundleVersion)")
if [ "${BETA_CHANNEL:-0}" = "1" ]; then BUILD_CHECK_ARGS+=(--beta-release); fi
"$PYTHON_BIN" "$APPCAST_UPDATER" "${BUILD_CHECK_ARGS[@]}"

if [ -n "${NOTARYTOOL_KEY:-}" ] && [ -n "${NOTARYTOOL_KEY_ID:-}" ] && [ -n "${NOTARYTOOL_ISSUER_ID:-}" ]; then
    NOTARYTOOL_ARGS=(--key "$NOTARYTOOL_KEY" --key-id "$NOTARYTOOL_KEY_ID" --issuer "$NOTARYTOOL_ISSUER_ID")
else
    NOTARYTOOL_ARGS=(--keychain-profile "$KEYCHAIN_PROFILE")
fi

if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
    if ! xcrun notarytool history "${NOTARYTOOL_ARGS[@]}" >/dev/null 2>&1; then
        echo "Error: notarytool credentials are not configured or not readable." >&2
        echo "Provide either keychain profile '$KEYCHAIN_PROFILE' or NOTARYTOOL_KEY, NOTARYTOOL_KEY_ID, and NOTARYTOOL_ISSUER_ID." >&2
        exit 1
    fi
fi

if [ "${SKIP_SENTRY:-0}" != "1" ]; then
    export PATH="$HOME/.local/bin:$PATH"
    SENTRY_PREFLIGHT_OK=1
    if ! command -v sentry-cli >/dev/null 2>&1; then
        echo "Error: sentry-cli not on PATH." >&2
        echo "  Install: curl -sSfL https://sentry.io/get-cli/ | INSTALL_DIR=\"\$HOME/.local/bin\" bash" >&2
        SENTRY_PREFLIGHT_OK=0
    fi
    if ! command -v op >/dev/null 2>&1; then
        echo "Error: 1Password CLI (op) not on PATH." >&2
        echo "  Install: brew install 1password-cli" >&2
        SENTRY_PREFLIGHT_OK=0
    fi
    if [ "$SENTRY_PREFLIGHT_OK" = "1" ]; then
        if ! op read "$SENTRY_TOKEN_REFERENCE" >/dev/null 2>&1; then
            echo "Error: Cannot read Sentry token from 1Password." >&2
            echo "  Expected token reference: '$SENTRY_TOKEN_REFERENCE'." >&2
            SENTRY_PREFLIGHT_OK=0
        fi
    fi
    if [ "$SENTRY_PREFLIGHT_OK" != "1" ]; then
        echo "Or set SKIP_SENTRY=1 to skip Sentry upload (not recommended for production releases)." >&2
        exit 1
    fi
fi

if [[ "$RELEASE_NOTES" = /* ]]; then
    RELEASE_NOTES_PATH="$RELEASE_NOTES"
elif [ -f "$RELEASE_NOTES" ]; then
    RELEASE_NOTES_PATH="$(cd "$(dirname "$RELEASE_NOTES")" && pwd)/$(basename "$RELEASE_NOTES")"
else
    if [ -f "$PROJECT_ROOT/$RELEASE_NOTES" ]; then
        RELEASE_NOTES_PATH="$PROJECT_ROOT/$RELEASE_NOTES"
    else
        RELEASE_NOTES_PATH="$REPO_ROOT/$RELEASE_NOTES"
    fi
fi
if [ ! -f "$RELEASE_NOTES_PATH" ]; then
    echo "Error: release notes not found: $RELEASE_NOTES_PATH" >&2
    exit 1
fi
RENDER_SCRIPT="$REPO_ROOT/scripts/render_release_notes.sh"
RELEASE_NOTES_HTML=$("$RENDER_SCRIPT" "$VERSION" --html "$RELEASE_NOTES_PATH")

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

SITE_DIR="$REPO_ROOT/Site"
if [ "${SKIP_SITE_CHECK:-0}" = "1" ]; then
    echo -e "${YELLOW}SKIP_SITE_CHECK=1 set; not verifying the generated site pages.${NC}"
else
    if ! command -v npm >/dev/null 2>&1; then
        echo -e "${RED}Error: npm is required to verify the generated site pages under Site/public.${NC}" >&2
        echo "Install Node.js, or set SKIP_SITE_CHECK=1 only if the Website workflow is already green for this commit." >&2
        exit 1
    fi
    if [ ! -d "$SITE_DIR/node_modules" ]; then
        echo "Installing Site dependencies from the lockfile..."
        npm ci --prefix "$SITE_DIR" --no-audit --no-fund >/dev/null
    fi
    npm run build --prefix "$SITE_DIR" --silent
    npm run check --prefix "$SITE_DIR" --silent >/dev/null
    if ! git -C "$REPO_ROOT" diff --quiet -- Site/public \
        || [ -n "$(git -C "$REPO_ROOT" ls-files --others --exclude-standard -- Site/public)" ]; then
        echo -e "${RED}Error: the committed site pages under Site/public were out of step with their sources.${NC}" >&2
        echo "The rebuild just regenerated them. Review the changes below, commit them with the release" >&2
        echo "source, push, and rerun release.sh:" >&2
        git -C "$REPO_ROOT" status --short -- Site/public >&2
        exit 1
    fi
    echo -e "${GREEN}✓ Generated site pages match their sources${NC}"
fi

if [ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]; then
    echo -e "${RED}Error: release worktree is not clean${NC}" >&2
    echo "Commit the complete, verified release source before building and publishing." >&2
    git -C "$REPO_ROOT" status --short >&2
    exit 1
fi

CURRENT_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)
if command -v gh >/dev/null 2>&1; then
    # `gh release create` tags the remote default branch unless the release commit is pushed.
    if ! gh api "repos/$GITHUB_USER/$REPO_NAME/commits/$CURRENT_SHA" >/dev/null 2>&1; then
        echo -e "${RED}Error: current commit is not reachable on GitHub:${NC} $CURRENT_SHA" >&2
        echo "Push the release commit before running release.sh so v$VERSION tags the built source." >&2
        exit 1
    fi
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo -e "  ${BLUE}Ping Warden Release Automation v${VERSION}${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo -e "${GREEN}Step 1: Building release archive...${NC}"
rm -rf "$ARCHIVE_PATH"
RELEASE_CHANNEL="production"
if [ "${BETA_CHANNEL:-0}" = "1" ]; then RELEASE_CHANNEL="beta"; fi
xcodebuild archive \
    -project "$PROJECT_ROOT/PingWarden.xcodeproj" \
    -scheme PingWarden \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -destination 'generic/platform=macOS' \
    PING_WARDEN_RELEASE_CHANNEL="$RELEASE_CHANNEL" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO

if [ ! -d "$ARCHIVED_APP_PATH" ]; then
    echo -e "${RED}Error: archive did not contain $ARCHIVED_APP_PATH${NC}" >&2
    exit 1
fi
if [ ! -d "$ARCHIVE_PATH/dSYMs" ]; then
    echo -e "${RED}Error: archive did not contain dSYMs${NC}" >&2
    exit 1
fi
validate_app_artifact "$ARCHIVED_APP_PATH" "$VERSION" 0
ARCHIVED_RELEASE_CHANNEL="$(plist_value "$ARCHIVED_APP_PATH/Contents/Info.plist" PingWardenReleaseChannel || true)"
if [ "$ARCHIVED_RELEASE_CHANNEL" != "$RELEASE_CHANNEL" ]; then
    echo -e "${RED}Error: archive release channel is '$ARCHIVED_RELEASE_CHANNEL', expected '$RELEASE_CHANNEL'${NC}" >&2
    exit 1
fi

mkdir -p "$BUILD_DIR"
rm -rf "$BUILD_DIR/$APP_NAME.app"
rsync -a "$ARCHIVED_APP_PATH/" "$BUILD_DIR/$APP_NAME.app/"
echo -e "${GREEN}✓ Fresh archive and staged app verified${NC}"
echo ""

if [ "${SKIP_NOTARIZE:-0}" = "1" ]; then
    echo -e "${YELLOW}Step 2: Skipping notarization (SKIP_NOTARIZE=1)${NC}"
else
    echo -e "${GREEN}Step 2: Notarizing app...${NC}"
    if ! "$NOTARIZE_SCRIPT" "$VERSION"; then
        echo -e "${RED}Notarization failed!${NC}"
        exit 1
    fi

    echo -e "${GREEN}✓ Notarization complete${NC}"
fi
echo ""

if [ ! -f "$DMG_PATH" ]; then
    echo -e "${RED}Error: DMG not found: $DMG_PATH${NC}"
    echo "notarize.sh should have created it"
    exit 1
fi

echo -e "${GREEN}✓ DMG found: $(basename "$DMG_PATH")${NC}"
echo ""

echo -e "${GREEN}Validating release artifact...${NC}"
if ! validate_dmg_artifact "$DMG_PATH" "$VERSION" 1; then
    echo -e "${RED}Error: DMG artifact validation failed${NC}" >&2
    exit 1
fi
ARTIFACT_BUILD_VERSION="$VALIDATED_BUNDLE_VERSION"
MINIMUM_SYSTEM_VERSION="$VALIDATED_MINIMUM_SYSTEM_VERSION"
echo -e "${GREEN}✓ Artifact v$VALIDATED_SHORT_VERSION (build $ARTIFACT_BUILD_VERSION), macOS $MINIMUM_SYSTEM_VERSION+${NC}"
echo ""

echo -e "${GREEN}Step 3: Signing update for Sparkle...${NC}"

SIGN_TOOL=""
if command -v xcrun >/dev/null 2>&1; then
    SIGN_TOOL=$(xcrun --find sign_update 2>/dev/null || true)
fi
if [ -z "$SIGN_TOOL" ]; then
    SIGN_TOOL=$(find "$HOME/Library/Developer/Xcode/DerivedData" \
                     -maxdepth 8 -type f -name "sign_update" -perm -u+x -print -quit 2>/dev/null || true)
fi

if [ -z "$SIGN_TOOL" ] || [ ! -x "$SIGN_TOOL" ]; then
    echo -e "${RED}Error: sign_update tool not found${NC}"
    echo "Build the Sparkle SPM package once so DerivedData contains sign_update,"
    echo "or install the Sparkle command-line tools system-wide."
    exit 1
fi

SIGNATURE=""
if SIGNATURE=$("$SIGN_TOOL" "$DMG_PATH" --account "$SPARKLE_KEYCHAIN_ACCOUNT" -p 2>/dev/null | tr -d '\r\n') && [ -n "$SIGNATURE" ]; then
    :
fi

if [ -z "$SIGNATURE" ]; then
    echo -e "${RED}Error: Sparkle signature generation returned an empty signature${NC}"
    echo "Ensure the EdDSA key exists in the login keychain account '$SPARKLE_KEYCHAIN_ACCOUNT'."
    exit 1
fi

PUBLIC_KEY=$(plist_value "$BUILD_DIR/$APP_NAME.app/Contents/Info.plist" SUPublicEDKey)
SIGNING_PUBLIC_KEY=$("$(dirname "$SIGN_TOOL")/generate_keys" --account "$SPARKLE_KEYCHAIN_ACCOUNT" -p)
if [ "$PUBLIC_KEY" != "$SIGNING_PUBLIC_KEY" ]; then
    echo "Error: Sparkle signing key does not match the app's embedded public key" >&2
    exit 1
fi
if ! "$SIGN_TOOL" --account "$SPARKLE_KEYCHAIN_ACCOUNT" --verify "$DMG_PATH" "$SIGNATURE" >/dev/null; then
    echo -e "${RED}Error: Sparkle archive signature did not verify${NC}" >&2
    exit 1
fi

echo -e "${GREEN}✓ Signature: ${SIGNATURE}${NC}"

echo ""

DMG_SIZE=$(stat -f%z "$DMG_PATH")
# LC_ALL=C keeps the RFC 822 day and month names English; "UTC" is not a valid RFC 822 zone token.
DMG_DATE=$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")

echo -e "${GREEN}Step 4: Preparing release metadata...${NC}"
echo "  Version: $VERSION"
echo "  DMG Size: $DMG_SIZE bytes"
echo "  Date: $DMG_DATE"
echo ""

echo -e "${GREEN}Step 5: Updating appcast.xml...${NC}"

if [ ! -f "$APPCAST_FILE" ]; then
    echo "Creating new $APPCAST_BASENAME"
    cat > "$APPCAST_FILE" << EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>$APPCAST_CHANNEL_TITLE</title>
    <link>https://$GITHUB_USER.github.io/$REPO_NAME/$APPCAST_BASENAME</link>
    <description>$APPCAST_CHANNEL_DESCRIPTION</description>
    <language>en</language>
  </channel>
</rss>
EOF
fi

[ -n "$RELEASE_NOTES_HTML" ] || { echo "Error: release notes are empty" >&2; exit 1; }

if [ "${CRITICAL_UPDATE:-0}" = "1" ]; then
    CRITICAL_UPDATE_TAG="
      <sparkle:criticalUpdate />"
    echo "  ✓ marking v$VERSION as a critical update (recommended for all users)"
else
    CRITICAL_UPDATE_TAG=""
fi

NEW_ITEM="    <item xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\">
      <title>Version $VERSION</title>
      <link>https://github.com/$GITHUB_USER/$REPO_NAME/releases/tag/v$VERSION</link>
      <sparkle:version>$ARTIFACT_BUILD_VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <description><![CDATA[
$RELEASE_NOTES_HTML
      ]]></description>$CRITICAL_UPDATE_TAG
      <pubDate>$DMG_DATE</pubDate>
      <enclosure
        url=\"https://github.com/$GITHUB_USER/$REPO_NAME/releases/download/v$VERSION/$DMG_BASENAME\"
        sparkle:version=\"$ARTIFACT_BUILD_VERSION\"
        sparkle:shortVersionString=\"$VERSION\"
        length=\"$DMG_SIZE\"
        type=\"application/octet-stream\"
        $([ -n "$SIGNATURE" ] && echo "sparkle:edSignature=\"$SIGNATURE\"")
      />
      <sparkle:minimumSystemVersion>$MINIMUM_SYSTEM_VERSION</sparkle:minimumSystemVersion>
    </item>"

INSERT_FILE=$(mktemp -t pingwarden-appcast-item)
printf "%s\n" "$NEW_ITEM" > "$INSERT_FILE"
APPCAST_ARGS=(--stable "$STABLE_APPCAST" --beta "$BETA_APPCAST" --item "$INSERT_FILE")
if [ "${BETA_CHANNEL:-0}" = "1" ]; then APPCAST_ARGS+=(--beta-release); fi
# update_appcast.py drops the sparkle-signatures trailers, so both feeds are re-signed after it.
"$PYTHON_BIN" "$APPCAST_UPDATER" "${APPCAST_ARGS[@]}"
rm -f "$INSERT_FILE"
for FEED in "$STABLE_APPCAST" "$BETA_APPCAST"; do
    xmllint --noout "$FEED"
    "$SIGN_TOOL" "$FEED" --account "$SPARKLE_KEYCHAIN_ACCOUNT" --disable-signing-warning
    "$SIGN_TOOL" --account "$SPARKLE_KEYCHAIN_ACCOUNT" --verify "$FEED" >/dev/null
    swift "$REPO_ROOT/scripts/verify_sparkle.swift" "$FEED" "$PUBLIC_KEY"
done
echo -e "${GREEN}✓ Stable and beta appcasts signed and verified${NC}"

echo -e "${GREEN}Step 6: Creating GitHub release...${NC}"

if ! command -v gh &> /dev/null; then
    echo -e "${YELLOW}⚠ GitHub CLI (gh) not installed${NC}"
    echo ""
    echo "To create release manually:"
    echo "1. Go to https://github.com/$GITHUB_USER/$REPO_NAME/releases/new"
    echo "2. Tag: v$VERSION"
    echo "3. Title: Ping Warden v$VERSION"
    echo "4. Upload: $DMG_PATH"
    echo "5. Copy notes from $RELEASE_NOTES"
    echo ""
else
    # Pre-release tags must be marked --prerelease or GitHub promotes them to "latest release".
    VERSION_NOTES_FILE=$(mktemp -t pingwarden-release-notes)
    "$RENDER_SCRIPT" "$VERSION" --markdown "$RELEASE_NOTES_PATH" > "$VERSION_NOTES_FILE"
    GH_NOTES_ARGS=(--notes-file "$VERSION_NOTES_FILE")

    # Bash 3.2 fails expanding an empty array under `set -u`, so build one non-empty argument array.
    GH_RELEASE_ARGS=(
        release create "v$VERSION"
        "$DMG_PATH"
        --title "Ping Warden v$VERSION"
        --target "$CURRENT_SHA"
    )
    if [ "${BETA_CHANNEL:-0}" = "1" ] || [[ "$VERSION" == *-* ]]; then
        GH_RELEASE_ARGS+=(--prerelease)
        echo "  ✓ marking GitHub release as pre-release"
    fi
    GH_RELEASE_ARGS+=("${GH_NOTES_ARGS[@]}")

    gh "${GH_RELEASE_ARGS[@]}"

    echo -e "${GREEN}✓ GitHub release created${NC}"
fi

echo ""

SENTRY_RELEASE="$(sentry_release_for_app "$ARCHIVED_APP_PATH")"
SENTRY_ORG="ames-consulting-llc"
SENTRY_PROJECT="ping-warden"
XCARCHIVE_DSYMS="$ARCHIVE_PATH/dSYMs"

export PATH="$HOME/.local/bin:$PATH"

echo -e "${GREEN}Step 7: Publishing release to Sentry...${NC}"

if [ "${SKIP_SENTRY:-0}" = "1" ]; then
    echo -e "${YELLOW}SKIP_SENTRY=1 set; skipping Sentry upload.${NC}"
elif [ ! -d "$XCARCHIVE_DSYMS" ]; then
    echo -e "${RED}Error: No dSYMs found at $XCARCHIVE_DSYMS${NC}" >&2
    echo "notarize.sh should have produced the xcarchive there." >&2
    exit 1
else
    SENTRY_AUTH_TOKEN="$(op read "$SENTRY_TOKEN_REFERENCE" 2>/dev/null)" || {
        echo -e "${RED}Error: cannot read $SENTRY_TOKEN_REFERENCE${NC}" >&2
        exit 1
    }
    [[ -n "$SENTRY_AUTH_TOKEN" ]] || {
        echo -e "${RED}Error: $SENTRY_TOKEN_REFERENCE is empty${NC}" >&2
        exit 1
    }
    export SENTRY_AUTH_TOKEN
    export SENTRY_ORG SENTRY_PROJECT
    export SENTRY_LOG_LEVEL=warn

    # Inside an `if` so the subshell's non-zero exit is exempt from `set -e`.
    SENTRY_FAILURES=0
    if (
        set +e
        shopt -s nullglob

        dsyms=("$XCARCHIVE_DSYMS"/*.dSYM)
        if (( ${#dsyms[@]} == 0 )); then
            echo "Error: no .dSYM bundles found in $XCARCHIVE_DSYMS" >&2
            exit 1
        fi

        uuids=()
        dwarf_file_count=0
        for dsym in "${dsyms[@]}"; do
            if [[ ! -d "$dsym/Contents/Resources/DWARF" ]]; then
                echo "Error: not a dSYM bundle: $dsym" >&2
                exit 1
            fi
            dwarfs=("$dsym"/Contents/Resources/DWARF/*)
            if (( ${#dwarfs[@]} == 0 )); then
                echo "Error: dSYM bundle has no DWARF files: $dsym" >&2
                exit 1
            fi
            dsym_uuid_count=0
            for dwarf in "${dwarfs[@]}"; do
                dwarf_file_count=$((dwarf_file_count + 1))
                sentry-cli debug-files check "$dwarf" || exit 1
                dwarf_err_file="$(mktemp)"
                dwarf_status=0
                dwarf_output="$(dwarfdump --uuid "$dwarf" 2>"$dwarf_err_file")" || dwarf_status=$?
                if (( dwarf_status != 0 )); then
                    echo "Error: dwarfdump --uuid failed for $dwarf" >&2
                    cat "$dwarf_err_file" >&2
                    rm -f "$dwarf_err_file"
                    exit 1
                fi
                if [[ -s "$dwarf_err_file" ]]; then
                    echo "Error: dwarfdump --uuid wrote to stderr for $dwarf:" >&2
                    cat "$dwarf_err_file" >&2
                    rm -f "$dwarf_err_file"
                    exit 1
                fi
                rm -f "$dwarf_err_file"
                dwarf_status=0
                dwarf_uuids="$(printf '%s\n' "$dwarf_output" | awk '{print tolower($2)}')" || dwarf_status=$?
                if (( dwarf_status != 0 )); then
                    echo "Error: failed to parse dwarfdump --uuid output for $dwarf" >&2
                    exit 1
                fi
                while IFS= read -r uuid || [[ -n "$uuid" ]]; do
                    [[ -n "$uuid" ]] || continue
                    if [[ ! "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
                        echo "Error: unrecognized dwarfdump --uuid output for $dwarf: '$uuid'" >&2
                        exit 1
                    fi
                    uuids+=("$uuid")
                    dsym_uuid_count=$((dsym_uuid_count + 1))
                done <<< "$dwarf_uuids"
            done
            if (( dsym_uuid_count == 0 )); then
                echo "Error: dwarfdump --uuid produced no UUIDs for dSYM $dsym; refusing to upload or finalize a partial release." >&2
                exit 1
            fi
        done

        if (( ${#uuids[@]} == 0 )); then
            echo "Error: no dSYM UUIDs collected; refusing to upload or finalize." >&2
            exit 1
        fi

        sentry-cli debug-files upload --wait "$XCARCHIVE_DSYMS" || exit 1

        DSYM_EXPECTED_MIN_UUIDS="$dwarf_file_count" "$PYTHON_BIN" - ${uuids[@]+"${uuids[@]}"} <<'PY' || exit 5
import json, os, sys, urllib.parse, urllib.request
org, project, token = os.environ["SENTRY_ORG"], os.environ["SENTRY_PROJECT"], os.environ["SENTRY_AUTH_TOKEN"]
uuids = sys.argv[1:]
if not uuids:
    print("Error: no dSYM UUIDs to verify.", file=sys.stderr)
    sys.exit(1)
expected_min = int(os.environ.get("DSYM_EXPECTED_MIN_UUIDS", "0"))
if len(uuids) < expected_min:
    print(f"Error: expected at least {expected_min} UUID(s) (one per DWARF file), got {len(uuids)}.", file=sys.stderr)
    sys.exit(1)
missing = []
for uuid in uuids:
    url = f"https://us.sentry.io/api/0/projects/{org}/{project}/files/dsyms/?query={urllib.parse.quote(uuid)}"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        files = json.load(resp)
    listed = any(f.get("debugId", "").lower().startswith(uuid) for f in files)
    print(f"{'LISTED ' if listed else 'MISSING'} {uuid}")
    if not listed:
        missing.append(uuid)
if missing:
    print(f"Error: {len(missing)} UUID(s) not listed in Sentry: {', '.join(missing)}", file=sys.stderr)
    sys.exit(1)
PY

        sentry-cli releases new "$SENTRY_RELEASE" || exit 2
        sentry-cli releases set-commits "$SENTRY_RELEASE" --auto || true  # needs repo integration; non-fatal
        sentry-cli releases finalize "$SENTRY_RELEASE" || exit 4
        exit 0
    ); then
        :
    else
        SENTRY_FAILURES=$?
    fi

    unset SENTRY_AUTH_TOKEN SENTRY_ORG SENTRY_PROJECT SENTRY_LOG_LEVEL
    if [ "$SENTRY_FAILURES" = "0" ]; then
        echo -e "${GREEN}✓ Sentry release published: $SENTRY_RELEASE${NC}"
    else
        echo -e "${RED}⚠ Sentry step exited with code $SENTRY_FAILURES — check above. Release continues.${NC}"
    fi
fi

echo ""

echo -e "${GREEN}Step 8: Publishing appcasts to gh-pages...${NC}"
if [ "${SKIP_GH_PAGES:-0}" = "1" ]; then
    echo -e "${YELLOW}SKIP_GH_PAGES=1 set; skipping gh-pages publish.${NC}"
else
    if ! verify_local_appcasts_cover_published "$REPO_ROOT" origin; then
        echo "The GitHub release already exists; reconcile the feeds, re-sign them, and publish gh-pages by hand." >&2
        exit 1
    fi
    PUBLISH_DIR=$(mktemp -d -t pingwarden-publish)
    git -C "$REPO_ROOT" worktree add --quiet --detach "$PUBLISH_DIR" origin/gh-pages
    cleanup_publish() {
        git -C "$REPO_ROOT" worktree remove "$PUBLISH_DIR" || true
    }
    trap cleanup_publish EXIT
    cp "$STABLE_APPCAST" "$PUBLISH_DIR/appcast.xml"
    cp "$BETA_APPCAST" "$PUBLISH_DIR/appcast-beta.xml"
    git -C "$PUBLISH_DIR" add appcast.xml appcast-beta.xml
    if ! git -C "$PUBLISH_DIR" diff --cached --quiet; then
        git -C "$PUBLISH_DIR" commit -m "Update stable and beta appcasts for v$VERSION"
        git -C "$PUBLISH_DIR" push origin HEAD:gh-pages
    fi
    cleanup_publish
    trap - EXIT
    echo -e "${GREEN}✓ Both appcasts published${NC}"
fi

echo ""

echo -e "${GREEN}Step 9: Publishing DMG to Gumroad product...${NC}"

if [ "${BETA_CHANNEL:-0}" = "1" ]; then
    echo -e "${YELLOW}Beta channel; skipping Gumroad deliverable upload.${NC}"
elif [ "${SKIP_GUMROAD:-0}" = "1" ]; then
    echo -e "${YELLOW}SKIP_GUMROAD=1 set; skipping Gumroad upload.${NC}"
else
    GUMROAD_PUBLISH_ARGS=("$GUMROAD_PRODUCT_ID" "$DMG_PATH" --wait-seconds "${GUMROAD_WAIT_SECONDS:-300}")
    if ! "$PYTHON_BIN" "$GUMROAD_PUBLISHER" "${GUMROAD_PUBLISH_ARGS[@]}"; then
        echo -e "${RED}Error: the Gumroad deliverable was not published.${NC}" >&2
        echo "Everything before this step (GitHub release, Sentry, both appcasts) is already live." >&2
        echo "Once Gumroad has finished processing the upload, rerun just this step from $REPO_ROOT:" >&2
        echo "  $PYTHON_BIN scripts/publish_gumroad.py $GUMROAD_PRODUCT_ID \"${DMG_PATH#"$REPO_ROOT/"}\"" >&2
        exit 1
    fi
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "${SKIP_GH_PAGES:-0}" = "1" ] || { [ "${BETA_CHANNEL:-0}" != "1" ] && [ "${SKIP_GUMROAD:-0}" = "1" ]; }; then
    echo -e "${YELLOW}Delivery incomplete; a required delivery was skipped.${NC}"
else
    echo -e "${GREEN}Release Complete!${NC}"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo ""
echo "1. Test the update:"
echo "   - Install an older version"
echo "   - Click 'Check for Updates'"
echo "   - Verify v$VERSION is offered"
echo ""
echo "2. Announce on Reddit:"
echo "   - r/GeForceNOW"
echo "   - r/xcloud"
echo "   - r/macgaming"
echo ""
echo "Release artifacts:"
echo "  • $DMG_PATH"
echo "  • GitHub release: https://github.com/$GITHUB_USER/$REPO_NAME/releases/tag/v$VERSION"
echo "  • Appcast: $APPCAST_FILE (published to gh-pages)"
echo "  • Gumroad deliverable: product '$GUMROAD_PRODUCT_ID' (stable releases; skipped for betas)"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
