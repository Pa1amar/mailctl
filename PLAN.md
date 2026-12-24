# Plan: a modern mail server installed by one script

Date: 2026-12-23.
Status: stages 0–3 are done. The [mailctl](mailctl) script, the [README](README.md) and the tests in `tests/` are ready. Stage 4 needs a domain and a VPS. Section 7 lists where the result differs from the plan.

## 1. The result

One file, `mailctl`, runs on a clean VPS with Ubuntu Server and sets up:

- mail: SMTP, IMAP, JMAP, Sieve filters;
- calendars and contacts: CalDAV, CardDAV;
- spam filtering, automatic TLS certificates, a web admin panel;
- SPF, DKIM, DMARC, MTA-STS, TLS-RPT;
- encrypted off-site backups and a tested restore.

The first version has no webmail (section 3 says why). Mail is read in Thunderbird, Apple Mail, on iOS and Android.

## 2. The core: Stalwart

The choice is **Stalwart Community 1.3.2** (AGPL-3.0): one Rust executable instead of five or more separate services.

| Option | For | Against | Decision |
|---|---|---|---|
| Stalwart 1.3.2 | Everything in one file, JMAP, built-in ACME, DKIM and DNS | Version 1.0 is only two months old, many vulnerabilities | **Chosen** |
| mailcow 2026-12a | Mature, ready-made stack, has webmail | Docker, many containers, Dovecot 2.3, PHP, about 6 GB of RAM (estimate) | **Fallback** |
| Postfix + Dovecot 2.4 + Rspamd | The most proven components | No JMAP, the whole combination would be ours to maintain | Rejected |

mox, Mailu, docker-mailserver and Maddy were not compared in detail.

### The main risk of this choice

What speaks against Stalwart:

- of the 33 published vulnerabilities of the project, 28 came out in December 2026, 7 of them of high severity;
- most lead to denial of service, but two are worse: full account access through OAuth and a skipped certificate check with MTA-STS;
- seven releases in a row, 1.2.0 to 1.3.1, were withdrawn by the developer;
- fixes are made only for the newest minor version.

Stalwart remains the choice because the goal was the latest technology and a single script. The conditions:

1. Everything unneeded is off: Exchange protocols, POP3, dynamic registration of OAuth clients. So is text extraction from attachments, if it can be configured.
2. A memory limit and automatic restart in systemd: an attack on memory restarts the service but does not take down the whole server.
3. **When to move to mailcow:** remote code execution without login, an authentication bypass or data loss in version 1.3.x or later.

## 3. Decisions

| Topic | Decision | Why |
|---|---|---|
| OS | Ubuntu Server 26.04 LTS, also 24.04 LTS; amd64 or arm64 | Both have long support. All tests run on both versions. Debian 13 is possible later |
| Resources | 2 vCPU, 4 GB of RAM, 40 GB of disk | The default cache limits of Stalwart add up to about 2.4 GB |
| Running | A sandboxed systemd service, no Docker | A single file gains nothing from a container, and Docker complicates the network and the firewall |
| Storage | RocksDB on the local disk | Recommended by Stalwart for a single server |
| Reverse proxy | None | Stalwart serves port 443 itself, client IPs are not lost |
| Certificates | Let's Encrypt, TLS-ALPN-01 | Needs neither port 80 nor a DNS token. Lifetimes shrink to 64 days in February 2027 and to 45 in February 2028; renewal is automatic |
| Webmail | None in v1 | Bulwark has 47 vulnerabilities, 3 of them critical. Its Lite version shares an address with the admin panel. Roundcube and SnappyMail need PHP |
| Antivirus | None; dangerous attachment types raise the spam score | ClamAV takes about 1.5 GB of RAM (estimate) for little benefit |
| Password guessing | Stalwart's built-in bans | A second tool is not needed |
| Login | TOTP or a passkey is mandatory for the administrator, app passwords for clients | The administrator has no mailbox |
| Firewall | UFW, everything unneeded closed, existing rules kept | Ubuntu's own tool, off by default. The SSH port is opened before it is turned on. The script does not change SSH password login; `doctor` warns about it |

