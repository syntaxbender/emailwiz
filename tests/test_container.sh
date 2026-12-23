#!/usr/bin/env bash
# Disposable test. No published ports, no access to the Internet or to real mail.
set -euo pipefail
image=${1:-local/emailwiz:review}
cd "$(dirname "$0")"
work=$(mktemp -d)
name=emailwiz-test-${work##*.}
trap 'docker logs --tail 35 "$name" 2>/dev/null || true' ERR
cleanup() {
    docker container rm -f "$name" >/dev/null 2>&1 || :
    docker volume rm "$name"-{db,mail,queue,dkim,spam} >/dev/null 2>&1 || :
    rm -rf -- "$work"
}
trap cleanup EXIT
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj "/CN=mail.example.com" \
    -addext subjectAltName=DNS:mail.example.com -keyout "$work/privkey.pem" \
    -out "$work/fullchain.pem" 2>/dev/null
ctl() { docker exec -i "$name" emailwizctl "$@"; }
start() {
    docker run -d --name "$name" --network none \
        -v "$work:/run/emailwiz/tls:ro" -v "$name-db:/var/lib/emailwiz" \
        -v "$name-mail:/var/vmail" -v "$name-queue:/var/spool/postfix" \
        -v "$name-dkim:/etc/postfix/dkim" -v "$name-spam:/var/lib/spamassassin" \
        -e EMAILWIZ_DOMAIN=example.com -e EMAILWIZ_POP3="$1" -e EMAILWIZ_SPAMASSASSIN="$1" "$image"
    for attempt in {1..45}; do
        if docker exec "$name" sh -c 'postfix status && doveadm service status auth && pgrep -x opendkim' >/dev/null 2>&1; then return; fi
        sleep 1
    done
    return 1
}
start no
docker exec "$name" cmp /etc/resolv.conf /var/spool/postfix/etc/resolv.conf
if printf 'dummy\n' | ctl user add invalid@example.com --unix-user root --password-stdin; then exit 1; fi
ctl domain list
printf 'dummy-test-1\n' | ctl user add info@example.com --password-stdin
printf 'dummy-test-2\n' | ctl user add sales@example.com --password-stdin
ctl alias add contact@example.com --to info@example.com
ctl user list
ctl user delete sales@example.com
ctl user enable sales@example.com
ctl domain add example.net >/dev/null
ctl system render
dkim=$(docker exec "$name" sha256sum /etc/postfix/dkim/keytable)
docker exec -i "$name" python3 - no <test_mail.py
docker stop -t 10 "$name"
docker container rm "$name"
start yes
[[ $(docker exec "$name" sha256sum /etc/postfix/dkim/keytable) == "$dkim" ]]
ctl user list
docker exec -i "$name" python3 - yes <test_mail.py
ctl user delete info@example.com --purge
docker exec "$name" test -d /var/vmail/10000/Mail
ctl user delete contact@example.com --purge
docker exec "$name" test ! -d /var/vmail/10000
docker exec "$name" test -d /var/vmail/10001/Mail
