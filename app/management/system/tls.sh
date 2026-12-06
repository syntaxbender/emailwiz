#!/bin/sh

system_tls() {
	require_root
	require_database
	[ "$#" -ge 1 ] || die "system tls requires HOSTNAME."
	hostname=$(normalize_domain "$1")
	shift
	validate_domain "$hostname"
	cert_dir=''
	authenticator=''
	no_reload=0
	while [ "$#" -gt 0 ]; do
		case "$1" in
			--cert-dir)
				[ "$#" -ge 2 ] || die "--cert-dir requires a value."
				cert_dir=$2
				shift 2
				;;
			--authenticator)
				[ "$#" -ge 2 ] || die "--authenticator requires a value."
				authenticator=$2
				shift 2
				;;
			--no-reload) no_reload=1; shift ;;
			*) die "Unknown system tls option: $1" ;;
		esac
	done
	[ -n "$cert_dir" ] || die "system tls requires --cert-dir DIR."
	validate_certificate_hostname "$cert_dir" "$hostname"
	if [ -z "$authenticator" ]; then
		authenticator=$(metadata_get certificate_authenticator || true)
		authenticator=${authenticator:-external}
	fi
	validate_certificate_authenticator "$authenticator"

	domain_count=$(active_domain_count)
	tls_keys="'canonical_mail_hostname', 'canonical_cert_dir', 'certificate_authenticator'"
	old_tls=$(sql "SELECT 'INSERT INTO metadata VALUES(' || quote(key) || ',' || quote(value) || ');' FROM metadata WHERE key IN ($tls_keys);")
	q_hostname=$(sql_escape "$hostname")
	q_cert_dir=$(sql_escape "$cert_dir")
	sql "BEGIN IMMEDIATE;
		INSERT OR REPLACE INTO metadata(key, value) VALUES
		('canonical_mail_hostname', '$q_hostname'),
		('canonical_cert_dir', '$q_cert_dir'),
		('certificate_authenticator', '$authenticator');
		COMMIT;"

	if [ "$domain_count" -gt 0 ]; then
		apply_configuration "$no_reload" || {
			apply_status=$?
			sql "BEGIN IMMEDIATE; DELETE FROM metadata WHERE key IN ($tls_keys); $old_tls COMMIT;" ||
				die "Could not restore the previous canonical TLS metadata."
			restore_services_after_failure "$apply_status"
			die "Could not apply configuration. The previous canonical TLS metadata was restored."
		}
	fi
	say "Canonical mail TLS identity set to $hostname using $cert_dir ($authenticator)."
}
