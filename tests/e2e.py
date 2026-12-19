#!/usr/bin/env python3
"""End-to-end functional test for the grommunio container stack (run on the docker host).

Talks to the published ports on E2E_HOST (default 127.0.0.1) with FQDN as the
HTTP Host header, uses `docker exec` on the containers for a few internal
checks, and creates a test domain with two users via the admin API.
Only run it against a test deployment: it sends mail and creates accounts.

Every run also checks that mail clients are asked for the mailbox password and
nothing else (no OAuth for Outlook, EWS, ActiveSync, DAV, IMAP or POP3), with
the sign-in through Keycloak switched on or off. With ENABLE_KEYCLOAK=bundled
the Keycloak container of this project is checked as well: what it publishes
below https://FQDN/auth/, and a sign-in to grommunio Web through its login
page as alice@DOMAIN, with one wrong password before the right one.

Environment (defaults in brackets):
  FQDN, DOMAIN            as in var.local.env            [mail.gxtest.local, gxtest.local]
  ADMIN_PASS              grommunio admin password        [Grommunio123!]
  ENABLE_KEYCLOAK         as in var.local.env             [false]
                          "bundled" runs the checks of the Keycloak container of this
                          project, which is expected at https://FQDN/auth/ (the default
                          of KEYCLOAK_URL). Any other value skips them: nothing here
                          looks at a Keycloak server that is operated elsewhere.
  KEYCLOAK_REALM          as in var.local.env             [grommunio]
  E2E_HOST                address of the docker host      [127.0.0.1]
  E2E_SMTP_PORT           host port published for SMTP    [25]
  E2E_HTTP_PORT, E2E_HTTPS_PORT, E2E_ADMIN_PORT, E2E_IMAP_PORT, E2E_IMAPS_PORT,
  E2E_SUBMISSION_PORT, E2E_SMTPS_PORT   other published ports [80 443 8443 143 993 587 465]
  E2E_POP3_PORT, E2E_POP3S_PORT         published POP3 ports  [110 995]
  E2E_USER_PASS, E2E_USER2_PASS  passwords of the test users alice@/bob@DOMAIN
  E2E_EXEC_PREFIX         command prefix used instead of "docker exec", e.g.
                          "kubectl exec -n grommunio" (Kubernetes)      [docker exec]
  E2E_TARGET_<name>       maps a compose container name (gromox-core, gromox-archive,
                          gromox-office, chat-db, archive-db, gromox-keycloak; "-" written
                          as "_") to the exec target, e.g.
                          E2E_TARGET_gromox_core="grommunio-core-0 --"
                          and E2E_TARGET_chat_db="grommunio-mariadb-0 --"

Exit code 0 when all checks pass; prints PASS/FAIL per check. XFAIL marks a
check that cannot pass with the packages in the tested images (the reason is
printed); it does not count as a failure. SKIP marks a check that does not
apply to this run (the reason is printed); the last line counts them.
"""
import html, imaplib, json, os, poplib, re, smtplib, ssl, subprocess, sys, time, urllib.request, urllib.error, uuid
from email.message import EmailMessage, Message
from email.utils import make_msgid, formatdate
from http.client import HTTPException, HTTPSConnection
from http.cookiejar import CookieJar

FQDN = os.environ.get("FQDN", "mail.gxtest.local")
DOMAIN = os.environ.get("DOMAIN", "gxtest.local")
ADMIN_PASS = os.environ.get("ADMIN_PASS", "Grommunio123!")
HOST = os.environ.get("E2E_HOST", "127.0.0.1")
USER = f"alice@{DOMAIN}"
USER_PASS = os.environ.get("E2E_USER_PASS", "Al1cePass!")
USER2 = f"bob@{DOMAIN}"
USER2_PASS = os.environ.get("E2E_USER2_PASS", "B0bPass!!")
CORE = "gromox-core"
SMTP_PORT = int(os.environ.get("E2E_SMTP_PORT", "25"))
HTTP_PORT = int(os.environ.get("E2E_HTTP_PORT", "80"))
HTTPS_PORT = int(os.environ.get("E2E_HTTPS_PORT", "443"))
ADMIN_PORT = int(os.environ.get("E2E_ADMIN_PORT", "8443"))
IMAP_PORT = int(os.environ.get("E2E_IMAP_PORT", "143"))
IMAPS_PORT = int(os.environ.get("E2E_IMAPS_PORT", "993"))
SUBMISSION_PORT = int(os.environ.get("E2E_SUBMISSION_PORT", "587"))
SMTPS_PORT = int(os.environ.get("E2E_SMTPS_PORT", "465"))
POP3_PORT = int(os.environ.get("E2E_POP3_PORT", "110"))
POP3S_PORT = int(os.environ.get("E2E_POP3S_PORT", "995"))
EXEC_PREFIX = os.environ.get("E2E_EXEC_PREFIX", "docker exec").split()
# an empty value is the default, as for the containers
KEYCLOAK = os.environ.get("ENABLE_KEYCLOAK") or "false"
REALM = os.environ.get("KEYCLOAK_REALM") or "grommunio"


def exec_target(container):
    """Exec command for a compose container name; E2E_TARGET_<name> overrides the target."""
    mapped = os.environ.get("E2E_TARGET_" + container.replace("-", "_"))
    return EXEC_PREFIX + (mapped.split() if mapped else [container])

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

results = []
xfailed = []


def check(name, ok, info="", xfail=""):
    """xfail: why the check is expected to fail in this deployment (empty: it must pass)."""
    if xfail and not ok:
        xfailed.append(name)
        print(f"XFAIL {name}  {xfail}  {info}")
        return
    results.append((name, bool(ok), info))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}")


skipped = []


def skip(name, why):
    """A check that does not apply to this run; why names what it would need."""
    skipped.append(name)
    print(f"SKIP  {name}  {why}")


CSRF = {"token": None, "csrf": None}


def http(url, method="GET", data=None, headers=None, token=None):
    req = urllib.request.Request(url, method=method, data=data)
    req.add_header("Host", FQDN)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if token:
        # admin-api reads the JWT from a cookie and wants a CSRF header on non-GET
        req.add_header("Cookie", f"grommunioAuthJwt={token}")
        if CSRF["csrf"]:
            req.add_header("X-Csrf-Token", CSRF["csrf"])
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=30) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=ctx))


def http_noredir(url):
    req = urllib.request.Request(url)
    req.add_header("Host", FQDN)
    try:
        with opener.open(req, timeout=30) as r:
            return r.status, dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers)


def request(target, method="GET", data=None, headers=None, jar=None):
    """One request to the HTTPS port: the target is sent as written, no redirect
    is followed. Returns status, headers and body; status 0 and the error as
    body when no answer came. jar: a CookieJar for https://FQDN/."""
    page = urllib.request.Request(f"https://{FQDN}{target}", method=method) if jar is not None else None
    conn = HTTPSConnection(HOST, HTTPS_PORT, context=ctx, timeout=30)
    try:
        conn.putrequest(method, target, skip_host=True, skip_accept_encoding=True)
        conn.putheader("Host", FQDN)
        for k, v in (headers or {}).items():
            conn.putheader(k, v)
        if page is not None:
            jar.add_cookie_header(page)
            if page.has_header("Cookie"):
                conn.putheader("Cookie", page.get_header("Cookie"))
        if data is not None:
            conn.putheader("Content-Length", str(len(data)))
        conn.endheaders(data)
        r = conn.getresponse()
        body = r.read()
        if page is not None:
            jar.extract_cookies(r, page)
        return r.status, r.headers, body
    except (OSError, HTTPException) as e:
        return 0, Message(), str(e).encode()
    finally:
        conn.close()


