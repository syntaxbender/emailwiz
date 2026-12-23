#!/usr/bin/env bash
# Read local state before issuing certificates, writing files or starting services.
mail_result() {
  case "$1" in
    FAIL) mail_errors=$((mail_errors + 1)) ;;
    UNKNOWN) mail_unknown=$((mail_unknown + 1)) ;;
  esac
  printf '[%s] %s\n' "$1" "$2"
}

mail_check() {
  local label=$1
  shift
  if ( "$@" ) >/dev/null 2>&1; then
    mail_result OK "$label"
  else
    mail_result FAIL "$label"
  fi
}

mail_has_subids() {
  awk -F: -v u="$service_user" -v id="$service_uid" \
    '($1==u || $1==id) && $2>0 && $3>=65536 {found=1} END {exit !found}' "$1"
}

mail_private_group() {
  local gid members
  gid=$(id -g "$service_user") || return 1
  members=$(getent group "$service_user" | cut -d: -f4) || return 1
  [[ -z $members || $members == "$service_user" ]] &&
    getent passwd | awk -F: -v g="$gid" -v u="$service_user" '$4==g && $1!=u {bad=1} END {exit bad}'
}

mail_check_account() {
  local file ctl=/usr/local/sbin/emailwizctl
  if [[ -e $ctl ]] && ! grep -Fxq '# Emailwiz container wrapper' "$ctl"; then
    mail_result FAIL "Existing host installation or unmanaged $ctl"
  fi
  service_uid=$(id -u "$service_user" 2>/dev/null) || service_uid=''
  service_home=$(getent passwd "$service_user" | cut -d: -f6) || service_home=''
  if [[ -z $service_uid || $service_uid == 0 || $service_home != "/home/$service_user" ||
        ! -d $service_home || $(id -gn "$service_user") != "$service_user" ||
        $(stat -c %u "$service_home") != "$service_uid" ]]; then
    mail_result FAIL "Dedicated account $service_user with private group and owned home /home/$service_user"
    return
  fi
  mail_result OK "Service user $service_user (UID $service_uid)"
  mail_check "Private group protecting the TLS key" mail_private_group
  for file in /etc/subuid /etc/subgid; do
    mail_check "$file range of at least 65536 for $service_user" mail_has_subids "$file"
  done
  mail_check "Linger for $service_user" test "$(loginctl show-user "$service_user" -p Linger --value 2>/dev/null)" = yes
  mail_check "User systemd session" mail_as_user systemctl --user show-environment
  mail_check "Rootless Podman for $service_user" test \
    "$(mail_as_user podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" = true
  if [[ -f "$MAIL_ETC/owner.conf" ]]; then
    # Root-owned state written by mail_install_host_files.
    local account owner_uid home hostname cert_dir mode data
    source "$MAIL_ETC/owner.conf"
    if [[ $account == "$service_user" && $owner_uid == "$service_uid" && $mode == "$install_mode" &&
          $data == "${mail_root:-$service_home/containers/emailwiz}" ]]; then
      existing_install=yes
    else
      mail_result FAIL "Account, deployment mode or data directory changed. Migrate separately."
    fi
  fi
  if [[ $install_mode == quadlet ]]; then
    mail_check "Quadlet destination is free or managed" mail_as_user bash -ec '
      unit="$HOME/.config/containers/systemd/emailwiz.container"
      [[ ! -e $unit ]] || grep -Fxq "# Managed by Emailwiz" "$unit"'
  fi
}

