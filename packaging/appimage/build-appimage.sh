#!/usr/bin/env bash
set -euo pipefail

readonly SHARUN_REVISION=1ba082176a85c25c0f82eb282e5e9f218ae4c58c
readonly SHARUN_SHA256=cfa8b0462551c385b5d3602a8b7ecb08a50b428f71d9562636500a76923bfecd

usage() {
    cat <<'EOF'
Usage: build-appimage.sh <build-dir> <install-prefix> <output-dir>

Package an installed desktop build of Okular as a Sharun-based AppImage.
The build must have been configured with install-prefix as CMAKE_INSTALL_PREFIX
and installed with cmake --install. The version is read from the configured
CMake build.
EOF
}

if [[ $# -ne 3 ]]; then
    usage >&2
    exit 2
fi

build_dir=$(cd "$1" && pwd -P)
install_prefix=$(cd "$2" && pwd -P)
output_dir=$3
version_header="$build_dir/core/version.h"
if [[ ! -f "$version_header" ]]; then
    echo "Missing generated version header: $version_header; configure the CMake build first" >&2
    exit 1
fi
source_version=$(awk -F '"' '$1 ~ /^#define OKULAR_VERSION_STRING / { print $2; exit }' "$version_header")
if [[ ! "$source_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Could not read a valid OKULAR_VERSION_STRING from $version_header" >&2
    exit 1
fi
version="v$source_version"
manifest="$build_dir/install_manifest.txt"
desktop="$install_prefix/share/applications/org.kde.okular.desktop"
icon="$install_prefix/share/icons/hicolor/128x128/apps/okular.png"

if [[ ! -f "$manifest" ]]; then
    echo "Missing CMake install manifest: $manifest" >&2
    exit 1
fi
if [[ ! -x "$install_prefix/bin/okular" ]]; then
    echo "Missing installed Okular executable: $install_prefix/bin/okular" >&2
    exit 1
fi
if [[ ! -f "$desktop" ]]; then
    echo "Missing installed desktop entry: $desktop" >&2
    exit 1
fi
if [[ ! -f "$icon" ]]; then
    icon=$(find "$install_prefix/share/icons/hicolor" -type f -name okular.png -print -quit)
fi
if [[ -z "$icon" || ! -f "$icon" ]]; then
    echo "Could not find an installed Okular icon under $install_prefix/share/icons" >&2
    exit 1
fi

for command in curl readelf sha256sum patchelf; do
    if ! command -v "$command" >/dev/null 2>&1; then
        echo "Required command not found: $command" >&2
        exit 1
    fi
done

mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd -P)
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
mkdir -p "$work_dir/tmp"

sharun="$work_dir/quick-sharun.sh"
curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/pkgforge-dev/Anylinux-AppImages/$SHARUN_REVISION/useful-tools/quick-sharun.sh" \
    --output "$sharun"
printf '%s  %s\n' "$SHARUN_SHA256" "$sharun" | sha256sum --check --status || {
    echo "The downloaded quick-sharun.sh did not match its pinned SHA-256 checksum" >&2
    exit 1
}
chmod +x "$sharun"

app_binaries=()
application_data=()
has_main_binary=false
while IFS= read -r installed_file; do
    case "$installed_file" in
        "$install_prefix"/*) ;;
        *) continue ;;
    esac
    if [[ ! -f "$installed_file" ]]; then
        continue
    fi
    if readelf -h "$installed_file" >/dev/null 2>&1; then
        app_binaries+=("$installed_file")
        if [[ "$installed_file" == "$install_prefix/bin/okular" ]]; then
            has_main_binary=true
        fi
    elif [[ "$installed_file" == "$install_prefix/share/"* ]]; then
        application_data+=("$installed_file")
    fi
done < "$manifest"

if [[ "$has_main_binary" != true ]]; then
    echo "CMake install manifest does not include $install_prefix/bin/okular" >&2
    exit 1
fi

package_dir="$work_dir/output"
appdir="$work_dir/AppDir"
mkdir -p "$package_dir"
for installed_file in "${application_data[@]}"; do
    relative_path=${installed_file#"$install_prefix/share/"}
    destination="$appdir/share/$relative_path"
    mkdir -p "${destination%/*}"
    cp -L "$installed_file" "$destination"
done
(
    cd "$work_dir"
    export APPDIR="$appdir" OUTPATH="$package_dir" TMPDIR="$work_dir/tmp"
    export MAIN_BIN=okular VERSION="$source_version" DESKTOP="$desktop" ICON="$icon"
    export DEPLOY_QT=1 DEPLOY_KF=1 DEPLOY_DATADIR=0 STRACE_MODE=1
    export I_WANT_FAT_APPIMAGE=1
    OUTPUT_APPIMAGE=0 "$sharun" "${app_binaries[@]}"

    # KDE and Qt may install plugins under different library directories.
    plugin_paths=()
    while IFS= read -r -d '' plugin_dir; do
        plugin_root=${plugin_dir%/*}
        plugin_paths+=("\${SHARUN_DIR}/${plugin_root#"$appdir/"}")
    done < <(find "$appdir/lib" -type d \( -name platforms -o -name okular_generators \) -print0)
    if [[ ${#plugin_paths[@]} -eq 0 ]]; then
        echo "No bundled Qt or Okular plugin directories found" >&2
        exit 1
    fi
    plugin_path=$(IFS=:; echo "${plugin_paths[*]}")
    printf 'SHARUN_ALLOW_QT_PLUGIN_PATH=1\nQT_PLUGIN_PATH=%s\n' "$plugin_path" >> "$appdir/.env"
    "$sharun" --make-appimage
)

shopt -s nullglob
appimages=("$package_dir"/*.AppImage)
if [[ ${#appimages[@]} -ne 1 ]]; then
    echo "Expected Sharun to produce one AppImage; found ${#appimages[@]}" >&2
    exit 1
fi

architecture=$(uname -m)
destination="$output_dir/Okular-$version-$architecture.AppImage"
if [[ -e "$destination" ]]; then
    echo "Refusing to overwrite existing file: $destination" >&2
    exit 1
fi
mv "${appimages[0]}" "$destination"
echo "Created $destination"