def below_fqdn(url):
    """Request target of an address below https://FQDN/, None for any other address."""
    p = urllib.parse.urlsplit(url)
    if p.scheme != "https" or p.netloc.lower() not in (FQDN.lower(), FQDN.lower() + ":443"):
        return None
    return (p.path or "/") + ("?" + p.query if p.query else "")


def browse(url, jar, method="GET", data=None, headers=None):
    """request() that follows redirects, but only below https://FQDN/: the
    passwords and cookies of the test users go nowhere else. Returns status,
    headers and body of the last answer and its address."""
    code, hdr, body = 0, Message(), b"not an address below https://FQDN/"
    for _ in range(10):
        target = below_fqdn(url)
        if target is None:
            break
        code, hdr, body = request(target, method, data, headers, jar)
        if code not in (301, 302, 303, 307, 308) or not hdr.get("Location"):
            break
        url = urllib.parse.urljoin(url, hdr["Location"])
        if code in (301, 302, 303):
            method, data, headers = "GET", None, None
    return code, hdr, body, url


def dexec(container, *cmd):
    return subprocess.run([*exec_target(container), *cmd], capture_output=True, text=True, timeout=180)


# ── 1. supervisord: everything RUNNING in all three containers ─────────
for c in ("gromox-core", "gromox-archive", "gromox-office"):
    r = dexec(c, "supervisorctl", "status")
    # programs disabled by configuration (autostart=false) show as "STOPPED   Not started"
    bad = [l for l in r.stdout.splitlines() if "RUNNING" not in l and "Not started" not in l]
    check(f"supervisor all RUNNING in {c}", not bad and r.stdout.strip(), "; ".join(bad)[:300])

# The Information Store (exmdb, port 5000) is served by gromox-istore or, with
# istore_standalone=0, by gromox-http; it carries the FQDN as host_id so that
# it runs the schema upgrades (mysql_adaptor schema_upgrade=host:FQDN).
gxcfg = {}
for line in dexec(CORE, "cat", "/etc/gromox/gromox.cfg").stdout.splitlines():
    if "=" in line and not line.lstrip().startswith("#"):
        k, v = line.split("=", 1)
        gxcfg[k.strip()] = v.strip()
try:
    istore_mode = int(gxcfg.get("istore_standalone", "3"), 0)
except ValueError:
    istore_mode = -1
want = "istore" if istore_mode & 1 else "http"
# as gromox: ss shows no process names to root without CAP_SYS_PTRACE
r = dexec(CORE, "runuser", "-u", "gromox", "--", "ss", "-tlnp", "sport = :5000")
check(f"Information Store (exmdb :5000) served by gromox-{want}", f'(("{want}"' in r.stdout,
      f"istore_standalone={gxcfg.get('istore_standalone')} " + r.stdout.strip().replace("\n", " | ")[-200:])
check("gromox.cfg host_id is the FQDN (Information Store schema upgrades)", gxcfg.get("host_id") == FQDN, gxcfg.get("host_id", ""))

# ── 2. HTTP surface via host ports ─────────────────────────────────────
code, hdr = http_noredir(f"https://{HOST}:{HTTPS_PORT}/")
loc = hdr.get("Location", "")
check("https:// root redirects to /web/ without internal port", code == 301 and loc.endswith("/web/") and ":8443" not in loc, f"{code} {loc}")
code, hdr = http_noredir(f"http://{HOST}:{HTTP_PORT}/web/")
check("http:// redirects to https", code == 301 and hdr.get("Location", "").startswith("https://"), f"{code} {hdr.get('Location')}")
for path, want in (("/web/", 200), ("/dav/", 401), ("/Microsoft-Server-ActiveSync", 401), ("/chat/", 200), ("/files/", 200), ("/archive/", 200), ("/office/healthcheck", 200)):
    code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}{path}")
    extra = ""
    if path == "/office/healthcheck":
        extra = body.decode(errors="replace")[:20]
        want_ok = code == 200 and body.strip() == b"true"
    elif path == "/archive/":
        want_ok = code in (200, 302) and b"piler" in body.lower() or b"archive" in body.lower()
    else:
        want_ok = code == want
    check(f"GET {path} -> {want}", want_ok, f"got {code} {extra}")
for path in ("/files", "/archive", "/office", "/web"):
    code, hdr = http_noredir(f"https://{HOST}:{HTTPS_PORT}{path}")
    loc = hdr.get("Location", "")
    check(f"redirect of {path} carries no internal port", ":8443" not in loc and ":9443" not in loc, f"{code} {loc}")

# admin UI on host 8443 -> container 9443
code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/")
check("admin UI reachable on :8443", code == 200 and b"<html" in body.lower(), f"{code}")
code, hdr = http_noredir(f"https://{HOST}:{ADMIN_PORT}/antispam")
check("admin /antispam redirect carries no :9443", ":9443" not in hdr.get("Location", ""), hdr.get("Location", ""))
code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/status")
check("admin API /api/v1/status", code == 200, f"{code} {body[:80]!r}")

# ── 3. admin API login + provisioning ──────────────────────────────────
code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/login", "POST",
                       data=f"user=admin&pass={urllib.parse.quote(ADMIN_PASS)}".encode(),
                       headers={"Content-Type": "application/x-www-form-urlencoded"})
token = None
j = None
try:
    j = json.loads(body)
    token = j.get("grommunioAuthJwt")
    CSRF["csrf"] = j.get("csrf")
except Exception:
    pass
# a login answer holds the session token and the CSRF value: show its keys only
shown = ("keys: " + ", ".join(sorted(j)) if isinstance(j, dict) and {"grommunioAuthJwt", "csrf"} & set(j)
         else repr(body[:120]))
check("admin API login", code == 200 and token, f"{code} {shown}")

