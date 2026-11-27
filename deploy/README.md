# Pull-based deploy

Each Docker host follows `main` on its own: `gitops-deploy.timer` checks every
5 minutes, and when a commit changes the host's stack folder it runs
`docker compose pull` and `up -d`, waits for the containers to be healthy on
the pinned images, and posts the result to Discord. Hosts only need outbound
HTTPS; nothing connects in to deploy.

## Set up a new host

For a fresh Debian 13 VPS (written for OVH; Proxmox VMs are set up by
cloud-init), logged in with an SSH key as your own (sudo) user.
`bootstrap.sh` installs Docker CE from Docker's apt repository, turns on
automatic updates, disables root login and SSH passwords, and installs
gitops-deploy. It is safe to re-run.

```sh
sudo apt update && sudo apt install -y git
sudo git clone https://github.com/wtarit/selfhosted.git /opt/selfhosted
sudo STACK=<folder> /opt/selfhosted/deploy/bootstrap.sh   # STACK defaults to the hostname
```

Optional: `REBOOT_TIME=04:30` reboots at that time when an update needs it.

Secrets stay on the host and never go in the repository: the stack's `.env`
(gitignored) and the Discord webhook.

```sh
sudo install -m 600 /path/to/.env /opt/selfhosted/<stack>/.env
echo 'DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/...' | sudo tee -a /etc/gitops-deploy.env >/dev/null

sudo systemctl start gitops-deploy.service   # first deploy, reports to Discord
sudo systemctl enable --now gitops-deploy.timer
```

The script ends by listing anything still missing. Firewall rules are not
part of it: set them at the provider, or in the `DOCKER-USER` chain, because
ports Docker publishes bypass `ufw`.

## Updates

| What | How |
| --- | --- |
| Debian packages | `unattended-upgrades`, Debian's defaults (security and point releases) |
| Docker within its major version | `unattended-upgrades`, held to one major by `/etc/apt/preferences.d/docker` |
| Docker major version | change `DOCKER_MAJOR` (or `COMPOSE_MAJOR`, `CONTAINERD_MAJOR`) in `bootstrap.sh` after reading the release notes, commit, then on each host `sudo git -C /opt/selfhosted pull` and re-run the script |
| Stack images | Dependabot PR; merging it deploys within about 5 minutes |
| `bootstrap.sh` itself | not applied automatically; pull and re-run as above |

`daemon.json` sets `live-restore`, so containers keep running while Docker
restarts for an update (Docker only promises this across patch releases, so a
minor update may briefly restart them). It also turns off the userland proxy,
so containers see the client's real address; a stack that accepts IPv6
connections needs `enable_ipv6: true` on its network.

Docker's signing key is kept in `docker.asc`, fingerprint
`9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88`.

## Operating

Logs: `journalctl -u gitops-deploy`. A failed commit is reported once and not
retried; the next commit to `main` is deployed as usual. To retry the same
commit, remove `/var/lib/gitops-deploy/<stack>.failed`.
