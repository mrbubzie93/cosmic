#!/usr/bin/env bash
set -Eeuo pipefail

readonly cosmic_tag=epoch-1.12.0
readonly cosmic_commit=8653f82a0094894ef69c685923e5f78371b70f8c
readonly rust_version=1.95.0
readonly just_version=1.59.0
readonly rustup_version=1.29.0
readonly rustup_sha256=9732d6c5e2a098d3521fca8145d826ae0aaa067ef2385ead08e6feac88fa5792
readonly package_name=cosmic-desktop-source
readonly package_version="${cosmic_tag#epoch-}-1"
readonly upstream=https://github.com/pop-os/cosmic-epoch.git

usage() {
    cat <<'HELP'
Usage: ./build-cosmic-debian-arm64.sh [--build-only] [--jobs N] [--work-dir DIR]

Build COSMIC Epoch 1.12.0 from source on Debian testing (forky) or Debian 13
(trixie) arm64.
The script installs build prerequisites through Apt, compiles as your user,
then installs a local .deb. Run it as a regular user with sudo access.

  --build-only     Produce the .deb without installing COSMIC.
  --jobs N         Set Cargo's parallel job count (default: 2).
  --work-dir DIR   Keep sources, toolchain and package in DIR
                   (default: ~/.cache/cosmic-source, or under XDG_CACHE_HOME).
  -h, --help       Show this help.

Allow several hours and tens of GB of free disk space. For a low-memory
machine, use --jobs 1. Use a Wayland-capable login manager to select COSMIC.
HELP
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

build_only=false
jobs=2
work_dir="${XDG_CACHE_HOME:-$HOME/.cache}/cosmic-source"

while (($#)); do
    case $1 in
        --build-only)
            build_only=true
            shift
            ;;
        --jobs)
            [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die '--jobs requires a positive integer.'
            jobs=$2
            shift 2
            ;;
        --work-dir)
            [[ -n ${2:-} && $2 != -* ]] || die '--work-dir requires a directory.'
            work_dir=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1. Run with --help for usage."
            ;;
    esac
done

[[ $EUID != 0 ]] || die 'Run this script as your regular user. It invokes sudo for Apt.'
[[ -r /etc/os-release ]] || die 'Missing /etc/os-release.'
# shellcheck disable=SC1091
. /etc/os-release
[[ ${ID:-} == debian ]] || die 'This script requires Debian.'
case ${VERSION_CODENAME:-} in
    forky|trixie) ;;
    *) die 'This script targets Debian testing (forky) and Debian 13 (trixie).' ;;
esac
[[ $(dpkg --print-architecture) == arm64 && $(uname -m) == aarch64 ]] ||
    die 'This script requires a Debian arm64 userspace and an aarch64 kernel.'
command -v sudo >/dev/null || die 'Install sudo and run as a user with sudo access.'

work_dir=$(realpath -m -- "$work_dir")
# Several upstream Just recipes interpolate paths directly into shell commands.
[[ $work_dir =~ ^/[a-zA-Z0-9_./+-]+$ && $work_dir != / ]] ||
    die 'Choose a work directory without spaces or shell metacharacters.'
mkdir -p -- "$work_dir"
exec 9>"$work_dir/.build.lock"
flock -n 9 || die "A COSMIC build is already using $work_dir."

build_deps=(
    build-essential ca-certificates clang cmake curl desktop-file-utils dpkg-dev
    gettext git git-lfs intltool libclang-dev libdav1d-dev libdbus-1-dev
    libdisplay-info-dev libdrm-dev libegl-dev libexpat1-dev libflatpak-dev
    libfontconfig-dev libfreetype-dev libgbm-dev libglib2.0-dev libglvnd-dev
    libgstreamer-plugins-base1.0-dev libgstreamer1.0-dev libheif-dev libinput-dev
    libpam0g-dev libpipewire-0.3-dev libpixman-1-dev libpulse-dev libseat-dev
    libspa-0.2-dev libssl-dev libsystemd-dev libudev-dev libwayland-dev libxcb1-dev
    libxkbcommon-dev lld meson nasm ninja-build pkg-config zlib1g-dev
)
printf 'Installing Debian build prerequisites.\n'
sudo apt-get update
sudo apt-get install --yes --no-install-recommends "${build_deps[@]}"

# Keep the toolchain and Cargo cache local to this build.
export CARGO_HOME="$work_dir/cargo"
export RUSTUP_HOME="$work_dir/rustup"
export RUSTUP_TOOLCHAIN="$rust_version"
export PATH="$CARGO_HOME/bin:$PATH"
export CARGO_BUILD_JOBS="$jobs"
export CARGO_PROFILE_RELEASE_STRIP=debuginfo
export CARGO_NET_GIT_FETCH_WITH_CLI=true
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET CARGO_BUILD_BUILD_DIR

if [[ ! -x $CARGO_HOME/bin/rustup ]]; then
    rustup_url="https://static.rust-lang.org/rustup/archive/$rustup_version/aarch64-unknown-linux-gnu/rustup-init"
    curl --fail --silent --show-error --location --retry 3 \
        --output "$work_dir/rustup-init" "$rustup_url"
    printf '%s  %s\n' "$rustup_sha256" "$work_dir/rustup-init" | sha256sum --check
    chmod 0755 "$work_dir/rustup-init"
    "$work_dir/rustup-init" -y --no-modify-path --default-toolchain none
    rm -- "$work_dir/rustup-init"