if token:
    code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains", token=token)
    doms = json.loads(body).get("data", []) if code == 200 else []
    if not any(d.get("domainname") == DOMAIN for d in doms):
        code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/system/domains", "POST", token=token,
                               data=json.dumps({"domainname": DOMAIN, "maxUser": 100, "chat": True}).encode(),
                               headers={"Content-Type": "application/json"})
        check("create domain via admin API", code in (200, 201), f"{code} {body[:200]!r}")
        did = json.loads(body).get("ID") if code in (200, 201) else None
        if did is None:
            r = dexec(CORE, "grommunio-admin", "domain", "create", "-u", "100", DOMAIN)
            print("   CLI fallback:", (r.stdout + r.stderr).strip()[:200])
            code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains", token=token)
            doms = json.loads(body).get("data", []) if code == 200 else []
            did = next((d["ID"] for d in doms if d["domainname"] == DOMAIN), None)
    else:
        did = next(d["ID"] for d in doms if d["domainname"] == DOMAIN)
        check("domain exists", True, f"ID {did}")
    if did:
        code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users?limit=100", token=token)
        users = json.loads(body).get("data", []) if code == 200 else []
        # chat must be enabled on the domain before users can get chat accounts
        code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/system/domains/{did}", "PATCH", token=token,
                               data=json.dumps({"chat": True}).encode(), headers={"Content-Type": "application/json"})
        check("enable chat for the domain via admin API (chat.yaml connection)", code == 200 and json.loads(body).get("chat") is True, f"{code} {body[:120]!r}")
        for uname, upass, dname in ((USER, USER_PASS, "Alice Test"), (USER2, USER2_PASS, "Bob Test")):
          if not any(u.get("username") == uname for u in users):
            payload = {"username": uname, "password": upass, "status": 0, "pop3_imap": True, "smtp": True,
                       "changePassword": True, "properties": {"displayname": dname, "storagequotalimit": 1024000}}
            code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users", "POST", token=token,
                                   data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
            check(f"create user {uname} via admin API", code in (200, 201), f"{code} {body[:200]!r}")
            if code not in (200, 201):
                r = dexec(CORE, "grommunio-admin", "user", "create", "--password", upass, uname)
                print("   CLI fallback:", (r.stdout + r.stderr).strip()[:200])
        # re-read and make sure both users may use IMAP/SMTP (idempotent on re-runs)
        code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users?limit=100", token=token)
        users = json.loads(body).get("data", []) if code == 200 else []
        for uname in (USER, USER2):
            uid = next((u["ID"] for u in users if u["username"] == uname), None)
            if uid is None:
                check(f"user {uname} exists", False)
                continue
            code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users/{uid}", "PATCH", token=token,
                                   data=json.dumps({"pop3_imap": True, "smtp": True}).encode(),
                                   headers={"Content-Type": "application/json"})
            check(f"user {uname} has IMAP/SMTP privileges", code == 200, f"{code} {body[:100]!r}")
    # dashboard services endpoint (issue 24 regression)
    code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/system/dashboard/services", token=token)
    check("admin API dashboard/services", code == 200, f"{code} {body[:120]!r}")
    # passwd endpoint used by the webmail plugin (PR 41): reachable on 9080 inside the container
    r = dexec(CORE, "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-X", "PUT", "http://[::1]:8080/api/v1/passwd")
    check("passwd plugin endpoint [::1]:8080 reaches admin-api (not a 301)", r.stdout.strip() in ("400", "401", "405", "415"), r.stdout.strip())
    r = dexec(CORE, "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "http://localhost:8080/statusmonitor")
    check("admin-api statusmonitor vhost localhost:8080", r.stdout.strip() in ("200", "403"), r.stdout.strip())
    # chat integration: admin-api talks to chat via chat.yaml (localhost:8065)
    code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users?limit=100", token=token)
    users = json.loads(body).get("data", []) if code == 200 else []
    uid = next((u["ID"] for u in users if u["username"] == USER), None)
    if uid:
        code, hdr, body = http(f"https://{HOST}:{ADMIN_PORT}/api/v1/domains/{did}/users/{uid}", "PATCH", token=token,
                               data=json.dumps({"chat": True}).encode(), headers={"Content-Type": "application/json"})
        ok = code == 200 and json.loads(body).get("chat") is True
        r = subprocess.run([*exec_target("chat-db"), "mariadb", "-u" + os.environ.get("CHAT_MYSQL_USER", "grochat"), "-p" + os.environ.get("CHAT_MYSQL_PASS", "grommunio"), os.environ.get("CHAT_MYSQL_DB", "grochat"), "-N", "-s", "-e",
                            f"SELECT COUNT(*) FROM Users WHERE Email='{USER}'"], capture_output=True, text=True)
        check("admin-api creates the chat account for the user (chat.yaml connection works)", ok and r.stdout.strip() == "1", f"{code} {body[:100]!r} rows={r.stdout.strip()}")

time.sleep(3)

# ── 4. IMAP login (STARTTLS on 143 and implicit TLS on 993) ────────────
def imap_login(port, starttls):
    try:
        if starttls:
            m = imaplib.IMAP4(HOST, port, timeout=30)
            m.starttls(ctx)
        else:
            m = imaplib.IMAP4_SSL(HOST, port, ssl_context=ctx, timeout=30)
        m.login(USER, USER_PASS)
        m.select("INBOX")
        return m
    except Exception as e:
        print("   imap error:", e)
        return None

m = imap_login(IMAPS_PORT, False)
check("IMAPS login (993)", m is not None)
if m:
    m.logout()
m = imap_login(IMAP_PORT, True)
check("IMAP STARTTLS login (143)", m is not None)
if m:
    m.logout()

# ── 5. SMTP: authenticated submission (587 STARTTLS, 465 TLS) to self ──
def send(port, wrapper):
    subj = f"e2e {port} {uuid.uuid4().hex[:8]}"
    msg = EmailMessage()
    msg["From"] = USER
    msg["To"] = USER
    msg["Subject"] = subj
    msg["Date"] = formatdate()
    msg["Message-ID"] = make_msgid(domain=DOMAIN)
    msg["Bcc"] = USER2
    msg.set_content(f"container e2e test {subj}")
    try:
        if wrapper:
            s = smtplib.SMTP_SSL(HOST, port, context=ctx, timeout=30)
        else:
            s = smtplib.SMTP(HOST, port, timeout=30)
            s.starttls(context=ctx)
        s.login(USER, USER_PASS)
        s.send_message(msg)
        s.quit()
        return subj
    except Exception as e:
        print("   smtp error:", e)
        return None

subjects = []
for port, wrapper in ((SUBMISSION_PORT, False), (SMTPS_PORT, True)):
    subj = send(port, wrapper)
    check(f"SMTP submission with auth on {port}", subj is not None)
    if subj:
        subjects.append(subj)

# unauthenticated inbound on 25 (host 2525) -> local recipient accepted. Every local client
# (host loopback, other docker networks) reaches postfix masqueraded as the compose network
# gateway, i.e. inside mynetworks, so the open-relay refusal is verified on the configuration:
# reject_unauth_destination must follow permit_mynetworks and mynetworks must stay local.
subj_in = f"e2e inbound {uuid.uuid4().hex[:8]}"
try:
    s = smtplib.SMTP(HOST, SMTP_PORT, timeout=30)
    msg = EmailMessage(); msg["From"] = "sender@example.org"; msg["To"] = USER; msg["Subject"] = subj_in
    msg["Date"] = formatdate(); msg["Message-ID"] = make_msgid(domain="example.org"); msg.set_content(f"inbound {subj_in}")
    s.send_message(msg); s.quit()
    check("inbound SMTP (25) to local user accepted", True)
    subjects.append(subj_in)
except Exception as e:
    check("inbound SMTP (25) to local user accepted", False, str(e))
r = dexec(CORE, "postconf", "-h", "smtpd_recipient_restrictions", "mynetworks", "smtpd_relay_restrictions")
lines = r.stdout.splitlines()
rr = lines[0] if lines else ""
mn = lines[1] if len(lines) > 1 else ""
# with the archive enabled the checks for unauthenticated clients are relay restrictions
ua = next((l for l in lines[::2] if "reject_unauth_destination" in l), rr)
check("postfix: reject_unauth_destination after permit_mynetworks on port 25",
      "reject_unauth_destination" in ua and ua.index("permit_mynetworks") < ua.index("reject_unauth_destination"), ua[:160])
check("postfix: mynetworks limited to loopback + compose network", mn and "0.0.0.0/0" not in mn and "::/0" not in mn, mn)
r = dexec(CORE, "postconf", "-P", "2587/inet/smtpd_relay_restrictions", "2465/inet/smtpd_relay_restrictions")
check("postfix: submission ports relay only for authenticated users", r.stdout.count("permit_sasl_authenticated,reject") == 2, r.stdout.strip().replace("\n", " | "))
# archive envelope header: PREPEND takes effect at lookup time, so nothing may reject the
# recipient after the lookup, and it must only match one plain address
ri = dexec(CORE, "postconf", "-h", "grommunio_internal_recipient_restrictions").stdout.strip()
for what, lst in (("port 25", rr), ("internal relay port", ri)):
    if "check_recipient_access" in lst:
        before, after = lst.split("check_recipient_access", 1)
        check(f"postfix: archive envelope lookup follows all recipient rejects ({what})",
              "reject_unlisted_recipient" in before and "reject" not in after and "defer" not in after, lst[:160])
if "check_recipient_access" in rr:
    plain = dexec(CORE, "postmap", "-q", USER, "pcre:/etc/postfix/grommunio-archiver-envelope.cf").stdout.strip()
    odd = dexec(CORE, "postmap", "-q", f"x={USER}", "pcre:/etc/postfix/grommunio-archiver-envelope.cf").stdout.strip()
    check("postfix: archive envelope header only for a single plain address", plain.endswith(f"X-Envelope-To: {USER}") and "X-Envelope-To" not in odd, f"{plain!r} {odd!r}")
    r = dexec(CORE, "postconf", "-h", "disable_vrfy_command")
    check("postfix: VRFY disabled (it would run the archive envelope lookup)", r.stdout.strip() == "yes", r.stdout.strip())

# Archive envelope (verified in section 7): recipients named in headers the client supplied and
# recipients postfix rejected must not show up as recipients of the archived mail.
PHANTOM = {h: f"phantom{uuid.uuid4().hex[:10]}@{DOMAIN}" for h in ("X-Envelope-To", "X-Piler-Envelope-To", "Recipient")}
NOUSER = f"nouser{uuid.uuid4().hex[:10]}@{DOMAIN}"
subj_forged = f"e2e forged envelope {uuid.uuid4().hex[:8]}"
subj_rejected = f"e2e rejected rcpt {uuid.uuid4().hex[:8]}"
try:
    s = smtplib.SMTP(HOST, SMTP_PORT, timeout=30)
    msg = EmailMessage(); msg["From"] = "sender@example.org"; msg["To"] = USER; msg["Subject"] = subj_forged
    msg["Date"] = formatdate(); msg["Message-ID"] = make_msgid(domain="example.org")
    for h, addr in PHANTOM.items():
        msg[h] = addr
    msg.set_content(f"inbound {subj_forged}")
    s.send_message(msg); s.quit()
    check("inbound SMTP (25) with client-supplied envelope headers accepted", True)
    subjects.append(subj_forged)
except Exception as e:
    check("inbound SMTP (25) with client-supplied envelope headers accepted", False, str(e))
try:
    s = smtplib.SMTP(HOST, SMTP_PORT, timeout=30)
    msg = EmailMessage(); msg["From"] = "sender@example.org"; msg["To"] = USER; msg["Subject"] = subj_rejected
    msg["Date"] = formatdate(); msg["Message-ID"] = make_msgid(domain="example.org"); msg.set_content(f"inbound {subj_rejected}")
    s.ehlo(); s.mail("sender@example.org")
    codes = [s.rcpt(USER)[0], s.rcpt(NOUSER)[0]]
    s.data(msg.as_bytes()); s.quit()
    check("inbound SMTP (25): unknown recipient rejected, mail accepted for the other one", codes[0] == 250 and codes[1] >= 500, f"RCPT replies {codes}")
    subjects.append(subj_rejected)
except Exception as e:
    check("inbound SMTP (25): unknown recipient rejected, mail accepted for the other one", False, str(e))
# A recipient form that postfix resolves to bob's address but does not accept from an
# unauthenticated client. A client inside mynetworks gets it accepted: nothing to check then.
subj_form = f"e2e rewritten rcpt {uuid.uuid4().hex[:8]}"
FORM = f"{DOMAIN}!{USER2.split('@')[0]}"
form_rejected = False
try:
    s = smtplib.SMTP(HOST, SMTP_PORT, timeout=30)
    msg = EmailMessage(); msg["From"] = "sender@example.org"; msg["To"] = USER; msg["Subject"] = subj_form
    msg["Date"] = formatdate(); msg["Message-ID"] = make_msgid(domain="example.org"); msg.set_content(f"inbound {subj_form}")
    s.ehlo(); s.mail("sender@example.org")
    codes = [s.rcpt(USER)[0], s.docmd("RCPT", f"TO:<{FORM}>")[0]]
    form_rejected = codes[0] == 250 and codes[1] >= 400
    if form_rejected:
        s.data(msg.as_bytes())
        subjects.append(subj_form)
    else:
        s.rset()
    s.quit()
    check("inbound SMTP (25): transaction with a recipient given as <domain!user>", codes[0] == 250, f"RCPT replies {codes}")
except Exception as e:
    check("inbound SMTP (25): transaction with a recipient given as <domain!user>", False, str(e))

# ── 6. delivery: mails arrive in INBOX via IMAP ───────────────────────
ENVELOPE_HDR = re.compile(r"^X-(Piler-)?Envelope-To:", re.I | re.M)
found = set()
for _ in range(30):
    m = imap_login(IMAPS_PORT, False)
    if m:
        typ, data = m.search(None, "ALL")
        for num in (data[0].split() if data and data[0] else []):
            typ, d = m.fetch(num, "(BODY[HEADER.FIELDS (SUBJECT)])")
            hdr = b"".join(p[1] for p in d if isinstance(p, tuple)).decode(errors="replace")
            for s_ in subjects:
                if s_ in hdr:
                    found.add(s_)
        m.logout()
    if len(found) == len(subjects):
        break
    time.sleep(3)
check("all test mails delivered to INBOX", len(found) == len(subjects) and subjects, f"{len(found)}/{len(subjects)}")
m = imap_login(IMAPS_PORT, False)
leak = None
if m:
    typ, data = m.search(None, "ALL")
    for num in (data[0].split() if data and data[0] else []):
        typ, d = m.fetch(num, "(BODY[HEADER])")
        hdr = b"".join(p[1] for p in d if isinstance(p, tuple)).decode(errors="replace")
        if ENVELOPE_HDR.search(hdr):
            leak = hdr[:200]
    m.logout()
check("delivered mails carry no X-Envelope-To header (Bcc not disclosed)", leak is None, (leak or "")[:120].replace("\n", " "))
try:
    mb = imaplib.IMAP4_SSL(HOST, IMAPS_PORT, ssl_context=ctx, timeout=30); mb.login(USER2, USER2_PASS); mb.select("INBOX")
    typ, data = mb.search(None, "ALL"); n = len(data[0].split()) if data and data[0] else 0
    leak2 = None
    for num in (data[0].split() if data and data[0] else []):
        typ, d = mb.fetch(num, "(BODY[HEADER])")
        hdr = b"".join(p[1] for p in d if isinstance(p, tuple)).decode(errors="replace")
        if ENVELOPE_HDR.search(hdr):
            leak2 = hdr[:120]
    mb.logout()
    check("Bcc recipient received the copies without X-Envelope-To", n >= 2 and leak2 is None, f"bob INBOX={n} leak={leak2!r}")
except Exception as e:
    check("Bcc recipient received the copies without X-Envelope-To", False, str(e))

# ── 7. archive received BCC copies ────────────────────────────────────
def archived(subjs):
    q = "SELECT COUNT(*) FROM metadata WHERE " + " OR ".join(f"subject LIKE '%{x}%'" for x in subjs)
    r = subprocess.run([*exec_target("archive-db"), "mariadb", "-u" + os.environ.get("ARCHIVE_MYSQL_USER", "groarchive"), "-p" + os.environ.get("ARCHIVE_MYSQL_PASS", "grommunio"), os.environ.get("ARCHIVE_MYSQL_DB", "groarchive"), "-N", "-s", "-e", q],
                       capture_output=True, text=True)
    try:
        return int(r.stdout.strip() or 0)
    except ValueError:
        return -1

cnt = 0
for _ in range(12):
    cnt = archived(subjects) if subjects else 0
    if cnt >= len(subjects):
        break
    time.sleep(5)
check("archive stored the BCC copies of this run's mails", subjects and cnt == len(subjects), f"{cnt}/{len(subjects)}")

def archived_rcpts(subj):
    """Recipient addresses the archive recorded for the mail with this subject."""
    q = f"SELECT r.`to` FROM rcpt r JOIN metadata m ON m.id=r.id WHERE m.subject LIKE '%{subj}%'"
    r = subprocess.run([*exec_target("archive-db"), "mariadb", "-u" + os.environ.get("ARCHIVE_MYSQL_USER", "groarchive"), "-p" + os.environ.get("ARCHIVE_MYSQL_PASS", "grommunio"), os.environ.get("ARCHIVE_MYSQL_DB", "groarchive"), "-N", "-s", "-e", q],
                       capture_output=True, text=True)
    return set(r.stdout.split())

# Envelope headers below the first Received: line were written by the client. grommunio-archive
# ignores them since the release that introduced the envelope_headers_anywhere option; with an
# older package in the image these checks are reported as XFAIL.
r = dexec("gromox-archive", "pilerconf", "-q", "envelope_headers_anywhere")
OLD_ARCHIVE = "" if "envelope_headers_anywhere" in r.stdout else "grommunio-archive in the image predates the envelope header fix (no envelope_headers_anywhere option)"
rc = archived_rcpts(subj_forged)
check("archive: mail with client-supplied envelope headers keeps its real recipient", USER in rc, f"rcpt: {sorted(rc)}")
for h, addr in PHANTOM.items():
    check(f"archive: client-supplied {h}: header adds no recipient", USER in rc and addr not in rc, f"rcpt: {sorted(rc)}", xfail=OLD_ARCHIVE)
rc = archived_rcpts(subj_rejected)
check("archive: recipient rejected by postfix is not recorded", USER in rc and NOUSER not in rc, f"rcpt: {sorted(rc)}")
if form_rejected:
    rc = archived_rcpts(subj_form)
    check("archive: rejected <domain!user> recipient is not recorded as that user", USER in rc and USER2 not in rc, f"rcpt: {sorted(rc)}")
else:
    skip("archive: rejected <domain!user> recipient is not recorded as that user", f"postfix accepted <{FORM}> from this client")

# ── 8. Files: login with grommunio credentials through the proxy ──────
import base64
auth = base64.b64encode(f"{USER}:{USER_PASS}".encode()).decode()
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/files/remote.php/dav/files/" + urllib.parse.quote(USER) + "/", "PROPFIND",
                       headers={"Authorization": f"Basic {auth}", "Depth": "0"})