mail_check_stack() {
  local config stream=/etc/nginx/stream-conf.d/emailwiz.conf cmd
  for cmd in podman slirp4netns newuidmap newgidmap runuser loginctl systemctl nginx; do
    mail_check "$cmd installed" command -v "$cmd"
  done
  mail_check "Podman user Quadlet generator" test -x /usr/lib/systemd/user-generators/podman-user-generator
  mail_check "cgroup v2" test -f /sys/fs/cgroup/cgroup.controllers
  mail_check "Nginx running" systemctl is-active --quiet nginx
  # nginx -T validates syntax and module loading. Never print the host configuration.
  if config=$(nginx -T 2>/dev/null) && [[ -d /etc/nginx/stream-conf.d ]] &&
     awk '/^[[:space:]]*stream[[:space:]]*\{/ {stream=1}
          stream && /^[[:space:]]*include[[:space:]]+\/etc\/nginx\/stream-conf\.d\/\*\.conf;/ {found=1}
          /^[[:space:]]*}/ {stream=0} END {exit !found}' <<<"$config"; then
    mail_result OK 'Nginx stream include /etc/nginx/stream-conf.d/*.conf'
  else
    mail_result FAIL 'Check nginx -t and stream include /etc/nginx/stream-conf.d/*.conf'
  fi
  if [[ $install_mode == quadlet-rollout ]]; then
    mail_check "Quadlet Rollout CLI" command -v quadlet-rollout
    mail_check "Rollout state" test -d /var/lib/quadlet-rollout/state/quadlet
    mail_check "Rollout webhook" systemctl is-active --quiet quadlet-rollout-webhook.service
    mail_check "Nginx Rollout watcher" systemctl is-active --quiet nginx-rollout.path
    mail_check "No conflicting standalone stream file" test ! -e "$stream"
  else
    mail_check "Standalone user is outside Rollout" test ! -d "/var/lib/quadlet-rollout/state/quadlet/$service_user"
    if [[ -e $stream ]]; then mail_check "Managed $stream" grep -Fxq '# Managed by Emailwiz' "$stream"; fi
  fi
  if [[ -n $listen_ip && $listen_ip != 0.0.0.0 ]]; then
    mail_check "Local IPv4 address $listen_ip" mail_local_ip
  fi
  mail_check_account
}

mail_local_ip() {
  ip -o -4 address show | awk -v ip="$listen_ip" '{split($4, a, "/"); if(a[1]==ip) found=1} END {exit !found}'
}

# Recognize the ordered rules emitted by Shman. Arbitrary firewalls, NAT and
# upstream filtering cannot be interpreted reliably from a local ruleset.
mail_firewall_policy() {
  local rules=$1 port=$2 line jump=no policy=UNKNOWN
  while read -r line; do
    line=${line//\"/}
    case "$line" in
      '-P INPUT ACCEPT') policy=OPEN ;;
      '-P INPUT DROP') policy=CLOSED ;;
      '-A INPUT -i '*" -j SHMAN_WAN_IN") jump=yes ;;
      '-A INPUT '*)
        if [[ $jump == no ]]; then policy=UNKNOWN; fi ;;
    esac
  done <<<"$rules"
  if [[ $jump == no ]]; then printf '%s\n' "$policy"; return; fi
  while read -r line; do
    line=${line//\"/}
    case "$line" in
      '-A SHMAN_WAN_IN '*) ;;
      *) continue ;;
    esac
    case "$line" in
      *'--comment shman-wan:established -j ACCEPT'|*'--comment shman-wan:icmp -j ACCEPT'|*' -p udp '*) continue ;;
      '-A SHMAN_WAN_IN -m comment --comment shman-wan:drop -j DROP') echo CLOSED; return ;;
      '-A SHMAN_WAN_IN -p tcp -m tcp --dport '*)
        [[ "$line " == *" --dport $port "* ]] || continue
        case "$line" in
          *'--ctstate NEW -m comment --comment shman-wan:service -j ACCEPT'|*'--ctstate NEW -m comment --comment shman-wan:ssh -j ACCEPT') echo OPEN ;;
          *) echo UNKNOWN ;;
        esac
        return ;;
      *) echo UNKNOWN; return ;;
    esac
  done <<<"$rules"
  echo UNKNOWN
}

mail_check_firewall() {
  local family=$1 tool=$2 rules port expected actual label
  local -a ports=("${MAIL_PORTS[@]}" 110 143)
  [[ $use_pop3 == yes ]] || ports+=(995)
  [[ $certbot_authenticator != http-01 ]] || ports+=(80)
  rules=$("$tool" -w 3 -S 2>/dev/null) || rules=''
  for port in "${ports[@]}"; do
    expected=OPEN
    case "$port:$use_pop3" in 110:*|143:*|995:no) expected=CLOSED ;; esac
    actual=$(mail_firewall_policy "$rules" "$port")
    label="$family firewall TCP/$port (expected $expected)"
    if [[ $actual == UNKNOWN ]]; then
      mail_result UNKNOWN "$label. Verify manually."
    elif [[ $actual == "$expected" ]]; then
      mail_result OK "$label"
    else
      mail_result FAIL "$label, found $actual"
    fi
  done
}

