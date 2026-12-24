# mailctl: a mail server from one script

Installs the [Stalwart](https://stalw.art) 1.3.2 mail server on a clean Ubuntu 24.04 or 26.04 and manages it afterwards: certificates, DNS, users, backups, upgrades, health checks.

What you get: sending and receiving mail, IMAP, JMAP, calendars and contacts (CalDAV, CardDAV), spam filtering, DKIM signatures, SPF, DMARC and MTA-STS policies, TLS reports, and a web admin panel. This version has no webmail: users connect with an ordinary mail app.

> **Status:** the tests pass on Ubuntu 24.04 and 26.04 in an isolated lab. The script has not yet been tried on a real server with a real domain, so these are untested: Let's Encrypt, PTR, port 25, delivery to Gmail and Outlook, cloud DNS providers, S3 and B2 storage, ARM. Start with a spare domain.

## Requirements

- A server with Ubuntu 24.04 or 26.04, at least 2 GB of memory (4 GB is better), at least 40 GB of disk and a static IPv4 address.
- Your own domain and access to its DNS.
- **Outgoing port 25 open.** Many hosting providers block it by default and open it on request. If yours refuses, you need an external SMTP service (the `SMARTHOST_*` settings).
- A way to set the reverse DNS record (PTR) of the IP address. This is done at the hosting provider, not in the DNS of the domain.

## Installation

Download `mailctl` to the server and run it:

```bash
curl -fsSLO https://raw.githubusercontent.com/Pa1amar/mailctl/main/mailctl
sudo bash mailctl install
```

The script asks for the domain, the name of the first mailbox and the name of the server, shows its plan and asks you to confirm. It takes 1–3 minutes. At the end it shows the passwords once: save them.

Three steps are left to you:

1. Add the DNS records that the script printed (to see them again: `mailctl dns show`).
2. Ask the hosting provider to set the PTR record: server IP → `mail.your-domain`.
3. Wait. The server requests a certificate by itself as soon as it sees the records (it checks every 10 minutes). To do it now: `mailctl activate`.

Check everything at once:

```bash
sudo mailctl doctor
```

Before you use the server for real mail, turn on two-factor login for the administrator: `https://mail.your-domain/account`.

### Without questions

```bash
cat > mail.conf <<'E'
DOMAIN=example.com
FIRST_USER=anna
RESTIC_REPOSITORY=s3:https://s3.example.net/mail-backup
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
E
sudo bash mailctl install --config mail.conf --yes
```

Without a terminal the passwords go to `/root/mailctl-credentials`; read the file, then delete it. To see the plan without changing anything, use `--dry-run`. If the installation is interrupted, run it again: it continues where it stopped.

## Mail app settings

| | Server | Port | Encryption |
|---|---|---|---|
| Incoming (IMAP) | `mail.your-domain` | 993 | SSL/TLS |
| Outgoing (SMTP) | `mail.your-domain` | 465 | SSL/TLS |

The login is the full address. Many apps find these settings by themselves.

## Everyday commands

| Command | What it does |
|---|---|
| `mailctl user add anna@example.com` | creates a mailbox and prints its password; with `--password-stdin` it takes yours |
| `mailctl user passwd ADDRESS` | sets a new password |
| `mailctl user alias ADDRESS ALIAS` | adds another address |
| `mailctl user del ADDRESS` | deletes the mailbox with all its mail |
| `mailctl user list` | lists the mailboxes |
| `mailctl domain add second.com` | adds another domain |
| `mailctl backup list` | lists the backups |
| `mailctl dkim rotate`, then `mailctl dkim activate` | replaces the DKIM keys: the first command prints the new DNS records, the second starts using the keys |
| `mailctl unban IP` | lifts a ban caused by wrong passwords |
| `mailctl doctor` | checks everything |
| `mailctl export DIR` | writes all mail, calendars and contacts in open formats, for a move to another server |

Admin panel: `https://mail.your-domain/admin`.

## Tightening the policies

A new domain starts with mild settings, so that a DNS mistake does not cost you mail.

- After 2–4 weeks, if the DMARC reports are clean: `mailctl dns dmarc quarantine`; a month later `mailctl dns dmarc reject`. The command prints a record that you have to update in DNS.
- After a week with a working certificate: `mailctl dns mta-sts enforce`.

## Backups

Every night the script saves everything locally in `/var/backups/mailctl` and, if `RESTIC_REPOSITORY` is set, sends an encrypted copy off the server. **Without an off-site copy, losing the server means losing the mail.** To set it up, put `RESTIC_REPOSITORY` and its keys into `/etc/mailctl/config`, then run `mailctl backup`.

The encryption key is in `/etc/mailctl/restic-password`. Keep a copy outside the server: the off-site backup cannot be opened without it.

To bring the mail back on the same server:

```bash
sudo mailctl restore
```

To rebuild the server on a clean machine:

```bash
cat > restore.conf <<'E'
RESTIC_REPOSITORY=s3:https://s3.example.net/mail-backup
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
RESTIC_PASSWORD=your-encryption-key
E
sudo bash mailctl restore --from-restic --config restore.conf
```

If one repository holds copies of several servers, add the `HOSTNAME_FQDN` of the one you want.

Then point the A/AAAA and PTR records at the new IP. Passwords, mail, DKIM keys and the DMARC policy come back as they were on the day of the backup. Try a restore on a spare machine once, before you need it.

## Upgrades

Ubuntu installs its security updates by itself. Stalwart does not update by itself, and that is deliberate: its version and checksums are fixed in the script.

Every morning `doctor` compares the installed version with the list of Stalwart vulnerabilities. If it finds a serious one, it writes to `postmaster@your-domain`. You then need a newer `mailctl` that carries the new version:

```bash
sudo bash mailctl upgrade
```

During the upgrade the server is cut off from the network, copies its data and tests the new version. If anything is wrong, it brings back the old version together with the mail. Mail sent to you in the meantime is not lost: the sending servers try again.

`doctor` reports every new version on a line marked `new`. The message to `postmaster@your-domain` comes once, two weeks after the release, because young releases are sometimes withdrawn.

`tools/new-version.sh` builds a newer `mailctl` (it needs Linux with `curl`, `jq` and `cosign`). It takes the current versions of all four components, checks the SHA-256 sums and the signature of the server, and writes `mailctl.new`; the working file is not changed. Run the tests on the result before you use it, and try `upgrade` on a copy of the server first:

```bash
bash tools/new-version.sh
```

## Alerts

In `/etc/mailctl/config`:

- `ALERT_URL`: receives the text of a problem (an [ntfy](https://ntfy.sh) topic address works, for example);
- `HEARTBEAT_URL`: receives an "all is well" signal every morning (healthchecks.io, for example). If the signal stops, the server is down.

Set at least one of them: a message saying that mail is broken will not arrive by mail.

## All settings

| Setting | Value |
|---|---|
| `DOMAIN`, `FIRST_USER` | required |
| `HOSTNAME_FQDN` | name of the server, `mail.DOMAIN` by default |
| `PUBLIC_IPV4`, `PUBLIC_IPV6` | detected automatically |
| `ACME_EMAIL` | address for Let's Encrypt, `postmaster@DOMAIN` by default |
| `SMARTHOST_HOST`, `_PORT`, `_USER`, `_PASSWORD`, `_SPF` | sending through an external SMTP service |
| `DNS_PROVIDER`, `DNS_TOKEN` | automatic DNS records (Cloudflare, Hetzner, DigitalOcean and others). Tested only with RFC 2136; with a cloud provider, check the result with `mailctl dns check` |
| `DNS_PROVIDER_FILE` | file with the provider settings, when one token is not enough |
| `KEEP_DNS_TOKEN` | `yes` keeps the token on the server: needed for DANE |
| `TAKE_OVER_DNS` | `yes` allows existing MX and SPF records to be replaced |
| `RESTIC_REPOSITORY`, `RESTIC_PASSWORD`, `AWS_*`, `B2_*` | off-site backups |
| `ALERT_URL`, `HEARTBEAT_URL` | alerts |
| `FIREWALL` | `no` leaves the firewall alone |

After you edit `/etc/mailctl/config`, run `mailctl install`. Even with automatic DNS, the A/AAAA records of the server and the DMARC record have to be added by hand.

## Troubleshooting

| Symptom | What to do |
|---|---|
| Mail does not go out | `mailctl doctor`: usually port 25 is blocked |
| Mail to one domain does not go out | its DNSSEC signature may be broken: the server deliberately does not deliver to such a domain |
| Mail lands in spam | check the PTR record and `mailctl dns check`; a new IP takes several weeks to earn a reputation |
| No certificate | `mailctl activate` shows the reason |
| The server does not answer | `journalctl -u stalwart -n 50` |
| A user cannot log in | `mailctl unban THEIR_IP`: a hundred wrong passwords in a day ban the address for a day |

Removal: `mailctl uninstall` keeps the mail and the settings, `mailctl uninstall --purge` erases everything.
