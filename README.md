# Emailwiz

Emailwiz installs and manages a multi-domain mail server on Ubuntu. Postfix
provides SMTP, Dovecot provides IMAP/POP3 authentication and LMTP delivery, and
SQLite stores hosted domains, public mail addresses, password hashes and mailbox
mappings.

## Installed inventory

| Component | Purpose |
| --- | --- |
| Postfix + `postfix-sqlite` | SMTP, authenticated submission, recipient checks and virtual lookup maps |
| Dovecot IMAP/POP3/LMTP + `dovecot-sqlite` | Client access, SQLite authentication and Maildir delivery |
| SQLite | Domain, address, password-hash and mailbox metadata |
| OpenDKIM | A separate DKIM key and signing rule for every hosted domain |
| Certbot | One Let's Encrypt certificate for the canonical mail hostname |
| SpamAssassin (optional) | Inbound spam classification |
| Pigeonhole Sieve | User filtering and the default SpamAssassin-to-`Junk` rule when enabled |
| Fail2ban | Postfix and Dovecot login protection |

## Supported Ubuntu and Dovecot versions

The installer requires Ubuntu 22.04 or newer. The table lists Ubuntu releases
under standard support. Emailwiz selects the configuration syntax from the
installed Dovecot version.

| Ubuntu release | Ubuntu package family | Generated configuration |
| --- | --- | --- |
| 22.04 LTS | Dovecot 2.3.16 | 2.3 syntax with an external SQLite config |
| 24.04 LTS | Dovecot 2.3.21 | 2.3 syntax with an external SQLite config |
| 26.04 LTS | Dovecot 2.4.2 | 2.4 syntax with inline SQLite settings |
| 26.10 | Dovecot 2.4.4 | 2.4 syntax with inline SQLite settings |