mail_check_sockets() {
  local sockets port line backend
  local -a checked_ports=("${MAIL_PORTS[@]}" 110 143)
  [[ $use_pop3 == yes ]] || checked_ports+=(995)
  if ! sockets=$(ss -H -lntp 2>/dev/null); then mail_result FAIL 'Cannot inspect TCP listeners with ss'; return; fi
  for port in "${checked_ports[@]}"; do
    line=$(awk -v p=":$port$" '$4 ~ p' <<<"$sockets")
    if [[ -z $line ]]; then
      mail_result OK "TCP/$port free"
    elif [[ $port == 110 || $port == 143 || ( $port == 995 && $use_pop3 == no ) ]]; then
      mail_result FAIL "Unexpected listener on disabled TCP/$port"
    elif [[ $existing_install == yes && $line == *'"nginx"'* ]]; then
      mail_result OK "Nginx TCP/$port"
    elif [[ $install_mode == host && ( $line == *'"master"'* || $line == *'"dovecot"'* ) ]]; then
      mail_result OK "Host mail TCP/$port"
    else
      mail_result FAIL "TCP/$port already in use"
    fi
  done
  [[ $install_mode != host ]] || return 0
  for port in "${MAIL_PORTS[@]}"; do
    backend=$((port_offset + port))
    line=$(awk -v p=":$backend$" '$4 ~ p {print $4}' <<<"$sockets")
    if [[ -z $line ]]; then
      mail_result OK "Loopback TCP/$backend free"
    elif [[ $existing_install == yes && $line == "127.0.0.1:$backend" &&
          $(mail_as_user podman port emailwiz "$port/tcp" 2>/dev/null) == "$line" ]]; then
      mail_result OK "Emailwiz loopback TCP/$backend"
    else
      mail_result FAIL "TCP/$backend in use or exposed outside loopback"
    fi
  done
}

mail_package_installed() {
  [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == 'install ok installed' ]]
}

mail_check_tls() {
  mail_check "OpenSSL" command -v openssl
  if [[ -n $external_dir ]]; then
    mail_check "TLS pair for $maildomain" validate_certificate_hostname "$external_dir" "$maildomain"
    return
  fi
  if [[ $install_mode != host ]]; then mail_check "Certbot installed" command -v certbot; fi
  case "$certbot_authenticator" in
    http-01)
      if [[ $install_mode != host ]]; then
        mail_check 'Certbot Nginx plugin' mail_package_installed python3-certbot-nginx
      fi ;;
    dns-acme)
      if (emailwiz_certbot_validate_acme_dns_client "$acme_dns_client") >/dev/null 2>&1; then
        mail_check "ACME-DNS registration for $maildomain" "$acme_dns_client" check -d "$maildomain"
      else
        mail_result FAIL "Check ACME-DNS client $acme_dns_client"
      fi ;;
    dns-cloudflare)
      mail_check 'Cloudflare credentials' emailwiz_certbot_validate_cloudflare_credentials "$cloudflare_credentials"
      if [[ $install_mode != host ]]; then mail_check 'Certbot Cloudflare plugin' mail_package_installed python3-certbot-dns-cloudflare; fi ;;
  esac
}

mail_preflight() {
  local mail_errors=0 mail_unknown=0 existing_install=no
  cd / || die 'Cannot access /'
  if [[ $install_mode == host ]]; then
    MAIL_PORTS=(25 465 587 993)
    if [[ $use_pop3 == yes ]]; then MAIL_PORTS+=(995); fi
    mail_check "No conflicting container installation" test ! -e /etc/emailwiz/owner.conf
  else
    mail_check_stack
  fi
  mail_check_tls
  mail_check_sockets
  mail_check_firewall IPv4 iptables
  if [[ -z $listen_ip ]] && ip -6 -o address show scope global 2>/dev/null | grep . >/dev/null; then
    mail_check_firewall IPv6 ip6tables
  else
    mail_result SKIP 'IPv6 firewall (IPv4-only or no global IPv6 address)'
  fi
  if (( mail_unknown )); then warn "$mail_unknown firewall checks require manual verification."; fi
  (( mail_errors == 0 )) || die "$mail_errors prerequisite checks failed. Installation stopped."
}
