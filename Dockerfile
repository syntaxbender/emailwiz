FROM ubuntu:24.04
LABEL org.opencontainers.image.source="https://github.com/syntaxbender/emailwiz"
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    postfix postfix-sqlite dovecot-imapd dovecot-pop3d dovecot-lmtpd dovecot-sieve dovecot-sqlite \
    sqlite3 opendkim opendkim-tools spamassassin spamd spamc openssl ca-certificates \
    procps busybox tini python3 && \
    rm -rf /var/lib/apt/lists/* /etc/ssl/private/ssl-cert-snakeoil.key /etc/dovecot/private/* && \
    mkdir -p /usr/local/share/emailwiz && \
    cp -a /var/spool/postfix /usr/local/share/emailwiz/spool && \
    touch /usr/local/share/emailwiz/container
COPY app/ /usr/local/lib/emailwiz/
COPY emailwizctl /usr/local/sbin/
COPY packaging/start-mail /usr/local/sbin/
EXPOSE 25 465 587 993
HEALTHCHECK --interval=30s --timeout=8s --start-period=45s CMD postfix status && doveadm service status auth >/dev/null && pgrep -x opendkim >/dev/null
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/sbin/start-mail"]
