# openldap

[![CI](https://github.com/intechcore/openldap/actions/workflows/ci.yml/badge.svg)](https://github.com/intechcore/openldap/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/intechcore/openldap/badge)](https://scorecard.dev/viewer/?uri=github.com/intechcore/openldap)
[![Release](https://img.shields.io/github/v/release/intechcore/openldap)](https://github.com/intechcore/openldap/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=intechcore_openldap&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=intechcore_openldap)
[![Coverage](https://sonarcloud.io/api/project_badges/measure?project=intechcore_openldap&metric=coverage)](https://sonarcloud.io/summary/new_code?id=intechcore_openldap)

Self-maintained OpenLDAP **2.6 LTS** directory server, built from the official
[Symas](https://www.symas.com/symas-openldap-packages) OpenLDAP 2.6 LTS packages
on Debian 13 (trixie). Symas maintains OpenLDAP upstream, so these are
authoritative binaries, and using prebuilt packages keeps multi-arch builds
fast (no QEMU cross-compile).

Drop-in replacement for the abandoned `osixia/openldap` image: the same
environment variables drive first-boot setup, and the standard data/config
paths (`/var/lib/ldap`, `/etc/ldap/slapd.d`) are preserved so existing volumes
keep working.

> **OpenLDAP 2.6.15 withdrawn.** Symas removed its 2.6.15 packages on 2026-09-17
> after reports of slapd heap corruption with the `syncprov` and `accesslog` overlays
> ([ITS#10591](https://bugs.openldap.org/show_bug.cgi?id=10591), ITS#10597). This
> image follows: `2.6.13-4` and later build on 2.6.13 again, and `latest` points
> there. The images `2.6.15-1` and `2.6.15-2` stay published for existing pins, but
> move off them, especially if you load `syncprov` or `accesslog` through
> `/overlays`. The next update is 2.6.16 once Symas publishes it.

## Quick Start

```yaml
# docker-compose.yml
services:
  openldap:
    # renovate: image=ghcr.io/intechcore/openldap
    image: ghcr.io/intechcore/openldap:2.6.16-11
    environment:
      LDAP_ORGANISATION: "Example Inc."
      LDAP_DOMAIN: "example.org"
      LDAP_ADMIN_PASSWORD: "change-me"
      LDAP_CONFIG_PASSWORD: "change-me-too"
      LDAP_READONLY_USER: "true"
      LDAP_READONLY_USER_PASSWORD: "readonly-pw"
      LDAP_TLS: "true"
      LDAP_TLS_VERIFY_CLIENT: "never"        # the default, demand, is mutual TLS
      TZ: "Europe/Berlin"
    ports:
      - "389:389"
      - "636:636"
    volumes:
      - ./certs:/container/certs:ro          # TLS certs (optional)
      - ./bootstrap:/bootstrap:ro            # initial data LDIF (optional)
      - ./schema:/schema:ro                  # custom schemas (optional)
      - openldap-config:/etc/ldap/slapd.d
      - openldap-data:/var/lib/ldap

volumes:
  openldap-config:
  openldap-data:
```

## Features

- OpenLDAP 2.6.13 (LTS) from official Symas packages, version decoupled from Debian's `slapd`
- `cn=config` (dynamic) backend, `mdb` data store
- First-boot bootstrap driven by environment variables (osixia-compatible)
- Custom schema loading from `/schema` (`*.schema` and `*.ldif`); `openssh-lpk`
  (`sshPublicKey`) baked in; optional `rfc2307bis` (`LDAP_RFC2307BIS`) for unified
  web + Linux/SSSD accounts
- `memberof` + `refint` overlays enabled by default (osixia parity), plus
  `/overlays` for more (e.g. ppolicy)
- Initial data load from `/bootstrap` (`*.ldif`)
- TLS via mounted certs, with a self-signed fallback for dev/CI
- Health check over the local `ldapi://` socket
- Multi-arch: `linux/amd64`, `linux/arm64`

## Configuration

All variables are read **only on first boot** (empty config volume). Subsequent
starts reuse the persisted `cn=config`.

| Variable | Default | Description |
|---|---|---|
| `LDAP_ORGANISATION` | `Example Inc.` | `o:` of the base entry |
| `LDAP_DOMAIN` | `example.org` | Domain → base DN (`example.org` → `dc=example,dc=org`) |
| `LDAP_BASE_DN` | derived from domain | Override the computed base DN |
| `LDAP_ADMIN_PASSWORD` | `admin` | Password for `cn=admin,<base>` |
| `LDAP_CONFIG_PASSWORD` | = admin password | Password for `cn=admin,cn=config` |
| `LDAP_READONLY_USER` | `false` | Create a read-only bind account (no `userPassword` access) |
| `LDAP_READONLY_USER_USERNAME` | `readonly` | Read-only account CN |
| `LDAP_READONLY_USER_PASSWORD` | `readonly` | Read-only account password |
| `LDAP_READONLY_PW_USER` | `false` | Create a 2nd read-only account that **can** read `userPassword` |
| `LDAP_READONLY_PW_USERNAME` | `readpw` | Password-reading account CN |
| `LDAP_READONLY_PW_PASSWORD` | `readpw` | Password-reading account password |
| `LDAP_SERVICE_USER` | `false` | Create a service account with scoped write access, see [Service account](#service-account) |
| `LDAP_SERVICE_USER_USERNAME` | `service` | Service account CN |
| `LDAP_SERVICE_USER_PASSWORD` | `service` | Service account password |
| `LDAP_SERVICE_USER_SUBTREE` | `ou=people` | Subtree below the base DN where the account may write attributes |
| `LDAP_SERVICE_USER_MANAGE_ATTRS` | empty | Attributes with `manage` access in the subtree, e.g. `userPassword pwdAccountLockedTime` |
| `LDAP_SERVICE_USER_WRITE_ATTRS` | empty | Attributes with `write` access in the subtree, e.g. `preferredLanguage` |
| `LDAP_SERVICE_USER_GROUPS` | empty | Groups below the base DN whose `uniqueMember` the account may change, e.g. `cn=expired,ou=groups` |
| `LDAP_MEMBEROF` | `true` | Enable the memberof overlay (reverse `memberOf`) |
| `LDAP_REFINT` | `true` | Enable the refint overlay (referential integrity) |
| `LDAP_LASTBIND` | `false` | Enable the lastbind overlay (`authTimestamp` last-login) |
| `LDAP_UNIQUE` | `false` | Enable the unique overlay (reject duplicate attribute values) |
| `LDAP_UNIQUE_ATTRIBUTES` | `mail uid` | Attributes the unique overlay enforces |
| `LDAP_PASSWORD_HASH` | `{SSHA}` | Hash for new passwords (`{ARGON2}`, `{PBKDF2-SHA512}`, `{SSHA512}`, …) |
| `LDAP_RFC2307BIS` | `false` | Load the rfc2307bis schema instead of `nis` (POSIX as AUXILIARY) |
| `LDAP_TLS` | `false` | Enable `ldaps://` + StartTLS |
| `LDAP_TLS_CRT_FILENAME` | `ldap.crt` | Cert filename in `/container/certs` |
| `LDAP_TLS_KEY_FILENAME` | `ldap.key` | Key filename |
| `LDAP_TLS_CA_CRT_FILENAME` | `ca.crt` | CA cert filename |
| `LDAP_TLS_DH_PARAM_FILENAME` | `dhparam.pem` | DH params filename |
| `LDAP_TLS_VERIFY_CLIENT` | `demand` | `never`/`allow`/`try`/`demand`. The default `demand` is mutual TLS: slapd refuses a client without a certificate signed by the CA. Set `never` for ordinary clients |
| `LDAP_TLS_PROTOCOL_MIN` | `3.3` | Minimum TLS version (`3.3`=1.2, `3.4`=1.3) |
| `LDAP_TLS_CIPHER_SUITE` | _(OpenSSL default)_ | OpenSSL cipher string |
| `LDAP_TLS_WATCH` | `false` | Watch the cert file and hot-reload slapd on renewal |
| `LDAP_TLS_WATCH_INTERVAL` | `3600` | Cert-watch poll interval (seconds) |
| `LDAP_LOG_LEVEL` | `256` | slapd log level |
| `TZ` | _(UTC)_ | Container timezone, e.g. `Europe/Berlin` (affects log timestamps) |
| `LANG` | `C.UTF-8` | Locale; non-default locales are generated on first boot |

### TLS

Mount certificates into `/container/certs` (filenames configurable via the
variables above). If `LDAP_TLS=true` and no certificate is found, a self-signed
cert is generated at startup: convenient for dev/CI, **not** for production.

#### Renewals / Let's Encrypt

slapd reads its TLS material once at startup and does not watch the files. Two
ways to apply a renewed certificate without recreating the container:

- **`reload-tls`**: run `docker exec <container> reload-tls` (e.g. from a
  certbot deploy hook). It tells the running slapd to re-read its cert files.
- **`LDAP_TLS_WATCH=true`**: the image polls the cert file every
  `LDAP_TLS_WATCH_INTERVAL` seconds and reloads automatically when it changes,
  so any external renewer just has to rewrite the mounted cert.

A complete Let's Encrypt setup (certbot DNS-01 sidecar + auto-reload, no docker
socket) is in [`examples/letsencrypt/`](examples/letsencrypt/).

## Overlays

The **memberof** and **refint** overlays are enabled by default (matching
osixia, configured for `groupOfUniqueNames`/`uniqueMember`): `memberof`
maintains the reverse `memberOf` attribute, `refint` cleans DN references on
delete/rename. Disable either with `LDAP_MEMBEROF=false` / `LDAP_REFINT=false`.

Set `LDAP_LASTBIND=true` to also enable the **lastbind** overlay, which records
the time of each successful bind in the operational `authTimestamp` attribute (a
"last login" timestamp; note it writes on every successful bind).

Set `LDAP_UNIQUE=true` to enable the **unique** overlay, which rejects writes
that would duplicate a value of the attributes in `LDAP_UNIQUE_ATTRIBUTES`
(default `mail uid`), e.g. two accounts can't share an email address.

Drop additional `cn=config` LDIF files into `/overlays` to enable more overlays
on first boot (applied before the data load). The data backend is
`olcDatabase={1}mdb,cn=config`. Example, the **ppolicy** password-policy overlay:

```ldif
# /overlays/10-ppolicy.ldif
dn: cn=module{0},cn=config
changetype: modify
add: olcModuleLoad
olcModuleLoad: ppolicy

dn: olcOverlay=ppolicy,olcDatabase={1}mdb,cn=config
changetype: add
objectClass: olcOverlayConfig
objectClass: olcPPolicyConfig
olcOverlay: ppolicy
olcPPolicyDefault: cn=default,ou=policies,dc=example,dc=org
olcPPolicyHashCleartext: TRUE
```

## Access control

The default ACLs match osixia's restrictive model:

- `userPassword`: self can change it, anonymous may use it to authenticate
  (bind), nobody can read the hash.
- `pwdHistory`: nobody can read it. ppolicy keeps the hashes of the previous
  passwords there and checks them internally. On a server bootstrapped by an
  older image, run `docker exec <container> ldap-hide-pwdhistory` once.
- Everything else: a user reads **only its own entry**; the optional readonly
  account (`LDAP_READONLY_USER`) reads the whole tree; everyone else is denied.

Two read-only service accounts are available: `LDAP_READONLY_USER` reads all
entries but **never** the password hashes (the right choice for services that
authenticate via an LDAP bind), while `LDAP_READONLY_PW_USER` additionally reads
`userPassword`, only for services that verify passwords by reading the hash
locally (e.g. some Dovecot/Postfix setups). Both are read-only (no writes).

### Service account

`LDAP_SERVICE_USER` creates `cn=<LDAP_SERVICE_USER_USERNAME>,<base>` for an
application that must change a few attributes, so it does not need the rootdn.
The account reads the whole tree like the readonly account, never the password
hashes, and writes only what the other variables grant:

- `manage` on `LDAP_SERVICE_USER_MANAGE_ATTRS` in `LDAP_SERVICE_USER_SUBTREE`.
  `pwdAccountLockedTime` needs `manage`, since ppolicy maintains it.
  `userPassword` gets the privileges `=mw` instead, without read: the account
  sets passwords but never reads a hash. For ppolicy such a password is an
  administrative reset, the same as a reset by the rootdn: no history or
  quality check.
- `write` on `LDAP_SERVICE_USER_WRITE_ATTRS` in the same subtree, `=w` for
  `userPassword`. Then ppolicy checks the password like a change by the user.
- `write` on `uniqueMember` of each group in `LDAP_SERVICE_USER_GROUPS`.

It cannot add, delete or rename entries, change other attributes, or touch
entries outside the subtree, such as the readonly account.

The rules go in front of the default ones and end with `by * break`, so every
other client keeps its access. `ldap-service-user` writes them on first boot.
On a running server, also one bootstrapped without the account, set the
variables and run it:

```bash
docker exec <container> ldap-service-user
```

A rerun updates the password and replaces the rules of the account, found by
its DN. Other rules stay as they are. With `LDAP_SERVICE_USER=false` it removes
the rules and the account.

The `cn=admin,<base>` rootdn bypasses ACLs for administration. Tighten or widen
by mounting your own `cn=config` ACL LDIF into `/overlays`.

### Password hashing

`LDAP_PASSWORD_HASH` sets the scheme used for **new and changed** passwords.
Default `{SSHA}`. Available schemes: built-in `{SSHA}` / `{SHA}` / `{SMD5}` /
`{MD5}` / `{CRYPT}`, plus `{ARGON2}`, `{PBKDF2-SHA512}` / `{PBKDF2-SHA256}`,
`{SSHA512}` / `{SSHA256}` (the matching module is loaded automatically).

Switching schemes is a **lazy migration**: existing hashes keep verifying, and
each password is re-hashed with the new scheme the next time it is set (via
`ldappasswd`, or a cleartext write when ppolicy's `olcPPolicyHashCleartext` is
on). You can switch back to `{SSHA}` the same way. Notes: `LDAP_PASSWORD_HASH` is
read only on first boot (change it on a running server with an `olcPasswordHash`
`ldapmodify`); bind-based clients (Spring, Apache `mod_ldap`, …) don't care about
the scheme, but any client that reads the hash to verify locally must understand
it; `{ARGON2}` costs more CPU/RAM per bind than `{SSHA}`.

## Directory layout

| Path | Purpose |
|---|---|
| `/var/lib/ldap` | mdb data (persist) |
| `/etc/ldap/slapd.d` | `cn=config` (persist) |
| `/container/certs` | mounted TLS material |
| `/schema` | custom schemas (baked or mounted) |
| `/overlays` | first-boot overlay/`cn=config` LDIF (mount) |
| `/bootstrap` | first-boot data LDIF (mount) |

## Building Locally

```bash
make build                       # build openldap:2.6.13
make test                        # build + integration tests (needs docker compose)
make test-migration              # build + 2.4 -> 2.6 migration test
make test-arch                   # build linux/arm64 + smoke-test under emulation
make coverage                    # line coverage of the shell scripts, see below
make contract                    # every documented variable has a test
make lint                        # contract + shellcheck + hadolint
make scan                        # build + trivy scan
make bump-openldap V=2.6.14      # bump version + resolve Symas package revision
```

### Test coverage

`make coverage` measures the line coverage of `entrypoint.sh`, `reload-tls.sh`, `service-user.sh` and `hide-pwdhistory.sh`.
It builds the `coverage` stage of the Dockerfile, which runs both scripts under
[kcov](https://github.com/SimonKagstrom/kcov). Then it runs the integration and
migration tests against that image and merges the results of all containers:

```bash
docker build --target coverage -t openldap:coverage .
./tests/coverage.sh openldap:coverage build
```

The report goes to `build/coverage.xml` (SonarQube format) and `build/html/`. The
`sonar` CI job runs the same script and sends the report to SonarCloud. The tests
switch to coverage mode when `COVERAGE_DIR` names a host directory. Without it
they behave as before.

`make contract` runs `tests/contract.sh`. It checks that every variable in the
Configuration table above appears in a test under `tests/`. If CI cannot test a
variable, list it in `tests/contract-allowlist.txt` with a reason.

## Releasing

Releases are automatic, see [Automatic Releases](#automatic-releases). To
release by hand, run the **Release** workflow (`workflow_dispatch`). It builds and tests amd64
and arm64 on separate jobs, pushes exactly the tested images, derives
the version from `slapd -VV`, and pushes the multi-arch tag `<version>-<n>` to
`ghcr.io/intechcore/openldap`. It signs that image, then moves `<version>` and `latest` to it.
A release starts only from the head of `main`; it checks this before the build and again before it publishes. A run for an older commit ends without a release,
with a warning.

The release notes are written for people, not copied from the git log. They start with the
rebuild reason or the OpenLDAP update, then the `CHANGELOG.md` entries added since the previous
release. A table lists OpenLDAP, the Symas packages and the base image with its digest. The
commits follow in a collapsed block. `.github/scripts/release-notes.sh` writes them.

### Verify an image

Each release carries signed attestations. The build provenance proves which workflow of this
repository built the image, and from which commit:

```sh
gh attestation verify oci://ghcr.io/intechcore/openldap:2.6.13-6 --owner intechcore
```

The SBOM (SPDX) lists the packages in the image. It belongs to the image of one platform, so
check it on the digest of that platform, from `docker buildx imagetools inspect`:

```sh
docker buildx imagetools inspect ghcr.io/intechcore/openldap:2.6.13-6
gh attestation verify oci://ghcr.io/intechcore/openldap@sha256:<platform digest> \
  --owner intechcore --predicate-type https://spdx.dev/Document/v2.3
```

### Automatic Releases

Every input change on `main` releases by itself. Renovate proposes a new Symas OpenLDAP package and a new digest of `debian:trixie-slim`. Debian also ships security fixes as package updates, which change no file in git.

The `Rebuild` workflow checks the published `latest` image. It runs every night, and on each push to `main` that changes `Dockerfile`, `entrypoint.sh`, `reload-tls.sh`, `service-user.sh`, `hide-pwdhistory.sh` or `schema/`. It releases the next build (`2.6.13-4 → 2.6.13-5`, the first build of a new OpenLDAP gets `-1`) in these cases:

- The Dockerfile pins a newer OpenLDAP than the `org.opencontainers.image.version` label of the published image. A merged Renovate update releases without a manual step.
- The base image digest pinned in `FROM` differs from the `org.opencontainers.image.base.digest` label of the published image.
- Trivy finds fixable CRITICAL or HIGH vulnerabilities in Debian packages of the published image. A binary copied or downloaded in changes only with a new pinned version, which Renovate brings as an input change.
- apt has a newer version of a Debian package of the running server: the libraries that slapd and its modules link, such as `libssl3t64` or `libsasl2-2`. Debian also ships fixes without a CVE that Trivy rates. The Symas packages do not count, Renovate moves their pinned version. `.github/scripts/runtime-package-updates.sh` lists the packages.
- A file that goes into the image changed since the commit in the `org.opencontainers.image.revision` label of the published image.

It never releases an OpenLDAP lower than the published one. One check and release runs at a time, so a burst of pushes never publishes the same change twice.

A rebuild runs without the layer cache, so apt installs current packages. The release notes state the reason, with the CVE, package and fixed version of each Trivy finding. A release takes the current `main`, so merged changes go out with it.

The base stays on the Debian 13 codename on purpose. `stable-slim` moves to the next Debian release without notice. Move to Debian 14 by changing `FROM`.

## Where the binaries come from (and resilience)

The image installs the official **Symas** OpenLDAP 2.6 LTS packages (Symas
employs the OpenLDAP core team and is the project's commercial steward). We are
**not locked in**, because OpenLDAP itself is open source:

- **Canonical source**: [openldap.org](https://www.openldap.org/software/download/)
  (mirrored). The pinned version + a tarball SHA256 are all that's needed to
  build from scratch.
- **From-source fallback**: the previous build compiled OpenLDAP from that
  source on Debian; it is preserved in git history and can be restored if
  `repo.symas.com` ever goes away. (Trade-off: slower multi-arch builds, the
  reason we moved to prebuilt packages.)
- **Other options**: Debian's own `slapd` package (lags upstream), or the LTB
  project's builds (RPM only). RHEL no longer ships an OpenLDAP server.

For maximum durability you can also vendor the exact pinned `.deb` files
(e.g. attach them to a GitHub Release) so a build reproduces even without the
Symas repo.

## Upgrading

Within the 2.6 LTS line (e.g. `2.6.13` → `2.6.14`, the bumps Renovate proposes),
the mdb on-disk format is stable, so upgrading is **in place**: pull the new
image and recreate the container against the existing `*-data` / `*-config`
volumes, no `slapcat`/`slapadd` dump-and-reload needed. Snapshot the volumes
first (the `restic` backup). Major upgrades from 2.4/2.5 are a different story,
see [MIGRATION.md](MIGRATION.md).

Going back within the line works the same way. `2.6.15-x` to `2.6.13-4` is an in-place
recreate on the same volumes; snapshot them first.

## Migrating from osixia/openldap

See [MIGRATION.md](MIGRATION.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Report vulnerabilities privately, see [SECURITY.md](SECURITY.md).

## Disclaimer

This image is provided "as is", without warranty of any kind, as the [LICENSE](LICENSE) states.
Use it at your own risk. Intechcore GmbH is not liable for damage from its use, as far as the law
allows. It is published free of charge, outside of any commercial offering, with no obligation to
support it. Security reports are welcome, see [SECURITY.md](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE).
