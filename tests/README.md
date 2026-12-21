# Functional test

`e2e.py` exercises a running deployment from the docker host: service status,
redirects, admin API (login, domain and user creation, dashboard), IMAP and
SMTP with authentication, inbound mail, delivery, archive copies and the
result of the archive schema upgrade, Files (external user backend, upload, no
pending database upgrade), Office, Chat (API and the scripts of the web
client) and the search index. Every run also checks what mail clients are
offered to sign in with: Outlook (MAPI/HTTP, RPC over HTTP), EWS,
Autodiscover, the offline address book, ActiveSync and CalDAV/CardDAV ask for
the mailbox password with Basic authentication and for nothing else, IMAP and
POP3 announce no OAuth mechanism, and no option of gromox or grommunio Sync
for a sign-in with a token is set, with the sign-in through Keycloak switched
on or off. For this the test also connects to POP3 (ports 110 and 995,
`E2E_POP3_PORT` and `E2E_POP3S_PORT`).

It creates the domain `DOMAIN` with the users `alice@` and `bob@` and sends
test mails, so run it only against a test deployment:

```bash
FQDN=mail.example.test DOMAIN=example.test ADMIN_PASS=... python3 tests/e2e.py
```

`FQDN` must resolve to the docker host for the machine running the test (an
`/etc/hosts` entry is enough). TLS certificates are not verified. See the
docstring in `e2e.py` for all variables.

Pass `ENABLE_KEYCLOAK` as it is set in `var.local.env` (and `KEYCLOAK_REALM`,
if you set it): for a deployment with the bundled Keycloak, put
`ENABLE_KEYCLOAK=bundled` in front of `python3` in the command above. The
Keycloak container of this project is then tested as well: its health check,
the discovery document at `https://FQDN/auth/` (it names the public address
as issuer, and every address in it lies below that one), the paths below
`/auth/` that must not be public,
however they are written and including the published addresses without
their last slash, a sign-in to grommunio Web through the login page of
Keycloak as `alice@` after one wrong password, that grommunio Web takes no
password itself, that its sign-in service for tokens gives no session to a
string that is no token and leaves gromox-zcore running, the sign-out, and
that gromox-core and gromox-keycloak hold the same gromox package (this
check fails for two images of different builds). These checks wait up to
three minutes for Keycloak and for the
switch-over of grommunio Web, which takes about a minute after gromox-core
has started. The exec target of the Keycloak container can be set with
`E2E_TARGET_gromox_keycloak`, like those of the other containers.

A check reported as `SKIP` does not apply to the run; the line names the
reason, and the last line counts them. Without `ENABLE_KEYCLOAK=bundled` the
checks of the Keycloak container are skipped. A Keycloak server that is
operated elsewhere (`ENABLE_KEYCLOAK=true`) is not tested.

A check reported as `XFAIL` cannot pass with the packages in the tested images
and is not counted as a failure; the line names the reason. The checks that
headers supplied by the sender (`X-Envelope-To`, `X-Piler-Envelope-To`,
`Recipient`) add no recipient to the archived mail need a grommunio-archive
package that knows the `envelope_headers_anywhere` option.
