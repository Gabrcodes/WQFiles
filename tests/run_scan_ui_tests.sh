#!/usr/bin/env bash
# An explicitly selected disposable simulator, driven without opening Simulator.app.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
: "${WQ_SIMULATOR_UDID:?Set WQ_SIMULATOR_UDID to a disposable booted iOS simulator}"
OUT=$(mktemp -d "$ROOT/.work/tests/ui.XXXXXX")
APP="$OUT/WQScanUITests.app"
mkdir -p "$APP"
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
FLAGS=(-fobjc-arc -fmodules "-fmodules-cache-path=$OUT/modules" -target arm64-apple-ios15.0-simulator -isysroot "$SDK" -Wall -Wextra -Werror -O1 -DWQ_SCAN_UI_TESTING)
xcrun --sdk iphonesimulator clang "${FLAGS[@]}" -Dmain=WQProductionMain -c main.m -o "$OUT/main.o"
xcrun --sdk iphonesimulator clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
    WQCore.m WQAccess.m WQScanTask.m WQLocalization.m WQLaunchServices.m WQUI.m WQSharing.m WQApps.m WQCache.m WQPlistEditor.m WQHexViewer.m WQSQLiteViewer.m WQSQLiteSave.m WQHealth.m WQTrash.m WQArchive.m WQSyntax.m WQMediaStream.m WQWebServer.m WQTheme.m WQInspector.m WQShortcuts.m WQCrash.m WQHotdog.m WQWindows.m tests/WQScanUITests.m "$OUT/main.o" -o "$APP/WQScanUITests"
cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>cz.kolbi.wqfiles.scan-tests</string><key>CFBundleExecutable</key><string>WQScanUITests</string><key>CFBundleName</key><string>WQ Scan Tests</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string><key>MinimumOSVersion</key><string>15.0</string><key>LSRequiresIPhoneOS</key><true/><key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict><key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
BUNDLE=cz.kolbi.wqfiles.scan-tests
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl uninstall "$WQ_SIMULATOR_UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl install "$WQ_SIMULATOR_UDID" "$APP"
DATA=$(xcrun simctl get_app_container "$WQ_SIMULATOR_UDID" "$BUNDLE" data)
wait_marker() {
    for ((attempt=0; attempt<60; attempt++)); do
        if [[ -f "$DATA/Documents/$1" ]]; then return 0; fi
        if compgen -G "$DATA/Documents/FAIL-*" >/dev/null; then ls "$DATA/Documents/FAIL-"*; return 1; fi
        sleep 1
    done
    echo "Timed out waiting for $1; app data: $DATA" >&2
    return 1
}
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE"
wait_marker ready-for-background
xcrun simctl launch "$WQ_SIMULATOR_UDID" com.apple.Preferences
wait_marker background-paused
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE"
wait_marker ready-to-terminate
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" recover
wait_marker recovery-passed
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/recovered-screen.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Windows (#121): open, switch and close; then a relaunch brings them back.
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" windows
wait_marker switcher-shown
sleep 1
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/windows-switcher.png"
wait_marker windows-ready
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/windows-screen.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" windows-relaunch
wait_marker windows-passed
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/windows-relaunched.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# A bottom bar that went missing comes back (#128).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" bottom-bar
wait_marker bottom-bar-passed
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/bottom-bar.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Names for backups (#139) and Favorites (#136).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" names
wait_marker backup-named
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/backup-named.png"
wait_marker favorite-named
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/favorite-named.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Minimal Home with Favorites as rows (issue #123), for a look.
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" minimal-home
wait_marker minimal-home-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/minimal-home.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Disk Usage: slices, Other, drilling down (#133).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" disk-usage
wait_marker disk-usage-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/disk-usage.png"
wait_marker disk-usage-progress
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/disk-usage-progress.png"
wait_marker disk-usage-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Import Folder over an existing folder asks and merges (#132).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" merge-folder
wait_marker merge-asked
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/merge-folder.png"
wait_marker merge-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Moving a folder where one of that name exists asks and merges (#134).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" move-folder
wait_marker move-asked
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/move-folder.png"
wait_marker move-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Save to Files: files and folders without a ZIP (#143).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" save-files
for shot in save-files-bar save-files-picker; do
    wait_marker "$shot"
    sleep 1
    xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/$shot.png"
done
wait_marker save-files-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# A very long name doesn't cover Cancel while moving (#141).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" move-bar
wait_marker move-bar-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/move-bar.png"
wait_marker move-bar-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Move's first-time note, Rename first, Delete Permanently, Parent Folder, and
# App Data that waits for a pull (#135, #138).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" folder-actions
for shot in delete-asked permanent-asked parent-shown app-data-waiting; do
    wait_marker "$shot"
    xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/$shot.png"
done
wait_marker folder-actions-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Search in the plist editor (#126).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" plist-search
wait_marker plist-search-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/plist-search.png"
wait_marker plist-search-opened
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/plist-search-opened.png"
wait_marker plist-search-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Get Info locks and unlocks a file (#101).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" lock-file
wait_marker lock-asked
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/lock-file.png"
wait_marker lock-locked
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/lock-locked.png"
wait_marker lock-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# WebP opens as a picture and GIFs play (#129).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" pictures
wait_marker pictures-shown
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Pictures zoom and open in full screen, videos too (#140).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" viewer
for shot in viewer-picture viewer-zoomed viewer-bars viewer-video; do
    wait_marker "$shot"
    xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/$shot.png"
done
wait_marker viewer-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# The Apps list under the theme.
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" apps-list
wait_marker apps-list-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/apps-list.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Compact List and swipe to rename (issue #127).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" compact-list
wait_marker compact-list-shown
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/compact-list.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Search in the text viewer (issue #126).
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" text-find
wait_marker text-find-shown
sleep 1
xcrun simctl io "$WQ_SIMULATOR_UDID" screenshot "$OUT/text-find.png"
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
# Wi-Fi sharing uploads against the real server: the check before sending,
# refusals that reach the browser, and a normal upload.
xcrun simctl launch "$WQ_SIMULATOR_UDID" "$BUNDLE" wifi-upload
wait_marker wifi-upload-done
xcrun simctl terminate "$WQ_SIMULATOR_UDID" "$BUNDLE"
printf 'UIKit navigation, reconstruction, background/foreground, relaunch, windows, Wi-Fi upload, text search, compact list, Apps list, picture and video viewer, folder merge, move bar, Save to Files and disk usage checks: PASS\nArtifacts: %s\n' "$OUT"
