#!/bin/bash
# OrbitMonitor Release Script
# Usage: ./sign-and-publish.sh /path/to/OrbitMonitor.dmg 1.1 "Bug fixes and improvements"
#
# Prerequisites:
#   - Sparkle ed25519 private key in your Keychain (generated via generate_keys)
#   - Sparkle tools in /tmp/bin/ (from Sparkle-2.8.0.tar.xz)
#   - DMG must be notarised and stapled before signing

set -e

DMG_PATH="$1"
VERSION="$2"
NOTES="$3"

if [ -z "$DMG_PATH" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <path-to-dmg> <version> [release-notes]"
    echo "Example: $0 ~/Desktop/OrbitMonitor.dmg 1.1 'Bug fixes'"
    exit 1
fi

if [ ! -f "$DMG_PATH" ]; then
    echo "Error: DMG not found at $DMG_PATH"
    exit 1
fi

SPARKLE_TOOLS="/tmp/bin"
if [ ! -f "$SPARKLE_TOOLS/sign_update" ]; then
    echo "Error: Sparkle tools not found at $SPARKLE_TOOLS"
    echo "Download from: https://github.com/sparkle-project/Sparkle/releases"
    exit 1
fi

echo "=== OrbitMonitor Release ==="
echo "DMG: $DMG_PATH"
echo "Version: $VERSION"
echo ""

# Sign the DMG with ed25519
echo "Signing with ed25519..."
SIGNATURE=$("$SPARKLE_TOOLS/sign_update" "$DMG_PATH" 2>&1 | grep "sparkle:edSignature" | sed 's/.*sparkle:edSignature="\(.*\)".*/\1/')

if [ -z "$SIGNATURE" ]; then
    # Newer versions output differently
    SIGNATURE=$("$SPARKLE_TOOLS/sign_update" "$DMG_PATH" 2>&1)
    echo "Raw output: $SIGNATURE"
fi

FILE_SIZE=$(stat -f%z "$DMG_PATH")
PUB_DATE=$(date -u +"%a, %d %b %Y %H:%M:%S +0000")

echo "Signature: ${SIGNATURE:0:20}..."
echo "File size: $FILE_SIZE bytes"
echo "Date: $PUB_DATE"
echo ""

# Generate appcast item
cat <<EOF

=== Add this item to appcast.xml ===

    <item>
      <title>Version $VERSION</title>
      <description><![CDATA[
        <p>${NOTES:-New version available}</p>
      ]]></description>
      <pubDate>$PUB_DATE</pubDate>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure
        url="https://api.orbit.money/releases/OrbitMonitor-${VERSION}.dmg"
        sparkle:version="$VERSION"
        sparkle:shortVersionString="$VERSION"
        type="application/octet-stream"
        sparkle:edSignature="$SIGNATURE"
        length="$FILE_SIZE"
      />
    </item>

EOF

echo "=== Done ==="
echo "Next steps:"
echo "1. Upload DMG to https://api.orbit.money/releases/OrbitMonitor-${VERSION}.dmg"
echo "2. Update appcast.xml with the item above"
echo "3. Deploy appcast.xml to https://api.orbit.money/v1/appcast.xml"
