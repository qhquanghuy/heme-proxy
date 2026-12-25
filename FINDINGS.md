# Findings

## §2 Environment

- Blood 0.0.23 tarball has `blood`, `blood-dev` and `std-store/` at archive root, so
  stdenv's multi-root unpack check fails without `sourceRoot = "."`.
- Do not run `autoPatchelfHook` or stdenv fixup on the Blood output: blood hashes its own
  executable (via `/proc/self/exe`) against `std-store/sysroot.k2`, and any ELF rewrite
  (patchelf, strip) breaks the manifest check. Loading via the glibc `ld.so` wrapper also
  breaks it (self-hash becomes ld.so's). Keep the files unmodified (`dontFixup = true`)
  and rely on `nix-ld` (enabled on all hosts in the flake) to run the binary.
- `$out/bin/blood -> ../blood`, with `std-store/` beside the real binary.

## §3 Project init

- `blood new . --name heme-proxy` is rejected: package names are identifiers only. Used
  `heme_proxy` (binary can still be named `heme-proxy` at build time).
- `blood pkg add` takes one package per call and requires `--caps`/manifest approval. Wrote
  `deps`/`grants` into `package.blood` directly per `blood guide packages`.
- Generated `main` signature is `pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError }`.

## §5 Config

- The plan's "Full example" config has an `[[aws_auth]]` rule for `*.amazonaws.com`
  but no matching allowlist rule, while §5 also requires every swap/gcp/aws rule to be
  covered by the allowlist. Validation enforces the rule; the test fixture adds
  `[[allowlist.rules]] host = "*.amazonaws.com"` to the example.
- `toml` exposes no whole-document schema check, so `config.blood` checks allowed keys
  per table explicitly and maps `toml.Error` / IO errors to `ConfigError`.

## §6 GCP auth

- P1 stubs every `POST /token` on `oauth2.googleapis.com`, including ID-token
  JWT-bearer grant requests; iron-proxy only stubs the ADC access-token flow.
- The token form includes `scope=<space-joined scopes>` when scopes are configured, in
  addition to `grant_type`, `client_id`, `client_secret`, and `refresh_token`.
- Metadata token endpoints still pass through the allowlist first, so a box that uses
  `metadata.google.internal` must allowlist that host explicitly.

## §8.6 Certificates

- `tls.cert_leaf_p256` parses its host through `ServerName.parse`, which rejects `*`, so
  it cannot issue `*.example.com` SANs. `certs.blood` keeps `cert_leaf_p256` for concrete
  hosts and builds wildcard leaf DER with public `tls.DerReader`/DER writer helpers and
  `tls.ecdsa_p256_sign`, then verifies it with `tls.verify_server_chain` in tests.
- A `*.example.com` certificate only covers one leftmost label (RFC 9525), while the
  allowlist `*.example.com` pattern covers the apex and deeper subdomains too. Hosts such
  as `example.com` or `a.b.example.com` need explicit allowlist entries to pass TLS
  name verification.
- Allowlist pattern `*` has no certificate representation and is skipped by
  `distinct_hosts`; HTTPS handshakes to hosts covered only by `*` fail SNI matching.
- CA key is loaded from PKCS#8 PEM by walking PrivateKeyInfo with `tls.DerReader` to the
  P-256 ECPrivateKey scalar (no raw-key config fallback needed).

## §8 P1 implementation notes

- HTTP/HTTPS servers use `http.Exchange` with catch-all `/*rest` routes on
  `http.BoundServer` (`run` / `run_tls`) so request parsing, keep-alive, chunked bodies,
  and concurrent connections come from `pkg/http`. Listeners bind IPv4 only because
  `http.ServerConfig.addr` is a `u32`; IPv6 listen addresses are rejected at startup.
- SNI is not peeked from the ClientHello (no public peek/inject API on `tls.io`); the
  audit host and upstream target come from the Host header, and TLS default-deny still
  comes from identity-name matching. A host can therefore appear in audit with a
  different TLS identity only if it separately passes the allowlist.
- Upstream uses `ClientFetch` with `allow_http: true` (plain HTTP listener support) and
  `allow_private_ips: true`; the proxy's own resolved-IP deny-CIDR check is the policy
  gate. `ClientFetch` still rejects cleartext/private addresses on its own otherwise;
  note this differs from the plan's "allow_private_ips only in the TEST layer".
- Added optional `tls.upstream_ca` PEM path appended to host TLS roots via
  `ExtraTlsRoots`; `std.sys.TlsRoots.Live` ignores env CA files, and the smoke test's
  local HTTPS echo needs a custom upstream CA. Empty value keeps system roots only.
- P1 upstream responses are buffered (bounded by `proxy.max_request_body_bytes`); SSE
  streaming passthrough remains for the streaming milestone.
- Allowlist warn mode records transform action `warn`; the top-level audit `action`
  becomes `warn` while continuing to upstream.
- Metrics listener is a small blocking plain-HTTP loop; counters are
  `std.sync.Shared<Mutex<MetricsState>>` shared by the HTTP, HTTPS, and metrics servers.
