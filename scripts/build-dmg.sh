#!/usr/bin/env bash
set -euo pipefail
set -x

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
OLD_CWD="$(pwd -P)"
BUILD_DIR="$REPO_ROOT/build/dmg"
APP="cool-retro-term.app"
QML_DIR="$REPO_ROOT/app/qml"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
VERSION="$(git -C "$REPO_ROOT" describe --tags --always --dirty=-dirty 2>/dev/null || true)"
if [ -z "$VERSION" ]; then
    VERSION="unknown"
fi

if ! command -v qmake >/dev/null; then
    echo "qmake not found in PATH." >&2
    exit 1
fi
QT_DIR="${QT_DIR:-$(qmake -query QT_INSTALL_PREFIX)}"
QT_BIN="${QT_DIR%/}/bin"

mkdir -p "$BUILD_DIR"
rm -f "$BUILD_DIR/${APP%.app}.dmg"
pushd "$BUILD_DIR"

"$QT_BIN/qmake" CONFIG+=release "$REPO_ROOT/cool-retro-term.pro"
make -j"$JOBS"

# --- Deploy Qt frameworks & plugins (platforms/imageformats/tls/sqldrivers/...) ---
# NOTE: we deliberately do NOT pass -qmldir here. On a Nix-provided Qt,
# macdeployqt's internal call to qmlimportscanner always passes an empty
# -rootPath and fails ("qmlimportscanner: No such file or directory: \"\"")
# so no QML modules ever get deployed. We do the QML deployment ourselves
# below, which also works correctly on non-Nix Qt installs.
"$QT_BIN/macdeployqt" "$APP" -no-strip

# --- Bundle the full Qt QML module tree ourselves ---
QT_QML="$(qmake -query QT_INSTALL_QML)"
QML_DST="$APP/Contents/Resources/qml"
rm -rf "$QML_DST"
mkdir -p "$QML_DST"
cp -RL "$QT_QML/." "$QML_DST/"

# Use our freshly built QMLTermWidget plugin instead of any stock one.
rm -rf "$QML_DST/QMLTermWidget"
cp -R qmltermwidget/QMLTermWidget "$QML_DST/QMLTermWidget"

chmod -R u+w "$APP"

# qt.conf tells the app where to find its plugins and QML imports, relative
# to Contents/MacOS/cool-retro-term.
cat > "$APP/Contents/Resources/qt.conf" <<EOF
[Paths]
Plugins = PlugIns
Imports = Resources/qml
QmlImports = Resources/qml
EOF

rm -f "$APP/Contents/PlugIns/sqldrivers/"libqsql{odbc,psql,mimer}.dylib 2>/dev/null || true

# --- Relink any Qt/QML binaries copied above (they retain absolute paths
# into the Qt install prefix / Nix store) so the bundle is fully
# self-contained and portable, exactly what macdeployqt would have done had
# -qmldir worked. Walks every Mach-O file in the bundle, and for each
# external (non-system) dependency, copies the missing framework/dylib into
# Contents/Frameworks and rewrites the reference to @executable_path/...,
# recursing into newly-copied files until nothing external remains.
FRAMEWORKS_DIR="$APP/Contents/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"

