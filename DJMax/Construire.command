#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
echo "Compilation de DJMax…"
swift build -c release
mkdir -p DJMax.app/Contents/MacOS
temporary=$(mktemp DJMax.app/Contents/MacOS/.DJMax.XXXXXX)
trap 'rm -f "$temporary"' EXIT
cp .build/release/DJMax "$temporary"
chmod 755 "$temporary"
mv -f "$temporary" DJMax.app/Contents/MacOS/DJMax
cp Info.plist DJMax.app/Contents/Info.plist
touch DJMax.app
echo "DJMax.app est prête dans le dossier DJMax. Ouvre-la depuis le Finder."
