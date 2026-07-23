#!/bin/zsh
set -e

PROJECT="/Users/carlos/Documents/proyectos/pose2sim/RecordCamerasApp/RecordCameras.xcodeproj"
XCODEBUILD="/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
APP_NAME="RecordCameras.app"
DEST="/Applications/$APP_NAME"

echo "Building $APP_NAME (Release)..."
"$XCODEBUILD" \
    -project "$PROJECT" \
    -scheme RecordCameras \
    -configuration Release \
    build

SRC=$(find ~/Library/Developer/Xcode/DerivedData/RecordCameras-*/Build/Products/Release \
    -maxdepth 1 -name "$APP_NAME" | head -1)

if [[ -z "$SRC" ]]; then
    echo "Error: built app not found in DerivedData"
    exit 1
fi

echo "Copying $SRC → $DEST"
rm -rf "$DEST"
cp -R "$SRC" "$DEST"

echo "Done. $APP_NAME installed to $DEST"
