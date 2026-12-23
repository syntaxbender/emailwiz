#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
testdir=$(mktemp -d)
trap 'rm -rf -- "$testdir"' EXIT
render() {
  sh "$repo/emailwiz.sh" --mode quadlet --user emailwiz --render-dir "$@"
}
reject() {
  if "$repo/emailwiz.sh" --render-dir "$testdir/invalid" "$@" >/dev/null 2>&1; then
    echo "Unexpectedly accepted: $*" >&2
    exit 1
  fi
  [[ ! -e $testdir/invalid ]]
}
reject --mode host
reject --mode t
reject --mode quadlet --domain example.com
reject --mode quadlet --user root
reject --mode quadlet --user emailwiz --image $'x/y\nExec=/bin/false'
reject --mode quadlet --user emailwiz --port-offset 65200
reject --mode quadlet --user emailwiz --data-dir /home/emailwiz/../another
reject --mode quadlet --user emailwiz --check
reject --mode quadlet --user emailwiz --listen-ip 999.0.0.1
reject --mode quadlet --user emailwiz --cert-dir /srv/test --certbot-authenticator dns-acme
reject --mode quadlet --user emailwiz --certbot-authenticator dns-cloudflare
reject --mode quadlet --user emailwiz --certbot-authenticator dns-acme --cloudflare-credentials /tmp/cred
render "$testdir/default"
if render "$testdir/default" 2>/dev/null; then exit 1; fi
render "$testdir/custom" --domain example.com --hostname mx.example.com --with-pop3 --port-offset 12000 \
  --listen-ip 192.0.2.7 --image ghcr.io/example/mail:v2 --data-dir /home/emailwiz/other
python3 - "$testdir" <<'PY'
from pathlib import Path
import re, sys
for kind, offset in (("default", 10000), ("custom", 12000)):
    base = Path(sys.argv[1]) / kind
    ports = {25, 465, 587, 993}
    if kind == "custom":
        ports.add(995)
    unit = (base / "emailwiz.container").read_text()
    nginx = (base / "emailwiz.conf").read_text()
    assert set(re.findall(r"^PublishPort=(.*)$", unit, re.M)) == {f"127.0.0.1:{offset+p}:{p}/tcp" for p in ports}
    assert set(re.findall(r"proxy_pass (.*);", nginx)) == {f"127.0.0.1:{offset+p}" for p in ports}
    assert nginx.count("proxy_protocol on;") == len(ports)
    assert set(map(int, re.findall(r"listen .*:(\d+);", nginx))) == ports
    if kind == "custom":
        assert "listen 192.0.2.7:995;" in nginx and "[::]" not in nginx
        assert "Image=ghcr.io/example/mail:v2" in unit
        assert "/home/emailwiz/other/mailboxes" in unit
PY
source "$repo/app/helpers/common.sh"
source "$repo/app/installer/prerequisites.sh"
rules='-P INPUT ACCEPT
-A INPUT -i eth0 -j SHMAN_WAN_IN
-A SHMAN_WAN_IN -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment "shman-wan:established" -j ACCEPT'
for port in 25 80 465 587 993; do
  rules+=$'\n'"-A SHMAN_WAN_IN -p tcp -m tcp --dport $port -m conntrack --ctstate NEW -m comment --comment \"shman-wan:service\" -j ACCEPT"
done
rules+=$'\n-A SHMAN_WAN_IN -m comment --comment "shman-wan:drop" -j DROP'
[[ $(mail_firewall_policy "$rules" 25) == OPEN ]]
[[ $(mail_firewall_policy "$rules" 110) == CLOSED ]]
[[ $(mail_firewall_policy "$rules" 143) == CLOSED ]]
[[ $(mail_firewall_policy "" 465) == UNKNOWN ]]
[[ $(mail_firewall_policy "-P INPUT DROP" 25) == CLOSED ]]
[[ $(mail_firewall_policy "-P INPUT ACCEPT" 995) == OPEN ]]
mock_rules() { echo "$saved"; }
saved=$rules
MAIL_PORTS=(25 465 587 993)
use_pop3=no
mail_errors=0
mail_unknown=0
certbot_authenticator=http-01
mail_check_firewall IPv4 mock_rules >"$testdir/firewall"
[[ $mail_errors == 0 && $mail_unknown == 0 ]]
for port in 25 465 587 993 110 143 995 80; do
  grep -Fq "[OK] IPv4 firewall TCP/$port " "$testdir/firewall"
done
saved=${rules/--dport 993 /--dport 110 }
certbot_authenticator=dns-acme
mail_check_firewall IPv6 mock_rules >"$testdir/firewall"
[[ $mail_errors == 2 ]]
grep -Fq '[FAIL] IPv6 firewall TCP/993 ' "$testdir/firewall"
grep -Fq '[FAIL] IPv6 firewall TCP/110 ' "$testdir/firewall"
if grep -Fq 'TCP/80 ' "$testdir/firewall"; then exit 1; fi
use_pop3=yes
MAIL_PORTS+=(995)
saved=$rules
mail_check_firewall IPv6 mock_rules >"$testdir/firewall"
grep -Fq '[FAIL] IPv6 firewall TCP/995 ' "$testdir/firewall"
echo 'Quadlet options, generated files and firewall checks passed'