fi
rustup toolchain install "$rust_version" --profile minimal --component rust-src
if [[ ! -x $CARGO_HOME/bin/just ]] || [[ $("$CARGO_HOME/bin/just" --version) != "just $just_version" ]]; then
    cargo install just --version "=$just_version" --locked --force
fi

source_dir="$work_dir/cosmic-epoch-$cosmic_tag"
if [[ ! -d $source_dir/.git ]]; then
    git clone --depth 1 --branch "$cosmic_tag" -- "$upstream" "$source_dir"
fi
[[ $(git -C "$source_dir" rev-parse HEAD) == "$cosmic_commit" ]] ||
    die "Unexpected COSMIC revision in $source_dir."
git -C "$source_dir" -c filter.lfs.process='git-lfs filter-process' \
    -c filter.lfs.required=true submodule update --init --recursive --depth 1 --jobs "$jobs"
# Fetch LFS files even when resuming a checkout made without the LFS filter.
git -C "$source_dir" submodule foreach --recursive 'git lfs pull'

staging_dir=$(mktemp -d "$work_dir/stage.XXXXXXXX")
trap 'rm -rf -- "$staging_dir"' EXIT
trap 'printf "Build failed at line %s. Sources and compiled targets remain in %s.\n" "$LINENO" "$work_dir" >&2' ERR
umask 022
package_root="$staging_dir/$package_name"
mkdir -p "$package_root/DEBIAN"

# The portal now has a build-release recipe. Its old debug=0 variable is gone.
sed 's|cd xdg-desktop-portal-cosmic && {{ just }} debug=0|cd xdg-desktop-portal-cosmic \&\& {{ just }} build-release|' \
    "$source_dir/justfile" > "$staging_dir/epoch.just"
printf 'Building and staging COSMIC %s.\n' "$cosmic_tag"
just --justfile "$staging_dir/epoch.just" --working-directory "$source_dir" \
    install "$package_root" /usr

# The locker uses this PAM service even when an existing display manager logs users in.
install -Dm0644 "$source_dir/cosmic-greeter/debian/cosmic-greeter.pam" \
    "$package_root/etc/pam.d/cosmic-greeter"
printf '/etc/pam.d/cosmic-greeter\n' > "$package_root/DEBIAN/conffiles"

sound_build="$staging_dir/sounds"
meson setup "$sound_build" "$source_dir/cosmic-sound-theme" --prefix /usr
meson compile -C "$sound_build"
DESTDIR="$package_root" meson install -C "$sound_build" --no-rebuild

[[ -x $package_root/usr/bin/start-cosmic &&
   -x $package_root/usr/bin/cosmic-comp &&
   -f $package_root/usr/share/wayland-sessions/cosmic.desktop &&
   -x $package_root/usr/libexec/xdg-desktop-portal-cosmic ]] ||
    die 'One or more core COSMIC session files are missing from the staged install.'

# Resolve Debian runtime library dependencies from the staged ELF binaries.
mkdir "$staging_dir/debian"
printf 'Source: %s\n\nPackage: %s\nArchitecture: arm64\n' "$package_name" "$package_name" \
    > "$staging_dir/debian/control"
elf_files=()
while IFS= read -r -d '' file; do
    if readelf -h "$file" >/dev/null 2>&1; then
        elf_files+=("-e$file")
    fi
done < <(find "$package_root/usr" -type f -perm /111 -print0)
(("${#elf_files[@]}")) || die 'No compiled ELF binaries found in the staged package.'
library_deps=$(cd "$staging_dir" && dpkg-shlibdeps -O "${elf_files[@]}")
[[ $library_deps == shlibs:Depends=* ]] || die 'Could not resolve shared-library dependencies.'
library_deps=${library_deps#shlibs:Depends=}

cat > "$package_root/DEBIAN/control" <<CONTROL
Package: $package_name
Version: $package_version
Architecture: arm64
Section: x11
Priority: optional
Maintainer: Local COSMIC Build <root@localhost>
Installed-Size: $(du -sk "$package_root" | cut -f1)
Depends: $library_deps, dbus-user-session, dconf-gsettings-backend, fonts-open-sans, libgl1-mesa-dri, libpam-systemd, polkitd, xdg-desktop-portal, xdg-desktop-portal-gtk, xwayland
Recommends: accountsservice, desktop-file-utils, flatpak, gnome-keyring, gstreamer1.0-plugins-good, mesa-vulkan-drivers, network-manager, pipewire-audio | pulseaudio, switcheroo-control, udisks2, upower
Homepage: https://github.com/pop-os/cosmic-epoch
Description: COSMIC desktop built from upstream source
 COSMIC Wayland session, desktop components, applications and portal.
CONTROL

deb_file="$work_dir/${package_name}_${package_version}_arm64.deb"
dpkg-deb --root-owner-group -Zzstd --build "$package_root" "$staging_dir/package.deb"
mv -f -- "$staging_dir/package.deb" "$deb_file"
printf 'Package built at %s\n' "$deb_file"
if [[ $build_only == false ]]; then
    # Refresh credentials after a long compile and let Apt show its install plan.
    sudo apt install "$deb_file"
    printf 'COSMIC is installed. Log out and select COSMIC in your Wayland-capable login manager.\n'
fi