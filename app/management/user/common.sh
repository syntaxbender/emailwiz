#!/bin/sh

lookup_home_identity() {
	home=$1
	entries=$(getent passwd | awk -F: -v wanted="$home" '$6 == wanted { print $1 ":" $3 ":" $4 }')
	count=$(printf '%s\n' "$entries" | awk 'NF { count++ } END { print count + 0 }')
	[ "$count" -eq 1 ] || die "home_path must exactly match one existing Unix user's home directory: $home"
	printf '%s\n' "$entries"
}

validate_home_directory() {
	home=$1
	expected_uid=$2
	[ -n "$home" ] || die "Unix user '$unix_user' has no home directory configured."
	case "$home" in "$HOME_ROOT"/*) ;; *) die "home_path must be an existing path below $HOME_ROOT: $home" ;; esac
	case "$home" in *[!a-zA-Z0-9_./-]*) die "home_path contains unsupported characters: $home" ;; esac
	[ -d "$home" ] || die "Unix home directory does not exist: $home"
	[ ! -L "$home" ] || die "Symlinked Unix home directories are not supported: $home"
	resolved_home=$(readlink -f "$home")
	[ "$resolved_home" = "$home" ] || die "home_path must be canonical and cannot contain symlink or '..' components: $home"
	owner_uid=$(stat -c %u "$home")
	[ "$owner_uid" = "$expected_uid" ] || die "Unix home $home is owned by UID $owner_uid, but /etc/passwd maps it to UID $expected_uid."
}

resolve_unix_user() {
	requested_unix_user=$1
	case "$requested_unix_user" in
		''|-*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-]*)
			die "Invalid Unix user name: $requested_unix_user"
			;;
	esac
	passwd_entry=$(getent passwd "$requested_unix_user" 2>/dev/null) ||
		die "Unix user does not exist: $requested_unix_user"
	[ -n "$passwd_entry" ] || die "Unix user does not exist: $requested_unix_user"
	entry_count=$(printf '%s\n' "$passwd_entry" | awk 'END { print NR }')
	[ "$entry_count" -eq 1 ] || die "Unix user lookup returned more than one entry: $requested_unix_user"

	unix_user=${passwd_entry%%:*}
	passwd_rest=${passwd_entry#*:}
	passwd_rest=${passwd_rest#*:}
	uid=${passwd_rest%%:*}
	passwd_rest=${passwd_rest#*:}
	gid=${passwd_rest%%:*}
	passwd_rest=${passwd_rest#*:}
	passwd_rest=${passwd_rest#*:}
	home=${passwd_rest%%:*}

	[ "$unix_user" = "$requested_unix_user" ] ||
		die "Unix user lookup returned '$unix_user' for '$requested_unix_user'."
	case "$uid" in ''|*[!0-9]*) die "Unix user '$unix_user' has an invalid UID: $uid" ;; esac
	case "$gid" in ''|*[!0-9]*) die "Unix user '$unix_user' has an invalid GID: $gid" ;; esac
	validate_home_directory "$home" "$uid"
}

validate_home_path() {
	home=$1
	virtual_root=$(metadata_get mail_root)
	if [ -n "$virtual_root" ] && [ "${home%/*}" = "$virtual_root" ]; then
		validate_mail_root "$virtual_root"
		check_storage_parent "$virtual_root"
		uid=${home##*/}
		case "$uid" in ''|*[!0-9]*) die "Invalid virtual mailbox path." ;; esac
		gid=$uid
		[ "$uid" -ge 10000 ] && [ "$uid" -le 61183 ] &&
			[ -d "$home" ] && [ ! -L "$home" ] && [ "$(stat -c %u:%g "$home")" = "$uid:$gid" ] ||
			die "Unsafe virtual mailbox: $home"
		return
	fi
	identity=$(lookup_home_identity "$home")
	unix_user=${identity%%:*}
	rest=${identity#*:}
	uid=${rest%%:*}
	gid=${rest#*:}
	validate_home_directory "$home" "$uid"
}

prepare_mail_home() {
	home=$1
	uid=$2
	gid=$3
	mail_dir="$home/Mail"
	if [ -L "$mail_dir" ]; then
		die "Symlinked Mail directories are not supported: $mail_dir"
	elif [ -e "$mail_dir" ] && [ ! -d "$mail_dir" ]; then
		die "Mail path exists but is not a directory: $mail_dir"
	elif [ -d "$mail_dir" ]; then
		if [ -n "$(find "$mail_dir" -mindepth 1 -print -quit)" ]; then
			die "Mail directory is not empty; existing data was not touched: $mail_dir"
		fi
		warn "Reusing existing empty Mail directory: $mail_dir"
	else
		mkdir -m 0700 "$mail_dir"
	fi
	chown "$uid:$gid" "$mail_dir"
}

validate_existing_mail_home() {
	home=$1
	expected_uid=$2
	expected_gid=$3
	mail_dir="$home/Mail"
	[ -d "$mail_dir" ] || die "Managed Mail directory does not exist: $mail_dir"
	[ ! -L "$mail_dir" ] || die "Symlinked Mail directories are not supported: $mail_dir"
	mail_uid=$(stat -c %u "$mail_dir")
	mail_gid=$(stat -c %g "$mail_dir")
	[ "$mail_uid|$mail_gid" = "$expected_uid|$expected_gid" ] ||
		die "Managed Mail directory $mail_dir is owned by UID/GID $mail_uid/$mail_gid, expected $expected_uid/$expected_gid."
}

read_password() {
	from_stdin=$1
	if [ "$from_stdin" -eq 1 ]; then
		IFS= read -r password || die "Could not read password from stdin."
	else
		[ -t 0 ] || die "No terminal is available. Use --password-stdin."
		saved_stty=$(stty -g)
		trap 'stty "$saved_stty"' 0
		trap 'stty "$saved_stty"; exit 130' 1 2 15
		printf 'Password: ' >&2
		stty -echo
		if ! IFS= read -r password; then
			stty "$saved_stty"
			trap - 0 1 2 15
			die "Could not read password."
		fi
		stty echo
		printf '\nConfirm password: ' >&2
		stty -echo
		if ! IFS= read -r confirmation; then
			stty "$saved_stty"
			trap - 0 1 2 15
			die "Could not read password confirmation."
		fi
		stty "$saved_stty"
		trap - 0 1 2 15
		printf '\n' >&2
		[ "$password" = "$confirmation" ] || die "Passwords do not match."
	fi
	[ -n "$password" ] || die "Password cannot be empty."
	password_hash=$(printf '%s\n%s\n' "$password" "$password" | doveadm pw -s "$PASSWORD_SCHEME" 2>/dev/null | tail -n1)
	case "$password_hash" in
		\{*\}*) ;;
		*) die "Dovecot did not return a valid password hash." ;;
	esac
	password=''
	confirmation=''
}