check("Files WebDAV auth with grommunio user (external user backend)", code == 207, f"{code} {body[:150]!r}")
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/files/status.php")
try:
    st = json.loads(body)
except Exception:
    st = {}
check("Files status.php installed", code == 200 and st.get("installed") is True, f"{code} {body[:120]!r}")
check("Files needs no database upgrade and is not in maintenance mode",
      st.get("needsDbUpgrade") is False and st.get("maintenance") is False, f"{body[:120]!r}")
# > 1 MiB upload through the core proxy (issue 35)
blob = b"x" * (3 * 1024 * 1024)
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/files/remote.php/dav/files/" + urllib.parse.quote(USER) + "/e2e-3mb.bin", "PUT",
                       data=blob, headers={"Authorization": f"Basic {auth}", "Content-Type": "application/octet-stream"})
check("Files 3 MiB upload through proxy (no 413)", code in (201, 204), f"{code}")

# ── 9. Archive web UI login page / search through proxy ───────────────
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/archive/index.php?route=login/login")
check("archive login page renders (php extensions)", code == 200 and b"password" in body.lower(), f"{code} {body[:100]!r}")
import re as _re
assets = _re.findall(rb'(?:href|src)="(/archive/[^"]+\.(?:css|js))', body)
if assets:
    code, hdr, body2 = http(f"https://{HOST}:{HTTPS_PORT}" + assets[0].decode())
    check("archive static asset served through proxy", code == 200 and len(body2) > 100, f"{code} {assets[0].decode()}")
