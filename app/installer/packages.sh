#!/bin/sh

emailwiz_installer_install_packages() {
	apt-get -o APT::Update::Error-Mode=any update || return 1
	install_packages="postfix postfix-sqlite dovecot-imapd dovecot-lmtpd dovecot-sieve dovecot-sqlite sqlite3 opendkim opendkim-tools net-tools bind9-host openssl ca-certificates"
	if [ "$use_pop3" = yes ]; then
		install_packages="$install_packages dovecot-pop3d"
	fi
	if [ "$use_spamassassin" = yes ]; then
		install_packages="$install_packages spamassassin spamc"
		if apt-cache show spamd >/dev/null 2>&1; then install_packages="$install_packages spamd"; fi
	fi

	# Package names intentionally expand as separate arguments.
	# shellcheck disable=SC2086
	apt-get install -y --no-remove $install_packages
}

emailwiz_installer_install_application() {
	install_prefix=${EMAILWIZ_INSTALL_PREFIX:-/usr/local}
	install_root=${EMAILWIZ_INSTALL_LIB_DIR:-$install_prefix/lib/emailwiz}
	install_sbin_dir=${EMAILWIZ_INSTALL_SBIN_DIR:-$install_prefix/sbin}
	install -d -m 0755 "$install_root"
	install -d -m 0755 "$install_sbin_dir"

	# GNU install -D creates missing parent directories and propagates errors
	# from each module installation through find's batched exec.
	find "$EMAILWIZ_APP_DIR" -type f -name '*.sh' -exec sh -ec '
		source_root=$1
		target_root=$2
		shift 2
		for source_file do
			install -D -m 0644 "$source_file" "$target_root${source_file#"$source_root"}"
		done
	' sh "$EMAILWIZ_APP_DIR" "$install_root" {} +

	install -m 0755 "$EMAILWIZ_REPO_DIR/emailwizctl" "$install_sbin_dir/emailwizctl"
}

emailwiz_installer_run_management() {
	# Exercise the deployed module tree during installation, not the checkout
	# that launched the installer.
	"$install_sbin_dir/emailwizctl" "$@"
}
