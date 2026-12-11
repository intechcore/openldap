#!/bin/bash
# NOTE: no `pipefail` here on purpose. Many checks are `ldapsearch ... | grep -q`,
# and `grep -q` exits on first match, which makes ldapsearch take SIGPIPE (141).
# With pipefail that would mark the pipeline failed even though the match was
# found — a size-of-output race. Without it, the pipeline status is grep's.
set -eu

# Tests for the openldap image.
# Structural checks (image, binaries, healthcheck) + end-to-end LDAP tests
# (anonymous/admin/readonly binds, bootstrap data, custom schema, TLS).
#
# Usage: ./tests/integration/test-integration.sh [IMAGE_NAME:TAG]
# Requires: docker compose. All ldap* commands run inside the container.

IMAGE="${1:-openldap:2.6.13}"
IMAGE_NAME="${IMAGE%%:*}"
IMAGE_TAG="${IMAGE##*:}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONTAINER="openldap-integration-test"

BASE="dc=example,dc=test"
ADMIN_DN="cn=admin,${BASE}"
ADMIN_PW="adminpw"
CONFIG_PW="configpw"
RO_DN="cn=readonly,${BASE}"
RO_PW="ropw"
RPW_DN="cn=readpw,${BASE}"      # second readonly account that may read userPassword
RPW_PW="readpwpw"
USER_PW="Secret123"   # shared fixture password (see fixtures/bootstrap/21-people.ldif)
LDAPI="ldapi://%2Frun%2Fslapd%2Fldapi"

PASS=0
FAIL=0
TOTAL=101

# Standalone containers spun up by the configuration-variant tests.
# Opt-in coverage mode, used by tests/coverage.sh: COVERAGE_DIR is a host
# directory, mounted at /cov, where the coverage image writes its kcov data.
COVERAGE_DIR="${COVERAGE_DIR:-}"
COV_ARGS=()
if [[ -n "$COVERAGE_DIR" ]]; then
    export COVERAGE_DIR
    export COMPOSE_FILE="$SCRIPT_DIR/docker-compose.yml:$SCRIPT_DIR/docker-compose.coverage.yml"
    COV_ARGS=(-v "$COVERAGE_DIR:/cov")
fi

# docker run for a container that starts through the entrypoint.
drun() {
    docker run "${COV_ARGS[@]+"${COV_ARGS[@]}"}" "$@"
    return $?
}

# Removes containers. In coverage mode, stop them first: kcov writes its data
# when the traced process exits, and a SIGKILL loses it. kcov (PID 1) also
# waits for the cert watcher, which holds its trace pipe, so signal every
# process but PID 1 first.
rmc() {
    local c
    if [[ -n "$COVERAGE_DIR" ]]; then
        for c in "$@"; do
            docker exec "$c" sh -c 'kill -TERM -1' >/dev/null 2>&1 || true
        done
        docker stop "$@" >/dev/null 2>&1 || true
    fi
    docker rm -f "$@" >/dev/null 2>&1 || true
    return 0
}

