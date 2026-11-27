#!/usr/bin/env bash
# Set up a Debian 13 OVH VPS to run one stack from this repository: Docker CE
# from Docker's apt repository, automatic security and Docker patch updates,
# SSH hardening, and gitops-deploy. (Proxmox VMs get theirs from cloud-init.)
#
# Run from a clone of this repository, through sudo from your own account:
#   sudo apt install -y git
#   sudo git clone https://github.com/wtarit/selfhosted.git /opt/selfhosted
#   sudo STACK=<folder> /opt/selfhosted/deploy/bootstrap.sh
#
# Settings (environment, all optional):
#   STACK        stack folder to deploy, saved in /etc/gitops-deploy.env
#                (otherwise gitops-deploy uses the short hostname)
#   REBOOT_TIME  reboot at this time (HH:MM) when an update needs it; delete
#                /etc/apt/apt.conf.d/53unattended-upgrades-reboot to turn off
#
# Safe to re-run: it applies changes made to this script and never touches
# secrets. Changing daemon.json restarts Docker; live-restore keeps the
# containers running.
set -euo pipefail

# Docker major versions this host follows. Releases within them install
# automatically. To move to a new major, read its release notes, change the
# number here, commit, and re-run on each host.
DOCKER_MAJOR=29    # docker-ce, docker-ce-cli
COMPOSE_MAJOR=5    # docker-compose-plugin
CONTAINERD_MAJOR=2 # containerd.io

DEPLOY_DIR=$(dirname "$(readlink -f "$0")")
REPO_DIR=$(dirname "$DEPLOY_DIR")
CONF=/etc/gitops-deploy.env
SSH_DROPIN=/etc/ssh/sshd_config.d/10-bootstrap.conf
export DEBIAN_FRONTEND=noninteractive

log() { printf '\n==> %s\n' "$*"; }
die() {
  printf 'bootstrap: %s\n' "$*" >&2
  exit 1
}

# put <path> <mode>: write stdin to <path> unless it already has that content,
# and set its mode either way. Returns 1 when the content was unchanged.
# Errors call die: set -e does not apply inside a function used as a condition.
put() {
  local tmp
  tmp=$(mktemp) || die "mktemp failed"
  cat >"$tmp" || die "could not read the content for $1"
  if [[ -f $1 ]] && cmp -s "$tmp" "$1"; then
    rm -f "$tmp"
    chmod "$2" "$1" || die "could not chmod $1"
    return 1
  fi
  install -D -m "$2" "$tmp" "$1" || die "could not write $1"
  rm -f "$tmp"
  echo "  wrote $1"
}

# set_conf <key> <value>: set KEY=value in $CONF, keeping its other lines.
set_conf() {
  [[ $2 =~ ^[A-Za-z0-9._/-]+$ ]] || die "$1 may only contain letters, digits and . _ / - (got '$2')"
  if grep -q "^$1=" "$CONF"; then
    sed -i "s|^$1=.*|$1=$2|" "$CONF"
  else
    # Start on a new line if the file does not end with one.
    [[ ! -s $CONF || -z $(tail -c 1 "$CONF") ]] || echo >>"$CONF"
    echo "$1=$2" >>"$CONF"
  fi
}

[[ $EUID -eq 0 ]] || die "run as root: sudo $0"
distro=$(. /etc/os-release && echo "$ID")
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
[[ $distro == debian ]] || die "Debian only (found $distro)"
arch=$(dpkg --print-architecture)

# Debian's own packages clash with Docker CE's. Stop rather than remove them:
# on a host already running containers that would take them down. Any state
# but not-installed (n) or config-files (c) counts, half-installed included.
conflicts=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' \
  docker.io docker-compose docker-doc podman-docker containerd runc 2>/dev/null |
  awk '$1 ~ /^.[^nc]/ { print $2 }' || true)
[[ -z $conflicts ]] || die "remove Debian's container packages first: $(echo $conflicts)"

log "Base packages"
# Most are in the image already; listed so a missing one is installed.
#   apparmor             applies Docker's default profile to containers
#   ca-certificates      HTTPS to Docker's apt repository
#   curl, python3        gitops-deploy's Discord report (git came first, to clone)
#   qemu-guest-agent     prepares the filesystem for OVH snapshots and backups
#   unattended-upgrades  automatic updates, configured below
apt-get update -q
apt-get install -y -q apparmor ca-certificates curl python3 qemu-guest-agent unattended-upgrades

log "Docker apt repository"
# Docker's key, kept in this repository. Fingerprint:
# 9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88
put /etc/apt/keyrings/docker.asc 644 <"$DEPLOY_DIR/docker.asc" || true
put /etc/apt/sources.list.d/docker.sources 644 <<EOF || true
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $codename
Components: stable
Architectures: $arch
Signed-By: /etc/apt/keyrings/docker.asc
EOF
# A version that matches a pin outranks every other version, so apt (and
# unattended-upgrades) never moves to the next major on its own.
put /etc/apt/preferences.d/docker 644 <<EOF || true
# Written by deploy/bootstrap.sh: one major version of each.
Package: docker-ce docker-ce-cli
Pin: version 5:$DOCKER_MAJOR.*
Pin-Priority: 900

Package: docker-compose-plugin
Pin: version $COMPOSE_MAJOR.*
Pin-Priority: 900

Package: containerd.io
Pin: version $CONTAINERD_MAJOR.*
Pin-Priority: 900
EOF

