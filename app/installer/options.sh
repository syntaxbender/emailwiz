#!/bin/sh

emailwiz_installer_usage() {
	cat <<'EOF'
Usage: emailwiz.sh [OPTIONS]

  --mode MODE             host (default), quadlet or quadlet-rollout.
  --user USER             Existing rootless service account for either Quadlet mode.
  --check                 Check requirements only. No installation or deployment.
  --render-dir DIR        Generate the two Quadlet deployment files only.
  --image IMAGE           Standalone image (ghcr.io/syntaxbender/emailwiz:latest).
  --listen-ip IPv4        Bind Nginx to one local IPv4 (default IPv4 and IPv6).
  --port-offset N         Loopback port offset (default 10000).
  --domain DOMAIN         Hosted domain (default: /etc/mailname).
  --hostname HOST         Canonical server name (default: mail.DOMAIN).
  --cert-dir DIR          Use an existing TLS pair instead of issuing a certificate.
  --data-dir DIR          Mailbox root (host) or persistent container storage (Quadlet).
  --with-pop3             Enable implicit TLS POP3 on TCP/995 only.
  --without-pop3          Disable POP3 (default).
  --with-spamassassin     Install SpamAssassin and filter inbound SMTP mail.
  --without-spamassassin  Do not install or configure SpamAssassin (default).
  --certbot-authenticator METHOD
                          http-01 (default), dns-acme or dns-cloudflare.
  --acme-dns-client PATH  Absolute acme-dns-client path for dns-acme
                          (default: /usr/local/bin/acme-dns-client).
  --cloudflare-credentials FILE
                          Root-only INI file containing a Cloudflare API token.
EOF
}

emailwiz_installer_parse_options() {
	initial_domain=''
	initial_hostname=''
	external_dir=''
	mail_root=''
	install_mode=host
	service_user=''
	listen_ip=''
	mail_image=''
	port_offset=''
	render_dir=''
	check_only=no
	use_pop3=no
	auth_explicit=0
	use_spamassassin=no
	certbot_authenticator=http-01
	acme_dns_client=/usr/local/bin/acme-dns-client
	acme_dns_client_explicit=0
	cloudflare_credentials=''
	while [ "$#" -gt 0 ]; do
		case "$1" in
			--with-pop3) use_pop3=yes ;;
			--without-pop3) use_pop3=no ;;
			--check) check_only=yes ;;
			--mode|--user|--listen-ip|--image|--port-offset|--render-dir|--domain|--hostname|--cert-dir|--data-dir)
				case "${2:-}" in ''|-*) die "$1 needs a value." ;; esac
				case "$1" in
					--mode) install_mode=$2 ;;
					--user) service_user=$2 ;;
					--listen-ip) listen_ip=$2 ;;
					--image) mail_image=$2 ;;
					--port-offset) port_offset=$2 ;;
					--render-dir) render_dir=$2 ;;
					--domain) initial_domain=$2 ;;
					--hostname) initial_hostname=$2 ;;
					--cert-dir) external_dir=$2 ;;
					--data-dir) mail_root=$2 ;;
				esac
				shift ;;
			--with-spamassassin) use_spamassassin=yes ;;
			--without-spamassassin) use_spamassassin=no ;;
			--certbot-authenticator)
				[ "$#" -ge 2 ] || { emailwiz_installer_usage >&2; die 'Missing value for --certbot-authenticator.'; }
				auth_explicit=1
				certbot_authenticator=$2
				shift
				;;
			--acme-dns-client)
				[ "$#" -ge 2 ] || { emailwiz_installer_usage >&2; die 'Missing value for --acme-dns-client.'; }
				acme_dns_client=$2
				acme_dns_client_explicit=1
				shift
				;;
			--cloudflare-credentials)
				[ "$#" -ge 2 ] || { emailwiz_installer_usage >&2; die 'Missing value for --cloudflare-credentials.'; }
				cloudflare_credentials=$2
				shift
				;;
			-h|--help) emailwiz_installer_usage; exit 0 ;;
			*) emailwiz_installer_usage >&2; die "Unknown option: $1" ;;
		esac
		shift
	done

	case "$install_mode" in
		host)
			[ -z "$service_user$listen_ip$mail_image$port_offset$render_dir" ] ||
				die "Quadlet arguments require --mode quadlet or quadlet-rollout."
			mail_root=${mail_root:-/var/vmail}
			;;
		quadlet|quadlet-rollout)
			[ "$check_only" = no ] || [ -z "$render_dir" ] || die "Choose --check or --render-dir."
			;;
		*) die "Unknown installation mode: $install_mode" ;;
	esac
	if [ -n "$external_dir" ]; then
		[ "$auth_explicit$acme_dns_client_explicit" = 00 ] && [ -z "$cloudflare_credentials" ] ||
			die 'Use --cert-dir without Certbot options.'
		certbot_authenticator=external
		return
	fi
	case "$certbot_authenticator" in
		http-01)
			[ "$acme_dns_client_explicit" -eq 0 ] || die '--acme-dns-client requires dns-acme.'
			[ -z "$cloudflare_credentials" ] || die '--cloudflare-credentials requires dns-cloudflare.'
			;;
		dns-acme)
			[ -z "$cloudflare_credentials" ] || die '--cloudflare-credentials cannot be combined with dns-acme.'
			;;
		dns-cloudflare)
			[ "$acme_dns_client_explicit" -eq 0 ] || die '--acme-dns-client cannot be combined with dns-cloudflare.'
			[ -n "$cloudflare_credentials" ] || die 'dns-cloudflare requires --cloudflare-credentials FILE.'
			;;
		*) die "Unknown Certbot authenticator: $certbot_authenticator" ;;
	esac
}
