#!/usr/bin/env bash
# Requires a disposable Ubuntu 24.04 container with nginx stream, podman and openssl.
# Exercise real file permissions, Quadlet generation and Nginx validation. Simulate the
# user manager, Podman runtime, Rollout and the host firewall in this isolated container.
set -euo pipefail
[[ ${EMAILWIZ_DISPOSABLE_STACK:-0} == 1 && -f /.dockerenv && ! -e /etc/emailwiz ]] || exit 1
repo=$(cd "$(dirname "$0")/.." && pwd)
useradd -m -r -U -s /usr/sbin/nologin emailwiz
install -d /etc/nginx/stream-conf.d /var/lib/quadlet-rollout/state/quadlet
printf '\nstream {\n    include /etc/nginx/stream-conf.d/*.conf;\n}\n' >>/etc/nginx/nginx.conf
install -d -m 0700 /etc/mailtest /etc/mailarchive
openssl req -x509 -nodes -newkey rsa:2048 -days 2 -subj '/CN=mail.example.com' \
  -addext subjectAltName=DNS:mail.example.com -keyout /etc/mailarchive/key.pem \
  -out /etc/mailarchive/cert.pem 2>/dev/null
ln -s ../mailarchive/key.pem /etc/mailtest/privkey.pem
ln -s ../mailarchive/cert.pem /etc/mailtest/fullchain.pem
install -m 0600 -o emailwiz /dev/null /run/ew-service-events
# mail_as_user deliberately sets a clean PATH.
cat >/usr/bin/systemctl <<'MOCK'
#!/bin/sh
case "$*" in
  *is-active*|'--user show-environment') exit 0 ;;
  '--user daemon-reload'|'--user restart emailwiz.service'|'reload nginx') echo "$*" >>/run/ew-service-events ;;
  *) exit 1 ;;
esac
MOCK
cat >/usr/bin/podman <<'MOCK'
#!/bin/sh
[ "$(id -un)" = emailwiz ] && [ "$HOME" = /home/emailwiz ] && [ "$XDG_RUNTIME_DIR" = /run/user/$(id -u) ] || exit 1
case "$*" in
  info*) echo true ;;
  'healthcheck run emailwiz') exit 0 ;;
  'exec -i --user 0 emailwiz /usr/local/sbin/emailwizctl user add test@example.com --password-stdin')
     read -r input
     [ "$input" = test-input ] ;;
  *) exit 1 ;;
esac
MOCK
printf '#!/bin/sh\necho no\n' >/usr/bin/loginctl
chmod +x /usr/bin/{systemctl,podman,loginctl}
for tool in slirp4netns newuidmap newgidmap quadlet-rollout; do
  ln -sf /bin/false "/usr/local/bin/$tool"
done
cat >/usr/local/bin/iptables <<'MOCK'
#!/bin/sh
echo '-A INPUT -i eth0 -j SHMAN_WAN_IN'
for port in 25 465 587 993; do
  echo "-A SHMAN_WAN_IN -p tcp -m tcp --dport $port -m conntrack --ctstate NEW -m comment --comment shman-wan:service -j ACCEPT"
done
echo '-A SHMAN_WAN_IN -m comment --comment shman-wan:drop -j DROP'
MOCK
chmod +x /usr/local/bin/iptables
ln -s /usr/local/bin/iptables /usr/local/bin/ip6tables
setup() { "$repo/emailwiz.sh" --domain example.com --cert-dir /etc/mailtest --user emailwiz "$@"; }
if setup --mode quadlet >/tmp/preflight 2>&1; then exit 1; fi
grep -F '[FAIL] Linger' /tmp/preflight
grep -F '[FAIL] /etc/subuid' /tmp/preflight
grep -F '[FAIL] /etc/subgid' /tmp/preflight
grep -F '[OK] IPv4 firewall TCP/993' /tmp/preflight
[[ ! -e /etc/emailwiz && ! -s /run/ew-service-events ]]
printf 'emailwiz:165536:65536\n' >>/etc/subuid
printf 'emailwiz:165536:65536\n' >>/etc/subgid
sed -i 's/echo no/echo yes/' /usr/bin/loginctl
# Fail on a mismatched WAN rule and on non-loopback exposure, before any files are written.
sed -i 's/465 587 993/465 587/' /usr/local/bin/iptables
printf '#!/bin/sh\necho "LISTEN 0 10 0.0.0.0:10465 0.0.0.0:*"\n' >/usr/local/bin/ss
chmod +x /usr/local/bin/ss
if setup --mode quadlet >/tmp/preflight 2>&1; then exit 1; fi
grep -F '[FAIL] IPv4 firewall TCP/993' /tmp/preflight
grep -F '[FAIL] TCP/10465' /tmp/preflight
[[ ! -e /etc/emailwiz && ! -s /run/ew-service-events ]]
sed -i 's/465 587/465 587 993/' /usr/local/bin/iptables
rm /usr/local/bin/ss
setup --mode quadlet --check
[[ ! -e /etc/emailwiz && ! -s /run/ew-service-events ]]
unit=/home/emailwiz/.config/containers/systemd/emailwiz.container
if [[ ${1:-} == rollout ]]; then
  setup --mode quadlet-rollout
  [[ ! -e /etc/nginx/stream-conf.d/emailwiz.conf && ! -e "$unit" && ! -s /run/ew-service-events ]]
  grep -Fxq mode=quadlet-rollout /etc/emailwiz/owner.conf
else
  setup --mode quadlet
  grep -Fx -- '--user restart emailwiz.service' /run/ew-service-events
  grep -Fx -- 'reload nginx' /run/ew-service-events
  [[ $(stat -c %U "$unit") == emailwiz ]]
  setup --mode quadlet --render-dir /tmp/render
  cmp "$unit" /tmp/render/emailwiz.container
  cmp /etc/nginx/stream-conf.d/emailwiz.conf /tmp/render/emailwiz.conf
  QUADLET_UNIT_DIRS=/tmp/render /usr/lib/systemd/user-generators/podman-user-generator --dryrun >/tmp/unit 2>&1
  grep -Fq 'ExecStart=/usr/bin/podman run' /tmp/unit
fi
[[ $(stat -c '%U:%G:%a' /etc/emailwiz/tls/privkey.pem) == root:emailwiz:640 ]]
[[ $(stat -c '%U:%G:%a' /etc/emailwiz/owner.conf) == root:root:600 ]]
runuser -u emailwiz -- test -r /etc/emailwiz/tls/privkey.pem
runuser -u nobody -- test ! -r /etc/emailwiz/tls/privkey.pem
grep -Fx EMAILWIZ_HOSTNAME=mail.example.com /etc/emailwiz/mail.env
hook=/etc/letsencrypt/renewal-hooks/deploy/emailwiz
openssl genrsa -out /etc/mailarchive/bad.pem 2048 2>/dev/null
ln -sfn ../mailarchive/bad.pem /etc/mailtest/privkey.pem
RENEWED_LINEAGE=/unrelated "$hook"
if RENEWED_LINEAGE=/etc/mailtest "$hook"; then exit 1; fi
cmp /etc/mailarchive/key.pem /etc/emailwiz/tls/privkey.pem
printf '%s\n' test-input | /usr/local/sbin/emailwizctl user add test@example.com --password-stdin
echo 'Quadlet host integration test passed'
