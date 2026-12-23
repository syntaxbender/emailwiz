"""Run only in the disposable --network none container started by test_container.sh."""
import imaplib
import os
import poplib
import smtplib
import socket
import ssl
import sys
import time

second = sys.argv[1] == "yes"
for uid in (10000, 10001):
    path = f"/var/vmail/{uid}/Mail"
    assert os.stat(path).st_uid == uid and os.stat(path).st_gid == uid
    assert os.stat(path).st_mode & 0o077 == 0

for port in (110, 143) if second else (110, 143, 995):
    with socket.socket() as sock:
        assert sock.connect_ex(("127.0.0.1", port)) != 0, port

server = "mail.example.com"
tls = ssl.create_default_context(cafile="/run/emailwiz/tls/fullchain.pem")
connect = socket.create_connection

def via_proxy(address, *args, **kwargs):
    host, port = address
    assert host == server
    sock = connect(("127.0.0.1", port), timeout=8)
    sock.sendall(f"PROXY TCP4 127.0.0.1 127.0.0.1 54321 {port}\r\n".encode())
    return sock

socket.create_connection = via_proxy
with smtplib.SMTP(server, 25, local_hostname="test.example.com") as smtp:
    smtp.starttls(context=tls)
    smtp.ehlo()
    assert not smtp.has_extn("auth")
with smtplib.SMTP_SSL(server, 465, context=tls, local_hostname="test.example.com") as smtp:
    assert smtp.login("info@example.com", "dummy-test-1")[0] == 235
with smtplib.SMTP(server, 587, local_hostname="test.example.com") as smtp:
    smtp.ehlo()
    assert not smtp.has_extn("auth")
    assert smtp.mail("info@example.com")[0] == 530
    smtp.starttls(context=tls)
    assert smtp.login("info@example.com", "dummy-test-1")[0] == 235
    if not second:
        smtp.sendmail("info@example.com", ["contact@example.com"], "Subject: test\r\n\r\nMail\r\n")
for user, password, expected in (("info", "dummy-test-1", 1), ("sales", "dummy-test-2", 0)):
    with imaplib.IMAP4_SSL(server, 993, ssl_context=tls) as client:
        client.login(f"{user}@example.com", password)
        for attempt in range(20):
            status, data = client.select(readonly=True)
            if status == "OK" and int(data[0]) == expected:
                break
            time.sleep(0.5)
        else:
            raise AssertionError((user, status, data))
if second:
    client = poplib.POP3_SSL(server, 995, context=tls)
    client.user("info@example.com")
    client.pass_("dummy-test-1")
    assert client.stat()[0] == 1
    client.quit()
print("TLS, separate virtual UIDs, SMTP, IMAP and mailbox contents verified")
