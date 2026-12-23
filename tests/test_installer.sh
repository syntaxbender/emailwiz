#!/bin/sh

set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/emailwiz-installer-test.XXXXXX")
trap 'find -P "$test_dir" -xdev -depth -delete' EXIT
EMAILWIZ_APP_DIR="$repo_dir/app"
EMAILWIZ_TEST_MODE=0
OS_RELEASE_FILE="$test_dir/os-release"
MAILNAME_FILE="$test_dir/mailname"
. "$EMAILWIZ_APP_DIR/installer/main.sh"

require_root() { :; }
cat > "$test_dir/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >> "${MOCK_APT_LOG:?}"
[ "${MOCK_APT_UPDATE_FAIL:-0}" != 1 ]
EOF
chmod +x "$test_dir/apt-get"
export MOCK_APT_LOG="$test_dir/steps"
export PATH="$test_dir:$PATH"
detect_dovecot() { DOVECOT_VERSION=2.3.16; }
emailwiz_installer_require_canonical_dns() { :; }
emailwiz_certbot_run() { printf '%s\n' "$test_dir/cert"; }
emailwiz_installer_open_mail_ports() { exit 1; }
emailwiz_installer_install_application() { :; }
emailwiz_installer_run_management() { printf '%s\n' "$*" >> "$test_dir/steps"; }
emailwiz_installer_configure_postfix() { :; }
emailwiz_installer_configure_opendkim() { :; }
emailwiz_installer_configure_fail2ban() { exit 1; }
emailwiz_installer_configure_spamassassin() { :; }
emailwiz_installer_finalize_services() { :; }
emailwiz_installer_print_summary() { :; }

printf 'ID=debian\nVERSION_ID=22.04\n' > "$OS_RELEASE_FILE"
printf 'EXAMPLE.COM\n' > "$MAILNAME_FILE"
if (emailwiz_installer_main) >/dev/null 2>&1; then
	printf '%s\n' 'Unsupported system accepted.' >&2
	exit 1
fi
test ! -e "$test_dir/steps"

printf 'ID=ubuntu\nVERSION_ID=22.04\n' > "$OS_RELEASE_FILE"
printf 'not a domain\n' > "$MAILNAME_FILE"
if (emailwiz_installer_main) >/dev/null 2>&1; then
	printf '%s\n' 'Invalid mailname accepted.' >&2
	exit 1
fi
test ! -e "$test_dir/steps"

mkdir "$test_dir/cert"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=mail.example.com \
	-addext subjectAltName=DNS:mail.example.com -out "$test_dir/cert/fullchain.pem" \
	-keyout "$test_dir/cert/privkey.pem" 2>/dev/null
validate_certificate_hostname "$test_dir/cert" mail.example.com
if (validate_certificate_hostname "$test_dir/cert" wrong.example.com) >/dev/null 2>&1; then
	printf '%s\n' 'Certificate with a mismatched hostname accepted.' >&2
	exit 1
fi
printf 'EXAMPLE.COM\n' > "$MAILNAME_FILE"
if (MOCK_APT_UPDATE_FAIL=1; export MOCK_APT_UPDATE_FAIL; emailwiz_installer_main) >/dev/null 2>&1; then
	printf '%s\n' 'Installer continued after a package index failure.' >&2
	exit 1
fi
[ "$(wc -l < "$test_dir/steps")" -eq 1 ]
emailwiz_installer_main
grep -Fxq 'apt-get -o APT::Update::Error-Mode=any update' "$test_dir/steps"
grep -Fq 'apt-get install -y --no-remove postfix ' "$test_dir/steps"
if grep -q 'apt-get purge' "$test_dir/steps"; then
	printf '%s\n' 'Installer attempted to purge packages.' >&2
	exit 1
fi
grep -Fxq 'domain add example.com --ensure --no-reload' "$test_dir/steps"
grep -Fxq 'system init --spamassassin no --pop3 no --mail-root /var/vmail' "$test_dir/steps"
if grep -Eq 'dovecot-pop3d|fail2ban|ufw' "$test_dir/steps"; then exit 1; fi

# Explicit domain, hostname, TLS and mailbox preferences need no /etc/mailname.
printf 'invalid\n' > "$MAILNAME_FILE"
emailwiz_certbot_run() { exit 1; }
emailwiz_installer_main --domain example.net --hostname mail.example.com --cert-dir "$test_dir/cert" \
	--with-pop3 --data-dir /srv/mail
grep -Fq 'dovecot-pop3d' "$test_dir/steps"
grep -Fxq 'system init --spamassassin no --pop3 yes --mail-root /srv/mail' "$test_dir/steps"
grep -Fxq 'domain add example.net --ensure --no-reload' "$test_dir/steps"
grep -Fxq "system tls mail.example.com --cert-dir $test_dir/cert --authenticator external --no-reload" "$test_dir/steps"

printf '%s\n' 'Installer preflight tests passed'