else:
    check("archive static asset served through proxy", False, "no asset link found in login page")
r = subprocess.run([*exec_target("archive-db"), "mariadb", "-u" + os.environ.get("ARCHIVE_MYSQL_USER", "groarchive"), "-p" + os.environ.get("ARCHIVE_MYSQL_PASS", "grommunio"), os.environ.get("ARCHIVE_MYSQL_DB", "groarchive"), "-N", "-s", "-e",
                    f"SELECT COUNT(*) FROM rcpt r JOIN metadata m ON m.id=r.id WHERE m.subject LIKE 'e2e %' AND r.`to` = '{USER2}'"], capture_output=True, text=True)
check("archive copy keeps the Bcc recipient (X-Envelope-To)", (r.stdout.strip() or "0") != "0", f"bcc rcpt rows: {r.stdout.strip()}")
# the upgrade program stays RUNNING whatever the result: read the setup log
SCHEMA_UPGRADE = "archive schema upgrade of this start ended without error"
for _ in range(12):
    r = dexec("gromox-archive", "sh", "-c",
              '[ -e /etc/supervisor.d/grommunio-archive-schema-upgrade.conf ] || exit 4; '
              'f="${LOGFILE:-/var/log/grommunio-setup.log}"; [ -f "$f" ] || exit 3; grep "schema-upgrade: " "$f" | tail -n 2')
    lines = r.stdout.splitlines()
    last = lines[-1] if lines else ""
    if r.returncode != 0 or any(x in last for x in ("is current", "upgraded in", "nothing to apply", "ERROR")):
        break
    time.sleep(5)  # the run has not started or is still at work
if r.returncode == 3:
    skip(SCHEMA_UPGRADE, "the setup log of gromox-archive is not a file: the result is in the container log")
elif r.returncode == 4:
    check(SCHEMA_UPGRADE, False, xfail="gromox-archive in the tested image has no schema upgrade program")
else:
    # a failed run logs two ERROR lines, the first of them names the cause
    cause = next((l for l in lines if "ERROR" in l), last or "no result line in the setup log")
    check(SCHEMA_UPGRADE, r.returncode == 0 and "ERROR" not in last and any(x in last for x in ("is current", "upgraded in", "nothing to apply")),
          cause[-200:])

