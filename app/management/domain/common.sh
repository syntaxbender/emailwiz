#!/bin/sh

ensure_dkim_key() {
	domain=$1
	selector=$2
	domain_dir="$DKIM_ROOT/$domain"
	mkdir -p "$domain_dir"
	if [ ! -f "$domain_dir/$selector.private" ] || [ ! -f "$domain_dir/$selector.txt" ]; then
		opendkim-genkey -D "$domain_dir" -d "$domain" -s "$selector"
	fi
	if [ "${EMAILWIZ_TEST_MODE:-0}" != 1 ]; then
		set_dkim_key_permissions "$domain" "$selector"
	fi
}

set_dkim_key_permissions() (
	domain_dir="$DKIM_ROOT/$1"
	private_key="$domain_dir/$2.private"
	[ ! -L "$DKIM_ROOT" ] && [ ! -L "$domain_dir" ] && [ ! -L "$private_key" ] ||
		die "DKIM directories and private keys must not be symbolic links."
	chgrp opendkim "$DKIM_ROOT" "$domain_dir" "$private_key" || exit 1
	chmod 0750 "$DKIM_ROOT" "$domain_dir" || exit 1
	chmod 0640 "$private_key" || exit 1
	runuser -u opendkim -- test -r "$private_key" || die "OpenDKIM cannot read the key for $1."
)

render_dns_records() (
	domain=$1
	hostname=$2
	selector=$3
	pval=$(tr -d '\n' < "$DKIM_ROOT/$domain/$selector.txt" | sed 's/k=rsa.* "p=/k=rsa; p=/;s/"[[:space:]]*"//g;s/"[[:space:]]*).*//' | grep -o 'p=.*') ||
		die "Could not read the public DKIM key for $domain."
	printf '%s._domainkey.%s\tTXT\tv=DKIM1; k=rsa; %s\n' "$selector" "$domain" "$pval"
	printf '_dmarc.%s\tTXT\tv=DMARC1; p=reject; rua=mailto:dmarc@%s; fo=1\n' "$domain" "$domain"
	printf '%s\tTXT\tv=spf1 mx a:%s -all\n' "$domain" "$hostname"
	printf '%s\tMX\t10\t%s\t300\n' "$domain" "$hostname"
)

print_dns_records() {
	output="$DNS_DIR/$1.txt"
	say "=== ADD THE FOLLOWING DNS RECORDS ==="
	cat "$output"
	say "Records were also stored in $output"
}

safe_remove_dkim_dir() {
	domain=$1
	target="$DKIM_ROOT/$domain"
	[ -e "$target" ] || return 0
	[ ! -L "$target" ] || die "Refusing to purge symlinked DKIM directory: $target"
	resolved=$(readlink -f "$target")
	expected=$(readlink -f "$DKIM_ROOT")/$domain
	[ "$resolved" = "$expected" ] || die "Refusing to purge unexpected DKIM path: $resolved"
	find -P "$target" -xdev -depth -delete
}
