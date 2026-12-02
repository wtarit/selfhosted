# Stalwart

Stalwart mail server with a local recursive DNS resolver (unbound), alone on
a VPS set up with [`deploy/bootstrap.sh`](../deploy/README.md).

- Ports are published straight from the container, with no reverse proxy.
  The bootstrap script turns off Docker's userland proxy, so Stalwart sees
  each client's real address. Stalwart obtains its own TLS certificates (ACME
  TLS-ALPN-01 on 443).
- Settings (hostname, domains, accounts, relay, DNS resolver) live in
  Stalwart's data store, not in this repository. They are set in the setup
  wizard and the web admin. `config.json` in the `stalwart-etc` volume only
  says where the data store is.
- Data is RocksDB in the `stalwart-data` volume.

| Port | Use |
| --- | --- |
| 25 | SMTP from other mail servers |
| 465 | Submission over TLS, from mail apps |
| 993 | IMAP over TLS |
| 443 | Web admin, account page, JMAP, ACME |
| 8080 | Setup wizard, bound to `127.0.0.1` on the host |

## Before the first deploy

- An A record for the mail hostname pointing at the VPS (not proxied, if the
  DNS is on Cloudflare), and reverse DNS for the VPS addresses set to the
  same name. Add the AAAA record only once IPv6 connections are confirmed to
  show real client addresses.
- The firewall allows 25, 465, 993 and 443 (and SSH). Ports Docker publishes
  bypass `ufw`, so filter at the provider or in the `DOCKER-USER` chain.
- `.env` from [`.env.sample`](.env.sample), installed as described in
  `deploy/README.md`.

## First setup

1. Deploy (`sudo systemctl start gitops-deploy.service`). With no
   `config.json`, Stalwart starts in bootstrap mode and only the wizard on
   8080 answers. 443 stays closed until setup is done.
2. Read the temporary admin password, which is shown once:
   `sudo docker compose logs stalwart` in `/opt/selfhosted/stalwart`.
3. From your workstation, `ssh -L 8080:127.0.0.1:8080 <user>@<host>`, then
   open <http://localhost:8080>.
4. In the wizard: the mail hostname and domain, RocksDB storage (the
   default), the internal account directory, logging to **Console** (read
   with `docker compose logs`), and a TLS certificate and DKIM keys. Skip
   automatic DNS. Restart the container afterwards
   (`sudo docker compose restart stalwart`) to leave bootstrap mode.
5. TLS certificate names, at `/admin/Management/x:Domain` > the domain > TLS:
   set **Additional Hostnames** to `mail` (the mail hostname's first label).
   Left empty, Stalwart also requests `mta-sts`, `ua-auto-config`,
   `autoconfig` and `autodiscover` under the domain, and the whole
   certificate fails while any of them does not resolve to this host. Add
   them once their DNS points here, then restart.
6. DNS resolver, at `/admin/Settings/x:DnsResolver`: **Custom**, two servers
   at `172.30.53.53` port 53, one over UDP and one over TCP. The large public
   resolvers are refused by DNS blocklists such as Spamhaus, and Stalwart
   needs a validating resolver over TCP for DNSSEC.
7. Outgoing mail through the relay:
   - `/admin/Settings/x:MtaRoute`: a route of type **Relay** named after the
     relay (for example `mailgun`), the relay's host, port 465, protocol
     SMTP, implicit TLS on, invalid certificates not allowed, and Basic auth.
     For the secret, choose type **EnvironmentVariable** with the name
     `MAILGUN_SMTP_PASSWORD` (set in `.env`). Implicit TLS on 465 avoids
     STARTTLS, which the default TLS strategy treats as optional.
   - `/admin/Settings/x:MtaOutboundStrategy`: in **Route**, change the final
     else from `'mx'` to the route's name in quotes. In **TLS**, delete the
     rule that switches to `'invalid-tls'` after a TLS error, so the relay
     connection never accepts an invalid certificate.
8. Publish the DNS records Stalwart lists for the domain (MX, DKIM, and so on).
   Keep the relay's SPF include.

Changing `.env` needs `sudo docker compose up -d` in this folder; a restart
does not reread it.

Checks:

- Blocklists answer through unbound:
  `sudo docker compose exec unbound drill @127.0.0.1 2.0.0.127.zen.spamhaus.org`
  returns `127.0.0.2`, `127.0.0.4` and `127.0.0.10`. That entry is always
  listed. `NXDOMAIN` or `127.255.255.254` means the queries are refused.
- A test message from outside shows the sender's real address in its
  `Received` header.

## Backups

Use Stalwart's built-in backup (scheduled, to S3-compatible storage, with
the encryption key kept off the server). Do not copy the live
`stalwart-data` volume: a copy of a running RocksDB is inconsistent. Also
keep a copy of `config.json`, which the built-in backup does not include.
Test a restore once.

## Updates

Dependabot opens a PR for each new Stalwart or unbound image; merging it
deploys within about 5 minutes. Before merging a Stalwart update, take a
backup and read the release notes: an older version cannot read data a newer
one wrote, and some releases need a manual step.
