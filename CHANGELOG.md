# Changelog

All notable changes to this image are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). The image is versioned
after the bundled OpenLDAP release with a build suffix (e.g. `2.6.13-1`).

## [Unreleased]

### Security
- Nobody but the rootdn reads `pwdHistory` any more. The default ACLs exposed
  the hashes of the previous passwords to the readonly accounts. New servers
  get the rule on first boot; on a running server run `ldap-hide-pwdhistory`
  once. ppolicy still rejects a password from the history.

### Added
- The rebuild releases when apt has a newer version of a Debian package of the running server: the
  libraries that slapd and its modules link. Before, such an update without a CRITICAL or HIGH
  CVE waited for the next base image.
- Tests of the rebuild check on the built image: which packages it watches, that it reports only
  upgrades of those and skips the pinned Symas packages, and that a failed `apt-get update`
  fails it. A stub stands in for apt-get.
- Service account with scoped write access, `LDAP_SERVICE_USER` and the
  `LDAP_SERVICE_USER_*` variables. It reads the tree like the readonly account
  and writes only the granted attributes in one subtree and the members of the
  listed groups, so an application no longer needs the rootdn. A password it
  sets is an administrative reset for ppolicy, and it never reads a hash. The
  new `ldap-service-user` command adds, updates or removes the account and its
  rules on a running server, without touching the other rules.
- Line coverage of `entrypoint.sh` and `reload-tls.sh` with kcov. The new
  `sonar` CI job runs the integration and migration tests against the
  `coverage` stage of the Dockerfile and sends the report to SonarCloud. The
  published image does not change. Run it locally with `make coverage`.
- Configuration contract check `tests/contract.sh` in the `lint` job: every
  variable of the README Configuration table must appear in a test. New
  integration tests cover `LDAP_TLS_CRT_FILENAME`, `LDAP_TLS_KEY_FILENAME`,
  `LDAP_TLS_CA_CRT_FILENAME`, `LDAP_TLS_DH_PARAM_FILENAME`,
  `LDAP_TLS_PROTOCOL_MIN`, `LDAP_TLS_WATCH`, `LDAP_TLS_WATCH_INTERVAL` and
  `LDAP_UNIQUE_ATTRIBUTES`.
- Build provenance and SBOM attestations for every release, checked with
  `gh attestation verify`. OpenSSF Scorecard workflow and README badges. arm64
  builds and tests run on native runners instead of QEMU.
- `SECURITY.md`, `CONTRIBUTING.md` and `.editorconfig`. OCI labels `vendor`,
  `authors`, `revision` and `created`; the Release workflow passes the commit
  and the build time.
- Examples use `example.org` in place of the Intechcore domain.
- Weekly `Rebuild` workflow. It releases the next build when the base image
  was rebuilt under the same tag, or when Trivy finds fixable CRITICAL or HIGH
  vulnerabilities in the published image. New labels
  `org.opencontainers.image.base.{name,digest}` record the base image.
- Initial release: OpenLDAP 2.6.13 (LTS) from the official Symas OpenLDAP 2.6
  LTS apt packages on Debian 13 (trixie), as a self-maintained replacement for
  the abandoned `osixia/openldap` image.
- Hybrid bootstrap entrypoint compatible with the osixia env contract
  (`LDAP_DOMAIN`, `LDAP_ORGANISATION`, `LDAP_ADMIN_PASSWORD`,
  `LDAP_CONFIG_PASSWORD`, `LDAP_READONLY_USER*`, `LDAP_TLS*`, `LDAP_LOG_LEVEL`).
- Custom schema loading from `/schema` (`*.schema` and `*.ldif`); the
  `openssh-lpk` schema (`sshPublicKey`) is baked in.
- `memberof` + `refint` overlays enabled by default (osixia parity, toggles
  `LDAP_MEMBEROF` / `LDAP_REFINT`), configured for `groupOfUniqueNames` /
  `uniqueMember`; `memberOf` is indexed.
- Optional `lastbind` overlay (`LDAP_LASTBIND`) recording `authTimestamp` (last
  successful bind / "last login").
- Optional `unique` overlay (`LDAP_UNIQUE`, attributes via
  `LDAP_UNIQUE_ATTRIBUTES`, default `mail uid`) rejecting duplicate values.
- Configurable password hash (`LDAP_PASSWORD_HASH`, default `{SSHA}`):
  `{ARGON2}`, `{PBKDF2-SHA512}`, `{SSHA512}`, … with the matching module loaded
  automatically; existing hashes keep working (lazy migration).
