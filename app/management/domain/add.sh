#!/bin/sh

domain_add() {
	require_root
	require_database
	[ "$#" -ge 1 ] || die "domain add requires DOMAIN."
	domain=$(normalize_domain "$1")
	shift
	validate_domain "$domain"
	no_reload=0
	ensure=0
	while [ "$#" -gt 0 ]; do
		case "$1" in
			--no-reload) no_reload=1; shift ;;
			--ensure) ensure=1; shift ;;
			*) die "Unknown domain add option: $1" ;;
		esac
	done
	if domain_exists "$domain"; then
		[ "$ensure" -eq 1 ] || die "Domain already exists. Use '$PROGRAM domain enable $domain' if it is disabled."
		domain_is_active "$domain" || die "Domain is disabled. Enable $domain before rerunning installation."
		apply_configuration "$no_reload" || {
			restore_services_after_failure "$?"
			die "Could not apply configuration for $domain."
		}
		print_dns_records "$domain"
		return
	fi

	load_canonical_tls
	selector=mail
	ensure_dkim_key "$domain" "$selector"

	q_domain=$(sql_escape "$domain")
	sql "INSERT INTO domains(name, dkim_selector) VALUES('$q_domain', '$selector');"
	apply_configuration "$no_reload" || {
		apply_status=$?
		sql "DELETE FROM domains WHERE name = '$q_domain';" ||
			die "Could not roll back the database row for $domain."
		restore_services_after_failure "$apply_status"
		die "Could not apply configuration. The database row for $domain was rolled back."
	}
	print_dns_records "$domain"
}
