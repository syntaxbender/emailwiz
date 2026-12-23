#!/usr/bin/env bash
# Standalone and Rollout modes share one set of paths and port mappings.
MAIL_ETC=/etc/emailwiz
MAIL_PORTS=()

mail_validate_options() {
  [[ $service_user =~ ^[a-z_][a-z0-9_-]*$ && $service_user != root && $service_user != quadlet-rollout ]] ||
    die "Set --user to the existing rootless service account."
  if [[ $install_mode == quadlet-rollout && -z $render_dir && -n $mail_image$listen_ip$port_offset ]]; then
    die "Rollout manages the image and network settings in the services repository."
  fi
  port_offset=${port_offset:-10000}
  mail_image=${mail_image:-ghcr.io/syntaxbender/emailwiz:latest}
  [[ $mail_image =~ ^[a-zA-Z0-9.-]+(:[0-9]+)?/[a-zA-Z0-9_./-]+(:[a-zA-Z0-9._-]+|@sha256:[[:xdigit:]]{64})?$ ]] ||
    die "Invalid image."
  [[ -z $mail_root || ( $mail_root == /home/"$service_user"/* && $mail_root != */. ) ]] ||
    die "The storage path must be below /home/$service_user."
  local path
  for path in "$external_dir" "$mail_root" "$cloudflare_credentials" "$acme_dns_client"; do
    [[ -z $path || ( $path =~ ^/[A-Za-z0-9_./-]+$ && $path != *..* && $path != */ && $path != *//* && $path != */./* ) ]] ||
      die "Invalid absolute path: $path"
  done
  [[ $port_offset =~ ^[1-9][0-9]{3,4}$ ]] && (( port_offset >= 1024 && port_offset <= 64540 )) ||
    die "Port offset must be between 1024 and 64540."
  if [[ -n "$listen_ip" ]]; then
    local octet
    [[ "$listen_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Invalid IPv4 address."
    for octet in ${listen_ip//./ }; do (( 10#$octet <= 255 )) || die "Invalid IPv4 address."; done
  fi
  MAIL_PORTS=(25 465 587 993)
  if [[ "$use_pop3" == yes ]]; then MAIL_PORTS+=(995); fi
}

mail_render_nginx() {
  local port
  echo '# Managed by Emailwiz'
  for port in "${MAIL_PORTS[@]}"; do
    echo 'server {'
    if [[ -n "$listen_ip" ]]; then
      echo "    listen $listen_ip:$port;"
    else
      echo "    listen 0.0.0.0:$port;"
      echo "    listen [::]:$port;"
    fi
    cat <<CONF
    proxy_protocol on;
    proxy_timeout 1h;
    proxy_pass 127.0.0.1:$((port_offset + port));
}
CONF
  done
}

mail_render_quadlet() {
  local data=${mail_root:-%h/containers/emailwiz} port
  cat <<UNIT
# Managed by Emailwiz
[Unit]
Description=Emailwiz mail server
After=network-online.target
Wants=network-online.target

[Container]
Image=$mail_image
ContainerName=emailwiz
Pull=missing
AutoUpdate=registry
Network=slirp4netns:port_handler=rootlesskit
EnvironmentFile=$MAIL_ETC/mail.env
Volume=$MAIL_ETC/tls:/run/emailwiz/tls:ro
Volume=$data/database:/var/lib/emailwiz
Volume=$data/mailboxes:/var/vmail
Volume=$data/dkim:/etc/postfix/dkim
Volume=$data/queue:/var/spool/postfix
Volume=$data/spamassassin:/var/lib/spamassassin
LogDriver=journald
UNIT
  for port in "${MAIL_PORTS[@]}"; do
    echo "PublishPort=127.0.0.1:$((port_offset + port)):$port/tcp"
  done
  cat <<UNIT

[Service]
ExecStartPre=/usr/bin/mkdir -p -m 0700 $data/database $data/mailboxes $data/dkim $data/queue $data/spamassassin
TimeoutStartSec=600
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
UNIT
}

mail_render_files() (
  set -C
  mkdir -p -- "$render_dir"
  mail_render_quadlet >"$render_dir/emailwiz.container"
  mail_render_nginx >"$render_dir/emailwiz.conf"
  say "Generated files in $render_dir"
)

mail_install_stream() (
  local target=/etc/nginx/stream-conf.d/emailwiz.conf tmp backup=''
  if [[ -e $target ]]; then
    grep -Fxq '# Managed by Emailwiz' "$target" || die "Unmanaged stream file: $target"
    backup=$(mktemp /etc/nginx/stream-conf.d/.previous.XXXXXXXX)
    cp -p "$target" "$backup"
  fi
  tmp=$(mktemp /etc/nginx/stream-conf.d/.emailwiz.XXXXXXXX)
  trap 'rm -f -- "$tmp" ${backup:+"$backup"}' EXIT
  mail_render_nginx >"$tmp"
  chmod 0644 "$tmp"
  mv -fT "$tmp" "$target"
  if ! nginx -t || ! systemctl reload nginx; then
    if [[ -n "$backup" ]]; then mv -fT "$backup" "$target"; else rm -f -- "$target"; fi
    die "Nginx rejected the mail stream configuration. Restored previous files."
  fi
)

mail_as_user() {
  local runtime=/run/user/$service_uid
  runuser -u "$service_user" -- env -i HOME="$service_home" USER="$service_user" PATH=/usr/bin:/bin \
    XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"
}

mail_prepare_certificate() {
  if [[ -n $external_dir ]]; then
    certdir=$external_dir
  else
    local -a args
    case "$certbot_authenticator" in
      http-01) args=(--nginx) ;;
      dns-acme) args=(--manual --preferred-challenges dns --manual-auth-hook "$acme_dns_client") ;;
      dns-cloudflare) args=(--dns-cloudflare --dns-cloudflare-credentials "$cloudflare_credentials") ;;
    esac
    certbot certonly "${args[@]}" --non-interactive --agree-tos --register-unsafely-without-email \
      --cert-name "$maildomain" -d "$maildomain"
    certdir=/etc/letsencrypt/live/$maildomain
  fi
  validate_certificate_hostname "$certdir" "$maildomain"
}

mail_install_host_files() {
  local work=$1 hook=/etc/letsencrypt/renewal-hooks/deploy/emailwiz
  install -d -m 0755 "$MAIL_ETC"
  printf 'account=%q\nowner_uid=%q\nhome=%q\nhostname=%q\ncert_dir=%q\nmode=%q\ndata=%q\n' \
    "$service_user" "$service_uid" "$service_home" "$maildomain" "$certdir" "$install_mode" \
    "${mail_root:-$service_home/containers/emailwiz}" >"$work/owner.conf"
  printf 'EMAILWIZ_DOMAIN=%s\nEMAILWIZ_HOSTNAME=%s\nEMAILWIZ_SPAMASSASSIN=%s\nEMAILWIZ_POP3=%s\n' \
    "$domain" "$maildomain" "$use_spamassassin" "$use_pop3" >"$work/mail.env"
  install -m 0600 "$work/owner.conf" "$MAIL_ETC"
  install -m 0640 -g "$service_user" "$work/mail.env" "$MAIL_ETC"
  install -Dm 0755 "$EMAILWIZ_REPO_DIR/packaging/sync-tls" "$hook"
  "$hook" --initial
  install -Dm 0755 "$EMAILWIZ_REPO_DIR/packaging/emailwizctl" /usr/local/sbin/emailwizctl
}

mail_install_quadlet() {
  # Only the service account writes below its home. Never follow user links as root.
  mail_render_quadlet | mail_as_user bash -ec '
    umask 077
    dir="$HOME/.config/containers/systemd"
    mkdir -p "$dir"
    unit="$dir/emailwiz.container"
    if [[ -e $unit ]] && ! grep -Fxq "# Managed by Emailwiz" "$unit"; then
      echo "Refusing to replace unmanaged Quadlet: $unit" >&2
      exit 1
    fi
    tmp=$(mktemp "$dir/.emailwiz.XXXXXX")
    cat >"$tmp"
    mv -fT "$tmp" "$unit"
    systemctl --user daemon-reload
    systemctl --user restart emailwiz.service
  '
  local attempt
  for attempt in {1..45}; do
    if mail_as_user podman healthcheck run emailwiz >/dev/null 2>&1; then
      mail_install_stream
      return
    fi
    sleep 2
  done
  die "Emailwiz health check failed. No Nginx changes applied."
}

install_quadlet_mode() (
  local work
  work=$(mktemp -d /tmp/emailwiz.XXXXXXXX)
  trap 'rm -rf -- "$work"' EXIT
  cd / || exit 1
  mail_prepare_certificate
  mail_install_host_files "$work"
  if [[ "$install_mode" == quadlet ]]; then
    mail_install_quadlet
    say "Emailwiz is ready. Run sudo emailwizctl --help"
  else
    say "Host prepared. No Rollout registration or deployment was started."
    say "When service definitions are active, register with sudo quadlet-rollout user add $service_user"
  fi
)
