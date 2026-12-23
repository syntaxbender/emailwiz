#!/bin/sh

# Run as root inside a disposable Ubuntu container with the mail stack and
# Python 3 installed. All SMTP and IMAP traffic stays on loopback.
set -eu
[ "${EMAILWIZ_DISPOSABLE_STACK:-0}" = 1 ] && [ -f /.dockerenv ] || {
	printf '%s\n' 'Run this test in a disposable Docker container.' >&2
	exit 1
}
repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ctl="$repo_dir/emailwizctl"
EMAILWIZ_APP_DIR="$repo_dir/app"
. "$EMAILWIZ_APP_DIR/installer/main.sh"

domain=example.com
maildomain=mail.example.com
certdir=$(mktemp -d /tmp/emailwiz-stack.XXXXXX)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$maildomain" \
	-addext "subjectAltName=DNS:$maildomain" \
	-out "$certdir/fullchain.pem" -keyout "$certdir/privkey.pem" 2>/dev/null
allow_suboptimal_ciphers=yes
use_spamassassin=no

"$ctl" system init --spamassassin yes
"$ctl" system tls "$maildomain" --cert-dir "$certdir" --no-reload
"$ctl" domain add "$domain" --no-reload >/dev/null
"$ctl" domain add example-net.test --no-reload >/dev/null
"$ctl" domain add "$domain" --ensure --no-reload >/dev/null
printf '%s\n' 'virtual-test' | "$ctl" user add virtual@example.com --password-stdin
[ "$(stat -c %u:%g:%a /var/vmail/60001/Mail)" = 60001:60001:700 ]
! getent passwd 60001 >/dev/null
"$ctl" user delete virtual@example.com --purge
[ ! -d /var/vmail/60001 ]
useradd -m mailboxowner
printf '%s\n' 'first-test-password' | "$ctl" user add ahmet.mehmet@example.com --unix-user mailboxowner --password-stdin
"$ctl" alias add info@example-net.test --to ahmet.mehmet@example.com
printf '%s\n' 'second-test-password' | "$ctl" alias add support@example-net.test \
	--to ahmet.mehmet@example.com --password-stdin

emailwiz_installer_configure_postfix
emailwiz_installer_configure_postfix
systemctl() { [ "$*" = daemon-reload ]; }
emailwiz_installer_configure_opendkim
postconf -e 'inet_interfaces = loopback-only'
postconf -e 'maillog_file = /var/log/emailwiz-postfix-test.log'
trap 'test ! -f /var/log/emailwiz-postfix-test.log || tail -n 80 /var/log/emailwiz-postfix-test.log' EXIT
"$ctl" system render --no-reload
[ "$(postconf -M | awk '$1 == "submission" && $2 == "inet" { n++ } END { print n+0 }')" -eq 1 ]
runuser -u opendkim -- test -r /etc/postfix/dkim/example.com/mail.private
runuser -u mailboxowner -- test -r /var/lib/dovecot/sieve/default.svbin
opendkim -x /etc/opendkim.conf
dovecot -F -o log_path=/dev/stderr &
postfix start

python3 - "$certdir/fullchain.pem" <<'PY'
import imaplib
import smtplib
import socket
import ssl
import sys
import time
from email.message import EmailMessage

tls = ssl.create_default_context(cafile=sys.argv[1])
original = "ahmet.mehmet@example.com"
alias = "support@example-net.test"
delivery_only = "info@example-net.test"
first_password = "first-test-password"
second_password = "second-test-password"

# The client connects through loopback and verifies the canonical name.
original_getaddrinfo = socket.getaddrinfo
def resolve(host, *args, **kwargs):
    return original_getaddrinfo("127.0.0.1" if host == "mail.example.com" else host, *args, **kwargs)
socket.getaddrinfo = resolve

def connect_imap():
    return imaplib.IMAP4_SSL("mail.example.com", ssl_context=tls, timeout=15)

with smtplib.SMTP("mail.example.com", 587, timeout=30) as smtp:
    smtp.starttls(context=tls)
    smtp.login(alias, second_password)
    code, _ = smtp.mail(original)
    if code == 250:  # Postfix may defer sender checks until RCPT TO.
        code, _ = smtp.rcpt(delivery_only)
    assert code == 553, code
    smtp.rset()
    for recipient in ("ahmetmehmet+shop@example.com", delivery_only):
        message = EmailMessage()
        message["From"] = alias
        message["To"] = recipient
        message["Subject"] = "Emailwiz integration test"
        message.set_content("Local test message")
        assert smtp.send_message(message) == {}

with smtplib.SMTP_SSL("mail.example.com", 465, context=tls, timeout=30) as smtp:
    assert smtp.login("ah.metmehmet@example.com", first_password)[0] == 235

# Simulate a message already classified by SpamAssassin, arriving on port 25.
with smtplib.SMTP("mail.example.com", 25, timeout=30) as smtp:
    message = EmailMessage()
    message["From"] = "sender@example.org"
    message["To"] = delivery_only
    message["Subject"] = "Emailwiz flagged test message"
    message["X-Spam-Flag"] = "YES"
    message.set_content("Local test message")
    assert smtp.send_message(message) == {}

for username, password in (("ah.metmehmet@example.com", first_password), (alias, second_password)):
    for _ in range(20):
        with connect_imap() as imap:
            assert imap.login(username, password)[0] == "OK"
            assert imap.select(readonly=True)[0] == "OK"
            count = imap.search(None, "SUBJECT", '"Emailwiz integration test"')[1][0].split()
            if len(count) == 2:
                break
        time.sleep(0.5)
    else:
        raise AssertionError(f"shared mailbox for {username} has {len(count)} test messages")

with connect_imap() as imap:
    imap.login(alias, second_password)
    for _ in range(20):
        if imap.select("Junk", readonly=True)[0] == "OK":
            messages = imap.search(None, "SUBJECT", '"Emailwiz flagged test message"')[1][0].split()
            if len(messages) == 1:
                break
        time.sleep(0.5)
    else:
        raise AssertionError("Sieve did not file the flagged message in Junk")

for username, password in ((delivery_only, first_password),
                           (alias, first_password),
                           ("ahmetmehmet+shop@example.com", first_password)):
    with connect_imap() as imap:
        try:
            imap.login(username, password)
        except imaplib.IMAP4.error:
            pass
        else:
            raise AssertionError(f"unexpected login for {username}")
print("SMTP submission, LMTP delivery, Sieve and shared IMAP mailbox verified")
PY