# ── 10. Office document server via proxy ──────────────────────────────
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/office/web-apps/apps/api/documents/api.js")
check("office api.js served through proxy", code == 200 and b"DocsAPI" in body, f"{code}")
r = subprocess.run([*exec_target("gromox-office"), "bash", "-c", "cd /usr/share/grommunio-files && sudo -u grofiles ./occ -n onlyoffice:documentserver --check 2>&1"], capture_output=True, text=True)
check("Files <-> document server connection check (JWT, internal URL)", "successfully" in r.stdout.lower() or "ok" in r.stdout.lower(), r.stdout.strip()[-120:])
r = dexec("gromox-office", "bash", "-c", "grep -c '\"enable\": {' /etc/grommunio-office/default.json; jq -r .services.CoAuthoring.token.enable.browser /etc/grommunio-office/default.json")
check("document server JWT enabled", r.stdout.strip().endswith("true"), r.stdout.strip().replace("\n", " "))

# ── 11. Chat API via proxy ────────────────────────────────────────────
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/chat/api/v4/system/ping")
check("chat API ping through proxy", code == 200 and b"OK" in body, f"{code} {body[:80]!r}")
# the page is kept on the chat volume, its scripts are part of the image
code, hdr, body = http(f"https://{HOST}:{HTTPS_PORT}/chat/")
scripts = sorted({s_.decode() for s_ in re.findall(rb'src="(/chat/static/[^"?]+\.js)["?]', body)})
bad = [f"{s_} got {c}" for s_ in scripts for c in (http(f"https://{HOST}:{HTTPS_PORT}{s_}")[0],) if c != 200]
check("chat web client: the scripts named by /chat/ are served", scripts and not bad,
      ", ".join(bad)[:300] or (f"{len(scripts)} scripts" if scripts else "no script named"))

# ── 12. gromox-index ran and created an index for the user ────────────
r = dexec(CORE, "bash", "-c", "sudo -u groindex -g groweb /usr/bin/grommunio-index -Aq; ls /var/lib/grommunio-web/sqlite-index/ 2>/dev/null | head")
r3 = dexec(CORE, "bash", "-c", "stat -c '%G' /var/lib/grommunio-web/sqlite-index/*/ 2>/dev/null | sort -u")
check("search indexes are readable by grommunio-web (group groweb)", r3.stdout.strip() == "groweb", r3.stdout.strip().replace("\n", ","))
r2 = dexec(CORE, "bash", "-c", "ss -tlnp | grep -E ':24 ' ; postconf -h mynetworks")
check("delivery-queue bound to loopback only and gateways excluded from mynetworks",
      "127.0.0.1]:24" in r2.stdout or "127.0.0.1:24" in r2.stdout, r2.stdout.strip().replace("\n", " | ")[:200])
mn2 = r2.stdout.strip().splitlines()[-1].strip() if r2.stdout.strip() else ""
if EXEC_PREFIX[0] == "docker":
    check("postfix mynetworks excludes the docker gateways", "!" in mn2 and "172.28.0.0/24" in mn2, mn2[:120])
else:
    check("postfix mynetworks is loopback only (Kubernetes: never trust the pod network)", mn2.split() == ["127.0.0.0/8", "[::1]/128"], mn2[:120])
check("grommunio-index runs as groindex:groweb", r.returncode == 0, (r.stdout + r.stderr)[:200].replace("\n", " "))

# ── 13. bundled Keycloak: what is public, sign-in to grommunio Web ────
KC_HEALTHY = "Keycloak container is healthy by its own health check"
KC_ISSUER = "Keycloak discovery document at the public address names the public issuer"
KC_NOT_PUBLIC = "public listener answers 404 for {}, however the path is written"
KC_LOGIN_PAGE = "grommunio Web sends the browser to the login page of Keycloak"
KC_WRONG_PASSWORD = "Keycloak refuses a wrong password"
KC_SIGN_IN = "sign-in to grommunio Web through the login page of Keycloak"
KC_OWN_LOGIN = "a password posted to the login of grommunio Web itself does not sign in"
KC_NO_TOKEN = "service=token with a string that is no token: no session, gromox-zcore keeps its process id"
KC_SIGN_OUT = "sign-out of grommunio Web ends the session, at Keycloak as well"
KC_VERSION = "gromox-core and gromox-keycloak hold the same gromox package"

# lower case, as the containers write the name into the address of Keycloak
ISSUER = f"https://{FQDN.lower()}/auth/realms/{REALM}"
NOT_PUBLIC = (
    ("the realm document", (f"/auth/realms/{REALM}", f"/auth/realms/{REALM}/")),
    ("the account console", (f"/auth/realms/{REALM}/account", f"/auth/realms/{REALM}/account/")),
    ("the administration console", ("/auth/admin/", "/auth/admin/master/console/", f"/auth/admin/{REALM}/console/")),
    ("the administration interface", ("/auth/admin/realms", f"/auth/admin/realms/{REALM}/users", "/auth/admin/serverinfo")),
    ("realm master", ("/auth/realms/master/", "/auth/realms/master/.well-known/openid-configuration",
                      "/auth/realms/master/protocol/openid-connect/certs")),
    ("client registration", (f"/auth/realms/{REALM}/clients-registrations/openid-connect",
                             f"/auth/realms/{REALM}/clients-registrations/default")),
    ("SAML and identity brokering", (f"/auth/realms/{REALM}/protocol/saml", f"/auth/realms/{REALM}/protocol/saml/descriptor",
                                     f"/auth/realms/{REALM}/broker/e2e/endpoint")),
    ("health and metrics", ("/auth/health", "/auth/health/ready", "/auth/health/live", "/auth/metrics")),
    ("another realm", (f"/auth/realms/{REALM}-e2e/.well-known/openid-configuration",
                       f"/auth/realms/{REALM}-e2e/protocol/openid-connect/certs")),
    ("a published address without its last slash", (f"/auth/realms/{REALM}/protocol/openid-connect",
                                                    f"/auth/realms/{REALM}/login-actions", "/auth/resources")),
)
PUBLISHED = (f"realms/{REALM}/protocol/openid-connect/certs", f"realms/{REALM}/login-actions/authenticate",
             f"realms/{REALM}/.well-known/openid-configuration", "resources/e2e")
PUBLISHED_BELOW = (f"realms/{REALM}/protocol/openid-connect/", f"realms/{REALM}/login-actions/", "resources/")


def written(path):
    """The forms in which a path below /auth/ is asked for: as it is, with a
    slash written as %2F, and in forms that the web server and Keycloak read
    differently. The web server chooses what it publishes by the decoded path
    with every "../" resolved, Keycloak gets the path as the client wrote it.
    """
    plain = path.rstrip("/")
    head, _, tail = plain.rpartition("/")
    below = path[len("/auth/"):]
    back = "..%2F" * (plain.count("/") - 1)
    forms = [path, head + "%2F" + tail + path[len(plain):]]
    forms += [plain + "/" + back + p.replace("/", "%2F") for p in PUBLISHED]
    for prefix in PUBLISHED_BELOW:
        forms += [f"/auth/{prefix}" + (".." + sep) * prefix.count("/") + below.replace("/", sep)
                  for sep in ("%2F", "%252F", ";/", "\\")]
        forms.append(f"/auth/{prefix}e2e#/" + "../" * (prefix.count("/") + 1) + below)
    return forms