### DNS and deliverability

- The script first reads the existing MX, SPF, DKIM and DMARC records. **Nothing is overwritten without confirmation.** An existing MX means a move from another server and gets its own warning.
- With a token of the DNS provider, records are created automatically. Without one, the script prints a ready zone and checks it once it has been added.
- The token is **removed** after the installation, because anyone who breaks into the server could redirect all mail of the domain with it. The `--keep-dns-token` option keeps it.
- The script manages DMARC itself: `none`, then `quarantine`, then `reject`. By default Stalwart publishes `reject` at once, which can break other sources of mail for the domain.
- DKIM: two signatures, RSA-2048 and Ed25519, because not everyone checks Ed25519.
- MTA-STS: testing mode first, then `enforce`. TLS-RPT is always on.
- DANE is published only with DNSSEC and a kept token.
- IPv6 is used for sending only when its PTR record is set.
- If the hosting provider blocks port 25, mail can go through an external relay (`--smarthost`).
- Not used: DKIM2 (still a draft), BIMI (needs a paid certificate).

## 4. The `mailctl` script

Bash, one file. It is interactive, or automatic with `--config mail.env`, and has `--dry-run`.

| Command | Action |
|---|---|
| `install` | Checks, installation, configuration. A second run continues after a failure and breaks nothing |
| `doctor` | Service, queue, disk, certificate, DNS, blocklists, age of the backup, vulnerabilities |
| `dns` | Show and check the records, move to the next DMARC stage |
| `dkim rotate` | Replace the DKIM keys |
| `user` | Manage mailboxes |
| `backup`, `restore` | An encrypted copy to S3 or B2 with restic, and a restore on a new server |
| `upgrade` | An upgrade that rolls back on failure |
| `export` | Maildir, `.ics`, `.vcf` and Sieve, so that you can leave Stalwart |
| `uninstall` | Removal. The data stays unless `--purge` is given |

**Checks before the installation:** root, OS, processor, RAM, disk, host name, A/AAAA/PTR, incoming and outgoing port 25, ports in use, time, blocklists.

**Supply chain:**

- the versions of the server, the CLI, the web panel and the spam rules are pinned together with their SHA-256; the signature of the server is verified through Sigstore when a version is added to the script;
- the official Stalwart installer is not used, because it installs the latest version.

**Secrets** are created on the server and only root can read them. The administrator's password is shown once.

### Upgrades

- Stalwart is never upgraded blindly. A daily check compares its version with vulnerabilities and withdrawn releases and warns the administrator.
- Feature releases wait 14 days. Security fixes are taken right after the tests, which include an upgrade of a server with data.
- The order of `upgrade`: close all public ports except SSH; make a copy; verify the file; replace it; test it locally; open the ports or restore the copy.
- The ports are closed, so a rollback in this window loses no mail: sending servers try again. Once the ports are open, going back to the copy would lose new mail.
- Ubuntu packages get security fixes automatically.

## 5. Stages and acceptance

| Stage | Content | Done when |
|---|---|---|
| 0. Research | Check the open questions (section 7) on a test machine | Every question has a written answer, the choice of the core is confirmed |
| 1. Base | Checks, installation, firewall, first start | A message passes inside the test machine, a second run changes nothing |
| 2. Mail | DNS, certificates, DKIM, DMARC, MTA-STS, relay | The tests pass with a local DNS and the Pebble test certificate authority |
| 3. Operation | Backups, restore, upgrade, `doctor`, `export`, removal | A server is rebuilt from a copy; an upgrade with data and a rollback work; the export can be read by Dovecot |
| 4. Production | A real VPS and domain | internet.nl shows no mail errors, except DANE and DNSSEC when they are off; DMARC is judged after the move to `quarantine` or `reject`; Gmail and Outlook accept messages with SPF, DKIM and DMARC = pass |