- Optional `rfc2307bis` schema (`LDAP_RFC2307BIS`) loaded in place of `nis`,
  making `posixAccount`/`posixGroup` AUXILIARY so one entry can be both an
  inetOrgPerson and a POSIX account/group (unified web + Linux/SSSD directory).
- ppolicy module (and its `pwdPolicy` schema) loaded by default, so the schema
  is available without activating the overlay.
- TLS hardened by default: minimum TLS 1.2 (`LDAP_TLS_PROTOCOL_MIN`, default
  `3.3`) and an optional `LDAP_TLS_CIPHER_SUITE`.
- Restrictive default ACLs (osixia parity): users read only their own entry,
  `userPassword` hashes are not readable, readonly account reads the tree.
- Optional second read-only account (`LDAP_READONLY_PW_USER`) that may read
  `userPassword` hashes, for services that verify passwords locally; the plain
  `LDAP_READONLY_USER` never sees hashes.
- Overlay/`cn=config` loading from `/overlays` on first boot (e.g. ppolicy);
  the mdb backend is placed at `olcDatabase={1}mdb,cn=config`.
- Initial data bootstrap from `/bootstrap` (`*.ldif`).
- Timezone (`TZ`) and locale (`LANG`, default `C.UTF-8`; others generated on
  first boot) support — `tzdata` and `locales` are installed in the image.
- TLS via mounted certificates in `/container/certs`, with a self-signed
  fallback for dev/CI.
- TLS certificate hot-reload without a restart: the `reload-tls` helper and an
  opt-in cert watcher (`LDAP_TLS_WATCH`), plus a Let's Encrypt DNS-01 example
  (certbot sidecar) in `examples/letsencrypt/`.
- Pinned Symas package revision (`SYMAS_VERSION`); renovate tracks new 2.6
  releases and `make bump-openldap` resolves the matching package version.
- Base-image security updates applied at build time (`apt-get upgrade`) before
  the pinned Symas packages are installed, so the pin is preserved.
- Integration suite (73 cases) covering ppolicy (lockout, history, min-length,
  admin unlock, auto-unlock, disable via pwdAccountLockedTime, pwdMaxAge expiry),
  CRUD, memberof/refint, lastbind, unique, password-hash, rfc2307bis, a full
  access-control matrix (admin / readonly / password-reading readonly / user /
  anonymous, plus unauthenticated-bind rejection), indexed search, binary
  attributes, openssh-lpk, TLS depth (mounted certs, reload-tls renewal +
  non-TLS no-op, mutual-TLS client cert, cipher suite), config-password default,
  plus container behaviour (restart persistence of data + cn=config,
  bootstrap-skip, healthcheck health, non-root slapd, non-TLS mode, CMD override,
  base-DN derivation) and a slapcat → offline slapadd backup round-trip. A
  2.4→2.6 migration test (`test-migration.sh`) reimports an osixia/openldap:1.5.0
  export, and `test-arch.sh` smoke-tests the `linux/arm64` image under emulation.
- CI: build + integration + migration + arm64-smoke tests, hadolint/shellcheck
  lint, Trivy scan, multi-arch (`amd64`/`arm64`) release to ghcr.io.
- `MIGRATION.md` with the slapcat → strip → reimport recipe from osixia.

### Changed
- The rebuild check runs every night instead of every Monday. The build runs `apt-get
  full-upgrade`, the same plan as the check, so it also takes updates that need a new dependency.
- The weekly rebuild releases for vulnerabilities in Debian packages only, which a rebuild
  upgrades. A binary copied or downloaded in changes only with a new pinned version, which
  Renovate brings as an input change. Before, its findings released an unchanged image on every
  run. They stay in the Trivy issue.
