#!/usr/bin/env bash
# Host prerequisite on every mainnet server (srv-c before Rehearsal 1, the production servers
# later): Docker Engine at the version pinned in config/docker.env, from Docker's official apt
# repository, packages held. Ubuntu and Debian only.
#   install-docker.sh [--dry-run]   install, or only check when the pinned version is in place
#   install-docker.sh --check       read-only check
# The daemon gets no bridge and leaves iptables alone (config below), written before the first
# start: every mainnet container uses --network host or none, and the host's own firewall rules
# (P2P chain, rehearsal-fw.sh) stay as they are. Docker never takes over FORWARD.
# Refuses when Docker is already installed from another source or at another version.
set -euo pipefail
source "$(dirname "$0")/../scripts/lib.sh"
# shellcheck source=../config/docker.env
source "$CONFIG_DIR/docker.env"

readonly KEYRING=/etc/apt/keyrings/docker.asc
readonly SOURCES=/etc/apt/sources.list.d/docker.list
readonly DAEMON_JSON=/etc/docker/daemon.json
readonly DAEMON_CONFIG='{
  "bridge": "none",
  "iptables": false,
  "ip6tables": false
}'
readonly PACKAGES=(docker-ce docker-ce-cli containerd.io)

check_only=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --check) check_only=1 ;;
    *) die "usage: $0 [--dry-run | --check]" ;;
  esac
done
require_root
require_set DOCKER_VERSION CONTAINERD_VERSION DOCKER_APT_GPG_FINGERPRINT DOCKER_APT_GPG_FILE_SHA256
start_run_log "$MAINNET_LOG_DIR"
# shellcheck source=/dev/null
source /etc/os-release
[[ "$ID" == ubuntu || "$ID" == debian ]] || die "Docker install supports ubuntu and debian, not '$ID'"
arch="$(dpkg --print-architecture)"
repo="https://download.docker.com/linux/$ID"

installed() { dpkg-query -W -f '${Version}' "$1" 2> /dev/null || true; }

# apt_version <package> <upstream version> : the repository's package version for this distro.
# awk reads to the end: leaving early kills apt-cache with SIGPIPE, exit 141 under pipefail.
apt_version() {
  apt-cache madison "$1" | awk -v want="$2-1~$ID." '{ v = $3 } !found && (index(v, want) == 1 || index(v, "5:" want) == 1) { print v; found = 1 }'
}

refuse_foreign() {
  local pkg
  for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
    [[ -z "$(installed "$pkg")" ]] || die "package $pkg is installed: remove it by hand first (conflicts with docker-ce)"
  done
}

apt_key() {
  local tmp
  tmp="$(mktemp)"
  curl -fsSL -m 60 -o "$tmp" "$repo/gpg" || die "cannot download Docker's apt key from $repo/gpg"
  [[ "$(sha256sum < "$tmp" | cut -d' ' -f1)" == "$DOCKER_APT_GPG_FILE_SHA256" ]] ||
    { rm -f "$tmp"; die "Docker's apt key differs from the pinned sha256: check fingerprint $DOCKER_APT_GPG_FINGERPRINT by hand"; }
  run install -D -m 644 "$tmp" "$KEYRING"
  rm -f "$tmp"
  run sh -c "echo 'deb [arch=$arch signed-by=$KEYRING] $repo $VERSION_CODENAME stable' > $SOURCES"
  run apt-get update -q
}

daemon_config() {
  if [[ -e "$DAEMON_JSON" ]]; then
    python3 -I -c 'import json, sys; sys.exit(json.load(open(sys.argv[1])) != json.loads(sys.argv[2]))' \
      "$DAEMON_JSON" "$DAEMON_CONFIG" || die "$DAEMON_JSON exists with other settings: merge by hand"
    return
  fi
  run install -d -m 755 /etc/docker
  run sh -c "printf '%s\n' '$DAEMON_CONFIG' > $DAEMON_JSON"
}

install_packages() {
  local docker containerd
  docker="$(apt_version docker-ce "$DOCKER_VERSION")" containerd="$(apt_version containerd.io "$CONTAINERD_VERSION")"
  if [[ -z "$docker" || -z "$containerd" ]]; then
    ((DRY_RUN)) || die "the repository has no docker-ce $DOCKER_VERSION or containerd.io $CONTAINERD_VERSION for $ID $VERSION_CODENAME"
    docker="<docker-ce $DOCKER_VERSION for $ID>" containerd="<containerd.io $CONTAINERD_VERSION for $ID>"
  fi
  # needrestart would restart other services after the install, the production node's PM2 among them.
  run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y -q --no-install-recommends \
    "docker-ce=$docker" "docker-ce-cli=$docker" "containerd.io=$containerd"
  run apt-mark hold "${PACKAGES[@]}"
}

check() {
  local server
  server="$(docker version --format '{{.Server.Version}}' 2> /dev/null)" || die "Docker daemon does not answer"
  [[ "$server" == "$DOCKER_VERSION" ]] || die "Docker $server runs, pinned is $DOCKER_VERSION"
  [[ "$(apt-mark showhold)" == *docker-ce* ]] || die "docker-ce is not held"
  ! ip link show docker0 > /dev/null 2>&1 || die "a docker0 bridge exists: daemon.json is not in effect"
  ! iptables -S DOCKER > /dev/null 2>&1 || die "Docker created iptables chains: daemon.json is not in effect"
  log "Docker $server installed, held, no bridge, no iptables changes"
}

if ((check_only)); then
  check
  exit 0
fi
if [[ "$(installed docker-ce)" == *":$DOCKER_VERSION-"* ]]; then
  log "docker-ce $DOCKER_VERSION already installed"
  step check check
  exit 0
fi
[[ -z "$(installed docker-ce)" ]] || die "docker-ce $(installed docker-ce) is installed, pinned is $DOCKER_VERSION: upgrade by hand"
step refuse-foreign refuse_foreign
step daemon-config daemon_config
step apt-key apt_key
step install install_packages
((DRY_RUN)) || step check check
