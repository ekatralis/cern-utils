#!/usr/bin/env bash

set -euo pipefail

# EOS release series to install. Must exist in the repository as
# <codename>/tag/<series> and <codename>/deps/<series>.
# Override with: sudo EOS_SERIES=5.4 ./install_eos_ubuntu.sh
EOS_SERIES="${EOS_SERIES:-5.5}"

EOS_REPO_HOST="storage-ci.web.cern.ch/storage-ci"
EOS_REPO_PATH="${EOS_REPO_HOST}/ubuntu/eos/diopside"
XRD_REPO="https://xrootd.web.cern.ch/ubuntu"

EOS_KEY=/etc/apt/trusted.gpg.d/storage-ci.gpg
XRD_KEY=/etc/apt/trusted.gpg.d/xrootd.asc
EOS_LIST=/etc/apt/sources.list.d/eos-client.list
XRD_LIST=/etc/apt/sources.list.d/xrootd.list

FORCE=false
REMOVE=false

log() { echo "[Installer] $*"; }
die() { echo "[Installer] ERROR: $*" >&2; exit 1; }

show_help() {
cat <<EOF
EOS installer for Ubuntu systems. Script must be run with root privileges

Usage:
  install_eos_ubuntu.sh [OPTIONS]

Options:
  --force      Remove existing EOS packages and configuration, then reinstall
  --remove     Remove EOS packages and configuration, then exit
  --help       Show this help message

Environment:
  EOS_SERIES   EOS release series to install (default: 5.5)

Examples:
  sudo ./install_eos_ubuntu.sh
  sudo ./install_eos_ubuntu.sh --force
  sudo EOS_SERIES=5.4 ./install_eos_ubuntu.sh --force
  sudo ./install_eos_ubuntu.sh --remove
EOF
}

# Every mount at or below /eos, deepest first.
eos_mounts() {
    awk '$2 == "/eos" || index($2, "/eos/") == 1 { print $2 }' /proc/self/mounts | sort -r
}

# Installed (or half-installed) EOS packages, including the bundled XRootD.
eos_packages() {
    { dpkg-query -W -f='${db:Status-Abbrev}|${Package}\n' \
        eos-client 'eos-fusex*' 'eos-xrootd*' 'libeosxrd*' 'libeosxrootd*' \
        2>/dev/null || true; } \
        | awk -F'|' '$1 !~ /^un/ { print $2 }' | sort -u
}

# /eos is a gateway to live storage: NEVER use "rm -r" on it.
# Unmount everything, then rmdir, which can only remove an empty directory.
remove_eos_mountpoint() {
    local mnt mounts

    systemctl stop autofs 2>/dev/null || true
    if systemctl is-active --quiet autofs; then
        die "autofs is still running; refusing to touch /eos"
    fi

    mounts="$(eos_mounts)"
    while IFS= read -r mnt; do
        [[ -n "$mnt" ]] || continue
        log "Unmounting ${mnt}"
        umount "$mnt" || die "Cannot unmount ${mnt}. Find what uses it with 'fuser -vm ${mnt}', close it and rerun. autofs is stopped; 'systemctl start autofs' brings it back."
    done <<< "$mounts"

    [[ -z "$(eos_mounts)" ]] || die "Something is still mounted under /eos; nothing was deleted"

    if [[ -d /eos && ! -L /eos ]]; then
        rmdir /eos || die "/eos is not empty although nothing is mounted there. Inspect it by hand; nothing was deleted."
    elif [[ -e /eos || -L /eos ]]; then
        die "/eos is not a plain directory. Inspect it by hand; nothing was deleted."
    fi
}

purge_eos() {
    local -a pkgs

    remove_eos_mountpoint

    # Remove the bundled XRootD libraries too: the 5.4 and 5.5 series ship
    # the same file in differently named packages, so leftovers break upgrades.
    mapfile -t pkgs < <(eos_packages)
    if [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' xrootd-client 2>/dev/null || true)" == i* ]]; then
        pkgs+=(xrootd-client)
    fi
    if (( ${#pkgs[@]} > 0 )); then
        log "Purging: ${pkgs[*]}"
        # apt refuses to work on a half-finished install; dpkg can still purge it.
        apt-get purge -y "${pkgs[@]}" \
            || dpkg --purge "${pkgs[@]}" \
            || die "Could not purge the EOS packages; configuration left in place"
    fi

    rm -rf /etc/eos
    rm -f /etc/auto.eos /etc/auto.master.d/eos.autofs
    rm -f "$EOS_LIST" "$XRD_LIST" "$EOS_KEY" "$XRD_KEY"
}

check_distro() {
    local release components component xrd_dists

    log "Checking repository support for Ubuntu ${CODENAME}, EOS ${EOS_SERIES}"

    release="$(curl -fsSL "https://${EOS_REPO_PATH}/dists/${CODENAME}/Release")" \
        || die "EOS repository does not support Ubuntu codename ${CODENAME} (or is unreachable)"
    components=" $(sed -n 's/^Components:[[:space:]]*//p' <<< "$release") "
    for component in "${CODENAME}/tag/${EOS_SERIES}" "${CODENAME}/deps/${EOS_SERIES}"; do
        [[ "$components" == *" ${component} "* ]] \
            || die "EOS repository has no component '${component}'. Available:${components}"
    done

    xrd_dists="$(curl -fsSL "${XRD_REPO}/conf/distributions")" \
        || die "Cannot reach the XRootD repository"
    grep -qw -- "$CODENAME" <<< "$xrd_dists" \
        || die "XRootD repository does not support Ubuntu codename ${CODENAME}"
}

enable_browse_mode() {
    local conf=/etc/autofs.conf
    if grep -Eq '^[[:space:]]*browse_mode[[:space:]]*=' "$conf"; then
        sed -i -E 's/^[[:space:]]*browse_mode[[:space:]]*=.*/browse_mode = yes/' "$conf"
    else
        sed -i -E '/^\[[[:space:]]*autofs[[:space:]]*\]/a browse_mode = yes' "$conf"
    fi
}

for arg in "$@"; do
    case "$arg" in
        --help|-h) show_help; exit 0 ;;
        --remove)  REMOVE=true ;;
        --force)   FORCE=true ;;
        *)
            echo "Unknown option: $arg"
            echo "Use --help for usage information"
            exit 1
            ;;
    esac