Package revisions receive Ubuntu security backports, so the upstream version
number alone does not indicate whether a security fix is installed. The current
packages are listed in the [Ubuntu package index](https://packages.ubuntu.com/en/dovecot-core).
Versions outside the Dovecot 2.3 and 2.4 families are rejected.

## Workflow and architecture

The installer installs Ubuntu packages, configures the services and sets up the
first hosted domain from `/etc/mailname`. It obtains the certificate for
`mail.<initial-domain>` and installs `emailwizctl` for ongoing administration.

All hosted domains share one canonical server hostname and TLS certificate.
For example, `example.com` and `example.net` can both use
`mail.example.com` for MX, SMTP and IMAP. Each hosted domain has its own DKIM,
SPF and DMARC records.

```text
Inbound :25        Postfix -> SQLite recipient lookup -> Dovecot LMTP -> Maildir
Sending :465/587   Postfix -> Dovecot SASL -> SQLite authentication
Access :993/995    Dovecot -> SQLite authentication -> Maildir
```

Public addresses and physical mailboxes are separate:

- `user add` creates one mailbox mapped to an existing Unix user's home,
  UID and GID. Emailwiz does not create the Unix account or use its
  `/etc/shadow` password.
- Every public login address has its own password hash in SQLite.
- `alias add --to` maps another public address to an existing mailbox. An alias
  may be delivery-only or have its own login password.
- Dovecot resolves all addresses sharing a Maildir to one internal storage
  identity, `mailbox.<storage-id>@emailwiz.internal`. Emailwiz generates the
  storage ID once per mailbox. Clients use their public addresses to log in.
- Mail is stored under `<unix-home>/Mail`; several aliases may share its
  messages, folders, read/deleted state and Sieve rules.

When creating a mailbox, a missing `Mail` directory is created with the Unix
user's UID/GID. An empty existing directory is reused with a warning. The Unix
home must have the expected owner, and a non-empty unmanaged `Mail` directory
or symlink causes an error. Existing mail is never migrated automatically.

Postfix connects to Dovecot SASL and LMTP over Unix sockets. Postfix checks
ownership of the SMTP envelope sender (`MAIL FROM`) against the authenticated
public address. OpenDKIM uses a separate signing key for each hosted domain.

Domain and TLS commands regenerate the service configuration from SQLite.
Address, alias and password changes take effect through database lookups for
new requests.

## Installation examples

Before installation:

1. Put the initial hosted domain, such as `example.com`, in `/etc/mailname`.
2. Point `mail.example.com` to the server with an A and/or AAAA record.
3. Configure the same hostname as the server's PTR/rDNS identity.
4. Allow inbound ports 25, 110, 465, 587, 993 and 995 at the hosting provider.
5. For HTTP-01, also make TCP/80 reachable through UFW and the provider
   firewall. Emailwiz prints this requirement but does not change the TCP/80
   UFW rule.

Clone the complete repository and run the installer as root:

```sh
git clone https://github.com/syntaxbender/emailwiz.git
cd emailwiz
sudo sh emailwiz.sh
```

The default command uses Let's Encrypt HTTP-01. It selects the Nginx or Apache
Certbot plugin when either server owns TCP/80, otherwise it uses Certbot
standalone. Self-signed certificate generation is not supported.

Every installer option appears in these examples:

```sh
# Show installer options.
sh emailwiz.sh --help
sh emailwiz.sh -h

# HTTP-01 without SpamAssassin (default).
sudo sh emailwiz.sh
sudo sh emailwiz.sh --certbot-authenticator http-01 --without-spamassassin

# Enable SpamAssassin with any certificate method.
sudo sh emailwiz.sh --with-spamassassin

# acme-dns DNS-01.
sudo sh emailwiz.sh \
  --certbot-authenticator dns-acme \
  --acme-dns-client /usr/local/bin/acme-dns-client

# Cloudflare DNS-01.
sudo sh emailwiz.sh \
  --certbot-authenticator dns-cloudflare \
  --cloudflare-credentials /etc/letsencrypt/credentials/cloudflare.ini
```

For acme-dns, register the canonical hostname and publish the requested CNAME
before installation:

```sh
sudo acme-dns-client register \
  -d mail.example.com \
  -s https://auth.acme-dns.example
sudo acme-dns-client check -d mail.example.com
```

The client path must be absolute, root-owned and not writable by group or
others. `_acme-challenge.mail.example.com` must resolve to the CNAME returned
during registration.

For Cloudflare, create a token restricted to `Zone:DNS:Edit`, store it outside
the repository and protect the credentials file:

```ini
# /etc/letsencrypt/credentials/cloudflare.ini
dns_cloudflare_api_token = REPLACE_WITH_TOKEN
```

```sh
sudo chown root:root /etc/letsencrypt/credentials/cloudflare.ini
sudo chmod 0600 /etc/letsencrypt/credentials/cloudflare.ini
```

Installation creates the canonical `mail.<initial-domain>` certificate, adds
the initial hosted domain, generates its DKIM key and prints its required
MX/SPF/DKIM/DMARC records. DNS output is also stored under
`/var/lib/emailwiz/dns/`.

Rerunning the installer with the same active domain reuses the domain and its
mailboxes. Add `dmarc@<domain>` as a mailbox or delivery alias if you publish
the generated DMARC reporting address.

## Usage examples

Run `emailwizctl --help` to display the complete command syntax. Management
commands that change system state require root.

### Domains

```sh
# Add a hosted domain, generate DKIM and print its DNS records.
sudo emailwizctl domain add example.net

# List active domains or include disabled domains.
sudo emailwizctl domain list
sudo emailwizctl domain list --all

# Disable a domain without deleting its users, mail or DKIM key.
sudo emailwizctl domain delete example.net

# Re-enable a disabled domain.
sudo emailwizctl domain enable example.net

# Permanently remove a domain after all of its addresses have been purged.
sudo emailwizctl domain delete example.net --purge
```

The canonical hostname and certificate are system-wide and are not deleted
with a hosted domain. At least one active hosted domain must currently remain.
`domain add`, `domain enable` and `domain delete` also accept `--no-reload` to
write the new state and generated configuration without reloading services.
Use `domain add --ensure` to accept an already active domain and refresh its
configuration and DNS output.

### Mail users

Create the Unix account first. `--unix-user` makes Emailwiz read its home, UID
and GID from `/etc/passwd`; no filesystem path or Unix password is supplied:

```sh
sudo useradd -m mehmet
sudo emailwizctl user add alice@example.com --unix-user mehmet
```

One Unix home can be registered by `user add` only once. Add every additional
address for that Maildir with `alias add --to`.

Passwords are prompted for without echoing. For automation, send exactly one
line through standard input instead of placing a password in shell arguments:

```sh
printf '%s\n' "$MAIL_PASSWORD" |
  sudo emailwizctl user add alice@example.com \
    --unix-user mehmet --password-stdin
```

All user lifecycle commands are:

```sh
# List active addresses, filter by domain, or include disabled entries.
sudo emailwizctl user list
sudo emailwizctl user list --domain example.com
sudo emailwizctl user list --domain example.com --all
sudo emailwizctl user list --all

# Change a password interactively or through standard input.
sudo emailwizctl user passwd alice@example.com
printf '%s\n' "$NEW_PASSWORD" |
  sudo emailwizctl user passwd alice@example.com --password-stdin

# Soft-delete, re-enable or permanently purge an address.
sudo emailwizctl user delete alice@example.com
sudo emailwizctl user enable alice@example.com
sudo emailwizctl user delete alice@example.com --purge
```

Soft deletion disables login and delivery but retains the SQLite row and mail.
Purging removes the address; when it is the final address using a mailbox,
exactly `<unix-home>/Mail` is deleted. The Unix account and the rest of its home
are retained.

### Aliases

Aliases point to an active address and share its physical Maildir:

```sh
# Delivery-only alias: no password and no login.
sudo emailwizctl alias add info@example.net --to alice@example.com

# Login alias with its own interactively entered password.
sudo emailwizctl alias add support@example.net \
  --to alice@example.com --passwd

# Login alias with its own password supplied through standard input.
printf '%s\n' "$ALIAS_PASSWORD" |
  sudo emailwizctl alias add support@example.net \
    --to alice@example.com --password-stdin
```

Aliases appear in `user list` and use the same `user passwd`, `user delete` and
`user enable` commands. Assigning a password to a delivery-only alias makes it
login-capable. A login-capable address may be used as its authenticated SMTP
envelope sender; a delivery-only alias may only receive mail.

### Registration, login and delivery cases

Dots are removed only to create a lookup key inside one domain:

```text
Registered address : ahmet.mehmet@example.com
Canonical lookup   : ahmetmehmet@example.com
Physical mailbox   : /home/mehmet/Mail
```

The canonical lookup is not another public address or mailbox. The registered
spelling remains the managed identity, while equivalent spellings resolve to
it during login and delivery. Dots in the domain name are never removed.

#### Registration

| Attempt | Result |
| --- | --- |
| Register `ahmet.mehmet@example.com` | Accepted and stored in lowercase with canonical key `ahmetmehmet@example.com` |
| Register `ahmetmehmet@example.com` afterward | Rejected because that canonical identity already exists |
| Register `ah.metmehmet@example.com` afterward | Rejected for the same canonical collision |
| Register `ahmet.mehmet+shop@example.com` | Rejected because `+tag` is delivery-only |
| Register a local part containing `_`, `-` or `%` | Rejected; registration accepts letters, digits and non-consecutive internal dots |
| Register `ahmet.mehmet@example.net` | Allowed because `example.com` and `example.net` are independent domains |

#### Login

Assume `ahmet.mehmet@example.com` was registered with its own password:

| Login attempt | Result |
| --- | --- |
| `ahmet.mehmet@example.com` with its password | Accepted |
| `ahmetmehmet@example.com` with the same password | Accepted and resolved to the registered `ahmet.mehmet@example.com` identity |
| `ah.metmehmet@example.com` with the same password | Accepted after dot canonicalization |
| `AHMET.MEHMET@EXAMPLE.COM` with the same password | Accepted after lowercase normalization |
| `ahmet.mehmet+shop@example.com` | Rejected; tags are not valid login identities |
| A delivery-only alias | Rejected because it has no password |
| A login alias with its own password | Accepted; the target address's password is not inherited |
| Wrong password, disabled address or disabled domain | Rejected |

#### Inbound delivery

| SMTP envelope recipient | Result |
| --- | --- |
| `ahmet.mehmet@example.com` | Delivered to the mapped Maildir |
| `ahmetmehmet@example.com` | Delivered to the same Maildir after dot canonicalization |
| `ah.metmehmet@example.com` | Delivered to the same Maildir |
| `ahmet.mehmet+shop@example.com` | Removes `+shop` for lookup and delivers to the base address |
| `ah.metmehmet+shop@example.com` | Removes the tag and dots, then delivers to the same Maildir |
| Delivery-only or login alias | Delivered to the alias target's Maildir |
| Unknown canonical address, disabled address or disabled domain | Rejected during SMTP recipient validation |

Canonicalization changes routing only. It does not rewrite message headers, so
a message sent to an alias, dotted variant or tagged address keeps the sender's
original `To:` value. Neither the canonical lookup key nor Dovecot's internal
storage identity is shown as the recipient.

### System maintenance

```sh
# Show installed/configured Dovecot families, SpamAssassin mode and TLS identity.
sudo emailwizctl system version

# Regenerate and validate Postfix, Dovecot and OpenDKIM configuration.
sudo emailwizctl system render
sudo emailwizctl system render --no-reload

# Attach a certificate managed outside the installer.
sudo emailwizctl system tls mail.example.com \
  --cert-dir /etc/custom-certs/mail.example.com \
  --authenticator external

# Initialize or upgrade the SQLite schema and generated support files.
# The installer runs this automatically.
sudo emailwizctl system init
sudo emailwizctl system init --spamassassin yes
sudo emailwizctl system init --spamassassin no
```

`system init --spamassassin yes|no` records the mode already selected for the
installation and regenerates its support files; it does not install or remove
SpamAssassin packages.

`system tls` accepts `http-01`, `dns-acme`, `dns-cloudflare` or `external` as
the optional `--authenticator` value, and accepts `--no-reload`. The certificate
directory must be absolute, contain `fullchain.pem` and `privkey.pem`, and cover
the canonical hostname. A hostname change regenerates the local DNS
instructions. Apply the updated MX and SPF records at your DNS provider.

After an Ubuntu release upgrade, regenerate the configuration so Emailwiz can
select the installed Dovecot syntax family:

```sh
sudo emailwizctl system render
sudo emailwizctl system version
```

### Client settings

Use the full registered address as the username and the canonical hostname for
both protocols:

| Setting | Example |
| --- | --- |
| Username | `alice@example.com` |
| SMTP server | `mail.example.com` |
| SMTP port | 465 (implicit TLS) or 587 (STARTTLS) |
| IMAP server | `mail.example.com` |
| IMAP port | 993 (implicit TLS) |

Use the same canonical hostname for MX targets, PTR/rDNS and Postfix's SMTP
identity.
