#!/bin/bash
# Settings of the sign-in through Keycloak, evaluated in one place: sourced by
# the start scripts of gromox-core and gromox-keycloak, so that both act on the
# same values. Nothing here runs another program or reads a file.
#   keycloak_settings [MODE]   MODE: instead of ENABLE_KEYCLOAK, same values
# applies the defaults, checks the values and exports KEYCLOAK_MODE (off,
# external, bundled, invalid) and the other KEYCLOAK_* values. Status 1:
# invalid, one "ERROR: ..." line per problem on standard error. Never exits,
# changes no shell option: under "set -e" call it as "keycloak_settings || ...".

# the passwords var.env ships as defaults; they are public knowledge
keycloak_default_password() {
  case "$1" in
    'Grommunio123!'|admin|grommunio|sfaedre3r32re23|Lu3s3WmFxXghtLwJnuqN) return 0 ;;
  esac
  return 1
}

keycloak_host_name() {
  local LC_ALL=C
  [ "${#1}" -le 253 ] &&
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?([.][A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

keycloak_settings() {
  # byte-wise patterns and ASCII-only case conversion, whatever the locale
  local LC_ALL=C
  local enable="${1-${ENABLE_KEYCLOAK:-}}"
  local mode="" rc=0 url="${KEYCLOAK_URL:-}" realm="${KEYCLOAK_REALM:-}" client="${KEYCLOAK_CLIENT_ID:-}"
  local secret="${KEYCLOAK_CLIENT_SECRET:-}" host="${KEYCLOAK_HOST:-}" origin=""
  local console=false admin_user="${KEYCLOAK_ADMIN_USER:-}" admin_url=""
  local scheme authority path adm pass off chars aname aport
  # lengths count characters, not the bytes that continue a UTF-8 character
  local cont=$'[\x80-\xbf]'

  case "${enable}" in
    ""|false) mode=off ;;
    true)     mode=external ;;
    bundled)  mode=bundled ;;
    *)
      echo "ERROR: ENABLE_KEYCLOAK must be false, true or bundled, not '${enable//[[:cntrl:]]/?}'" >&2
      rc=1 ;;
  esac

  # ── a Keycloak server operated elsewhere ──────────────────────────
  # nothing is asked of URL, realm and client but what a request needs
  if [ "${mode}" = "external" ]; then
    while [ "${url%/}" != "${url}" ]; do url="${url%/}"; done
    if [ -z "${url}" ]; then
      echo "ERROR: KEYCLOAK_URL is not set (ENABLE_KEYCLOAK=true needs the URL of the Keycloak server)" >&2
      rc=1
    elif [[ ! "${url}" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#]+(/[^?#]*)?$ ]] || [[ "${url}" =~ [[:space:][:cntrl:]] ]]; then
      echo "ERROR: KEYCLOAK_URL is not a URL like https://sso.example.com/ (no query, no blanks)" >&2
      rc=1
    else
      url="${url}/"
    fi
    if [ -z "${realm}" ]; then
      echo "ERROR: KEYCLOAK_REALM is not set (ENABLE_KEYCLOAK=true needs the realm of the Keycloak server)" >&2
      rc=1
    elif [[ "${realm}" =~ [/?#[:cntrl:]] ]]; then
      echo "ERROR: KEYCLOAK_REALM must not contain a slash, a question mark, a hash sign or control characters" >&2
      rc=1
    fi
    if [ -z "${client}" ]; then
      echo "ERROR: KEYCLOAK_CLIENT_ID is not set (ENABLE_KEYCLOAK=true needs the client of grommunio Web)" >&2
      rc=1
    elif [[ "${client}" =~ [[:cntrl:]] ]]; then
      echo "ERROR: KEYCLOAK_CLIENT_ID must not contain control characters" >&2
      rc=1
    fi
    # an empty secret is the setting of a public client, which has none
    if [[ "${secret}" =~ [[:cntrl:]] ]]; then
      echo "ERROR: KEYCLOAK_CLIENT_SECRET must not contain control characters" >&2
      rc=1
    fi
    if keycloak_host_name "${FQDN:-}"; then origin="https://${FQDN,,}"; fi
  fi

  # ── the Keycloak container of this project ────────────────────────
  # strict checks, because the realm is created from these values
  if [ "${mode}" = "bundled" ]; then
    # served by the web server of gromox-core: https://<name>/auth/, no port
    if [ -z "${url}" ] && [ -n "${FQDN:-}" ]; then url="https://${FQDN}/auth/"; fi
    if [ -z "${url}" ]; then
      echo "ERROR: FQDN is not set (KEYCLOAK_URL defaults to https://<FQDN>/auth/)" >&2
      rc=1
    elif [ -z "${KEYCLOAK_URL:-}" ] && ! keycloak_host_name "${FQDN:-}"; then
      # the URL was built from FQDN: name the variable that was set
      echo "ERROR: FQDN is not a host name (KEYCLOAK_URL defaults to https://<FQDN>/auth/)" >&2
      rc=1
    elif [[ ! "${url}" =~ ^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]*)([^?#]*)$ ]]; then
      echo "ERROR: KEYCLOAK_URL is not a URL like https://mail.example.com/auth/" >&2
      rc=1
    else
      scheme="${BASH_REMATCH[1],,}"
      authority="${BASH_REMATCH[2]}"
      path="${BASH_REMATCH[3]}"
      while [ "${path%/}" != "${path}" ]; do path="${path%/}"; done
      if [ "${scheme}" != "https" ]; then
        echo "ERROR: KEYCLOAK_URL must begin with https:// (ENABLE_KEYCLOAK=bundled)" >&2
        rc=1
      elif [[ "${authority}" =~ ^[^:@]*:[0-9]*$ ]]; then
        echo "ERROR: KEYCLOAK_URL must not name a port (ENABLE_KEYCLOAK=bundled: Keycloak is published on port 443 of the mail system)" >&2
        rc=1
      elif ! keycloak_host_name "${authority}"; then
        echo "ERROR: KEYCLOAK_URL: the name after https:// is not a host name (letters, digits, dots and hyphens)" >&2
        rc=1
      elif [ "${path}" != "/auth" ]; then
        echo "ERROR: KEYCLOAK_URL must be https://<name>/auth/ (ENABLE_KEYCLOAK=bundled: Keycloak serves the path /auth only)" >&2
        rc=1
      else
        origin="https://${authority,,}"
        url="${origin}/auth/"
      fi
    fi

    realm="${realm:-grommunio}"
    if [[ ! "${realm}" =~ ^[A-Za-z0-9_-]{1,36}$ ]]; then
      echo "ERROR: KEYCLOAK_REALM may hold letters, digits, underscores and hyphens only, 36 at most (ENABLE_KEYCLOAK=bundled)" >&2
      rc=1
    elif [ "${realm,,}" = "master" ]; then
      echo "ERROR: KEYCLOAK_REALM must not be master: that realm administers the Keycloak server itself" >&2
      rc=1
    fi

    client="${client:-grommunio}"
    if [[ ! "${client}" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "ERROR: KEYCLOAK_CLIENT_ID may hold letters, digits, dots, underscores and hyphens only (ENABLE_KEYCLOAK=bundled)" >&2
      rc=1
    else
      case "${client,,}" in
        account|account-console|admin-cli|broker|realm-management|security-admin-console)
          echo "ERROR: KEYCLOAK_CLIENT_ID '${client}' is the name of a client that Keycloak creates in every realm; choose another one" >&2
          rc=1 ;;
      esac
    fi

    if [ -z "${secret}" ]; then
      echo "ERROR: KEYCLOAK_CLIENT_SECRET is not set (ENABLE_KEYCLOAK=bundled needs one of at least 32 characters, for example from: openssl rand -hex 32)" >&2
      rc=1
    elif [[ "${secret}" =~ [[:cntrl:]] ]]; then
      echo "ERROR: KEYCLOAK_CLIENT_SECRET must not contain control characters" >&2
      rc=1
    elif [[ "${secret}" == *[+%]* ]]; then
      # grommunio Web sends the secret as it is; Keycloak decodes it: a plus
      # sign arrives as a blank, a percent sign begins an escape
      echo "ERROR: KEYCLOAK_CLIENT_SECRET must not contain a plus sign or a percent sign: Keycloak does not take them as written from grommunio Web (for example: openssl rand -hex 32)" >&2
      rc=1
    else
      chars="${secret//${cont}/}"
      if [ "${#chars}" -lt 32 ]; then
        echo "ERROR: KEYCLOAK_CLIENT_SECRET is shorter than 32 characters (for example: openssl rand -hex 32)" >&2
        rc=1
      fi
    fi

    host="${host:-gromox-keycloak}"
    if ! keycloak_host_name "${host}"; then
      echo "ERROR: KEYCLOAK_HOST is not a host name (letters, digits, dots and hyphens)" >&2
      rc=1
    fi

    # Administration console: whoever signs in there can sign in as every user
    # of the mail system. Published only with a long password of its own;
    # anything else leaves it off: an ERROR line, the status stays 0.
    admin_user="${admin_user:-admin}"
    off="the Keycloak administration console stays off"
    case "${KEYCLOAK_ADMIN_CONSOLE:-false}" in
      false) ;;
      true)
        console=true
        pass="${KEYCLOAK_ADMIN_PASS:-}"
        chars="${pass//${cont}/}"
        if [[ ! "${admin_user}" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]{2,63}$ ]]; then
          echo "ERROR: KEYCLOAK_ADMIN_USER must be 3 to 64 letters, digits, dots, underscores, hyphens or at signs; ${off}" >&2
          console=false
        fi
        if [ -z "${pass}" ]; then
          echo "ERROR: KEYCLOAK_ADMIN_CONSOLE=true needs KEYCLOAK_ADMIN_PASS (at least 16 characters); ${off}" >&2
          console=false
        elif [[ "${pass}" =~ [[:cntrl:]] ]]; then
          echo "ERROR: KEYCLOAK_ADMIN_PASS must not contain control characters; ${off}" >&2
          console=false
        elif [ "${#chars}" -lt 16 ]; then
          echo "ERROR: KEYCLOAK_ADMIN_PASS is shorter than 16 characters; ${off}" >&2
          console=false
        elif keycloak_default_password "${pass}"; then
          echo "ERROR: KEYCLOAK_ADMIN_PASS is a default value from var.env; ${off}" >&2
          console=false
        fi
        # where a browser reaches the admin port (the default of gromox-core)
        adm="${ADMIN_URL:-}"
        if [ -z "${adm}" ] && [ -n "${FQDN:-}" ]; then adm="https://${FQDN}:8443"; fi
        while [ "${adm%/}" != "${adm}" ]; do adm="${adm%/}"; done
        aname=""; aport=""
        if [[ "${adm}" =~ ^[Hh][Tt][Tt][Pp][Ss]://([A-Za-z0-9.-]+)(:([0-9]{1,5}))?$ ]]; then
          aname="${BASH_REMATCH[1]}"
          # base 10 whatever the leading zeros
          aport="${BASH_REMATCH[3]:+$((10#${BASH_REMATCH[3]}))}"
        fi
        if keycloak_host_name "${aname}" &&
           { [ -z "${aport}" ] || { [ "${aport}" -ge 1 ] && [ "${aport}" -le 65535 ]; }; }; then
          admin_url="https://${aname,,}"
          if [ -n "${aport}" ] && [ "${aport}" != "443" ]; then
            admin_url="${admin_url}:${aport}"
          fi
          admin_url="${admin_url}/auth"
        else
          echo "ERROR: ADMIN_URL must be https://<name>[:<port>] for the Keycloak administration console; ${off}" >&2
          console=false
        fi
        if [ "${console}" != "true" ]; then admin_url=""; fi
        ;;
      *)
        echo "ERROR: KEYCLOAK_ADMIN_CONSOLE must be true or false; ${off}" >&2 ;;
    esac
  fi

  if [ "${rc}" -ne 0 ]; then
    mode=invalid
    origin=""
    console=false
    admin_url=""
  fi
  export KEYCLOAK_MODE="${mode}"
  export KEYCLOAK_ORIGIN="${origin}"
  export KEYCLOAK_ADMIN_CONSOLE="${console}"
  export KEYCLOAK_ADMIN_URL="${admin_url}"
  # KEYCLOAK_URL ends in exactly one slash, KEYCLOAK_ADMIN_URL in none
  if [ "${mode}" = "external" ] || [ "${mode}" = "bundled" ]; then
    export KEYCLOAK_URL="${url}"
    export KEYCLOAK_REALM="${realm}"
    export KEYCLOAK_CLIENT_ID="${client}"
  fi
  if [ "${mode}" = "bundled" ]; then
    export KEYCLOAK_HOST="${host}"
    export KEYCLOAK_ADMIN_USER="${admin_user}"
  fi
  return "${rc}"
}
