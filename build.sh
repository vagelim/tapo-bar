#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/Tapo Bar.app"
RESOURCES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RESOURCES"
uv python install 3.11
PYTHON="$(uv python find --managed-python 3.11)"
BASE="$($PYTHON -c 'import sys; print(sys.base_prefix)')"
rm -rf "$RESOURCES/runtime"
cp -R "$BASE" "$RESOURCES/runtime"
uv pip install --python "$PYTHON" --target "$RESOURCES/runtime/lib/python3.11/site-packages" -r "$ROOT/requirements.txt"
cp "$ROOT/helper/bulb.py" "$RESOURCES/bulb.py"
swiftc -parse-as-library -O -target arm64-apple-macosx13.0 "$ROOT"/Sources/*.swift -o "$APP/Contents/MacOS/TapoBar" -framework SwiftUI -framework AppKit -framework Security -framework EventKit
/usr/libexec/PlistBuddy -c 'Clear dict' "$APP/Contents/Info.plist" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string local.TapoBar' -c 'Add :CFBundleName string Tapo Bar' -c 'Add :CFBundleExecutable string TapoBar' -c 'Add :CFBundlePackageType string APPL' -c 'Add :CFBundleShortVersionString string 0.1.0' -c 'Add :CFBundleVersion string 1' -c 'Add :LSMinimumSystemVersion string 13.0' -c 'Add :LSUIElement bool true' -c 'Add :NSCalendarsUsageDescription string Tapo Bar reads selected calendars to apply your meeting lighting preset.' -c 'Add :NSCalendarsFullAccessUsageDescription string Tapo Bar reads selected calendars to apply your meeting lighting preset.' -c 'Add :NSLocalNetworkUsageDescription string Tapo Bar discovers and controls your light bulbs on your local network.' -c 'Add :NSHighResolutionCapable bool true' "$APP/Contents/Info.plist"
codesign --force --sign - "$APP/Contents/MacOS/TapoBar"
codesign --force --sign - "$APP"