is_external_dep() {
    case "$1" in
        @*|/usr/lib/*|/System/Library/*|"") return 1 ;;
        *) return 0 ;;
    esac
}

copy_framework() {
    local src_binary="$1"
    local fw_root name dst_fw
    fw_root="$(echo "$src_binary" | sed -E 's#(.*/[A-Za-z0-9_.+-]+\.framework)/.*#\1#')"
    name="$(basename "$fw_root" .framework)"
    dst_fw="$FRAMEWORKS_DIR/$name.framework"
    if [ ! -e "$dst_fw/Versions/A/$name" ]; then
        mkdir -p "$dst_fw/Versions/A"
        cp -L "$fw_root/Versions/A/$name" "$dst_fw/Versions/A/$name"
        if [ -d "$fw_root/Versions/A/Resources" ]; then
            mkdir -p "$dst_fw/Versions/A/Resources"
            cp -RL "$fw_root/Versions/A/Resources/." "$dst_fw/Versions/A/Resources/" 2>/dev/null || true
        fi
        ln -sfn A "$dst_fw/Versions/Current"
        ln -sfn "Versions/Current/$name" "$dst_fw/$name"
        [ -d "$fw_root/Versions/A/Resources" ] && ln -sfn "Versions/Current/Resources" "$dst_fw/Resources"
        chmod u+w "$dst_fw/Versions/A/$name"
        install_name_tool -id "@executable_path/../Frameworks/$name.framework/Versions/A/$name" "$dst_fw/Versions/A/$name" 2>/dev/null || true
    fi
    echo "$dst_fw/Versions/A/$name"
}

copy_flat_dylib() {
    local src="$1" name dst
    name="$(basename "$src")"
    dst="$FRAMEWORKS_DIR/$name"
    if [ ! -e "$dst" ]; then
        cp -L "$src" "$dst"
        chmod u+w "$dst"
        install_name_tool -id "@executable_path/../Frameworks/$name" "$dst" 2>/dev/null || true
    fi
    echo "$dst"
}

declare -a QUEUE=()
declare -A QUEUED=()
enqueue() {
    local abs
    abs="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
    if [ -z "${QUEUED[$abs]:-}" ]; then
        QUEUED[$abs]=1
        QUEUE+=("$abs")
    fi
}
while IFS= read -r -d '' f; do
    file -b "$f" 2>/dev/null | grep -q "Mach-O" && enqueue "$f"
done < <(find "$APP/Contents/MacOS" "$APP/Contents/PlugIns" "$APP/Contents/Resources" "$APP/Contents/Frameworks" -type f -print0 2>/dev/null)

while [ ${#QUEUE[@]} -gt 0 ]; do
    f="${QUEUE[0]}"
    QUEUE=("${QUEUE[@]:1}")
    file -b "$f" 2>/dev/null | grep -q "Mach-O" || continue
    while IFS= read -r dep; do
        is_external_dep "$dep" || continue
        case "$dep" in
            *.framework/*)
                dst_bin="$(copy_framework "$dep")"
                name="$(basename "$dst_bin")"
                install_name_tool -change "$dep" "@executable_path/../Frameworks/$name.framework/Versions/A/$name" "$f"
                enqueue "$dst_bin"
                ;;
            *.dylib)
                dst="$(copy_flat_dylib "$dep")"
                name="$(basename "$dst")"
                install_name_tool -change "$dep" "@executable_path/../Frameworks/$name" "$f"
                enqueue "$dst"
                ;;
        esac
    done < <(otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}')
done

BAD_DEPS="$(find "$APP" -type f -exec sh -c 'file -b "$1" 2>/dev/null | grep -q Mach-O && otool -L "$1" 2>/dev/null | tail -n +2 | awk "{print \$1}"' _ {} \; | grep -vE '^(@|/usr/lib/|/System/Library/)' || true)"
if [ -n "$BAD_DEPS" ]; then
    echo "WARNING: bundle still references external paths:" >&2
    echo "$BAD_DEPS" >&2
fi

# Remove stale signatures and ad-hoc sign so Gatekeeper doesn't report corruption.
codesign --remove-signature "$APP" 2>/dev/null || true
find "$APP" -name "_CodeSignature" -type d -exec rm -rf {} + 2>/dev/null || true
codesign --force --deep --sign - "$APP"
DMG_OUT="${APP%.app}-${VERSION}.dmg"
hdiutil create -volname "${APP%.app}" -srcfolder "$APP" -ov -format UDZO "$DMG_OUT"
mv "$BUILD_DIR/$DMG_OUT" "$OLD_CWD/$DMG_OUT"
popd