log "Docker daemon settings"
# Written before Docker is installed, so its first start already uses them.
#   userland-proxy false  published ports are forwarded by the firewall, so
#                         containers see the client's real address. Over IPv6
#                         that needs enable_ipv6: true on the stack's network;
#                         Docker picks its IPv6 subnet.
#   live-restore          containers keep running while Docker restarts
daemon_changed=0
if put /etc/docker/daemon.json 644 <<'EOF'; then daemon_changed=1; fi
{
  "ip6tables": true,
  "userland-proxy": false,
  "live-restore": true,
  "log-driver": "local"
}
EOF

log "Docker"
was_running=0
systemctl is-active -q docker && was_running=1
# Without recommends: they add buildx (unpinned), rootless mode and git, none
# of which this host uses.
apt-get update -q
apt-get install -y -q --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin
systemctl enable -q --now docker
# On a first install Docker starts with the new daemon.json already.
if ((daemon_changed && was_running)); then
  systemctl restart docker
  echo "  restarted Docker for the new daemon.json"
fi
docker --version
docker compose version

log "Automatic updates"
put /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
# Adds to Debian's 50unattended-upgrades (Debian and Debian-Security stay on).
put /etc/apt/apt.conf.d/52unattended-upgrades-docker 644 <<'EOF' || true
// Written by deploy/bootstrap.sh: Docker CE, within the pinned major versions
// (/etc/apt/preferences.d/docker).
Unattended-Upgrade::Origins-Pattern {
        "origin=Docker,archive=${distro_codename},label=Docker CE";
};
EOF
if [[ -n ${REBOOT_TIME:-} ]]; then
  [[ $REBOOT_TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "REBOOT_TIME must be HH:MM (00:00 to 23:59)"
  put /etc/apt/apt.conf.d/53unattended-upgrades-reboot 644 <<EOF || true
// Written by deploy/bootstrap.sh.
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "$REBOOT_TIME";
EOF
fi

log "SSH"
# Only when the account running this has a key, so the change cannot lock it out.
admin=${SUDO_USER:-}
admin_home=$(getent passwd "$admin" | cut -d: -f6 || true)
if [[ -z $admin || $admin == root ]]; then
  echo "  skipped: run this through sudo from your own account"
elif [[ ! -s $admin_home/.ssh/authorized_keys ]]; then
  echo "  skipped: $admin has no ~/.ssh/authorized_keys"
else
  if put "$SSH_DROPIN" 644 <<'EOF'; then
# Written by deploy/bootstrap.sh. sshd keeps the first value it reads, and this
# file sorts before the image's own files (for example 50-cloud-init.conf).
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
    # A file sshd rejects would stop SSH from starting at the next boot.
    sshd -t || {
      rm -f "$SSH_DROPIN"
      die "sshd rejected the settings; removed $SSH_DROPIN"
    }
    systemctl try-reload-or-restart ssh
  fi
  # Check what sshd actually uses: an earlier drop-in, a Match block or a
  # missing Include in sshd_config would override this file.
  effective=$(sshd -T -C "user=$admin,host=localhost,addr=127.0.0.1" |
    grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication) ' | sort)
  expected=$'kbdinteractiveauthentication no\npasswordauthentication no\npermitrootlogin no'
  [[ $effective == "$expected" ]] ||
    die "sshd is not using $SSH_DROPIN (it reports: $(echo $effective)); check /etc/ssh/sshd_config and sshd_config.d/"
  echo "  root login and passwords are off; key login as $admin"
fi

log "gitops-deploy"
install -m 755 "$DEPLOY_DIR/gitops-deploy.sh" /usr/local/bin/gitops-deploy
install -m 644 "$DEPLOY_DIR/gitops-deploy.service" "$DEPLOY_DIR/gitops-deploy.timer" /etc/systemd/system/
systemctl daemon-reload
# Holds the Discord webhook: root only, even if something else created it.
[[ -f $CONF ]] || install -m 600 /dev/null "$CONF"
chmod 600 "$CONF"
[[ -n ${STACK:-} ]] && set_conf STACK "$STACK"
[[ $REPO_DIR == /opt/selfhosted ]] || set_conf REPO_DIR "$REPO_DIR"

stack=$(sed -n 's/^STACK=//p' "$CONF")
stack=${stack:-$(hostname -s)}
missing=()
[[ -d $REPO_DIR/$stack ]] || missing+=("folder $stack/ in the repository (pushed to main)")
[[ -f $REPO_DIR/$stack/.env ]] || missing+=("secrets: sudo install -m 600 <file> $REPO_DIR/$stack/.env")
grep -q '^DISCORD_WEBHOOK_URL=.' "$CONF" || missing+=("DISCORD_WEBHOOK_URL in $CONF")

if ((${#missing[@]})); then
  echo "  stack '$stack' is not ready to deploy; still needed:"
  printf '    - %s\n' "${missing[@]}"
  echo "  then: sudo systemctl start gitops-deploy.service && sudo systemctl enable --now gitops-deploy.timer"
elif systemctl is-enabled -q gitops-deploy.timer; then
  echo "  stack '$stack': timer already enabled"
else
  echo "  stack '$stack' is ready. First deploy (reports to Discord), then the timer:"
  echo "    sudo systemctl start gitops-deploy.service && sudo systemctl enable --now gitops-deploy.timer"
fi

log "Done"