done

[[ $EUID -eq 0 ]] || die "Run as root or with sudo"
[[ -f /etc/os-release ]] || die "Are you sure that you are running this in the correct os?"
# shellcheck disable=SC1091
source /etc/os-release
if [[ "${ID:-}" != "ubuntu" && "${ID_LIKE:-}" != *ubuntu* ]]; then
    die "This script only works with ubuntu based systems"
fi
# UBUNTU_CODENAME is also right on derivatives such as Linux Mint.
CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
[[ -n "$CODENAME" ]] || die "Cannot determine the Ubuntu codename"

if [[ "$REMOVE" == true ]]; then
    purge_eos
    systemctl restart autofs 2>/dev/null || true
    log "EOS successfully removed"
    exit 0
fi

if [[ "$FORCE" != true ]]; then
    if [[ -e /eos || -e /etc/eos || -e /etc/auto.eos || -e /etc/auto.master.d/eos.autofs \
          || -n "$(eos_packages)" ]]; then
        die "EOS appears to be already installed on this system. Use --force to force a clean reinstall"
    fi
fi

# Run every check before removing anything, so a failure leaves the system as it was.
if ! command -v curl >/dev/null || ! command -v gpg >/dev/null; then
    apt-get update
    apt-get install -y curl gpg
fi
check_distro

TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
log "Downloading repository keys"
curl -fsSL "https://${EOS_REPO_HOST}/storageci.key" -o "$TMP/storage-ci.asc"
gpg --batch --yes --dearmor -o "$TMP/storage-ci.gpg" "$TMP/storage-ci.asc"
curl -fsSL https://xrootd.web.cern.ch/repo/RPM-GPG-KEY.txt -o "$TMP/xrootd.asc"

if [[ "$FORCE" == true ]]; then
    purge_eos
fi

log "Configuring eos repositories and installing client"
install -m 644 "$TMP/storage-ci.gpg" "$EOS_KEY"
install -m 644 "$TMP/xrootd.asc" "$XRD_KEY"

ARCH="$(dpkg --print-architecture)"
# tag = releases, deps = matching dependencies. "commit" (CI builds) is left out
# on purpose: apt would prefer those builds over the releases.
echo "deb [arch=${ARCH}] http://${EOS_REPO_PATH} ${CODENAME} ${CODENAME}/tag/${EOS_SERIES} ${CODENAME}/deps/${EOS_SERIES}" > "$EOS_LIST"
echo "deb [arch=${ARCH}] ${XRD_REPO} ${CODENAME} stable" > "$XRD_LIST"

others="$(grep -rlF "$EOS_REPO_HOST" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | grep -vxF "$EOS_LIST" || true)"
if [[ -n "$others" ]]; then
    log "WARNING: other apt files also use the EOS repository and may mix versions:"
    echo "$others"
fi

apt-get update
apt-get install -y eos-client eos-fusex autofs

# Create eos mountpoint
mkdir -p /eos

log "Creating EOS fuse config files in /etc/eos/"
mkdir -p /etc/eos /etc/auto.master.d
for letter in {a..z}; do
    cat > "/etc/eos/fuse.home-${letter}.conf" <<EOF
{"name": "home-${letter}", "hostport": "eoshome-${letter}.cern.ch", "remotemountdir": "/eos/user/${letter}/"}
EOF
    cat > "/etc/eos/fuse.project-${letter}.conf" <<EOF
{"name": "project-${letter}", "hostport": "eosproject-${letter}.cern.ch", "remotemountdir": "/eos/project/${letter}/"}
EOF
done

cat > /etc/eos/fuse.project.conf <<EOF
{"name":"project","hostport":"eosproject-fuse.cern.ch","remotemountdir":"/eos/project/","rm-rf-protect-levels":1}
EOF
cat > /etc/eos/fuse.user.conf <<EOF
{"name":"user","hostport":"eosuser-fuse.cern.ch","remotemountdir":"/eos/user/","rm-rf-protect-levels":2}
EOF

log "Creating eos autofs config"
{
    echo "user      -fstype=eosx,fsname=user       :eosxd"
    echo "project   -fstype=eosx,fsname=project    :eosxd"
    for letter in {a..z}; do
        echo "home-${letter}    -fstype=eosx,fsname=home-${letter}     :eosxd"
    done
    for letter in {a..z}; do
        echo "project-${letter} -fstype=eosx,fsname=project-${letter}  :eosxd"
    done
} > /etc/auto.eos
echo "/eos /etc/auto.eos --timeout=600" > /etc/auto.master.d/eos.autofs

log "Enabling autofs browse_mode"
enable_browse_mode

log "Restarting autofs service"
systemctl restart autofs

log "Installing kerberos and xrootd utils"
apt-get install -y krb5-user kstart xrootd-client

command -v eosxd >/dev/null || die "Installation finished but eosxd was not found"
[[ -z "$(dpkg --audit)" ]] || die "Some packages are only half installed; see 'dpkg --audit'"

log "Configured both eos and xrootd. Ensure an active kerberos token is present by running:"
log "kinit yourusername@CERN.CH"
log "Then ensure you can access your desired eos folder"