def login_form(body):
    """Address the login form of a page of Keycloak posts to ("" when the page has none)."""
    m = re.search(rb'<form\b[^>]*\baction="([^"]+)"', body)
    url = html.unescape(m.group(1).decode(errors="replace")) if m else ""
    return url if url.startswith(f"{ISSUER}/login-actions/authenticate?") else ""


def login_page(jar):
    """Opens grommunio Web without a session and follows its page to Keycloak.
    Returns the address the login form posts to (or "") and what was found."""
    code, hdr, body = request("/web/", jar=jar)
    m = re.search(rb'<meta\b[^>]*\bhttp-equiv="refresh"[^>]*\bcontent="\d+;\s*url=([^"]+)"', body, re.I)
    url = html.unescape(m.group(1).decode(errors="replace")) if m else ""
    if not url.startswith(f"{ISSUER}/protocol/openid-connect/auth?"):
        return "", f"GET /web/ -> {code}, " + (f"refresh to {url.split('?')[0]}" if url else "page without a refresh to another address")
    code, hdr, body, url = browse(url, jar)
    return login_form(body), f"GET /web/ -> refresh to {ISSUER}/protocol/openid-connect/auth -> {code} {urllib.parse.urlsplit(url).path}"


def signed_in(jar):
    """User of the grommunio Web session of this browser ("" when nobody is signed in)."""
    code, hdr, body = request("/web/grommunio.php?service=authenticated", jar=jar)
    try:
        answer = json.loads(body)
    except ValueError:
        return ""
    return (answer.get("username") or "?") if code == 200 and answer.get("authenticated") is True else ""


URLENCODED = {"Content-Type": "application/x-www-form-urlencoded"}
if KEYCLOAK != "bundled":
    why = ("ENABLE_KEYCLOAK=true: the Keycloak server is operated elsewhere, this check is for the bundled one" if KEYCLOAK == "true"
           else f"no bundled Keycloak in this run (ENABLE_KEYCLOAK={KEYCLOAK})")
    for name in (KC_HEALTHY, KC_ISSUER, *(KC_NOT_PUBLIC.format(what) for what, _ in NOT_PUBLIC), KC_LOGIN_PAGE,
                 KC_WRONG_PASSWORD, KC_SIGN_IN, KC_OWN_LOGIN, KC_NO_TOKEN, KC_SIGN_OUT, KC_VERSION):
        skip(name, why)
else:
    for _ in range(36):
        r = dexec("gromox-keycloak", "/home/healthcheck.sh")
        if r.returncode == 0:
            break
        time.sleep(5)
    check(KC_HEALTHY, r.returncode == 0, (r.stdout + r.stderr).strip()[-200:].replace("\n", " | "))

    code, hdr, body = request(f"/auth/realms/{REALM}/.well-known/openid-configuration")
    try:
        doc = json.loads(body)
    except ValueError:
        doc = {}
    elsewhere = sorted(k for k, v in doc.items() if isinstance(v, str) and v.startswith("http") and not (v + "/").startswith(ISSUER + "/"))
    check(KC_ISSUER, code == 200 and doc.get("issuer") == ISSUER and not elsewhere,
          f"{code} issuer={doc.get('issuer')!r}" + (f", elsewhere: {', '.join(elsewhere)}" if elsewhere else ""))

    # a 404 with another body than the web server's own page came from Keycloak
    code0, hdr0, page0 = request("/auth/")
    for what, paths in NOT_PUBLIC:
        forms = [form for path in paths for form in written(path)]
        bad = [f"{form} -> {code}" + ("" if code != 404 else " from Keycloak") for form in forms
               for code, hdr, body in (request(form),) if (code, body) != (404, page0)]
        check(KC_NOT_PUBLIC.format(what), code0 == 404 and not bad,
              (f"GET /auth/ -> {code0}; " if code0 != 404 else "") + (", ".join(bad)[:400] or f"{len(forms)} requests"))

    # gromox-core switches grommunio Web over about a minute after its start
    browser = CookieJar()
    for _ in range(36):
        action, found = login_page(browser)
        if action:
            break
        time.sleep(5)
    check(KC_LOGIN_PAGE, action, found)

    # Keycloak locks an account for a while when two failed sign-ins follow each
    # other within seconds: one wrong password per run, and a pause after it.
    def sign_in(action, user, password):
        return browse(action, browser, "POST", urllib.parse.urlencode({"username": user, "password": password, "credentialId": ""}).encode(), URLENCODED)

    code, hdr, body, url = sign_in(action, USER, uuid.uuid4().hex) if action else (0, Message(), b"", "")
    again = login_form(body)
    check(KC_WRONG_PASSWORD, code == 200 and again and not signed_in(browser),
          f"{code} {urllib.parse.urlsplit(url).path}, " + ("login form shown again" if again else "no login form in the answer"))
    time.sleep(3)
    if not again:
        again, found = login_page(browser)
    code, hdr, body, url = sign_in(again, USER, USER_PASS) if again else (0, Message(), b"", "")
    who = signed_in(browser)
    check(KC_SIGN_IN, code == 200 and urllib.parse.urlsplit(url).path == "/web/" and who == USER,
          f"{code} {urllib.parse.urlsplit(url).path}, session of {who or 'nobody'}")

    visitor = CookieJar()
    request("/web/", jar=visitor)
    data = urllib.parse.urlencode({"username": USER2, "password": USER2_PASS}).encode()
    code, hdr, body, url = browse(f"https://{FQDN}/web/?logon", visitor, "POST", data, URLENCODED)
    code2, hdr, body = request("/web/grommunio.php?service=authenticate", "POST", data, URLENCODED, visitor)
    who = signed_in(visitor)
    check(KC_OWN_LOGIN, code == 200 and code2 == 401 and not who,
          f"login form -> {code} {urllib.parse.urlsplit(url).path}, service=authenticate -> {code2}, session of {who or 'nobody'}")

    # gromox-zcore reads the tokens of grommunio Web: it must survive a bad one
    def zcore_pid():
        return dexec(CORE, "supervisorctl", "pid", "gromox-zcore").stdout.strip()

    pid = zcore_pid()
    visitor = CookieJar()
    request("/web/", jar=visitor)
    code, hdr, body = request("/web/grommunio.php?service=token", "POST", b"token=this-is-not-a-token", URLENCODED, visitor)
    time.sleep(2)  # a service that went down is back under another process id by now
    who, after = signed_in(visitor), zcore_pid()
    check(KC_NO_TOKEN, code == 401 and not who and pid.isdigit() and int(pid) > 0 and after == pid,
          f"{code}, session of {who or 'nobody'}, gromox-zcore pid {pid} -> {after}")

    # with a live Keycloak session the browser would be signed in again at once
    code, hdr, body, url = browse(f"https://{FQDN}/web/?logout", browser,
                                  headers={"Referer": f"https://{FQDN}/web/", "Sec-Fetch-Site": "same-origin"})
    who = signed_in(browser)
    action, found = login_page(browser)
    check(KC_SIGN_OUT, code == 200 and not who and action,
          f"{code} {urllib.parse.urlsplit(url).path}, session of {who or 'nobody'}, then: {found}")

    # pam_gromox in gromox-keycloak must be of the same build as gromox-core
    versions = [dexec(c, "rpm", "-q", "--qf", "%{VERSION}-%{RELEASE}", "gromox") for c in (CORE, "gromox-keycloak")]
    check(KC_VERSION, all(v.returncode == 0 for v in versions) and versions[0].stdout == versions[1].stdout,
          " / ".join((v.stdout + v.stderr).strip()[:80] for v in versions))

