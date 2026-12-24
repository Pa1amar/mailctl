# mailctl contract

What `mailctl` promises. Tests are written against this file, not against the code.

## Files

| Path | Purpose |
|---|---|
| `/usr/local/sbin/mailctl` | the script installs itself here |
| `/etc/mailctl/config` | settings, `KEY=value`, root 0600; parsed, never sourced |
| `/etc/mailctl/api-token` | API key for the local management listener, root 0600 |
| `/etc/mailctl/restic-password` | backup encryption key, root 0600 |
| `/etc/stalwart/config.json` | data store location |
| `/opt/stalwart/releases/<ver>/`, `/opt/stalwart/current` | binaries; `current` is a symlink |
| `/opt/stalwart/share/` | verified WebUI bundle and spam rules |
| `/var/lib/stalwart` | data (RocksDB) |
| `/var/backups/mailctl/backup-<UTC stamp>/` | local bundles: `db/`, `etc/`, `meta.json` |

Units: `stalwart.service`, `mailctl-activate.timer`, `mailctl-backup.timer`, `mailctl-doctor.timer`.

## Settings (`--config FILE`, or the flag `--key-name value`)

`DOMAIN` (required), `HOSTNAME_FQDN` (default `mail.$DOMAIN`, must be inside DOMAIN),
`FIRST_USER` (local part of the first mailbox, required; it also gets postmaster@ and abuse@),
`ACME_EMAIL` (default postmaster@DOMAIN), `ACME_DIRECTORY` (default Let's Encrypt),
`ACME_CA_FILE` (extra trusted CA, tests only),
`PUBLIC_IPV4`, `PUBLIC_IPV6` (default autodetect),
`SMARTHOST_HOST`, `SMARTHOST_PORT` (587), `SMARTHOST_USER`, `SMARTHOST_PASSWORD`, `SMARTHOST_SPF` (e.g. `include:relay.example`),
`DNS_PROVIDER` + `DNS_TOKEN` (single-token providers), or `DNS_PROVIDER_FILE` (raw Stalwart DnsServer JSON, e.g. TSIG),
`KEEP_DNS_TOKEN` (yes/no, default no), `TAKE_OVER_DNS` (yes/no, default no),
`DNS_CHECK_SERVER` (query this resolver instead of the authoritative servers),
`RESTIC_REPOSITORY` and any `AWS_*`/`B2_*` variables, `ALERT_URL`, `HEARTBEAT_URL`, `FIREWALL` (yes/no, default yes).

Unknown keys are an error. Values with a newline are an error.

## Commands

Exit codes: 0 success, 1 failure, 2 usage error. `doctor`: 0 healthy, 1 warnings only, 3 at least one failure.
Messages go to stderr, data (zone, lists) to stdout.

- `install [--config FILE] [--yes] [--dry-run] [--skip-check NAME,...]`
  - `--yes` never prompts; without a terminal and without `--yes` it exits 2.
  - `--dry-run` runs preflight and prints the steps; it changes nothing.
  - Preflight names: `os arch memory disk ports dns outbound25`.
  - Every download is checked against a SHA-256 embedded in the script; a mismatch stops before anything is installed.
  - Idempotent: a second run changes no password, key, account or DNS record and exits 0. An interrupted run is resumed by running it again.
  - Prints the admin and first-user passwords once. Without a terminal it writes them to `/root/mailctl-credentials` (0600) instead.
  - Works without DNS: the server runs, the zone is printed, and `mailctl-activate.timer` requests the certificate once DNS is right.
- `activate` checks DNS, requests the certificate for the names that resolve here; exit 0 only when a trusted certificate is served.
- `dns show` prints the zone. `dns check` compares it with live DNS: one line per record, `ok`, `MISSING` or `WRONG`; exit 0 only if all required ones are ok.
- `dns dmarc none|quarantine|reject`, `dns mta-sts testing|enforce`: change the wanted policy (records are printed by `dns show`).
- `dkim rotate [DOMAIN]` creates new keys and prints their records; the old keys keep signing until `dkim activate [DOMAIN]`.
- `user add ADDR [--password-stdin]`, `user list`, `user passwd ADDR [--password-stdin]`, `user del ADDR [--yes]`, `user alias ADDR ALIAS`.
  A generated password is printed on stdout.
- `domain add NAME`, `domain list`.
- `backup`, `backup list`, `restore [BUNDLE|latest] [--yes]`, `restore --from-restic [--snapshot ID] --config FILE [--yes]` (works on a clean machine; FILE needs RESTIC_REPOSITORY, its credentials and RESTIC_PASSWORD).
- `upgrade [--yes]` brings the server to the versions pinned in this copy of the script: closes the public mail and web ports, backs up, swaps, checks health, reopens; on failure it restores the backup and the old binary, and exits 1. `--pins FILE` overrides the pins (tests).
- `doctor [--notify]`, `export DIR`, `unban IP`, `uninstall [--purge] [--yes]` (data is kept without `--purge`).

## Guarantees

- After install only 25, 443, 465, 993 and SSH are reachable from outside; 8080 listens on 127.0.0.1 only. POP3, IMAP without TLS, ManageSieve and Exchange protocols are off.
- `POST /auth/register` (dynamic OAuth client registration) is refused.
- No recovery administrator remains configured after `install`, `restore` or `upgrade`, including failed ones.
- Secrets never appear in process arguments, the journal or world-readable files.
- The server is not an open relay. Mail submitted by a user is signed with RSA and Ed25519 DKIM keys.
- DMARC starts at `p=none`. An MX, SPF or DMARC record that points elsewhere is never overwritten without `TAKE_OVER_DNS=yes`.
- With a DNS provider configured, the token is removed after setup unless `KEEP_DNS_TOKEN=yes`.
- Existing UFW rules and unrelated services stay as they were.

## Details

- `--pins FILE` (install, upgrade, restore) replaces the embedded pins. Lines `KEY=value`: `STALWART_VERSION`, `STALWART_SHA256_X86_64`, `STALWART_SHA256_AARCH64`, `CLI_VERSION`, `CLI_SHA256_X86_64`, `CLI_SHA256_AARCH64`, `WEBUI_VERSION`, `WEBUI_SHA256`, `SPAM_RULES_VERSION`, `SPAM_RULES_SHA256`. Keys left out keep the embedded value.
- `--download-dir DIR` (install, upgrade, restore) takes release files from DIR instead of the network: first `DIR/<component>-<version>/<asset>` (components `stalwart`, `cli`, `webui`, `spam-filter`), then `DIR/<asset>`. The checksum is verified all the same; a missing file is downloaded.
- `upgrade`: same version is a no-op with exit 0; a lower version is refused with exit 1 and changes nothing.
- Credentials file: `ADMIN_LOGIN`, `ADMIN_PASSWORD`, `USER_LOGIN`, `USER_PASSWORD`, one `KEY=value` per line; logins are full addresses.
- `dns show`: a BIND zone fragment. First line `$TTL 3600`, comments start with `;`, all names absolute with a trailing dot, one record per line as `name IN TYPE rdata`, long TXT values as several quoted strings on the same line. Includes A/AAAA of the mail host and DMARC. PTR appears only as a comment.
- `ACME_CA_FILE` may hold several PEM certificates; they are added to the system trust store.
- `SecretKey` JSON is `{"@type":"Value","secret":"..."}`. After token removal no `DnsServer` object exists on the server and neither `DNS_TOKEN` nor `DNS_PROVIDER_FILE` remains in `/etc/mailctl/config`. The user's own provider file is left alone.
- The installer sets up a local validating resolver (unbound on 127.0.0.1:53) for Stalwart when that port is free; DANE and DNS blocklists need one. The host's own resolver settings stay as they were. A lab with private zones must therefore place its own `/etc/unbound/unbound.conf.d/*.conf` before `install`: `domain-insecure`, `local-zone: "test." nodefault`, the same for the reverse zones, and a `forward-zone` for `.`.
- `RESTIC_REPOSITORY` may be a local path. `RESTIC_PASSWORD` may be given at install; otherwise it is generated into `/etc/mailctl/restic-password`.
- With a DNS provider, two things stay manual because Stalwart cannot write them: the A/AAAA records of the mail host and the DMARC record. `install` says so.
- `dns check` reports a DMARC record as `WRONG` when its policy differs from the one chosen with `dns dmarc` (default `none`); where its reports go is up to the user.
- `doctor` shows a newer, not withdrawn Stalwart release as a `new` line that does not change the exit code. With `--notify` it mails postmaster once per release, 14 days or more after it came out.
- `doctor` skips the DNS, queue and task checks when the server is down, and says so.
- TLSA records are shown and checked only when `KEEP_DNS_TOKEN=yes` keeps them up to date.
- One command that changes the server runs at a time; others wait for it. After an interrupted `upgrade` or `restore`, `install` and `backup` refuse until the same command has been run again.
- `restore --from-restic` takes the newest copy of `HOSTNAME_FQDN` when it is set; without it, a repository with copies of several hosts is an error.
- An existing firewall rule that mentions the SSH port is kept and no wider rule is added.