EXTRA_CONTAINERS="openldap-notls openldap-domain openldap-basedn openldap-mtls openldap-cca openldap-loctz openldap-nolb openldap-nouniq openldap-argon2 openldap-bis openldap-bksrc openldap-cipher openldap-misc openldap-pwexp openldap-tlsfiles openldap-uniqattr openldap-svcboot openldap-svcrun openldap-svcbad openldap-svcretry openldap-pwdhist"
cleanup() {
    echo ""
    echo "--- Cleanup ---"
    cd "$SCRIPT_DIR"
    IMAGE_NAME="$IMAGE_NAME" IMAGE_TAG="$IMAGE_TAG" docker compose down -v 2>/dev/null || true
    # shellcheck disable=SC2086
    rmc $EXTRA_CONTAINERS
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

# ldapsearch/ldapadd inside the container over the local socket
dsearch() { docker exec "$CONTAINER" ldapsearch "$@"; }

wait_for_ldap() {
    local timeout="${1:-60}"
    # Gate on an authenticated read of the base entry: this only succeeds once
    # the final foreground slapd is up AND the mdb backend has loaded the data,
    # so the tests never race the bootstrap → final-slapd handover.
    for _ in $(seq 1 "$timeout"); do
        if docker exec "$CONTAINER" ldapsearch -x -H "$LDAPI" \
                -D "$ADMIN_DN" -w "$ADMIN_PW" -b "$BASE" -s base o 2>/dev/null \
                | grep -qi "^o: "; then
            return 0
        fi
        sleep 1
    done
    echo "  LDAP did not become ready within ${timeout}s"
    docker compose -f "$SCRIPT_DIR/docker-compose.yml" logs 2>&1 | tail -30 | sed 's/^/    /'
    return 1
}

echo "=== Tests for $IMAGE ==="
echo ""

# ── Structural checks ───────────────────────────────────────────────────────

echo "[1/$TOTAL] Image exists"
if docker image inspect "$IMAGE" > /dev/null 2>&1; then
    pass "Image $IMAGE found"
else
    fail "Image $IMAGE not found — build it first"
    echo ""; echo "=== Results: $PASS passed, $FAIL failed ==="; exit 1
fi

echo "[2/$TOTAL] slapd present and is OpenLDAP 2.6.x"
SLAPD_VER=$(docker run --rm --entrypoint "" "$IMAGE" sh -c 'slapd -VV 2>&1' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
if [[ -n "$SLAPD_VER" ]] && echo "$SLAPD_VER" | grep -q '^2\.6\.'; then
    pass "slapd $SLAPD_VER"
else
    fail "unexpected slapd version: '${SLAPD_VER:-none}'"
fi

echo "[3/$TOTAL] LDAP client tools present"
if docker run --rm --entrypoint "" "$IMAGE" sh -c 'ldapsearch -VV' > /dev/null 2>&1; then
    pass "ldapsearch is installed"
else
    fail "ldapsearch not found"
fi

echo "[4/$TOTAL] HEALTHCHECK instruction present"
HC=$(docker inspect --format='{{.Config.Healthcheck}}' "$IMAGE" 2>/dev/null || echo "")
if [[ -n "$HC" ]] && [[ "$HC" != "<nil>" ]]; then
    pass "HEALTHCHECK is defined"
else
    fail "HEALTHCHECK not found in image"
fi

# .github/scripts/runtime-package-updates.sh runs in the image. A stub
# apt-get stands in for the network, so the output is known.
check_packages() {
    docker run --rm --user 0 --entrypoint "" \
        -v "$SCRIPT_DIR/../../.github/scripts:/scripts:ro" \
        -v "$SCRIPT_DIR/fixtures/apt:/stub:ro" \
        -e PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        "$@" "$IMAGE" /scripts/runtime-package-updates.sh
}

echo "[99/$TOTAL] Rebuild check watches the Debian packages of slapd"
PKG_ERR=$(mktemp)
if OUT=$(check_packages -e APT_PLAN=plan-none 2>"$PKG_ERR"); then
    WATCHED=" $(sed -n 's/^Packages of the running server: //p' "$PKG_ERR") "
    MISSING=""
    for pkg in libc6 libssl3t64 libsasl2-2 libltdl7; do
        [[ "$WATCHED" == *" $pkg "* ]] || MISSING="$MISSING $pkg"
    done
    EXTRA=$(echo "$WATCHED" | tr ' ' '\n' | grep -E '^(symas-|openssl$)' | paste -sd' ' - || true)
    if [[ -z "$MISSING" && -z "$EXTRA" && -z "$OUT" ]]; then
        pass "watches the libraries of slapd and its modules, reports nothing without updates"
    else
        fail "missing:${MISSING:- none}, extra: ${EXTRA:-none}, output: ${OUT:-none}"
    fi
else
    fail "the check failed: $(cat "$PKG_ERR")"
fi
rm -f "$PKG_ERR"

echo "[100/$TOTAL] Rebuild check reports only upgrades of watched packages"
OUT=$(check_packages -e APT_PLAN=plan-updates 2>/dev/null || echo "exit $?")
if [[ "$OUT" = "libssl3t64 3.5.7-1~deb13u3 -> 3.5.10-1~deb13u1" ]]; then
    pass "reports libssl3t64, skips the pinned Symas package and openssl"
else
    fail "unexpected output: $OUT"
fi

echo "[101/$TOTAL] Rebuild check fails when apt cannot update"
if check_packages -e APT_UPDATE_FAILS=1 > /dev/null 2>&1; then
    fail "a failed apt-get update looked like no updates"
else
    pass "a failed apt-get update fails the check"
fi

# ── Integration ─────────────────────────────────────────────────────────────

echo ""
echo "Starting test environment..."
cd "$SCRIPT_DIR"
IMAGE_NAME="$IMAGE_NAME" IMAGE_TAG="$IMAGE_TAG" docker compose up -d

echo "Waiting for slapd to be ready..."
if ! wait_for_ldap 120; then
    fail "slapd did not start"
    echo ""; echo "=== Results: $PASS passed, $FAIL failed ==="; exit 1
fi
echo ""

echo "[5/$TOTAL] rootDSE advertises the naming context"
if dsearch -x -H "$LDAPI" -b "" -s base namingContexts 2>/dev/null | grep -qi "namingContexts: $BASE"; then
    pass "namingContexts includes $BASE"
else
    fail "namingContexts does not include $BASE"
fi

echo "[6/$TOTAL] Base entry exists with organisation"
if dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "$BASE" -s base 2>/dev/null | grep -qi "o: Example Test Org"; then
    pass "base entry has o: Example Test Org"
else
    fail "base entry missing or wrong organisation"
fi

echo "[7/$TOTAL] Default OUs created"
OUT=$(dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "$BASE" "(objectClass=organizationalUnit)" dn 2>/dev/null || true)
if echo "$OUT" | grep -qi "ou=people,$BASE" && echo "$OUT" | grep -qi "ou=groups,$BASE"; then
    pass "ou=people and ou=groups exist"
else
    fail "default OUs missing"
fi

echo "[8/$TOTAL] Admin can read the subtree"
COUNT=$(dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "$BASE" dn 2>/dev/null | grep -c "^dn:" || true)
if [[ "${COUNT:-0}" -ge 3 ]]; then
    pass "admin search returned $COUNT entries"
else
    fail "admin search returned only ${COUNT:-0} entries"
fi

echo "[9/$TOTAL] Readonly user can bind and search"
if dsearch -x -H "$LDAPI" -D "$RO_DN" -w "$RO_PW" -b "$BASE" -s base dn >/dev/null 2>&1; then
    pass "readonly bind + search works"
else
    fail "readonly bind/search failed"
fi

echo "[10/$TOTAL] Readonly user cannot write"
if docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$RO_DN" -w "$RO_PW" >/dev/null 2>&1 <<EOF
dn: uid=intruder,ou=people,$BASE
objectClass: inetOrgPerson
cn: Intruder
sn: Intruder
uid: intruder
EOF
then
    fail "readonly user was able to write (should be denied)"
else
    pass "readonly write correctly denied"
fi

echo "[11/$TOTAL] Bootstrap data loaded"
if dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "ou=people,$BASE" "(uid=alice)" cn 2>/dev/null | grep -qi "cn: Alice Example"; then
    pass "bootstrap user uid=alice present"
else
    fail "bootstrap user uid=alice not found"
fi

echo "[12/$TOTAL] Custom schema loaded into cn=config"
if docker exec "$CONTAINER" ldapsearch -x -H "$LDAPI" -D "cn=admin,cn=config" -w "configpw" \
    -b "cn=schema,cn=config" "(cn={*}itctest)" olcAttributeTypes 2>/dev/null | grep -q "itcTestAttr"; then
    pass "custom attribute itcTestAttr present in cn=config"
else
    fail "custom schema not loaded"
fi

echo "[13/$TOTAL] Admin can add and read back a new user"
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF || true
dn: uid=bob,ou=people,$BASE
objectClass: inetOrgPerson
cn: Bob Example
sn: Example
uid: bob
EOF
if dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "ou=people,$BASE" "(uid=bob)" uid 2>/dev/null | grep -qi "uid: bob"; then
    pass "added uid=bob and read it back"
else
    fail "could not add/read uid=bob"
fi

echo "[14/$TOTAL] Wrong admin password is rejected"
if docker exec "$CONTAINER" ldapwhoami -x -H "$LDAPI" -D "$ADMIN_DN" -w "wrong-password" >/dev/null 2>&1; then
    fail "bind succeeded with wrong password"
else
    pass "bind with wrong password rejected"
fi

echo "[15/$TOTAL] TLS: StartTLS and ldaps:// work"
STARTTLS_OK=false
LDAPS_OK=false
docker exec -e LDAPTLS_REQCERT=never "$CONTAINER" \
    ldapsearch -x -ZZ -H ldap://localhost -b "" -s base >/dev/null 2>&1 && STARTTLS_OK=true
docker exec -e LDAPTLS_REQCERT=never "$CONTAINER" \
    ldapsearch -x -H ldaps://localhost -b "" -s base >/dev/null 2>&1 && LDAPS_OK=true
if $STARTTLS_OK && $LDAPS_OK; then
    pass "StartTLS (ldap://) and ldaps:// both work"
else
    fail "TLS failed (StartTLS=$STARTTLS_OK, ldaps=$LDAPS_OK)"
fi

echo "[16/$TOTAL] reload-tls hot-swaps the cert without a restart"
served_subject() {
    docker exec "$CONTAINER" sh -c \
        'echo | openssl s_client -connect 127.0.0.1:636 2>/dev/null | openssl x509 -noout -subject' 2>/dev/null
}
SUBJ_BEFORE=$(served_subject)
# Issue a fresh cert (new CN) at the paths slapd is configured to use, then ask
# the running server to re-read it — simulating a Let's Encrypt renewal.
docker exec "$CONTAINER" sh -c '
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=renewed.example.test" \
        -keyout /etc/ldap/certs/ldap.key -out /etc/ldap/certs/ldap.crt 2>/dev/null &&
    cp /etc/ldap/certs/ldap.crt /etc/ldap/certs/ca.crt &&
    chown openldap:openldap /etc/ldap/certs/ldap.crt /etc/ldap/certs/ldap.key /etc/ldap/certs/ca.crt' >/dev/null 2>&1
docker exec "$CONTAINER" reload-tls >/dev/null 2>&1 || true
SUBJ_AFTER=$(served_subject)
if echo "$SUBJ_AFTER" | grep -q "CN=renewed.example.test" && [[ "$SUBJ_BEFORE" != "$SUBJ_AFTER" ]]; then
    pass "renewed cert served after reload-tls (no restart)"
else
    fail "cert not reloaded (before='$SUBJ_BEFORE' after='$SUBJ_AFTER')"
fi

# ── Schema extension (ppolicy) + realistic data + CRUD ──────────────────────
# Helpers that run a write op from stdin inside the container.
dmodify() { docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1; }
dadd()    { docker exec -i "$CONTAINER" ldapadd    -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1; }
uwhoami() { docker exec "$CONTAINER" ldapwhoami -x -H "$LDAPI" -D "cn=$1,ou=people,$BASE" -w "$2" >/dev/null 2>&1; }

echo "[17/$TOTAL] ppolicy overlay loaded from /overlays + default policy present"
OV=$(docker exec "$CONTAINER" ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" \
        -D "cn=admin,cn=config" -w "$CONFIG_PW" -b "cn=config" "(olcOverlay=ppolicy)" dn 2>/dev/null)
POL=$(dsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=default,ou=policies,$BASE" -s base pwdLockout 2>/dev/null)
if echo "$OV" | grep -qi "olcOverlay=.*ppolicy,olcDatabase={1}mdb" && echo "$POL" | grep -qi "pwdLockout: TRUE"; then
    pass "ppolicy active on {1}mdb + default policy present"
else
    fail "ppolicy overlay or default policy missing"
fi

echo "[18/$TOTAL] realistic dataset loaded (inetOrgPerson + groupOfUniqueNames)"
NPEOPLE=$(dsearch -LLL -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "ou=people,$BASE" "(objectClass=inetOrgPerson)" dn 2>/dev/null | grep -c '^dn:')
NMEMB=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=everyone,ou=groups,$BASE" uniqueMember 2>/dev/null | grep -c '^uniqueMember:')
if [[ "${NPEOPLE:-0}" -ge 11 ]] && [[ "${NMEMB:-0}" -ge 11 ]]; then
    pass "people=$NPEOPLE, group 'everyone' members=$NMEMB"
else
    fail "dataset incomplete (people=$NPEOPLE, members=$NMEMB)"
fi

echo "[19/$TOTAL] a fixture user can bind with its password"
if uwhoami asmith "$USER_PW"; then
    pass "asmith bind works (ppolicy hashed the cleartext on add)"
else
    fail "asmith bind failed"
fi

echo "[20/$TOTAL] CRUD: add, modify, read back, delete a user"
CRUD_OK=true
dadd <<EOF || CRUD_OK=false
dn: cn=tuser,ou=people,$BASE
objectClass: inetOrgPerson
cn: tuser
sn: User
displayName: Temp User
mail: tuser@example.test
userPassword: $USER_PW
EOF
dmodify <<EOF || CRUD_OK=false
dn: cn=tuser,ou=people,$BASE
changetype: modify
replace: mail
mail: changed@example.test
EOF
dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=tuser,ou=people,$BASE" mail 2>/dev/null | grep -qi "changed@example.test" || CRUD_OK=false
docker exec "$CONTAINER" ldapdelete -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" "cn=tuser,ou=people,$BASE" >/dev/null 2>&1 || CRUD_OK=false
# A base search on the deleted DN must now fail (no such object).
docker exec "$CONTAINER" ldapsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=tuser,ou=people,$BASE" -s base dn >/dev/null 2>&1 && CRUD_OK=false
if $CRUD_OK; then pass "add/modify/read/delete cycle works"; else fail "CRUD cycle failed"; fi

echo "[21/$TOTAL] CRUD: add a member to a group"
dmodify <<EOF
dn: cn=testers,ou=groups,$BASE
changetype: modify
add: uniqueMember
uniqueMember: cn=zmuller,ou=people,$BASE
EOF
if dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=testers,ou=groups,$BASE" uniqueMember 2>/dev/null | grep -qi "cn=zmuller,"; then
    pass "uniqueMember added to cn=testers"
else
    fail "group membership update failed"
fi

echo "[22/$TOTAL] CRUD: change a user's password (ldappasswd) and bind with it"
if docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" \
        -s NewSecret456 "cn=ggreen,ou=people,$BASE" >/dev/null 2>&1 \
        && uwhoami ggreen NewSecret456 && ! uwhoami ggreen "$USER_PW"; then
    pass "password changed; new password binds, old one rejected"
else
    fail "password change/bind failed"
fi

echo "[23/$TOTAL] ppolicy: account locks after repeated bad binds"
for _ in 1 2 3; do uwhoami jkent wrong-pw || true; done
if uwhoami jkent "$USER_PW"; then
    fail "account not locked after 3 failed binds"
else
    pass "account locked after pwdMaxFailure failed binds"
fi

echo "[24/$TOTAL] ppolicy: disable/enable a user via pwdAccountLockedTime"
DISABLED=false; ENABLED=false
dmodify <<EOF
dn: cn=hhill,ou=people,$BASE
changetype: modify
replace: pwdAccountLockedTime
pwdAccountLockedTime: 20200101000000Z
EOF
uwhoami hhill "$USER_PW" || DISABLED=true
dmodify <<EOF
dn: cn=hhill,ou=people,$BASE
changetype: modify
delete: pwdAccountLockedTime
EOF
uwhoami hhill "$USER_PW" && ENABLED=true
if $DISABLED && $ENABLED; then
    pass "pwdAccountLockedTime disables then re-enables bind"
else
    fail "disable/enable failed (disabled=$DISABLED enabled=$ENABLED)"
fi

# ── Default overlays (osixia parity): memberof + refint ─────────────────────
echo "[25/$TOTAL] memberof computes reverse membership (memberOf)"
MO=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=asmith,ou=people,$BASE" memberOf 2>/dev/null)
if echo "$MO" | grep -qi "cn=developers,ou=groups,$BASE" && echo "$MO" | grep -qi "cn=everyone,ou=groups,$BASE"; then
    pass "asmith has computed memberOf (developers + everyone)"
else
    fail "memberOf not computed (got: $(echo "$MO" | grep -i memberof | tr '\n' ' '))"
fi

echo "[26/$TOTAL] refint cleans DN references when an entry is deleted"
docker exec "$CONTAINER" ldapdelete -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" "cn=ddavis,ou=people,$BASE" >/dev/null 2>&1
if dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=admins,ou=groups,$BASE" uniqueMember 2>/dev/null | grep -qi "cn=ddavis,"; then
    fail "refint did not remove the deleted user from cn=admins"
else
    pass "deleting cn=ddavis removed it from cn=admins uniqueMember"
fi

# ── osixia parity: memberOf index, ppolicy schema, TLS floor, strict ACL ────
ccfg() { docker exec "$CONTAINER" ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "cn=admin,cn=config" -w "$CONFIG_PW" "$@" 2>/dev/null; }

echo "[27/$TOTAL] memberOf is indexed on the mdb backend"
if ccfg -b "olcDatabase={1}mdb,cn=config" -s base olcDbIndex | grep -qiE '^olcDbIndex: memberOf eq'; then
    pass "olcDbIndex memberOf eq present"
else
    fail "memberOf is not indexed"
fi

echo "[28/$TOTAL] ppolicy module (schema) loaded by default"
if ccfg -b "cn=module{0},cn=config" -s base olcModuleLoad | grep -qi 'ppolicy'; then
    pass "ppolicy module loaded — pwdPolicy schema available by default"
else
    fail "ppolicy module not loaded by default"
fi

echo "[29/$TOTAL] TLS hardening: protocol floor configured + TLS 1.2 works"
PMIN=$(ccfg -b cn=config -s base olcTLSProtocolMin | sed -n 's/^olcTLSProtocolMin: //p')
T12=$(docker exec "$CONTAINER" sh -c 'echo | openssl s_client -connect 127.0.0.1:636 -tls1_2 2>/dev/null | openssl x509 -noout -subject 2>/dev/null' || true)
if [[ -n "$PMIN" ]] && [[ "$PMIN" != "0.0" ]] && [[ -n "$T12" ]]; then
    pass "olcTLSProtocolMin=$PMIN and TLS 1.2 handshake works"
else
    fail "TLS floor not enforced (min='$PMIN' tls1.2_cert='$T12')"
fi

# ── Access-control matrix ───────────────────────────────────────────────────
# Roles: admin (rootdn), readonly (non-admin service account), a regular user
# (asmith), and anonymous. Helper: count inetOrgPerson entries an identity can
# see under ou=people. "" DN = anonymous.
people_seen() {
    bind=""
    [[ -n "$1" ]] && bind="-D $1 -w $2"
    # shellcheck disable=SC2086
    docker exec "$CONTAINER" ldapsearch -LLL -x -H "$LDAPI" $bind \
        -b "ou=people,$BASE" "(objectClass=inetOrgPerson)" dn 2>/dev/null | grep -c '^dn:' || true
}
canread_pw() {
    docker exec "$CONTAINER" ldapsearch -LLL -x -H "$LDAPI" -D "$1" -w "$2" \
        -b "cn=$3,ou=people,$BASE" -s base userPassword 2>/dev/null | grep -c '^userPassword' || true
}

ADMIN_SEES=$(people_seen "$ADMIN_DN" "$ADMIN_PW")

echo "[30/$TOTAL] admin (rootdn) reads every user entry"
if [[ "${ADMIN_SEES:-0}" -ge 9 ]]; then
    pass "admin sees all $ADMIN_SEES users"
else
    fail "admin should see the whole directory (saw $ADMIN_SEES)"
fi

echo "[31/$TOTAL] readonly service account (non-admin) reads all users"
RO_SEES=$(people_seen "$RO_DN" "$RO_PW")
if [[ "${RO_SEES:-0}" = "${ADMIN_SEES:-0}" ]] && [[ "${RO_SEES:-0}" -ge 9 ]]; then
    pass "readonly sees all $RO_SEES users (same as admin)"
else
    fail "readonly should read all users (saw $RO_SEES vs admin $ADMIN_SEES)"
fi

echo "[32/$TOTAL] a regular user reads its own entry but not another's"
# With "by self read" a user can read its own entry by DN, but cannot read
# others (nor enumerate the subtree — the ou=people base is itself denied).
U_SELF=$(docker exec "$CONTAINER" ldapsearch -LLL -x -H "$LDAPI" -D "cn=asmith,ou=people,$BASE" -w "$USER_PW" -b "cn=asmith,ou=people,$BASE" -s base cn 2>/dev/null | grep -c '^cn:' || true)
U_OTHER=$(docker exec "$CONTAINER" ldapsearch -LLL -x -H "$LDAPI" -D "cn=asmith,ou=people,$BASE" -w "$USER_PW" -b "cn=bjones,ou=people,$BASE" -s base cn 2>/dev/null | grep -c '^cn:' || true)
U_ENUM=$(people_seen "cn=asmith,ou=people,$BASE" "$USER_PW")
if [[ "${U_SELF:-0}" -ge 1 ]] && [[ "${U_OTHER:-0}" -eq 0 ]] && [[ "${U_ENUM:-0}" -eq 0 ]]; then
    pass "asmith reads self ($U_SELF), not bjones ($U_OTHER), cannot enumerate ($U_ENUM)"
else
    fail "self-read-only wrong (self=$U_SELF other=$U_OTHER enum=$U_ENUM)"
fi

echo "[33/$TOTAL] anonymous reads no user entries"
ANON_SEES=$(people_seen "" "")
if [[ "${ANON_SEES:-0}" = "0" ]]; then
    pass "anonymous sees no user entries"
else
    fail "anonymous should see nothing under ou=people (saw $ANON_SEES)"
fi

echo "[34/$TOTAL] userPassword is private (admin yes; readonly/other user no)"
PW_ADMIN=$(canread_pw "$ADMIN_DN" "$ADMIN_PW" asmith)
PW_RO=$(canread_pw "$RO_DN" "$RO_PW" asmith)
PW_OTHER=$(canread_pw "cn=bjones,ou=people,$BASE" "$USER_PW" asmith)
if [[ "${PW_ADMIN:-0}" -ge 1 ]] && [[ "${PW_RO:-0}" -eq 0 ]] && [[ "${PW_OTHER:-0}" -eq 0 ]]; then
    pass "only admin can read userPassword (admin=$PW_ADMIN ro=$PW_RO other=$PW_OTHER)"
else
    fail "userPassword privacy wrong (admin=$PW_ADMIN ro=$PW_RO other=$PW_OTHER)"
fi

echo "[35/$TOTAL] a regular user may change its own password but not edit its entry"
# self can change own password (write on userPassword)
PWOK=false; ATTROK=false
docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "cn=cmiller,ou=people,$BASE" -w "$USER_PW" -s NewSecret789 >/dev/null 2>&1 \
    && uwhoami cmiller NewSecret789 && PWOK=true
# self may NOT modify other attributes of its own entry (self has read, not write)
if docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "cn=cmiller,ou=people,$BASE" -w NewSecret789 >/dev/null 2>&1 <<EOF
dn: cn=cmiller,ou=people,$BASE
changetype: modify
replace: mail
mail: hacked@example.test
EOF
then ATTROK=false; else ATTROK=true; fi
if $PWOK && $ATTROK; then
    pass "self password change allowed; self attribute edit denied"
else
    fail "self-write semantics wrong (pwChange=$PWOK attrEditDenied=$ATTROK)"
fi

echo "[36/$TOTAL] password-reading readonly account: reads hashes + all users, no write"
RPW_PWREAD=$(canread_pw "$RPW_DN" "$RPW_PW" asmith)
RPW_SEES=$(people_seen "$RPW_DN" "$RPW_PW")
RPW_WRITE=denied
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$RPW_DN" -w "$RPW_PW" >/dev/null 2>&1 <<EOF && RPW_WRITE=allowed
dn: cn=intruder2,ou=people,$BASE
objectClass: inetOrgPerson
cn: intruder2
sn: x
EOF
if [[ "${RPW_PWREAD:-0}" -ge 1 ]] && [[ "${RPW_SEES:-0}" = "${ADMIN_SEES:-0}" ]] && [[ "$RPW_WRITE" = "denied" ]]; then
    pass "readpw reads userPassword ($RPW_PWREAD) and all $RPW_SEES users, write denied"
else
    fail "readpw wrong (pwRead=$RPW_PWREAD sees=$RPW_SEES vs admin=$ADMIN_SEES write=$RPW_WRITE)"
fi

# ── Baked schema: openssh-lpk ───────────────────────────────────────────────
echo "[37/$TOTAL] openssh-lpk schema baked in (sshPublicKey usable)"
SSHKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItestonlyexamplekeyvalue000000 svc@example.test"
docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=ffoster,ou=people,$BASE
changetype: modify
add: objectClass
objectClass: ldapPublicKey
-
add: sshPublicKey
sshPublicKey: $SSHKEY
EOF
if dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=ffoster,ou=people,$BASE" -s base sshPublicKey 2>/dev/null | grep -q "ssh-ed25519"; then
    pass "added ldapPublicKey + sshPublicKey and read it back"
else
    fail "openssh-lpk schema not available (sshPublicKey could not be stored)"
fi

# ── Data-plane edge cases ───────────────────────────────────────────────────
echo "[38/$TOTAL] indexed search: substring and presence filters return matches"
SUB=$(dsearch -LLL -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "ou=people,$BASE" "(cn=a*)" dn 2>/dev/null | grep -c '^dn:' || true)
PRES=$(dsearch -LLL -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "ou=people,$BASE" "(mail=*)" dn 2>/dev/null | grep -c '^dn:' || true)
if [[ "${SUB:-0}" -ge 1 ]] && [[ "${PRES:-0}" -ge 9 ]]; then
    pass "substring (cn=a*)=$SUB, presence (mail=*)=$PRES"
else
    fail "indexed search returned too little (sub=$SUB pres=$PRES)"
fi

echo "[39/$TOTAL] ModRDN: rename a user and refint updates group references"
docker exec "$CONTAINER" ldapmodrdn -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" "cn=ijames,ou=people,$BASE" "cn=ijames2" >/dev/null 2>&1
RN_NEW=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=testers,ou=groups,$BASE" uniqueMember 2>/dev/null | grep -c 'cn=ijames2,' || true)
RN_OLD=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=testers,ou=groups,$BASE" uniqueMember 2>/dev/null | grep -c 'cn=ijames,' || true)
if [[ "${RN_NEW:-0}" -ge 1 ]] && [[ "${RN_OLD:-0}" -eq 0 ]]; then
    pass "rename propagated by refint (testers -> cn=ijames2)"
else
    fail "refint did not update references on rename (new=$RN_NEW old=$RN_OLD)"
fi

echo "[40/$TOTAL] ppolicy: password history blocks reuse"
docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "cn=bjones,ou=people,$BASE" -w "$USER_PW" -s Hist1Pass! >/dev/null 2>&1
docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "cn=bjones,ou=people,$BASE" -w Hist1Pass! -s Hist2Pass! >/dev/null 2>&1
if docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "cn=bjones,ou=people,$BASE" -w Hist2Pass! -s Hist1Pass! >/dev/null 2>&1; then
    fail "reusing a password from history was allowed"
else
    pass "reusing a password in history is rejected"
fi

echo "[41/$TOTAL] ppolicy: minimum length enforced on self password change"
if docker exec "$CONTAINER" ldappasswd -x -H "$LDAPI" -D "cn=eevans,ou=people,$BASE" -w "$USER_PW" -s short >/dev/null 2>&1; then
    fail "a password below pwdMinLength was accepted"
else
    pass "password below pwdMinLength is rejected"
fi

echo "[42/$TOTAL] binary attribute round-trip (jpegPhoto, base64)"
# Minimal valid JPEG (SOI+EOI markers) — slapd validates the jpegPhoto syntax.
BLOB="/9j/2Q=="
docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=asmith,ou=people,$BASE
changetype: modify
add: jpegPhoto
jpegPhoto:: $BLOB
EOF
GOT=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=asmith,ou=people,$BASE" jpegPhoto 2>/dev/null | sed -n 's/^jpegPhoto:: //p')
if [[ "$GOT" = "$BLOB" ]]; then
    pass "jpegPhoto stored and read back byte-identical"
else
    fail "binary round-trip mismatch (got '$GOT')"
fi

echo "[43/$TOTAL] rootDSE advertises supported features"
RD=$(docker exec "$CONTAINER" ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -b "" -s base supportedLDAPVersion supportedControl 2>/dev/null)
if echo "$RD" | grep -q "supportedLDAPVersion: 3" && echo "$RD" | grep -qi "^supportedControl:"; then
    pass "rootDSE advertises LDAPv3 and controls"
else
    fail "rootDSE missing supported* attributes"
fi

# ── Container behaviour ─────────────────────────────────────────────────────
echo "[44/$TOTAL] container HEALTHCHECK reports healthy"
HS=""
for _ in $(seq 1 30); do
    HS=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null || true)
    [[ "$HS" = "healthy" ]] && break
    sleep 2
done
if [[ "$HS" = "healthy" ]]; then
    pass "healthcheck status is healthy"
else
    fail "healthcheck not healthy (status=$HS)"
fi

echo "[45/$TOTAL] slapd runs as the non-root openldap user"
if [[ -n "$COVERAGE_DIR" ]]; then
    # kcov is PID 1 in the coverage image, so check its slapd child instead.
    P1=$(docker exec "$CONTAINER" sh -c 'exec awk "$0" /proc/[0-9]*/status' \
        '/^Name:/ {n = $2} /^State:/ {st = $2} /^Uid:/ && n == "slapd" && st != "Z" {print n; print $2; exit}' \
        2>/dev/null || true)
    P1_WHAT="the slapd child of kcov"
else
    P1=$(docker exec "$CONTAINER" sh -c 'cat /proc/1/comm; awk "/^Uid:/{print \$2}" /proc/1/status' 2>/dev/null || true)
    P1_WHAT="PID 1"
fi
if echo "$P1" | grep -qx slapd && echo "$P1" | grep -qx 999; then
    pass "$P1_WHAT is slapd running as uid 999"
else
    fail "slapd not running as non-root (got: $(echo "$P1" | tr '\n' ' '))"
fi

echo "[46/$TOTAL] slapcat produces a complete LDIF backup"
# The admin tools default to the Symas config dir, so point -F at our slapd.d.
SC=$(docker exec "$CONTAINER" slapcat -F /etc/ldap/slapd.d -o ldif-wrap=no -b "$BASE" 2>/dev/null | grep -c '^dn:' || true)
if [[ "${SC:-0}" -ge 9 ]]; then
    pass "slapcat dumped $SC entries"
else
    fail "slapcat backup incomplete ($SC entries)"
fi

echo "[47/$TOTAL] restart: data persists and bootstrap is skipped"
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=restartmarker,ou=people,$BASE
objectClass: inetOrgPerson
cn: restartmarker
sn: marker
EOF
docker restart "$CONTAINER" >/dev/null 2>&1
RST_OK=false
for _ in $(seq 1 90); do
    docker exec "$CONTAINER" ldapsearch -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "$BASE" -s base o >/dev/null 2>&1 && { RST_OK=true; break; }
    sleep 1
done
MARK=$(docker exec "$CONTAINER" ldapsearch -LLL -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=restartmarker,ou=people,$BASE" -s base cn 2>/dev/null | grep -c '^cn:' || true)
SKIP=$(docker logs "$CONTAINER" 2>&1 | grep -c "skipping bootstrap" || true)
if $RST_OK && [[ "${MARK:-0}" -ge 1 ]] && [[ "${SKIP:-0}" -ge 1 ]]; then
    pass "data survived restart and bootstrap was skipped"
else
    fail "restart behaviour wrong (ready=$RST_OK marker=$MARK skipMsg=$SKIP)"
fi

# ── Configuration variants (standalone containers) ──────────────────────────
echo "[48/$TOTAL] non-TLS mode: ldap:// works, ldaps:// is not served"
rmc openldap-notls
drun -d --name openldap-notls -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
NT_OK=false
for _ in $(seq 1 90); do docker exec openldap-notls ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { NT_OK=true; break; }; sleep 1; done
NT_LDAP=false; NT_LDAPS=false
docker exec openldap-notls ldapsearch -x -H ldap://localhost -b "" -s base >/dev/null 2>&1 && NT_LDAP=true
docker exec openldap-notls ldapsearch -x -H ldaps://localhost -b "" -s base >/dev/null 2>&1 || NT_LDAPS=true
rmc openldap-notls
if $NT_OK && $NT_LDAP && $NT_LDAPS; then
    pass "ldap:// works and ldaps:// is absent when LDAP_TLS=false"
else
    fail "non-TLS mode wrong (ready=$NT_OK ldap=$NT_LDAP ldapsAbsent=$NT_LDAPS)"
fi

echo "[49/$TOTAL] entrypoint runs a non-slapd command (CMD override)"
CMD_OUT=$(drun --rm -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" sh -c 'echo CMD_OVERRIDE_OK' 2>/dev/null || true)
if echo "$CMD_OUT" | grep -q "CMD_OVERRIDE_OK"; then
    pass "custom command executed via the entrypoint"
else
    fail "CMD override did not run"
fi

echo "[50/$TOTAL] base DN derived from domain and overridable"
rmc openldap-domain openldap-basedn
drun -d --name openldap-domain  -e LDAP_DOMAIN=a.b.test    -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
drun -d --name openldap-basedn  -e LDAP_DOMAIN=example.test -e LDAP_BASE_DN="dc=acme,dc=internal" -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
for _ in $(seq 1 90); do docker exec openldap-domain ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && break; sleep 1; done
for _ in $(seq 1 90); do docker exec openldap-basedn ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && break; sleep 1; done
DERIVED=false; OVERRIDE=false
docker exec openldap-domain ldapsearch -LLL -x -H "$LDAPI" -b "" -s base namingContexts 2>/dev/null | grep -qi "dc=a,dc=b,dc=test" && DERIVED=true
docker exec openldap-basedn ldapsearch -LLL -x -H "$LDAPI" -b "" -s base namingContexts 2>/dev/null | grep -qi "dc=acme,dc=internal" && OVERRIDE=true
rmc openldap-domain openldap-basedn
if $DERIVED && $OVERRIDE; then
    pass "a.b.test -> dc=a,dc=b,dc=test; LDAP_BASE_DN override honoured"
else
    fail "base DN handling wrong (derived=$DERIVED override=$OVERRIDE)"
fi

# ── Overlay/ppolicy depth + TLS depth ───────────────────────────────────────
echo "[51/$TOTAL] cn=config persisted across the restart (overlays still active)"
PP_PERSIST=false; MO_PERSIST=false
ccfg -b "cn=config" "(olcOverlay=ppolicy)" dn | grep -qi ppolicy && PP_PERSIST=true
dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=asmith,ou=people,$BASE" memberOf 2>/dev/null | grep -qi "cn=developers," && MO_PERSIST=true
if $PP_PERSIST && $MO_PERSIST; then
    pass "ppolicy overlay and computed memberOf survived the restart"
else
    fail "config did not persist (ppolicy=$PP_PERSIST memberOf=$MO_PERSIST)"
fi

echo "[52/$TOTAL] ppolicy: admin unlocks a locked account"
for _ in 1 2 3; do uwhoami jkent wrong-pw || true; done
PL_LOCKED=false; PL_UNLOCKED=false
uwhoami jkent "$USER_PW" || PL_LOCKED=true
docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=jkent,ou=people,$BASE
changetype: modify
delete: pwdAccountLockedTime
EOF
uwhoami jkent "$USER_PW" && PL_UNLOCKED=true
if $PL_LOCKED && $PL_UNLOCKED; then
    pass "locked account unlocked by clearing pwdAccountLockedTime"
else
    fail "admin unlock failed (locked=$PL_LOCKED unlocked=$PL_UNLOCKED)"
fi

echo "[53/$TOTAL] deleting a group removes memberOf from its members"
GD_BEFORE=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=ggreen,ou=people,$BASE" memberOf 2>/dev/null | grep -c 'cn=developers,' || true)
docker exec "$CONTAINER" ldapdelete -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" "cn=developers,ou=groups,$BASE" >/dev/null 2>&1
GD_AFTER=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=ggreen,ou=people,$BASE" memberOf 2>/dev/null | grep -c 'cn=developers,' || true)
if [[ "${GD_BEFORE:-0}" -ge 1 ]] && [[ "${GD_AFTER:-0}" -eq 0 ]]; then
    pass "members' memberOf cleaned when the group was deleted"
else
    fail "memberOf not cleaned on group delete (before=$GD_BEFORE after=$GD_AFTER)"
fi

echo "[54/$TOTAL] removing a member from a group drops its memberOf"
MR_BEFORE=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=hhill,ou=people,$BASE" memberOf 2>/dev/null | grep -c 'cn=everyone,' || true)
docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=everyone,ou=groups,$BASE
changetype: modify
delete: uniqueMember
uniqueMember: cn=hhill,ou=people,$BASE
EOF
MR_AFTER=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=hhill,ou=people,$BASE" memberOf 2>/dev/null | grep -c 'cn=everyone,' || true)
if [[ "${MR_BEFORE:-0}" -ge 1 ]] && [[ "${MR_AFTER:-0}" -eq 0 ]]; then
    pass "memberof dropped the reverse membership on member removal"
else
    fail "memberOf not updated on member removal (before=$MR_BEFORE after=$MR_AFTER)"
fi

echo "[55/$TOTAL] ppolicy: pwdLockoutDuration auto-unlocks after the window"
docker exec -i "$CONTAINER" ldapmodify -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF
dn: cn=default,ou=policies,$BASE
changetype: modify
replace: pwdLockoutDuration
pwdLockoutDuration: 3
EOF
for _ in 1 2 3; do uwhoami ffoster wrong-pw || true; done
AU_LOCKED=false; AU_UNLOCKED=false
uwhoami ffoster "$USER_PW" || AU_LOCKED=true
sleep 4
uwhoami ffoster "$USER_PW" && AU_UNLOCKED=true
if $AU_LOCKED && $AU_UNLOCKED; then
    pass "account auto-unlocked after pwdLockoutDuration elapsed"
else
    fail "auto-unlock failed (locked=$AU_LOCKED unlocked=$AU_UNLOCKED)"
fi

# ── TLS: mounted certs, renewal reload, mutual TLS ──────────────────────────
echo "[56/$TOTAL] a mounted TLS certificate is served (not the self-signed fallback)"
MNT="$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=mounted-server" -keyout "$MNT/ldap.key" -out "$MNT/ldap.crt" 2>/dev/null
cp "$MNT/ldap.crt" "$MNT/ca.crt"
# slapd (uid 999) must traverse the mounted dir and read the files; mktemp -d is
# 0700, which blocks it on Linux (Docker Desktop on macOS masks this).
chmod 755 "$MNT"; chmod 644 "$MNT"/*
rmc openldap-mtls
drun -d --name openldap-mtls -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_TLS=true -e LDAP_TLS_VERIFY_CLIENT=never -v "$MNT:/container/certs" "$IMAGE" >/dev/null 2>&1
MC_OK=false
for _ in $(seq 1 90); do docker exec openldap-mtls ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { MC_OK=true; break; }; sleep 1; done
MC_SUBJ=$(docker exec openldap-mtls sh -c 'echo | openssl s_client -connect 127.0.0.1:636 2>/dev/null | openssl x509 -noout -subject' 2>/dev/null || true)
if $MC_OK && echo "$MC_SUBJ" | grep -q "CN=mounted-server"; then
    pass "slapd served the mounted certificate ($MC_SUBJ)"
else
    fail "mounted cert not served (ready=$MC_OK subj=$MC_SUBJ)"
fi

echo "[57/$TOTAL] reload-tls applies a renewed mounted certificate"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=mounted-renewed" -keyout "$MNT/ldap.key" -out "$MNT/ldap.crt" 2>/dev/null
cp -f "$MNT/ldap.crt" "$MNT/ca.crt"; chmod 644 "$MNT"/*
docker exec openldap-mtls reload-tls >/dev/null 2>&1 || true
MC_SUBJ2=$(docker exec openldap-mtls sh -c 'echo | openssl s_client -connect 127.0.0.1:636 2>/dev/null | openssl x509 -noout -subject' 2>/dev/null || true)
rmc openldap-mtls
rm -rf "$MNT"
if echo "$MC_SUBJ2" | grep -q "CN=mounted-renewed"; then
    pass "reload-tls served the renewed mounted cert ($MC_SUBJ2)"
else
    fail "reload-tls did not pick up the renewed mounted cert (subj=$MC_SUBJ2)"
fi

echo "[58/$TOTAL] mutual TLS: LDAP_TLS_VERIFY_CLIENT=demand requires a client cert"
MT="$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Test CA" -keyout "$MT/ca.key" -out "$MT/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" -keyout "$MT/ldap.key" -out "$MT/srv.csr" 2>/dev/null
openssl x509 -req -in "$MT/srv.csr" -CA "$MT/ca.crt" -CAkey "$MT/ca.key" -CAcreateserial -days 2 -out "$MT/ldap.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=client" -keyout "$MT/client.key" -out "$MT/cli.csr" 2>/dev/null
openssl x509 -req -in "$MT/cli.csr" -CA "$MT/ca.crt" -CAkey "$MT/ca.key" -CAcreateserial -days 2 -out "$MT/client.crt" 2>/dev/null
chmod 755 "$MT"; chmod 644 "$MT"/*
rmc openldap-cca
drun -d --name openldap-cca -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_TLS=true -e LDAP_TLS_VERIFY_CLIENT=demand -v "$MT:/container/certs" "$IMAGE" >/dev/null 2>&1
CC_OK=false
for _ in $(seq 1 90); do docker exec openldap-cca ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { CC_OK=true; break; }; sleep 1; done
CC_NOCERT=false; CC_WITHCERT=false
docker exec -e LDAPTLS_REQCERT=allow openldap-cca \
    ldapsearch -x -H ldaps://localhost -b "" -s base >/dev/null 2>&1 || CC_NOCERT=true
docker exec -e LDAPTLS_REQCERT=allow -e LDAPTLS_CERT=/container/certs/client.crt -e LDAPTLS_KEY=/container/certs/client.key openldap-cca \
    ldapsearch -x -H ldaps://localhost -b "" -s base >/dev/null 2>&1 && CC_WITHCERT=true
rmc openldap-cca
rm -rf "$MT"
if $CC_OK && $CC_NOCERT && $CC_WITHCERT; then
    pass "ldaps rejected without a client cert, accepted with a valid one"
else
    fail "mutual TLS wrong (ready=$CC_OK noCertRejected=$CC_NOCERT withCert=$CC_WITHCERT)"
fi

# ── Locale & timezone ───────────────────────────────────────────────────────
echo "[59/$TOTAL] default locale is UTF-8"
LANG_VAL=$(docker exec "$CONTAINER" sh -c 'printf %s "$LANG"' 2>/dev/null)
CHARMAP=$(docker exec "$CONTAINER" locale charmap 2>/dev/null)
if [[ "$CHARMAP" = "UTF-8" ]] && echo "$LANG_VAL" | grep -qi 'UTF-8'; then
    pass "LANG=$LANG_VAL, charmap=$CHARMAP"
else
    fail "default locale is not UTF-8 (LANG=$LANG_VAL charmap=$CHARMAP)"
fi

echo "[60/$TOTAL] TZ sets the timezone and a non-default locale is generated"
rmc openldap-loctz
drun -d --name openldap-loctz -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e TZ=Europe/Berlin -e LANG=en_US.UTF-8 "$IMAGE" >/dev/null 2>&1
LT_OK=false
for _ in $(seq 1 90); do docker exec openldap-loctz ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { LT_OK=true; break; }; sleep 1; done
LT_TZ=$(docker exec openldap-loctz cat /etc/timezone 2>/dev/null)
LT_ZONE=$(docker exec openldap-loctz date +%Z 2>/dev/null)
LT_LOC=$(docker exec openldap-loctz sh -c 'locale -a 2>/dev/null | grep -ic "^en_US.utf8$"' 2>/dev/null || true)
rmc openldap-loctz
if $LT_OK && [[ "$LT_TZ" = "Europe/Berlin" ]] && echo "$LT_ZONE" | grep -qE 'CES?T' && [[ "${LT_LOC:-0}" -ge 1 ]]; then
    pass "TZ=Europe/Berlin (zone $LT_ZONE) and en_US.UTF-8 generated"
else
    fail "locale/TZ wrong (ready=$LT_OK tz=$LT_TZ zone=$LT_ZONE en_US=$LT_LOC)"
fi

# ── lastbind overlay ────────────────────────────────────────────────────────
echo "[61/$TOTAL] lastbind overlay records authTimestamp on a successful bind"
dadd <<EOF
dn: cn=lbuser,ou=people,$BASE
objectClass: inetOrgPerson
cn: lbuser
sn: User
userPassword: $USER_PW
EOF
LB_BEFORE=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=lbuser,ou=people,$BASE" -s base authTimestamp 2>/dev/null | grep -c '^authTimestamp:' || true)
uwhoami lbuser "$USER_PW"
LB_AFTER=$(dsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" -b "cn=lbuser,ou=people,$BASE" -s base authTimestamp 2>/dev/null | grep -c '^authTimestamp:' || true)
if [[ "${LB_BEFORE:-0}" -eq 0 ]] && [[ "${LB_AFTER:-0}" -ge 1 ]]; then
    pass "authTimestamp absent before, recorded after bind"
else
    fail "lastbind did not record authTimestamp (before=$LB_BEFORE after=$LB_AFTER)"
fi

echo "[62/$TOTAL] lastbind disabled (default): authTimestamp is NOT written"
rmc openldap-nolb
drun -d --name openldap-nolb -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
NLB_OK=false
for _ in $(seq 1 90); do docker exec openldap-nolb ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { NLB_OK=true; break; }; sleep 1; done
docker exec -i openldap-nolb ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF
dn: cn=nlb,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: nlb
sn: x
userPassword: Secret123
EOF
docker exec openldap-nolb ldapwhoami -x -H "$LDAPI" -D "cn=nlb,ou=people,dc=example,dc=test" -w Secret123 >/dev/null 2>&1
NLB_TS=$(docker exec openldap-nolb ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin -b "cn=nlb,ou=people,dc=example,dc=test" -s base authTimestamp 2>/dev/null | grep -c '^authTimestamp:' || true)
rmc openldap-nolb
if $NLB_OK && [[ "${NLB_TS:-1}" -eq 0 ]]; then
    pass "no authTimestamp written when LDAP_LASTBIND is unset"
else
    fail "authTimestamp written despite lastbind disabled (ready=$NLB_OK ts=$NLB_TS)"
fi

# ── unique overlay ──────────────────────────────────────────────────────────
echo "[63/$TOTAL] unique overlay rejects a duplicate mail, allows a unique one"
# asmith already has mail asmith@example.test (fixture) — a duplicate must fail.
DUP_REJECTED=false; UNIQ_OK=false
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF || DUP_REJECTED=true
dn: cn=dupmail,ou=people,$BASE
objectClass: inetOrgPerson
cn: dupmail
sn: x
mail: asmith@example.test
EOF
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF && UNIQ_OK=true
dn: cn=uniqmail,ou=people,$BASE
objectClass: inetOrgPerson
cn: uniqmail
sn: x
mail: uniqmail@example.test
EOF
if $DUP_REJECTED && $UNIQ_OK; then
    pass "duplicate mail rejected, unique mail accepted"
else
    fail "unique enforcement wrong (dupRejected=$DUP_REJECTED uniqueAccepted=$UNIQ_OK)"
fi

echo "[64/$TOTAL] unique disabled (default): a duplicate mail is allowed"
rmc openldap-nouniq
drun -d --name openldap-nouniq -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
NU_OK=false
for _ in $(seq 1 90); do docker exec openldap-nouniq ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { NU_OK=true; break; }; sleep 1; done
docker exec -i openldap-nouniq ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF
dn: cn=a,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: a
sn: x
mail: same@example.test
EOF
NU_DUP=false
docker exec -i openldap-nouniq ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF && NU_DUP=true
dn: cn=b,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: b
sn: x
mail: same@example.test
EOF
rmc openldap-nouniq
if $NU_OK && $NU_DUP; then
    pass "duplicate mail accepted when LDAP_UNIQUE is unset"
else
    fail "unexpected enforcement with unique disabled (ready=$NU_OK dupAccepted=$NU_DUP)"
fi

# ── password hashing scheme ─────────────────────────────────────────────────
echo "[65/$TOTAL] LDAP_PASSWORD_HASH applies the chosen scheme (argon2)"
rmc openldap-argon2
drun -d --name openldap-argon2 -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin -e LDAP_PASSWORD_HASH='{ARGON2}' "$IMAGE" >/dev/null 2>&1
AR_OK=false
for _ in $(seq 1 90); do docker exec openldap-argon2 ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { AR_OK=true; break; }; sleep 1; done
docker exec -i openldap-argon2 ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF
dn: cn=ar,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: ar
sn: x
EOF
docker exec openldap-argon2 ldappasswd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin -s ArgonPass123 "cn=ar,ou=people,dc=example,dc=test" >/dev/null 2>&1
AR_HASH=$(docker exec openldap-argon2 ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin -b "cn=ar,ou=people,dc=example,dc=test" userPassword 2>/dev/null | sed -n 's/^userPassword:: //p' | base64 -d 2>/dev/null || true)
AR_BIND=false
docker exec openldap-argon2 ldapwhoami -x -H "$LDAPI" -D "cn=ar,ou=people,dc=example,dc=test" -w ArgonPass123 >/dev/null 2>&1 && AR_BIND=true
rmc openldap-argon2
if $AR_OK && echo "$AR_HASH" | grep -q '{ARGON2}' && $AR_BIND; then
    pass "password stored as {ARGON2} and binds"
else
    fail "argon2 scheme not applied (ready=$AR_OK hash='$(echo "$AR_HASH" | cut -c1-12)' bind=$AR_BIND)"
fi

# ── rfc2307bis schema ───────────────────────────────────────────────────────
echo "[66/$TOTAL] LDAP_RFC2307BIS allows unified POSIX user + group entries"
rmc openldap-bis
drun -d --name openldap-bis -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin -e LDAP_RFC2307BIS=true "$IMAGE" >/dev/null 2>&1
BIS_OK=false
for _ in $(seq 1 90); do docker exec openldap-bis ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { BIS_OK=true; break; }; sleep 1; done
BIS_USER=false; BIS_GROUP=false
docker exec -i openldap-bis ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF && BIS_USER=true
dn: cn=puser,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
objectClass: posixAccount
cn: puser
sn: x
uid: puser
uidNumber: 10001
gidNumber: 10001
homeDirectory: /home/puser
EOF
docker exec -i openldap-bis ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF && BIS_GROUP=true
dn: cn=pgroup,ou=groups,dc=example,dc=test
objectClass: groupOfUniqueNames
objectClass: posixGroup
cn: pgroup
gidNumber: 10001
uniqueMember: cn=puser,ou=people,dc=example,dc=test
memberUid: puser
EOF
rmc openldap-bis
if $BIS_OK && $BIS_USER && $BIS_GROUP; then
    pass "unified inetOrgPerson+posixAccount and groupOfUniqueNames+posixGroup accepted"
else
    fail "rfc2307bis unified entries failed (ready=$BIS_OK user=$BIS_USER group=$BIS_GROUP)"
fi

echo "[67/$TOTAL] default nis: a unified group is rejected (posixGroup is STRUCTURAL)"
NIS_REJECTED=false
docker exec -i "$CONTAINER" ldapadd -x -H "$LDAPI" -D "$ADMIN_DN" -w "$ADMIN_PW" >/dev/null 2>&1 <<EOF || NIS_REJECTED=true
dn: cn=posixg,ou=groups,$BASE
objectClass: groupOfUniqueNames
objectClass: posixGroup
cn: posixg
gidNumber: 10002
uniqueMember: cn=asmith,ou=people,$BASE
EOF
if $NIS_REJECTED; then
    pass "groupOfUniqueNames+posixGroup rejected under nis (structural-class chain)"
else
    fail "nis unexpectedly accepted a two-structural-class group"
fi

# ── Backup/restore, TLS cipher, bind & policy edge cases ────────────────────
echo "[68/$TOTAL] slapcat backup round-trips through an offline slapadd restore"
rmc openldap-bksrc
drun -d --name openldap-bksrc -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_MEMBEROF=false -e LDAP_REFINT=false "$IMAGE" >/dev/null 2>&1
BK_OK=false
for _ in $(seq 1 90); do docker exec openldap-bksrc ldapsearch -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin -b "dc=example,dc=test" -s base o >/dev/null 2>&1 && { BK_OK=true; break; }; sleep 1; done
docker exec -i openldap-bksrc ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF
dn: cn=a,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: a
sn: x

dn: cn=b,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: b
sn: y
EOF
BK_DUMP="$(mktemp)"
docker exec openldap-bksrc slapcat -F /etc/ldap/slapd.d -b "dc=example,dc=test" 2>/dev/null > "$BK_DUMP"
BK_SRC=$(grep -c '^dn:' "$BK_DUMP" || true)
BK_RESTORED=$(docker run --rm -v "$BK_DUMP:/dump.ldif:ro" --entrypoint "" "$IMAGE" sh -c '
    SB=/opt/symas/etc/openldap/schema
    printf "include %s/core.schema\ninclude %s/cosine.schema\ninclude %s/inetorgperson.schema\ninclude %s/nis.schema\nmodulepath /opt/symas/lib/openldap\nmoduleload back_mdb\ndatabase mdb\nsuffix \"dc=example,dc=test\"\ndirectory /tmp/db\n" "$SB" "$SB" "$SB" "$SB" > /tmp/s.conf
    mkdir -p /tmp/cfg /tmp/db
    slaptest -f /tmp/s.conf -F /tmp/cfg >/dev/null 2>&1
    slapadd -F /tmp/cfg -b "dc=example,dc=test" -l /dump.ldif >/dev/null 2>&1
    slapcat -F /tmp/cfg -b "dc=example,dc=test" 2>/dev/null | grep -c "^dn:"
' 2>/dev/null || true)
rmc openldap-bksrc
rm -f "$BK_DUMP"
if $BK_OK && [[ "${BK_SRC:-0}" -ge 5 ]] && [[ "${BK_RESTORED:-0}" = "${BK_SRC:-0}" ]]; then
    pass "slapadd restored all $BK_RESTORED entries from the slapcat dump"
else
    fail "backup round-trip mismatch (src=$BK_SRC restored=$BK_RESTORED)"
fi

echo "[69/$TOTAL] LDAP_TLS_CIPHER_SUITE is applied and TLS still works"
rmc openldap-cipher
drun -d --name openldap-cipher -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_TLS=true -e LDAP_TLS_VERIFY_CLIENT=never -e LDAP_TLS_CIPHER_SUITE='HIGH:!aNULL:!MD5:!RC4' "$IMAGE" >/dev/null 2>&1
CS_OK=false
for _ in $(seq 1 90); do docker exec openldap-cipher ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { CS_OK=true; break; }; sleep 1; done
CS_VAL=$(docker exec openldap-cipher ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D cn=admin,cn=config -w admin -b cn=config -s base olcTLSCipherSuite 2>/dev/null | sed -n 's/^olcTLSCipherSuite: //p')
CS_TLS=$(docker exec openldap-cipher sh -c 'echo | openssl s_client -connect 127.0.0.1:636 2>/dev/null | openssl x509 -noout -subject 2>/dev/null' || true)
rmc openldap-cipher
if $CS_OK && [[ "$CS_VAL" = 'HIGH:!aNULL:!MD5:!RC4' ]] && [[ -n "$CS_TLS" ]]; then
    pass "olcTLSCipherSuite honoured and ldaps:// negotiates"
else
    fail "cipher suite not applied (set='$CS_VAL' tls='$CS_TLS')"
fi

echo "[70/$TOTAL] unauthenticated bind (DN + empty password) is rejected"
if docker exec "$CONTAINER" ldapwhoami -x -H "$LDAPI" -D "cn=asmith,ou=people,$BASE" -w "" >/dev/null 2>&1; then
    fail "an unauthenticated bind succeeded"
else
    pass "DN + empty password is refused (no unauthenticated bind)"
fi

echo "[71/$TOTAL] reload-tls is a safe no-op on a non-TLS server"
rmc openldap-misc
drun -d --name openldap-misc -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin "$IMAGE" >/dev/null 2>&1
MI_OK=false
for _ in $(seq 1 90); do docker exec openldap-misc ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { MI_OK=true; break; }; sleep 1; done
if $MI_OK && docker exec openldap-misc reload-tls 2>&1 | grep -qi 'not configured'; then
    pass "reload-tls reports TLS not configured and exits cleanly"
else
    fail "reload-tls did not no-op on a non-TLS server (ready=$MI_OK)"
fi

echo "[72/$TOTAL] LDAP_CONFIG_PASSWORD defaults to the admin password"
if docker exec openldap-misc ldapwhoami -x -H "$LDAPI" -D "cn=admin,cn=config" -w admin >/dev/null 2>&1; then
    pass "cn=admin,cn=config binds with the admin password when no config password is set"
else
    fail "config rootdn did not accept the admin password as default"
fi
rmc openldap-misc

echo "[73/$TOTAL] ppolicy: a password past pwdMaxAge (grace 0) is expired"
PWX_OV="$(mktemp -d)"; PWX_BS="$(mktemp -d)"
cat > "$PWX_OV/10-ppolicy.ldif" <<EOF
dn: olcOverlay=ppolicy,olcDatabase={1}mdb,cn=config
changetype: add
objectClass: olcOverlayConfig
objectClass: olcPPolicyConfig
olcOverlay: ppolicy
olcPPolicyDefault: cn=default,ou=policies,dc=example,dc=test
olcPPolicyHashCleartext: TRUE
EOF
cat > "$PWX_BS/20-policy.ldif" <<EOF
dn: ou=policies,dc=example,dc=test
objectClass: organizationalUnit
ou: policies

dn: cn=default,ou=policies,dc=example,dc=test
objectClass: device
objectClass: pwdPolicy
cn: default
pwdAttribute: userPassword
pwdMaxAge: 2
pwdGraceAuthNLimit: 0

dn: cn=exp,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: exp
sn: x
userPassword: Secret123
EOF
chmod 755 "$PWX_OV" "$PWX_BS"; chmod 644 "$PWX_OV"/* "$PWX_BS"/*
rmc openldap-pwexp
drun -d --name openldap-pwexp -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -v "$PWX_OV:/overlays:ro" -v "$PWX_BS:/bootstrap:ro" "$IMAGE" >/dev/null 2>&1
PX_OK=false
for _ in $(seq 1 90); do docker exec openldap-pwexp ldapsearch -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin -b "dc=example,dc=test" -s base o >/dev/null 2>&1 && { PX_OK=true; break; }; sleep 1; done
PX_FRESH=false; PX_EXPIRED=false
docker exec openldap-pwexp ldapwhoami -x -H "$LDAPI" -D "cn=exp,ou=people,dc=example,dc=test" -w Secret123 >/dev/null 2>&1 && PX_FRESH=true
sleep 4
docker exec openldap-pwexp ldapwhoami -x -H "$LDAPI" -D "cn=exp,ou=people,dc=example,dc=test" -w Secret123 >/dev/null 2>&1 || PX_EXPIRED=true
rmc openldap-pwexp
rm -rf "$PWX_OV" "$PWX_BS"
if $PX_OK && $PX_FRESH && $PX_EXPIRED; then
    pass "bind works fresh, then is refused once the password expires"
else
    fail "pwdMaxAge expiry wrong (ready=$PX_OK fresh=$PX_FRESH expired=$PX_EXPIRED)"
fi

# ── TLS file names, protocol floor, cert watcher ───────────────────────────
echo "[74/$TOTAL] custom TLS file names and DH params are used"
TF="$(mktemp -d)"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=named-files" \
    -keyout "$TF/server.key" -out "$TF/server.pem" 2>/dev/null
cp "$TF/server.pem" "$TF/chain.pem"
# The OpenSSL of the image knows the RFC 7919 groups, the host one may not.
docker run --rm --entrypoint "" "$IMAGE" \
    openssl genpkey -genparam -algorithm DH -pkeyopt group:ffdhe2048 > "$TF/dh.pem" 2>/dev/null
chmod 755 "$TF"; chmod 644 "$TF"/*
rmc openldap-tlsfiles
drun -d --name openldap-tlsfiles -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_TLS=true -e LDAP_TLS_VERIFY_CLIENT=never \
    -e LDAP_TLS_CRT_FILENAME=server.pem -e LDAP_TLS_KEY_FILENAME=server.key \
    -e LDAP_TLS_CA_CRT_FILENAME=chain.pem -e LDAP_TLS_DH_PARAM_FILENAME=dh.pem \
    -e LDAP_TLS_PROTOCOL_MIN=3.4 -e LDAP_TLS_WATCH=true -e LDAP_TLS_WATCH_INTERVAL=2 \
    -v "$TF:/container/certs" "$IMAGE" >/dev/null 2>&1
TF_OK=false
for _ in $(seq 1 90); do docker exec openldap-tlsfiles ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { TF_OK=true; break; }; sleep 1; done
tf_subject() {
    docker exec openldap-tlsfiles sh -c 'echo | openssl s_client -connect 127.0.0.1:636 2>/dev/null | openssl x509 -noout -subject' 2>/dev/null || true
    return 0
}
TF_CFG=$(docker exec openldap-tlsfiles ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D cn=admin,cn=config -w admin \
    -b cn=config -s base olcTLSCertificateFile olcTLSCertificateKeyFile olcTLSCACertificateFile \
    olcTLSDHParamFile olcTLSProtocolMin 2>/dev/null || true)
TF_SUBJ=$(tf_subject)
if $TF_OK && echo "$TF_SUBJ" | grep -q "CN=named-files" \
        && echo "$TF_CFG" | grep -qx "olcTLSCertificateFile: /container/certs/server.pem" \
        && echo "$TF_CFG" | grep -qx "olcTLSCertificateKeyFile: /container/certs/server.key" \
        && echo "$TF_CFG" | grep -qx "olcTLSCACertificateFile: /container/certs/chain.pem" \
        && echo "$TF_CFG" | grep -qx "olcTLSDHParamFile: /container/certs/dh.pem"; then
    pass "server.pem, server.key, chain.pem and dh.pem configured and served"
else
    fail "custom TLS file names not applied (ready=$TF_OK subj='$TF_SUBJ' cfg='$(echo "$TF_CFG" | tr '\n' ' ')')"
fi

echo "[75/$TOTAL] LDAP_TLS_PROTOCOL_MIN=3.4 refuses TLS 1.2 and accepts TLS 1.3"
TF_T12=$(docker exec openldap-tlsfiles sh -c 'echo | openssl s_client -connect 127.0.0.1:636 -tls1_2 2>/dev/null | openssl x509 -noout -subject 2>/dev/null' || true)
TF_T13=$(docker exec openldap-tlsfiles sh -c 'echo | openssl s_client -connect 127.0.0.1:636 -tls1_3 2>/dev/null | openssl x509 -noout -subject 2>/dev/null' || true)
if echo "$TF_CFG" | grep -qx "olcTLSProtocolMin: 3.4" && [[ -z "$TF_T12" ]] && [[ -n "$TF_T13" ]]; then
    pass "olcTLSProtocolMin=3.4, TLS 1.2 refused, TLS 1.3 works"
else
    fail "TLS floor 3.4 wrong (tls1.2='$TF_T12' tls1.3='$TF_T13')"
fi

echo "[76/$TOTAL] LDAP_TLS_WATCH reloads a renewed certificate on its own"
# Write the new pair next to the old one. Move the key first and the
# certificate last, since the watcher polls the certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=watched-renewal" \
    -keyout "$TF/new.key" -out "$TF/new.pem" 2>/dev/null
chmod 644 "$TF/new.key" "$TF/new.pem"
mv -f "$TF/new.key" "$TF/server.key"
mv -f "$TF/new.pem" "$TF/server.pem"
TF_RENEWED=false
for _ in $(seq 1 30); do
    tf_subject | grep -q "CN=watched-renewal" && { TF_RENEWED=true; break; }
    sleep 1
done
TF_LOG=$(docker logs openldap-tlsfiles 2>&1 | grep -c "TLS certificate change detected" || true)
rmc openldap-tlsfiles
rm -rf "$TF"
if $TF_RENEWED && [[ "${TF_LOG:-0}" -ge 1 ]]; then
    pass "the watcher saw the renewal and slapd serves the new cert"
else
    fail "cert watcher did not reload (renewed=$TF_RENEWED logged=$TF_LOG)"
fi

echo "[77/$TOTAL] LDAP_UNIQUE_ATTRIBUTES replaces the default attribute list"
rmc openldap-uniqattr
drun -d --name openldap-uniqattr -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_UNIQUE=true -e LDAP_UNIQUE_ATTRIBUTES=employeeNumber "$IMAGE" >/dev/null 2>&1
UA_OK=false
for _ in $(seq 1 90); do docker exec openldap-uniqattr ldapsearch -x -H "$LDAPI" -b "" -s base >/dev/null 2>&1 && { UA_OK=true; break; }; sleep 1; done
ua_add() {
    local cn="$1" mail="$2" number="$3"
    docker exec -i openldap-uniqattr ldapadd -x -H "$LDAPI" -D "cn=admin,dc=example,dc=test" -w admin >/dev/null 2>&1 <<EOF
dn: cn=$cn,ou=people,dc=example,dc=test
objectClass: inetOrgPerson
cn: $cn
sn: x
mail: $mail
employeeNumber: $number
EOF
    return $?
}
UA_FIRST=false; UA_DUP_NUM=false; UA_DUP_MAIL=false
ua_add ua1 same@example.test 1001 && UA_FIRST=true
ua_add ua2 other@example.test 1001 || UA_DUP_NUM=true
ua_add ua3 same@example.test 1003 && UA_DUP_MAIL=true
rmc openldap-uniqattr
if $UA_OK && $UA_FIRST && $UA_DUP_NUM && $UA_DUP_MAIL; then
    pass "duplicate employeeNumber rejected, duplicate mail accepted"
else
    fail "unique attribute list wrong (ready=$UA_OK first=$UA_FIRST dupNumRejected=$UA_DUP_NUM dupMailAccepted=$UA_DUP_MAIL)"
fi

echo "[78/$TOTAL] The Let's Encrypt deploy hook publishes the key first and the certificate last"
# The hook runs as root, as in the certbot container, into a tmpfs, where the
# owner it sets holds on every Docker host. A wrapper around mv logs
# each file it moves into place: the watcher polls the certificate, so the key
# has to be in place before it, and each file has to appear whole, by a rename.
DH=$(mktemp -d)
mkdir -p "$DH/live/example.test" "$DH/bin" "$DH/log"
for f in fullchain chain privkey; do echo "$f content" > "$DH/live/example.test/$f.pem"; done
cat > "$DH/bin/mv" <<'MV'
#!/bin/sh
for a; do last=$a; done
basename "$last" >> /log/mv.log
exec /bin/mv "$@"
MV
chmod 755 "$DH/bin/mv"
DH_STAT=$(docker run --rm --user 0 --entrypoint sh \
    -v "$DH/live:/live:ro" --tmpfs /certs -v "$DH/bin:/fakebin:ro" -v "$DH/log:/log" \
    -v "$SCRIPT_DIR/../../examples/letsencrypt/deploy-hook.sh:/deploy-hook.sh:ro" \
    -e RENEWED_LINEAGE=/live/example.test -e PATH="/fakebin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "$IMAGE" -c 'sh /deploy-hook.sh >/dev/null && cd /certs && stat -c "%n %a %u:%g" fullchain.pem chain.pem privkey.pem && ls -A | tr "\n" " " && cat privkey.pem' 2>&1 || true)
DH_ORDER=$({ tr '\n' ' ' < "$DH/log/mv.log"; } 2>/dev/null || true)
rm -rf "$DH"
if [[ "$DH_ORDER" == "privkey.pem chain.pem fullchain.pem " ]] \
    && echo "$DH_STAT" | grep -qx "privkey.pem 640 0:999" \
    && echo "$DH_STAT" | grep -qx "fullchain.pem 644 0:0" \
    && echo "$DH_STAT" | grep -qx "chain.pem 644 0:0" \
    && echo "$DH_STAT" | grep -q "^chain.pem fullchain.pem privkey.pem privkey content$"; then
    pass "key, chain, certificate renamed into place in that order, with their permissions"
else
    fail "deploy hook publishing wrong (order='$DH_ORDER' result='$(echo "$DH_STAT" | tr '\n' '|')')"
fi

# ── Service account with scoped write access (LDAP_SERVICE_USER) ────────────
# Own containers: the checks change passwords, locks and group members.
SV_BASE="dc=example,dc=test"
SV_ADMIN="cn=admin,${SV_BASE}"
SV_DN="cn=svc,${SV_BASE}"
SV_PW="svcpw"
SV_PEOPLE="ou=people,${SV_BASE}"
SV_GROUP="cn=testers,ou=groups,${SV_BASE}"
SV_ENV=(-e LDAP_SERVICE_USER=true -e LDAP_SERVICE_USER_USERNAME=svc -e "LDAP_SERVICE_USER_PASSWORD=$SV_PW"
    -e LDAP_SERVICE_USER_SUBTREE=ou=people
    -e "LDAP_SERVICE_USER_MANAGE_ATTRS=userPassword pwdAccountLockedTime"
    -e LDAP_SERVICE_USER_WRITE_ATTRS=preferredLanguage
    -e "LDAP_SERVICE_USER_GROUPS=cn=testers,ou=groups")

# Starts a container with the fixture data, extra docker args in "$@".
sv_start() {
    local name="$1"; shift
    rmc "$name"
    drun -d --name "$name" -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
        -e LDAP_CONFIG_PASSWORD=config -e LDAP_READONLY_USER=true -e LDAP_READONLY_USER_PASSWORD=ropw \
        -v "$SCRIPT_DIR/fixtures/overlays:/overlays:ro" -v "$SCRIPT_DIR/fixtures/bootstrap:/bootstrap:ro" \
        "$@" "$IMAGE" >/dev/null 2>&1
    for _ in $(seq 1 90); do
        docker exec "$name" ldapsearch -x -H "$LDAPI" -D "$SV_ADMIN" -w admin -b "$SV_BASE" -s base o >/dev/null 2>&1 && return 0
        sleep 1
    done
    return 1
}
# Modify as a bind DN, LDIF from stdin. Status of ldapmodify.
sv_mod() { docker exec -i "$1" ldapmodify -x -H "$LDAPI" -D "$2" -w "$3" >/dev/null 2>&1; }
sv_bind() { docker exec "$1" ldapwhoami -x -H "$LDAPI" -D "$2" -w "$3" >/dev/null 2>&1; }
sv_attr() { docker exec "$1" ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$SV_ADMIN" -w admin -b "$2" -s base "$3" 2>/dev/null | sed -n "s/^$3: //p"; }
sv_acl() { docker exec "$1" ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D cn=admin,cn=config -w config -b "olcDatabase={1}mdb,cn=config" -s base olcAccess 2>/dev/null | sed -n 's/^olcAccess: //p'; }
# The rules without their {n} index.
sv_rules() { sv_acl "$1" | sed 's/^{[0-9]*}//'; }
sv_setpw() { printf 'dn: %s\nchangetype: modify\nreplace: userPassword\nuserPassword: %s\n' "$2" "$3"; }

echo "[79/$TOTAL] service user: created on first boot, its rules in front of the default ones"
# The default rules: pwdHistory, userPassword, everything else.
SB_OK=false; sv_start openldap-svcboot "${SV_ENV[@]}" && SB_OK=true
SB_ACL=$(sv_acl openldap-svcboot)
SB_FIRST=$(echo "$SB_ACL" | head -6 | grep -c 'dn.exact="cn=svc,dc=example,dc=test"' || true)
SB_LAST=$(echo "$SB_ACL" | tail -3 | grep -c 'cn=svc' || true)
if $SB_OK && sv_bind openldap-svcboot "$SV_DN" "$SV_PW" && [[ "$SB_FIRST" == 6 && "$SB_LAST" == 0 ]] \
        && [[ $(echo "$SB_ACL" | wc -l) -eq 9 ]]; then
    pass "svc binds; 6 service rules, then the 3 default rules"
else
    fail "service user bootstrap wrong (ready=$SB_OK first=$SB_FIRST last=$SB_LAST rules='$SB_ACL')"
fi

echo "[80/$TOTAL] service user: reads all people like readonly, never a password hash"
SB_SVC_SEES=$(docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b "$SV_PEOPLE" '(objectClass=inetOrgPerson)' dn 2>/dev/null | grep -c '^dn:' || true)
SB_RO_SEES=$(docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "cn=readonly,${SV_BASE}" -w ropw -b "$SV_PEOPLE" '(objectClass=inetOrgPerson)' dn 2>/dev/null | grep -c '^dn:' || true)
SB_HASH=$(docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b "$SV_BASE" '(userPassword=*)' userPassword 2>/dev/null | grep -c '^userPassword' || true)
if [[ "$SB_SVC_SEES" -gt 0 && "$SB_SVC_SEES" == "$SB_RO_SEES" && "$SB_HASH" == 0 ]]; then
    pass "svc sees $SB_SVC_SEES people, as readonly; no hash readable"
else
    fail "service user read wrong (svc=$SB_SVC_SEES readonly=$SB_RO_SEES hashes=$SB_HASH)"
fi

echo "[81/$TOTAL] service user: resets a password like the rootdn (history and quality skipped, no pwdReset)"
SB_RESET=false; SB_HIST=false; SB_SHORT=false
sv_setpw openldap-svcboot "cn=asmith,$SV_PEOPLE" "Reset-Passw0rd-1" | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" \
    && sv_bind openldap-svcboot "cn=asmith,$SV_PEOPLE" "Reset-Passw0rd-1" && SB_RESET=true
sv_setpw openldap-svcboot "cn=bjones,$SV_PEOPLE" "Reset-Passw0rd-1" | sv_mod openldap-svcboot "$SV_ADMIN" admin
SB_SVC_ATTRS="$(sv_attr openldap-svcboot "cn=asmith,$SV_PEOPLE" pwdReset)|$(sv_attr openldap-svcboot "cn=asmith,$SV_PEOPLE" pwdHistory | wc -l | tr -d ' ')"
SB_ADM_ATTRS="$(sv_attr openldap-svcboot "cn=bjones,$SV_PEOPLE" pwdReset)|$(sv_attr openldap-svcboot "cn=bjones,$SV_PEOPLE" pwdHistory | wc -l | tr -d ' ')"
# The rootdn may set a password from the history and one that fails the quality check.
sv_setpw openldap-svcboot "cn=asmith,$SV_PEOPLE" "Reset-Passw0rd-1" | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_HIST=true
sv_setpw openldap-svcboot "cn=cmiller,$SV_PEOPLE" "short" | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_SHORT=true
# pwdHistory holds the previous hashes: the account must not read it either.
SB_SEES_HIST=$(docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b "cn=asmith,$SV_PEOPLE" -s base pwdHistory 2>/dev/null | grep -c '^pwdHistory' || true)
if $SB_RESET && $SB_HIST && $SB_SHORT && [[ "$SB_SVC_ATTRS" == "$SB_ADM_ATTRS" && "$SB_SVC_ATTRS" == "|1" && "$SB_SEES_HIST" == 0 ]]; then
    pass "reset binds; pwdReset and pwdHistory as for the rootdn ($SB_SVC_ATTRS); history and short password accepted; pwdHistory not readable"
else
    fail "service user reset wrong (reset=$SB_RESET history=$SB_HIST short=$SB_SHORT svc='$SB_SVC_ATTRS' admin='$SB_ADM_ATTRS' sees-history=$SB_SEES_HIST)"
fi

echo "[82/$TOTAL] service user: reads and clears pwdAccountLockedTime"
sv_mod openldap-svcboot "$SV_ADMIN" admin <<EOF
dn: cn=ddavis,$SV_PEOPLE
changetype: modify
replace: pwdAccountLockedTime
pwdAccountLockedTime: 20200101000000Z
EOF
SB_LOCKED=false; SB_SEES_LOCK=false; SB_UNLOCKED=false
sv_bind openldap-svcboot "cn=ddavis,$SV_PEOPLE" "$USER_PW" || SB_LOCKED=true
docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b "cn=ddavis,$SV_PEOPLE" -s base pwdAccountLockedTime 2>/dev/null \
    | grep -q '^pwdAccountLockedTime: 20200101000000Z' && SB_SEES_LOCK=true
printf 'dn: cn=ddavis,%s\nchangetype: modify\ndelete: pwdAccountLockedTime\n' "$SV_PEOPLE" | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" \
    && sv_bind openldap-svcboot "cn=ddavis,$SV_PEOPLE" "$USER_PW" && SB_UNLOCKED=true
if $SB_LOCKED && $SB_SEES_LOCK && $SB_UNLOCKED; then
    pass "locked user unlocked by svc, which also reads the lock"
else
    fail "service user unlock wrong (locked=$SB_LOCKED sees=$SB_SEES_LOCK unlocked=$SB_UNLOCKED)"
fi

echo "[83/$TOTAL] service user: writes an attribute of LDAP_SERVICE_USER_WRITE_ATTRS"
printf 'dn: cn=eevans,%s\nchangetype: modify\nreplace: preferredLanguage\npreferredLanguage: de\n' "$SV_PEOPLE" \
    | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" || true
if [[ "$(sv_attr openldap-svcboot "cn=eevans,$SV_PEOPLE" preferredLanguage)" == "de" ]]; then
    pass "preferredLanguage written"
else
    fail "service user could not write preferredLanguage"
fi

echo "[84/$TOTAL] service user: changes the members of a group in LDAP_SERVICE_USER_GROUPS"
SB_DEL=false; SB_LAST=false
printf 'dn: %s\nchangetype: modify\ndelete: uniqueMember\nuniqueMember: cn=jkent,%s\n' "$SV_GROUP" "$SV_PEOPLE" \
    | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_DEL=true
SB_MEMBEROF=$(sv_attr openldap-svcboot "cn=jkent,$SV_PEOPLE" memberOf | grep -c testers || true)
# Removing the last members needs a placeholder value, as groupOfUniqueNames requires one.
sv_mod openldap-svcboot "$SV_DN" "$SV_PW" <<EOF && SB_LAST=true
dn: $SV_GROUP
changetype: modify
add: uniqueMember
uniqueMember:
-
delete: uniqueMember
uniqueMember: cn=hhill,$SV_PEOPLE
uniqueMember: cn=ijames,$SV_PEOPLE
EOF
SB_LEFT=$(sv_attr openldap-svcboot "$SV_GROUP" uniqueMember | grep -c . || true)
if $SB_DEL && $SB_LAST && [[ "$SB_MEMBEROF" == 0 && "$SB_LEFT" == 0 ]]; then
    pass "member removed (memberOf follows), last members replaced by the placeholder"
else
    fail "service user group change wrong (del=$SB_DEL last=$SB_LAST memberOf=$SB_MEMBEROF left=$SB_LEFT)"
fi

echo "[85/$TOTAL] service user: everything else is denied"
SB_DENIED=""
printf 'dn: cn=ffoster,%s\nchangetype: modify\nreplace: mail\nmail: x@example.test\n' "$SV_PEOPLE" \
    | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_DENIED="$SB_DENIED mail"
printf 'dn: cn=admins,ou=groups,%s\nchangetype: modify\ndelete: uniqueMember\nuniqueMember: cn=bjones,%s\n' "$SV_BASE" "$SV_PEOPLE" \
    | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_DENIED="$SB_DENIED other-group"
sv_setpw openldap-svcboot "cn=readonly,$SV_BASE" "Strong-Passw0rd-9" | sv_mod openldap-svcboot "$SV_DN" "$SV_PW" && SB_DENIED="$SB_DENIED outside-subtree"
printf 'dn: cn=new,%s\nobjectClass: inetOrgPerson\ncn: new\nsn: new\n' "$SV_PEOPLE" \
    | docker exec -i openldap-svcboot ldapadd -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" >/dev/null 2>&1 && SB_DENIED="$SB_DENIED add"
docker exec openldap-svcboot ldapdelete -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" "cn=zmuller,$SV_PEOPLE" >/dev/null 2>&1 && SB_DENIED="$SB_DENIED delete"
docker exec openldap-svcboot ldapmodrdn -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" "cn=zmuller,$SV_PEOPLE" cn=zm >/dev/null 2>&1 && SB_DENIED="$SB_DENIED rename"
docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b cn=config -s base olcAccess 2>/dev/null \
    | grep -q olcAccess && SB_DENIED="$SB_DENIED cn=config"
if [[ -z "$SB_DENIED" ]]; then
    pass "mail, another group, an entry outside the subtree, add, delete, rename and cn=config denied"
else
    fail "service user was allowed:$SB_DENIED"
fi

echo "[86/$TOTAL] service user: the other clients keep their access"
SB_OTHERS=""
docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "cn=readonly,${SV_BASE}" -w ropw -b "$SV_PEOPLE" "(cn=ggreen)" dn 2>/dev/null \
    | grep -q "^dn: cn=ggreen" || SB_OTHERS="$SB_OTHERS readonly-read"
printf 'dn: cn=ggreen,%s\nchangetype: modify\nreplace: preferredLanguage\npreferredLanguage: fr\n' "$SV_PEOPLE" \
    | sv_mod openldap-svcboot "cn=readonly,${SV_BASE}" ropw && SB_OTHERS="$SB_OTHERS readonly-write"
sv_setpw openldap-svcboot "cn=ggreen,$SV_PEOPLE" "Own-Passw0rd-7" | sv_mod openldap-svcboot "cn=ggreen,$SV_PEOPLE" "$USER_PW" \
    && sv_bind openldap-svcboot "cn=ggreen,$SV_PEOPLE" "Own-Passw0rd-7" || SB_OTHERS="$SB_OTHERS self-password"
docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -D "cn=ggreen,$SV_PEOPLE" -w "Own-Passw0rd-7" -b "cn=hhill,$SV_PEOPLE" -s base dn 2>/dev/null \
    | grep -q "^dn:" && SB_OTHERS="$SB_OTHERS user-reads-others"
docker exec openldap-svcboot ldapsearch -LLL -x -H "$LDAPI" -b "$SV_PEOPLE" dn 2>/dev/null | grep -q "^dn:" && SB_OTHERS="$SB_OTHERS anonymous-read"
if [[ -z "$SB_OTHERS" ]]; then
    pass "readonly reads but cannot write; users change their own password and read only themselves; anonymous reads nothing"
else
    fail "access of other clients changed:$SB_OTHERS"
fi
rmc openldap-svcboot

echo "[87/$TOTAL] ldap-service-user: adds the account to a running server, keeps its rules"
SR_OK=false; sv_start openldap-svcrun && SR_OK=true
SR_BEFORE=$(sv_acl openldap-svcrun)
SR_BEFORE_RULES=$(sv_rules openldap-svcrun)
SR_RUN=false
docker exec "${SV_ENV[@]}" -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcrun ldap-service-user >/dev/null 2>&1 && SR_RUN=true
SR_AFTER=$(sv_acl openldap-svcrun)
SR_KEPT=$(echo "$SR_AFTER" | grep -v 'cn=svc' | sed 's/^{[0-9]*}//')
SR_RESET=false
sv_setpw openldap-svcrun "cn=asmith,$SV_PEOPLE" "Run-Passw0rd-1" | sv_mod openldap-svcrun "$SV_DN" "$SV_PW" \
    && sv_bind openldap-svcrun "cn=asmith,$SV_PEOPLE" "Run-Passw0rd-1" && SR_RESET=true
if $SR_OK && $SR_RUN && $SR_RESET && [[ "$SR_KEPT" == "$SR_BEFORE_RULES" ]] \
        && [[ "$(echo "$SR_AFTER" | head -6 | grep -c 'cn=svc')" == 6 ]]; then
    pass "account and 6 rules added in front; the previous rules unchanged; svc resets a password"
else
    fail "runtime setup wrong (ready=$SR_OK run=$SR_RUN reset=$SR_RESET before='$SR_BEFORE' after='$SR_AFTER')"
fi

echo "[88/$TOTAL] ldap-service-user: a rerun changes nothing, a new setting replaces only the service rules"
SR_ACL1=$(sv_acl openldap-svcrun)
docker exec "${SV_ENV[@]}" -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcrun ldap-service-user >/dev/null 2>&1 || true
SR_ACL2=$(sv_acl openldap-svcrun)
# New password, no writable attributes.
docker exec "${SV_ENV[@]}" -e LDAP_SERVICE_USER_PASSWORD=newsvcpw -e LDAP_SERVICE_USER_WRITE_ATTRS= \
    -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcrun ldap-service-user >/dev/null 2>&1 || true
SR_ACL3=$(sv_acl openldap-svcrun)
SR_LANG=false; SR_NEWPW=false; SR_OLDPW=false
printf 'dn: cn=eevans,%s\nchangetype: modify\nreplace: preferredLanguage\npreferredLanguage: de\n' "$SV_PEOPLE" \
    | sv_mod openldap-svcrun "$SV_DN" newsvcpw || SR_LANG=true
sv_bind openldap-svcrun "$SV_DN" newsvcpw && SR_NEWPW=true
sv_bind openldap-svcrun "$SV_DN" "$SV_PW" || SR_OLDPW=true
if [[ "$SR_ACL1" == "$SR_ACL2" && "$(echo "$SR_ACL3" | wc -l)" -eq $(( $(echo "$SR_ACL2" | wc -l) - 1 )) ]] \
        && $SR_LANG && $SR_NEWPW && $SR_OLDPW; then
    pass "rerun identical; without write attributes one rule less and preferredLanguage denied; new password replaces the old"
else
    fail "rerun wrong (same=$([[ "$SR_ACL1" == "$SR_ACL2" ]] && echo y || echo n) rules=$(echo "$SR_ACL3" | wc -l) lang-denied=$SR_LANG new=$SR_NEWPW old-refused=$SR_OLDPW)"
fi

echo "[89/$TOTAL] ldap-service-user: LDAP_SERVICE_USER=false removes the rules and the account"
SR_BADADMIN=false
docker exec -e LDAP_SERVICE_USER=false -e LDAP_SERVICE_USER_USERNAME=svc -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=wrong \
    openldap-svcrun ldap-service-user >/dev/null 2>&1 || SR_BADADMIN=true
[[ "$(sv_acl openldap-svcrun)" == "$SR_ACL3" ]] || SR_BADADMIN=false
SR_REMOVED=false
docker exec -e LDAP_SERVICE_USER=false -e LDAP_SERVICE_USER_USERNAME=svc -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin \
    openldap-svcrun ldap-service-user >/dev/null 2>&1 && SR_REMOVED=true
SR_ACL4=$(sv_acl openldap-svcrun)
SR_GONE=$(docker exec openldap-svcrun ldapsearch -LLL -x -H "$LDAPI" -D "$SV_ADMIN" -w admin -b "$SV_DN" -s base dn 2>/dev/null | grep -c '^dn:' || true)
if $SR_BADADMIN && $SR_REMOVED && [[ "$SR_ACL4" == "$SR_BEFORE" && "$SR_GONE" == 0 ]]; then
    pass "a wrong admin password changes nothing; then rules back to the original, account deleted"
else
    fail "removal wrong (bad-admin-refused=$SR_BADADMIN ran=$SR_REMOVED rules='$SR_ACL4' account=$SR_GONE)"
fi

echo "[90/$TOTAL] ldap-service-user: invalid settings fail and leave the rules unchanged"
SR_ACCEPTED=""
for bad in "LDAP_SERVICE_USER_MANAGE_ATTRS=user;Password" "LDAP_SERVICE_USER_USERNAME=a,b" \
        "LDAP_SERVICE_USER_SUBTREE=ou=x\"" "LDAP_SERVICE_USER_SUBTREE=ou=équipe" "LDAP_SERVICE_USER_GROUPS=cn=a,,ou=b" "LDAP_CONFIG_PASSWORD=wrong" \
        "LDAP_ADMIN_PASSWORD=wrong"; do
    docker exec "${SV_ENV[@]}" -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin -e "$bad" \
        openldap-svcrun ldap-service-user >/dev/null 2>&1 && SR_ACCEPTED="$SR_ACCEPTED $bad"
done
if [[ -z "$SR_ACCEPTED" && "$(sv_acl openldap-svcrun)" == "$SR_BEFORE" ]]; then
    pass "bad attribute, username, subtree, non-ASCII subtree, group, config and admin password refused; rules unchanged"
else
    fail "invalid settings accepted:$SR_ACCEPTED"
fi

echo "[91/$TOTAL] ldap-service-user: never leaves the database without rules"
# Only service rules left: removing them would mean "everyone reads everything".
printf 'dn: olcDatabase={1}mdb,cn=config\nchangetype: modify\ndelete: olcAccess\n' \
    | sv_mod openldap-svcrun cn=admin,cn=config config || true
docker exec "${SV_ENV[@]}" -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcrun ldap-service-user >/dev/null 2>&1 || true
SR_ONLY=$(sv_acl openldap-svcrun | wc -l | tr -d ' ')
SR_EMPTY_REFUSED=false
docker exec -e LDAP_SERVICE_USER=false -e LDAP_SERVICE_USER_USERNAME=svc -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin \
    openldap-svcrun ldap-service-user >/dev/null 2>&1 || SR_EMPTY_REFUSED=true
SR_STILL=$(sv_acl openldap-svcrun | wc -l | tr -d ' ')
rmc openldap-svcrun
if $SR_EMPTY_REFUSED && [[ "$SR_ONLY" == 6 && "$SR_STILL" == 6 ]]; then
    pass "removal refused while the service rules are the only ones"
else
    fail "empty rule set not refused (refused=$SR_EMPTY_REFUSED before=$SR_ONLY after=$SR_STILL)"
fi

echo "[92/$TOTAL] service user: a failed first boot bootstraps again on the next start"
docker volume rm -f openldap-svc-config openldap-svc-data >/dev/null 2>&1 || true
SV_VOLS=(-v openldap-svc-config:/etc/ldap/slapd.d -v openldap-svc-data:/var/lib/ldap)
rmc openldap-svcbad
drun --name openldap-svcbad "${SV_VOLS[@]}" -e LDAP_DOMAIN=example.test -e LDAP_ADMIN_PASSWORD=admin \
    -e LDAP_SERVICE_USER=true -e "LDAP_SERVICE_USER_MANAGE_ATTRS=bad;attr" "$IMAGE" >/dev/null 2>&1 \
    && SV_BAD_RC=0 || SV_BAD_RC=$?
SV_CFG_LEFT=$(docker run --rm -v openldap-svc-config:/c --entrypoint sh "$IMAGE" -c 'ls -A /c | wc -l' 2>/dev/null | tr -d ' ')
rmc openldap-svcbad
SV_RETRY=false
sv_start openldap-svcretry "${SV_VOLS[@]}" "${SV_ENV[@]}" && sv_bind openldap-svcretry "$SV_DN" "$SV_PW" && SV_RETRY=true
if [[ "$SV_BAD_RC" != 0 && "$SV_CFG_LEFT" == 0 ]] && $SV_RETRY; then
    pass "bad setting stops the first boot and leaves no cn=config; the next start creates the account"
else
    fail "failed first boot not retryable (rc=$SV_BAD_RC config-entries=$SV_CFG_LEFT retry=$SV_RETRY)"
fi

echo "[93/$TOTAL] ldap-service-user: names in another case find the same account and attribute"
docker exec "${SV_ENV[@]}" -e LDAP_SERVICE_USER_USERNAME=SVC -e "LDAP_SERVICE_USER_MANAGE_ATTRS=UserPassword pwdAccountLockedTime" \
    -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcretry ldap-service-user >/dev/null 2>&1 || true
SV_CASE_ACL=$(sv_acl openldap-svcretry)
SV_CASE_SVC=$(echo "$SV_CASE_ACL" | grep -ci 'cn=svc,' || true)
SV_CASE_HASH=$(docker exec openldap-svcretry ldapsearch -LLL -x -H "$LDAPI" -D "$SV_DN" -w "$SV_PW" -b "$SV_PEOPLE" '(userPassword=*)' userPassword 2>/dev/null | grep -c '^userPassword' || true)
if [[ "$SV_CASE_SVC" == 6 && "$SV_CASE_HASH" == 0 ]] && echo "$SV_CASE_ACL" | grep -q 'attrs=userPassword by dn.exact="cn=SVC,dc=example,dc=test" =mw'; then
    pass "SVC replaces the 6 rules of svc; UserPassword still gets =mw, no hash readable"
else
    fail "case handling wrong (service rules=$SV_CASE_SVC hashes=$SV_CASE_HASH rules='$SV_CASE_ACL')"
fi

echo "[94/$TOTAL] ldap-service-user: a hand-written rule that also names the account stays"
SV_HAND='to dn.base="cn=testers,ou=groups,dc=example,dc=test" by dn.exact="cn=svc,dc=example,dc=test" read by dn.exact="cn=readonly,dc=example,dc=test" read by * break'
printf 'dn: olcDatabase={1}mdb,cn=config\nchangetype: modify\nadd: olcAccess\nolcAccess: {0}%s\n' "$SV_HAND" \
    | sv_mod openldap-svcretry cn=admin,cn=config config || true
docker exec "${SV_ENV[@]}" -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin openldap-svcretry ldap-service-user >/dev/null 2>&1 || true
SV_HAND_RERUN=$(sv_rules openldap-svcretry | grep -cxF "$SV_HAND" || true)
docker exec -e LDAP_SERVICE_USER=false -e LDAP_SERVICE_USER_USERNAME=svc -e LDAP_CONFIG_PASSWORD=config -e LDAP_ADMIN_PASSWORD=admin \
    openldap-svcretry ldap-service-user >/dev/null 2>&1 || true
SV_HAND_LEFT=$(sv_rules openldap-svcretry)
rmc openldap-svcretry
docker volume rm -f openldap-svc-config openldap-svc-data >/dev/null 2>&1 || true
if [[ "$SV_HAND_RERUN" == 1 && "$(echo "$SV_HAND_LEFT" | grep -cxF "$SV_HAND")" == 1 && "$(echo "$SV_HAND_LEFT" | wc -l | tr -d ' ')" == 4 ]]; then
    pass "the shared rule survives a rerun and the removal; only the service rules go"
else
    fail "hand-written rule lost (after rerun=$SV_HAND_RERUN rules='$SV_HAND_LEFT')"
fi

# ── pwdHistory is hidden (ldap-hide-pwdhistory) ─────────────────────────────
PH_USER="cn=hhill,${SV_PEOPLE}"
PH_RULE='to attrs=pwdHistory by * none'
ph_hist() { docker exec openldap-pwdhist ldapsearch -LLL -o ldif-wrap=no -x -H "$LDAPI" -D "$1" -w "$2" -b "$PH_USER" -s base pwdHistory 2>/dev/null | grep -c '^pwdHistory' || true; }
ph_run() { docker exec -e LDAP_CONFIG_PASSWORD="${1:-config}" -e LDAP_ADMIN_PASSWORD=admin openldap-pwdhist ldap-hide-pwdhistory >/dev/null 2>&1; }

echo "[95/$TOTAL] pwdHistory: hidden from every account but the rootdn, the history still applies"
PH_OK=false; sv_start openldap-pwdhist -e LDAP_READONLY_PW_USER=true -e LDAP_READONLY_PW_PASSWORD=readpwpw && PH_OK=true
sv_setpw openldap-pwdhist "$PH_USER" "Hist-Passw0rd-1" | sv_mod openldap-pwdhist "$PH_USER" "$USER_PW" || true
sv_setpw openldap-pwdhist "$PH_USER" "Hist-Passw0rd-2" | sv_mod openldap-pwdhist "$PH_USER" "Hist-Passw0rd-1" || true
PH_ADMIN=$(ph_hist "$SV_ADMIN" admin)
PH_RO=$(ph_hist "cn=readonly,${SV_BASE}" ropw)
PH_RPW=$(ph_hist "cn=readpw,${SV_BASE}" readpwpw)
PH_SELF=$(ph_hist "$PH_USER" "Hist-Passw0rd-2")
PH_REUSE_REFUSED=false
sv_setpw openldap-pwdhist "$PH_USER" "Hist-Passw0rd-1" | sv_mod openldap-pwdhist "$PH_USER" "Hist-Passw0rd-2" || PH_REUSE_REFUSED=true
if $PH_OK && $PH_REUSE_REFUSED && [[ "$PH_ADMIN" -ge 2 && "$PH_RO" == 0 && "$PH_RPW" == 0 && "$PH_SELF" == 0 ]] \
        && sv_rules openldap-pwdhist | head -1 | tr -s ' ' | grep -qxF "$PH_RULE"; then
    pass "rootdn sees $PH_ADMIN history values; readonly, readpw and the user none; a password from the history refused"
else
    fail "pwdHistory exposed or history broken (admin=$PH_ADMIN readonly=$PH_RO readpw=$PH_RPW self=$PH_SELF reuse-refused=$PH_REUSE_REFUSED)"
fi

echo "[96/$TOTAL] ldap-hide-pwdhistory: on a server bootstrapped with the rule, it changes nothing"
PH_FRESH=$(sv_rules openldap-pwdhist)
PH_FRESH_RAN=false; ph_run && PH_FRESH_RAN=true
if $PH_FRESH_RAN && [[ "$(sv_rules openldap-pwdhist)" == "$PH_FRESH" ]]; then
    pass "the first-boot rule is recognized, no duplicate"
else
    fail "duplicate or changed rules on a fresh server (rules='$(sv_rules openldap-pwdhist)')"
fi

echo "[97/$TOTAL] ldap-hide-pwdhistory: hides the history on a server with the old rules, a rerun changes nothing"
# The rules of an older image: no pwdHistory rule.
printf 'dn: olcDatabase={1}mdb,cn=config\nchangetype: modify\ndelete: olcAccess\nolcAccess: {0}\n' \
    | sv_mod openldap-pwdhist cn=admin,cn=config config || true
PH_OLD_RULES=$(sv_rules openldap-pwdhist)
PH_OLD_RO=$(ph_hist "cn=readonly,${SV_BASE}" ropw)
PH_RAN=false; ph_run && PH_RAN=true
PH_NEW_RULES=$(sv_rules openldap-pwdhist)
PH_NEW_RO=$(ph_hist "cn=readonly,${SV_BASE}" ropw)
ph_run || true
PH_RERUN_RULES=$(sv_rules openldap-pwdhist)
if [[ "$PH_OLD_RO" -ge 2 ]] && $PH_RAN && [[ "$PH_NEW_RO" == 0 && "$PH_RERUN_RULES" == "$PH_NEW_RULES" ]] \
        && [[ "$PH_NEW_RULES" == "$(printf '%s\n%s' "$PH_RULE" "$PH_OLD_RULES")" ]]; then
    pass "readonly saw $PH_OLD_RO values, then none; the rule added in front of the old ones, once"
else
    fail "hide on a running server wrong (before=$PH_OLD_RO ran=$PH_RAN after=$PH_NEW_RO rules='$PH_NEW_RULES')"
fi

echo "[98/$TOTAL] ldap-hide-pwdhistory: a wrong config password fails and changes nothing"
printf 'dn: olcDatabase={1}mdb,cn=config\nchangetype: modify\ndelete: olcAccess\nolcAccess: {0}\n' \
    | sv_mod openldap-pwdhist cn=admin,cn=config config || true
PH_BEFORE=$(sv_rules openldap-pwdhist)
PH_BAD_REFUSED=false; ph_run wrong || PH_BAD_REFUSED=true
PH_AFTER=$(sv_rules openldap-pwdhist)
rmc openldap-pwdhist
if $PH_BAD_REFUSED && [[ "$PH_AFTER" == "$PH_BEFORE" ]]; then
    pass "refused; rules unchanged"
else
    fail "wrong config password accepted (refused=$PH_BAD_REFUSED)"
fi

# ── Summary ─────────────────────────────────────────────────────────────────
echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -gt 0 ]] && exit 1 || exit 0