safe_purge_mail_dir() {
	home=$1
	validate_home_path "$home"
	[ "$uid:$gid" = "$2" ] || die "Mail owner changed, refusing to purge."
	if [ -n "$virtual_root" ] && [ "${home%/*}" = "$virtual_root" ]; then
		find -P "$home" -xdev -depth -delete
		return
	fi
	mail_dir="$home/Mail"
	[ -e "$mail_dir" ] || return 0
	[ -d "$mail_dir" ] || die "Expected Mail directory is not a directory: $mail_dir"
	[ ! -L "$mail_dir" ] || die "Refusing to purge symlinked Mail directory: $mail_dir"
	resolved_home=$(readlink -f "$home")
	resolved_mail=$(readlink -f "$mail_dir")
	[ "$resolved_mail" = "$resolved_home/Mail" ] || die "Refusing to purge unexpected Mail path: $resolved_mail"
	find -P "$mail_dir" -xdev -depth -delete
}

# Keep virtual homes disjoint from the Unix-user namespace, including on purge.
validate_mail_root() {
	case "$1" in
		/|/home|/home/*|*[!a-zA-Z0-9_./-]*) die "Invalid virtual mail root: $1" ;;
		/*) ;;
		*) die "Mail root must be absolute." ;;
	esac
	[ "$(realpath -m "$1")" = "$1" ] || die "Mail root must be canonical and free of symlinks."
}

check_storage_parent() (
	dir=$1
	while [ "$dir" != / ]; do
		[ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c %u "$dir")" = 0 ] &&
			[ -z "$(find -P "$dir" -maxdepth 0 -perm /022 -print)" ] ||
			die "Mail storage needs root-owned, protected directories: $dir"
		dir=$(dirname "$dir")
	done
)

# Management mutations hold a directory lock. Do not recycle IDs after purge.
allocate_virtual_home() {
	virtual_root=$(metadata_get mail_root)
	validate_mail_root "$virtual_root"
	check_storage_parent "$(dirname "$virtual_root")"
	if [ ! -d "$virtual_root" ]; then mkdir -m 0711 "$virtual_root"; fi
	check_storage_parent "$virtual_root"
	minimum=60001
	maximum=61183
	if in_container; then minimum=10000; maximum=59999; fi
	uid=$(metadata_get next_virtual_uid)
	uid=${uid:-$minimum}
	case "$uid" in *[!0-9]*) die "Invalid virtual UID counter." ;; esac
	[ "$uid" -ge "$minimum" ] || die "Invalid virtual UID range."
	while [ "$uid" -le "$maximum" ]; do
		home=$virtual_root/$uid
		if ! getent passwd "$uid" >/dev/null && ! getent group "$uid" >/dev/null &&
			[ ! -e "$home" ] && [ ! -L "$home" ] &&
			[ "$(sql "SELECT count(*) FROM mailboxes WHERE uid=$uid OR gid=$uid;")" = 0 ]; then
			gid=$uid
			metadata_set next_virtual_uid "$((uid + 1))"
			mkdir -m 0700 "$home"
			chown "$uid:$gid" "$home"
			return
		fi
		uid=$((uid + 1))
	done
	die "Virtual mailbox UID range exhausted."
}
