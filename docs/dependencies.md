# Dependencies

Pinned third-party versions this pack runs or tests with, and the advisory check done when each was adopted. Nebari packs pin versions and check advisories; Tapas requires a version to be at least 14 days old before adoption.

## Runtime

### CNCF Distribution `registry:3.1.2`

- **Image:** `docker.io/library/registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c` (multi-arch index; Alpine 3.24 base)
- **Released:** 2026-09-24 (distribution/distribution v3.1.2). Older than 14 days at adoption.
- **Adopted:** 2026-11-30
- **GitHub advisories (distribution/distribution):** every published advisory is fixed at or before 3.1.2 (latest: GHSA-685w-q87j-wqw3, fixed in 3.1.2).
- **Image scan** (trivy 0.69.3, HIGH and CRITICAL, 2026-11-30): Alpine packages: 0. The `registry` Go binary: 8 HIGH, 0 CRITICAL (7 rows below; CVE-2026-78669 is reported for both golang.org/x/net and stdlib), all in Go dependencies with fixes upstream but no Distribution release that ships them yet:

| ID | Package | Installed | Fixed | Summary |
|---|---|---|---|---|
| CVE-2026-116587 | github.com/go-jose/go-jose/v4 | v4.1.4 | 4.1.6 | DoS via crafted RSA parameters in JWKs |
| CVE-2026-63209 | github.com/klauspost/compress | v1.18.4 | 1.18.7 | DoS via integer overflow |
| CVE-2026-78661 | golang.org/x/net | v0.59.0 | 0.62.0 | DoS via crafted HTML input (x/net/html) |
| CVE-2026-78669 | golang.org/x/net, stdlib | v0.59.0, 1.26.8 | 0.60.0, 1.26.9 | HTTP/2 DoS via excessive SETTINGS frames |
| CVE-2026-111943 | stdlib | 1.26.8 | 1.26.10 | crypto/x509: man-in-the-middle via untrusted intermediate certificates |
| CVE-2026-78667 | stdlib | 1.26.8 | 1.26.9 | net/http DoS via crafted Range headers |
| CVE-2026-97031 | stdlib | 1.26.8 | 1.26.9 | crypto/tls DoS via ECH outer extension references |

  Exposure in this pack: once the NetworkPolicy lands (plan Slice 4) the server is reachable only from namespaces in `callers`; before that, from anywhere in the cluster. Its only outbound TLS is to the upstream. The DoS findings could take the mirror down, which clients survive by falling back to conda-forge. The x509 finding concerns the registry's TLS to the upstream; a forged upstream could serve wrong bytes, but pixi verifies every package against the lockfile sha256 and the registry checks blob digests, so it could break installs, not change them. Re-check when Distribution releases 3.1.3 or later.
