#!/bin/zsh
set -e

ROOT="${0:A:h}"
PROJECT="$ROOT/RecordCameras.xcodeproj"
# Build into a fixed folder so we always install this build, not a stale one from DerivedData.
BUILD_DIR="$ROOT/build"
XCODEBUILD="/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
APP_NAME="RecordCameras.app"
DEST="/Applications/$APP_NAME"

echo "Building $APP_NAME (Release)..."
"$XCODEBUILD" \
    -project "$PROJECT" \
    -scheme RecordCameras \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    build

SRC="$BUILD_DIR/Build/Products/Release/$APP_NAME"

if [[ ! -d "$SRC" ]]; then
    echo "Error: built app not found at $SRC"
    exit 1
fi

echo "Copying $SRC → $DEST"
rm -rf "$DEST"
cp -R "$SRC" "$DEST"

echo "Done. $APP_NAME installed to $DEST"
