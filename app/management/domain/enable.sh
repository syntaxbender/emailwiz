#!/bin/sh

domain_enable() {
	require_root
	require_database
	[ "$#" -ge 1 ] || die "domain enable requires DOMAIN."
	domain=$(normalize_domain "$1")
	shift
	validate_domain "$domain"
	no_reload=0
	while [ "$#" -gt 0 ]; do
		case "$1" in --no-reload) no_reload=1; shift ;; *) die "Unknown domain enable option: $1" ;; esac
	done
	domain_exists "$domain" || die "Domain does not exist: $domain"
	q_domain=$(sql_escape "$domain")
	old_domain_state=$(sql "SELECT enabled || ',' || quote(deleted_at) FROM domains WHERE name = '$q_domain';")
	selector=$(sql "SELECT dkim_selector FROM domains WHERE name = '$q_domain';")
	load_canonical_tls
	ensure_dkim_key "$domain" "$selector"
	sql "UPDATE domains SET enabled = 1, deleted_at = NULL WHERE name = '$q_domain';"
	apply_configuration "$no_reload" || {
		apply_status=$?
		sql "UPDATE domains SET (enabled, deleted_at) = ($old_domain_state) WHERE name = '$q_domain';" ||
			die "Could not roll back the database state for $domain."
		restore_services_after_failure "$apply_status"
		die "Could not apply configuration. The database state for $domain was restored."
	}
	say "Enabled domain $domain."
}