# ── 14. mail clients sign in with the mailbox password, nothing else ──
# runs last: with the bundled Keycloak a user has signed in through it by now
def challenges(hdr):
    """Authentication schemes an answer offers, lower case."""
    schemes = []
    for value in hdr.get_all("WWW-Authenticate") or []:
        # commas outside quotes; a part without "name=" begins a challenge
        for part in re.split(r',(?=(?:[^"]*"[^"]*")*[^"]*$)', value):
            m = re.match(r'\s*([^\s=,"]+)(\s*=)?', part)
            if m and not m.group(2):
                schemes.append(m.group(1).lower())
    return schemes

MAPI = {"Content-Type": "application/mapi-http", "X-RequestType": "PING",
        "X-RequestId": "{%s}:1" % uuid.uuid4(), "X-ClientInfo": "{%s}:1" % uuid.uuid4()}
SOAP = {"Content-Type": "text/xml; charset=utf-8"}
for what, method, target, headers, data in (
        ("Outlook MAPI/HTTP mailbox", "POST", f"/mapi/emsmdb/?MailboxId={USER}", MAPI, b""),
        ("Outlook MAPI/HTTP address book", "POST", f"/mapi/nspi/?MailboxId={USER}", MAPI, b""),
        ("Outlook RPC over HTTP", "RPC_IN_DATA", f"/rpc/rpcproxy.dll?{FQDN}:6001", {}, None),
        ("EWS", "POST", "/EWS/Exchange.asmx", SOAP, b""),
        ("Autodiscover", "POST", "/Autodiscover/Autodiscover.xml", SOAP, b""),
        ("offline address book", "GET", "/OAB/oab.xml", {}, None),
        ("ActiveSync", "OPTIONS", "/Microsoft-Server-ActiveSync", {}, None),
        ("DAV", "PROPFIND", "/dav/", {"Depth": "0"}, None)):
    code, hdr, body = request(target, method, data, headers)
    check(f"{what} asks for Basic authentication and offers nothing else", code == 401 and set(challenges(hdr)) == {"basic"},
          f"{method} {target} -> {code} {hdr.get_all('WWW-Authenticate') or 'without WWW-Authenticate'}")

def imap_capabilities(port, starttls):
    """What the IMAP server announces: when the connection opens, and again after STARTTLS."""
    m = imaplib.IMAP4(HOST, port, timeout=30) if starttls else imaplib.IMAP4_SSL(HOST, port, ssl_context=ctx, timeout=30)
    seen = [m.capabilities]
    if starttls:
        m.starttls(ctx)
        seen.append(m.capabilities)
    m.logout()
    return seen

def pop3_capabilities(port, starttls):
    """What the POP3 server announces: when the connection opens, and again after STLS."""
    p = poplib.POP3(HOST, port, timeout=30) if starttls else poplib.POP3_SSL(HOST, port, context=ctx, timeout=30)
    seen = [p.capa()]
    if starttls:
        p.stls(ctx)
        seen.append(p.capa())
    p.quit()
    return [[" ".join([k, *v]) for k, v in c.items()] for c in seen]

for what, capabilities, port, starttls in (("IMAP (143)", imap_capabilities, IMAP_PORT, True), ("IMAPS (993)", imap_capabilities, IMAPS_PORT, False),
                                           ("POP3 (110)", pop3_capabilities, POP3_PORT, True), ("POP3S (995)", pop3_capabilities, POP3S_PORT, False)):
    name = f"{what} offers no sign-in with a token" + (", before and after STARTTLS" if starttls else "")
    try:
        seen = capabilities(port, starttls)
        # AUTH=XOAUTH2, AUTH=OAUTHBEARER (IMAP), SASL ... XOAUTH2 (POP3)
        bad = sorted({c for caps in seen for c in caps if "OAUTH" in c.upper()})
        auth = sorted({c for caps in seen for c in caps if "AUTH" in c.upper() or "SASL" in c.upper()})
        check(name, not bad and len(seen) == 1 + starttls, ", ".join(bad or auth) or "no sign-in mechanism announced")
    except Exception as e:
        check(name, False, str(e))

# options that offer mail clients a token sign-in or change what they must send
TOKEN_OPTIONS = "http_auth_outlook|oauth2_[a-z0-9_]*|oidc_[a-z0-9_]*|imap_auth_oidc|zcore_auth_oidc|http_auth_basic|http_auth_spnego|http_enforce_auth"
r = dexec(CORE, "sh", "-c", "cd /etc/gromox || exit 3; "
          f"grep -rIioE '^[[:space:]]*({TOKEN_OPTIONS})[[:space:]]*=' .; echo \"files: $(find . -type f | wc -l)\"")
lines = r.stdout.splitlines()
last = lines[-1] if lines else ""
check("gromox configuration sets no option for a token sign-in of mail clients",
      r.returncode == 0 and re.fullmatch(r"files:\s*[1-9]\d*", last) and len(lines) == 1, ", ".join(lines)[:300] or r.stderr.strip()[:200])
r = dexec(CORE, "sh", "-c", "ls -d /etc/gromox/gromox.cfg /etc/gromox/oidc_bridge.json /etc/gromox/http/oidc_bridge.json 2>/dev/null")
check("gromox has no oidc_bridge.json", r.stdout.split() == ["/etc/gromox/gromox.cfg"], " ".join(r.stdout.split()) or r.stderr.strip()[:200])
# unset or "legacy" is the sign-in with the mailbox password
r = dexec(CORE, "cat", "/etc/grommunio-sync/grommunio-sync.conf.php")
modes = re.findall(r"""^\s*define\s*\(\s*['"]OIDC_AUTH_MODE['"]\s*,\s*['"]?([^'")]*)""", r.stdout, re.M | re.I)
check("grommunio Sync signs in with the mailbox password (OIDC_AUTH_MODE)",
      r.returncode == 0 and "<?php" in r.stdout and all(m_.strip().lower() == "legacy" for m_ in modes),
      f"OIDC_AUTH_MODE: {', '.join(modes) or 'not set'}" if r.returncode == 0 else r.stderr.strip()[:200])

# the addresses a token sign-in of Outlook would use
code0, hdr0, page0 = request(f"/e2e-{uuid.uuid4().hex[:12]}/")
for target in ("/adfs/", "/adfs/.well-known/openid-configuration", "/oidc/", "/common/v2.0/.well-known/openid-configuration"):
    code, hdr, body = request(target)
    check(f"GET {target} -> 404, as for an address that does not exist", code == 404 and (code, body) == (code0, page0),
          f"{code}, {len(body)} bytes; an address that does not exist: {code0}, {len(page0)} bytes")

failed = [n for n, ok, _ in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} checks passed" + (f", {len(xfailed)} expected failures (XFAIL)" if xfailed else "")
      + (f", {len(skipped)} skipped (SKIP)" if skipped else ""))
if failed:
    print("FAILED:", *failed, sep="\n  - ")
sys.exit(1 if failed else 0)