**Condition for real use:** no unfixed vulnerabilities of high severity in the installed version.

Stages 0–3 need no domain and run on separate Ubuntu 26.04 and 24.04 test systems (WSL2, or QEMU in CI). These cannot be tested without a real domain and IP: a real certificate, PTR, port 25, DANE and arrival in the inbox.

### Files

```
mailctl              the script, with versions and SHA-256 inside
README.md            installation, daily work, restore
tools/new-version.sh builds a mailctl with newer versions
tests/CONTRACT.md    what the script promises
tests/lab/           isolated test machines and a "fake internet"
tests/integration/   the tests
```

## 6. What only the server owner can do

- Choose a domain and a VPS. Port 25 must be open: DigitalOcean and Vultr block it by default.
- Set the PTR record at the hosting provider and, if needed, ask for port 25 to be opened.
- Provide a DNS token or add the records by hand, and optionally turn on DNSSEC at the registrar.
- Choose the backup storage and **keep the encryption key outside the server**: the backups are useless without it.
- Set up TOTP or a passkey for the administrator.

The script cannot guarantee arrival in the inbox: a new IP has no reputation and earns it gradually. A single server also gives no high availability.

## 7. What development showed

| Question | Answer |
|---|---|
| Automatic first setup | Works: the service starts without a network, gets its settings, then is opened |
| Signed releases | Only the server is signed; verified for amd64 and arm64. The CLI, the web panel and the rules have no signature |
| Turning off attachment text and OAuth registration | Both are off |
| Admin panel only from chosen IPs | Not done, the panel is open on 443. Protection: a long password, bans for guessing, two-factor login |
| Pinning the web panel and the spam rules | Pinned and read from the disk. Stalwart still downloads the GeoIP lists itself |
| Exporting other users' mailboxes | Works through a temporary administrator |
| Ubuntu 26.04 | Works. It mounts `/tmp` separately, which the script allows for |

Added beyond the plan:

- A local unbound DNS server: without DNSSEC validation Stalwart silently turns DANE off, and blocklists do not answer public DNS servers.
- TLSA records are shown only when the DNS token is kept: added by hand, they break incoming mail after the first certificate renewal.
- Stalwart's limit of 25 messages an hour from one domain to one address does not apply to the server's own users.

Planned but not done: with automatic DNS, the DMARC and A/AAAA records are still added by hand (Stalwart does not write them in the needed form); there is no automated build of releases on GitHub.

## Sources

- Stalwart: [releases](https://github.com/stalwartlabs/stalwart/releases), [vulnerabilities](https://github.com/stalwartlabs/stalwart/security/advisories), [comparison of editions](https://stalw.art/compare), [version 1.0](https://stalw.art/blog/stalwart-1-0/), [upgrading](https://stalw.art/docs/install/upgrade/), [storage](https://stalw.art/docs/install/store/), [security](https://stalw.art/docs/install/security/), [DNS](https://stalw.art/docs/server/dns/automatic/), [ACME](https://stalw.art/docs/server/tls/acme/challenges/)
- Bulwark: [vulnerabilities](https://github.com/bulwarkmail/webmail/security/advisories), [hosting on Stalwart](https://bulwarkmail.org/docs/deployment/stalwart-app)
- [mailcow releases](https://github.com/mailcow/mailcow-dockerized/releases)
- [The new DMARC specification, May 2026](https://dmarc.org/2026/05/ietf-publishes-updated-dmarc-specification/)
- [Let's Encrypt: the move to 45 days](https://letsencrypt.org/2025/12/02/from-90-to-45)
- Ubuntu: [LTS releases](https://changelogs.ubuntu.com/meta-release-lts), [firewall](https://documentation.ubuntu.com/security/security-features/network/firewall/), [changes in 26.04](https://documentation.ubuntu.com/release-notes/26.04/summary-for-lts-users/)
- [Vultr: SMTP blocking](https://docs.vultr.com/support/products/compute/why-is-smtp-blocked)
