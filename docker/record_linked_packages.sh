#!/bin/sh
# Records which Alpine packages ended up in the static binary, for the SBOM.
#
# A "FROM scratch" image has no package database, so an SBOM scanner finds
# nothing in it. This writes a reduced copy of the build stage's apk database,
# holding only the packages which own a file the linker read, together with
# /etc/os-release to name the distribution. The list is taken from the linker
# map, so there are no package names to maintain by hand.
#
# Usage: docker/record_linked_packages.sh <linker-map> <output-root>
set -eu

LINK_MAP="$1"
OUT_ROOT="$2"
APK_DB="lib/apk/db/installed"
LINKED_FILES="$(mktemp)"

# "LOAD <file>" in the map names every input of the link. Resolve the "../"
# parts gcc puts into library paths, and drop the leading slash, which the apk
# database does not have.
sed -n 's/^LOAD //p' "$LINK_MAP" | while read -r FILE
do
    if [ -f "$FILE" ]
    then
        readlink -f "$FILE"
    fi
done | sed 's|^/||' | sort -u > "$LINKED_FILES"

mkdir -p "$OUT_ROOT/lib/apk/db" "$OUT_ROOT/etc"

# One paragraph per package: F: is a directory, R: a file in it. Keep the
# paragraphs which own a linked file, without their file lists -- those files
# are not part of the runtime image.
awk -v LIST="$LINKED_FILES" '
BEGIN {
    while ((getline sLine < LIST) > 0)
        Linked[sLine] = 1

    RS = ""
    FS = "\n"
}
{
    sDir = ""
    sRecord = ""
    fUsed = 0

    for (i = 1; i <= NF; i++)
    {
        sTag = substr($i, 1, 2)
        sValue = substr($i, 3)

        if (sTag == "F:")
            sDir = sValue
        else if (sTag == "R:")
        {
            if ((sDir "/" sValue) in Linked)
                fUsed = 1
        }
        else if (sTag != "M:" && sTag != "Z:" && sTag != "a:")
            sRecord = sRecord $i "\n"
    }

    if (fUsed)
        print sRecord
}' "/$APK_DB" > "$OUT_ROOT/$APK_DB"

rm -f "$LINKED_FILES"

cp -L /etc/os-release "$OUT_ROOT/etc/os-release"

echo "==> packages linked into the binary:"
sed -n 's/^P://p' "$OUT_ROOT/$APK_DB"

# Fail the build rather than ship an SBOM which silently lacks a library
for PACKAGE in libmaxminddb-static musl-dev
do
    if ! grep -qx "P:$PACKAGE" "$OUT_ROOT/$APK_DB"
    then
        echo "ERROR: $PACKAGE not found among the linked packages" >&2
        exit 1
    fi
done

# nshgeoip itself is no package, so declare it in a CycloneDX file, which the
# scanner reads and merges into the SBOM
VERSION="$(sed -n 's/.*NSHGEOIP_VERSION "\(.*\)".*/\1/p' "$(dirname -- "$0")/../src/version.h")"

if [ -z "$VERSION" ]
then
    echo "ERROR: no NSHGEOIP_VERSION in src/version.h" >&2
    exit 1
fi

mkdir -p "$OUT_ROOT/usr/share/sbom"

cat > "$OUT_ROOT/usr/share/sbom/nshgeoip.cdx.json" <<EOF
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.5",
  "version": 1,
  "components": [
    {
      "type": "application",
      "name": "nshgeoip",
      "version": "$VERSION",
      "purl": "pkg:github/nashcom/nshgeoip@v$VERSION",
      "licenses": [ { "license": { "id": "Apache-2.0" } } ]
    }
  ]
}
EOF

echo "==> declared nshgeoip $VERSION"