- Back to OpenLDAP 2.6.13. Symas withdrew its 2.6.15 packages on 2026-09-17 after
  reports of slapd heap corruption with the `syncprov` and `accesslog` overlays
  (ITS#10591, ITS#10597). The images `2.6.15-1` and `2.6.15-2` stay published but
  are not recommended; `latest` moves to 2.6.13. Upgrade in place, as within the
  2.6 line.
- The release guard ignores versions listed in `.github/withdrawn-versions`, so the
  image can release 2.6.13 again while 2.6.15 is the highest published tag.
- Releases are automatic. The Rebuild workflow also runs on each push to `main` that changes
  `Dockerfile`, `entrypoint.sh`, `reload-tls.sh` or `schema/`. It releases a newer pinned
  OpenLDAP, and a change of those files since the commit of the published image. A merged
  Renovate update of OpenLDAP now reaches the registry without a manual step. A lower OpenLDAP
  than the published one is still never released.
- Release notes summarize the release for people instead of listing the
  commits. They start with the rebuild reason or the OpenLDAP update, then the
  CHANGELOG entries added since the previous release, then a table of
  OpenLDAP, the Symas packages and the base image. The commits follow in a
  collapsed block. `.github/scripts/release-notes.sh` writes them.
- The weekly rebuild names each Trivy finding it fixes in the release notes:
  CVE, package, installed and fixed version.
- A release never publishes an older OpenLDAP than the latest image. The
  weekly rebuild skips, and a manual release fails unless `allow_downgrade` is
  set. Symas withdrew its 2.6.15 packages, so main pins 2.6.13 until 2.6.16.
- One `ci.yml` replaces `docker-publish.yml`, `lint.yml` and `security.yml`.
  Lint adds actionlint, zizmor and `trivy config`. The integration tests run
  on amd64 and arm64. Trivy fails on CRITICAL and reports HIGH to a tracking
  issue. All workflows set their token permissions and keep no credentials in
  the checkout. Releases are created with `gh release create`.
- The Release workflow builds and tests each architecture on its own job and
  pushes exactly the tested image by digest. Before, the tested amd64 image and
  the pushed image were two separate builds, and arm64 was not tested.
- Symas pin back to `2.6.13-3trixie1`. Symas removed 2.6.15 from its
  trixie repository on 2026-09-17, so `2.6.15-1trixie1` no longer installs.
- Base image `debian:stable-slim` → `debian:trixie-slim`, so an automatic
  rebuild never moves to the next Debian release.
- Renovate takes its common rules from the shared preset
  `github>intechcore/renovate-config`, which also turns on OSV vulnerability
  alerts.
- CI cancels the older run of a pull request on a new push, and every job has a time limit.
- The Trivy summary and tracking issue come from a local action, the same in each intechcore
  image repository.
- ShellCheck runs a pinned version that Renovate updates.
- `SECURITY.md`, `CONTRIBUTING.md` and `.editorconfig` follow the shared templates. The README
  and the docs use no em-dashes.

### Fixed
- A release checks the head of `main` again after the build and publishes nothing when it moved. It creates the GitHub release before it moves `latest`, so a refused tag leaves `latest` where it was.
- A release only publishes the head of `main`. A queued rebuild of an older commit no longer moves
  `latest` back. A manual release from another branch no longer moves it either.
- Only the CI run for the head of `main` updates the Trivy tracking issue. A duplicate issue is closed.
- `runtime-package-updates.sh` fails when `ldd` cannot read a binary. Before, the gap read as "no
  updates".
- A release moves `latest` and the version tag only after it signed the image. Before, a failed
  signing left them on an image without provenance and without a GitHub release.
- The weekly rebuild stops when it cannot resolve the digest of the base image. Without
  `pipefail`, a failed lookup gave an empty digest, which the rebuild took for a rebuilt base
  and released an unchanged image.
- The release notes compare a release with the last release before it, not with the highest
  version tag. While the withdrawn `2.6.15-2` was the highest tag, every 2.6.13 release said
  it moved OpenLDAP from 2.6.15 to 2.6.13, repeated earlier changelog entries and listed its
  commits from `v2.6.15-2`.
- The TLS examples set `LDAP_TLS_VERIFY_CLIENT: "never"`. Its default, `demand`, is mutual TLS,
  so a copied example refused every client without a client certificate. The README says so
  next to the variable.
- The examples pin `2.6.13-6`, no longer the withdrawn `2.6.15-2`, and Renovate no longer moves
  the image pin onto a withdrawn version.
- `MIGRATION.md` says that `LDAP_RFC2307BIS_SCHEMA` is renamed to `LDAP_RFC2307BIS`, rather
  than not handled.
- The Let's Encrypt deploy hook publishes the key first and the certificate last, each staged
  with its permissions and renamed into place. It copied the certificate first, in place: the
  watcher could reload the new certificate with the old key, or read a partly written file, and
  a first key was readable by others until its `chmod`. Integration test 78 checks the order.
- The Rebuild workflow never started since releases are signed: it called the release without
  the `id-token` and `attestations` permissions the release needs. It grants them now.
- A release counts the git tags as taken build numbers, next to the package tags, and never
  attaches to an existing tag. A deleted package or release can no longer free a number.
- A release fails when the package API cannot list the published tags, instead of counting from
  an empty list.

