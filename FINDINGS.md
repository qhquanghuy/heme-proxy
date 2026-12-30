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
- Upstream uses `http.PipeLane.Live` with `ClientReactorConfig` (`allow_http: true`,
  `allow_private_ips: true`) for streaming responses; the policy gate is now
  `VettedHostLookup`, a custom `http.HostLookup` that resolves through `std.sys.Dns`,
  normalizes IPv4-mapped/translated IPv6 to IPv4, and rejects denied addresses at dial
  time. The dialer dials exactly those vetted literals while keeping the original Host
  header and TLS SNI/verify name, closing the DNS-rebinding TOCTOU. The earlier
  `build_upstream_request` resolution remains only for 403 classification; security does
  not rely on it. `allow_private_ips: true` is still required to permit explicitly
  allowlisted loopback/private test upstreams.
- Added optional `tls.upstream_ca` PEM path appended to host TLS roots via
  `ExtraTlsRoots`; `std.sys.TlsRoots.Live` ignores env CA files, and the smoke test's
  local HTTPS echo needs a custom upstream CA. Empty value keeps system roots only.
- Upstream responses stream through `Outcome.Pipe` / `PipeLane.Live` (chunked/SSE chunks
  are forwarded before completion), with `ClientRequest.timeout.idle_ms` bounded by
  `upstream_response_header_timeout_ms` instead of `0`. Upstream headers/status audit is
  emitted from `Exchange.on_send`; client disconnects before headers are logged as 499.
  Request bodies are still buffered by `BoundServer`'s `BodyPlan.Buffer` (bounded by
  `proxy.max_request_body_bytes`), so very large request-body streaming remains a P4
  limitation.
- Pipeline now runs pure `preflight_request` (unsafe path, allowlist, GCP stub) before
  credential prep; only `Continue` requests touch caches. Secret and GCP caches use
  separate mutexes, and GCP minting releases the cache mutex during ADC reads and the
  token HTTP request (concurrent misses may mint duplicate tokens; no stampede lock yet).
- `upstream_deny_cidrs` must be non-empty in config; CIDR syntax is validated.
  `169.254.169.254/32` and `fd00:ec2::254/128` are always denied in addition to config.
- Leaf validity is floored at 825 days (`effective_leaf_hours`) so long-running proxies do
  not serve expired MITM leaves; wildcard leaves include both `*.domain` and the apex
  `domain` as SANs and SNI names. `ca.key` is written atomically with mode 0600; CA key
  material and final cached secret/token values are zeroized on drop/handoff (transient
  copies are noted in §9). Secret files are still CRLF-trimmed to match pragmatic
  text-secret files (not byte-exact like iron-proxy).
- Listener tasks report exit codes through a channel; main polls signal + exit channel,
  cancels remaining tasks when any listener exits early, and returns non-zero (e.g. a
  failed HTTPS bind no longer leaves a degraded proxy running).
- Metrics connection reads use a 2 s poll deadline so a stalled scrape cannot block
  `/metrics` indefinitely. Invalid IPv6 listen addresses are rejected during config
  validation (matching the IPv4-only listener). `ExtraTlsRoots` converts the system DER
  branch to PEM before appending the extra CA (ca_only/denied flags are not preserved on
  that latent branch).
- Smoke now probes readiness through the proxy HTTPS port, verifies streaming chunks
  arrive early, require-missing 403, enforce-mode 403, plain-HTTP `require_tls` gating,
  listener bind failure exit, and mode 0600 on `ca.key`.
- Allowlist warn mode records transform action `warn`; the top-level audit `action`
  becomes `warn` while continuing to upstream.
- Metrics listener is a small blocking plain-HTTP loop; counters are
  `std.sync.Shared<Mutex<MetricsState>>` shared by the HTTP, HTTPS, and metrics servers.

## §9 P2 AWS SSO + SigV4

- `aws_auth` config gained optional `session_name` (default `heme-proxy`) per the SSO cache
  naming rule, plus optional `sso_oidc_url` / `sso_portal_url` overrides (must be `https://`).
  Empty overrides use the plan's official `oidc.<region>.amazonaws.com` and
  `portal.sso.<region>.amazonaws.com` endpoints. Overrides exist so local/smoke tests can
  exercise the real edge HTTP + TLS path against a fake SSO/portal server. `sso_region` is
  validated as lowercase letters/digits/hyphens.
- `sso.blood` reads the cache files described in the plan: token from
  `<sha1(startUrl)>.json` with fallback to `<sha1(session_name)>.json` (AWS CLI v2
  `sso-session` token cache naming), and registration from `<sha1(session_name)>.json`
  (`clientId`, `clientSecret`, `expiresAt`). Extra cache-file keys are ignored by
  `std.json`. A refreshed access token is kept only in memory and is never written back.
  Refresh prefers the token file's refresh token (so a re-login while the proxy is running
  takes effect) and falls back to the in-memory refresh token if the file's exchange
  fails. Refresh requires a currently unexpired registration file (`expiresAt` RFC3339);
  an expired token without a refresh token/registration fails closed. The token file's
  `startUrl`/`region` fields are parsed but not cross-checked against config; the cache
  filename binds `startUrl`.
- Role credentials refresh at `expiration - 5 min` (epoch-ms from the portal response).
  On any refresh/portal failure the last good credentials are reused until their actual
  expiration, then requests are rejected with 500 `aws_creds_unavailable` and audit
  `rejected_by:"aws_creds_unavailable"`. Expired cached access tokens always trigger an
  OIDC refresh before the portal call (property-tested with random expiry offsets and the
  client stub). The shared cache holds its mutex only for snapshots/stores, not across
  SSO HTTP calls; concurrent misses can still duplicate a refresh/portal fetch (no
  single-flight lock, same as GCP). Final cache values are zeroized on release, but
  transient copies (snapshot clones, refresh request body, portal response text, and
  `derive_signing_key` intermediates) are not all explicitly wiped.
- `sigv4.blood` re-signs using the client's incoming `SignedHeaders` list (normalized,
  sorted), always ensuring `host`, `x-amz-date`, and (when a session token is supplied)
  `x-amz-security-token` are signed. The incoming credential scope's region/service are
  validated and reused; the scope date is derived from `x-amz-date` (client value if
  valid, otherwise `Clock.wall()` formatted as `YYYYMMDDTHHMMSSZ`). Existing
  `x-amz-security-token` headers are replaced; the client's `Authorization` is dropped.
  `x-amz-content-sha256` is preserved when present (`UNSIGNED-PAYLOAD` skips the body-size
  cap); the client-supplied hash is signed as-is rather than recomputed (a lying client
  gets an upstream 403). `STREAMING-*` payloads are rejected because aws-chunked
  signatures are not rewritten. A signed `content-length` header is preserved through
  re-signing (covered by an empty-body GET test; live STS also validated it).
- Canonicalization: URI paths encode bytes per RFC3986 with uppercase `%XX` and preserve
  existing `%XX` escapes; non-S3 services normalize empty/`.`/`..` segments while S3 keeps
  the path verbatim. Queries encode keys/values and sort by encoded key then encoded value.
  Header names are lowercased, whitespace trimmed/collapsed, and duplicate values joined
  in received order. Note the proxy preflight rejects literal `.`/`..` paths with 400
  `bad_path` before transforms, so those normalize-path vectors are reachable only through
  the pure SigV4 API, not through the proxy; canonicalization still implements them.
- Failure mapping: missing/malformed Authorization or signed headers -> 400
  `aws_auth_invalid`; body over `max_request_body_bytes` without `UNSIGNED-PAYLOAD` -> 413
  `body_too_large`; streaming payload -> 400 `aws_payload_unsupported`. Requests whose path
  matches no `aws_auth` rule are untouched (and never fetch credentials, because AWS
  preparation runs only after preflight + GCP/secrets continue).
- Tests: all 34 official AWS SigV4 vectors from botocore `aws4_testsuite` are embedded in
  `sigv4_tests.blood` (the saibotsivad mirror downloaded first had inconsistent
  `.creq`/`.sts` for the two url-encoded vectors, so the botocore copy was used), plus
  canonicalization/resign property tests. `sso_tests.blood` uses `http.Client.Stub` and
  `Clock.Test`. `aws_auth_tests.blood` covers audit secret safety.
- `scripts/smoke.sh` echo server is now `ThreadingHTTPServer` (the single-threaded server
  blocked on a keep-alive connection after the SSE test while the proxy tried the fake SSO
  endpoints) and serves fake OIDC/portal JSON. Smoke seeds an expired token plus
  registration file, verifies the fake OIDC refresh + portal fetch and SigV4 re-sign through
  a real TLS MITM request (dummy key id gone, scope matches, session-token header and body
  forwarded, audit has `aws_auth`, AWS secrets absent from the log).
- Live STS gate passed on 2026-12-28 through the proxy with dummy credentials and a real
  SSO cache: `GetCallerIdentity` returned the real account/role
  (`508266127363` / `AWSReservedSSO_ReadOnlyAccess_...`), audit logged `aws_auth`
  `continue` with status 200, and the proxy log contained no auth material. The gate used
  curl `--aws-sigv4` against the regional endpoint `sts.<sso_region>.amazonaws.com`; the
  global `sts.amazonaws.com` endpoint rejects a non-`us-east-1` credential scope, so the
  local gate config allowlists both the global and regional STS hosts. The exact
  `aws sts get-caller-identity` harness lives outside the repo at
  `/home/personal/projects/heme-sso-test/run-aws-cli-gate.sh` (needs root for the
  temporary iptables redirect) and was not run here; the curl gate proved the same live
  STS re-signing path.

## R1 schema + matcher + AWS port

- Config now uses `[gate]` / `[[gate.rule]]` (`allow`/`stub`, default deny with `warn`)
  and ordered `[[auth]]` entries (`put`/`hmac`/`aws_sigv4`). Old `allowlist`, `secrets`,
  `gcp_auth`, and `aws_auth` sections are rejected as unknown keys.
- `Match` compiles host patterns, literal-vs-glob paths, pkg/regex matchers (once at load),
  and `access_key_ids`; request eval checks tls, host, method, key id, glob, regex.
  Unsigned requests only match entries with empty `access_key_ids`.
- `put` and `hmac` parse and validate their schema but `validate_config` rejects them as
  not implemented until R2/R5 (fail-closed); `aws_sigv4` Sso source and signer are ported
  from the old implementation. Validation also rejects two overlapping signing attaches.
  GCP/secret runtime code from P1/P2 was removed with the old sections (R2/R4 re-add them
  under `[[auth]]`).
- Encoding choices for fields not shown in the full example: top-level literal source is
  `{ type = "literal", text = "..." }`; secret sub-values are a string or `{ file, ttl? }`
  (default ttl 1m); `file` sources default ttl to 1m when omitted; HMAC key encoding
  defaults to raw and signature encoding is required. AWS SSO overrides are `oidc_url` /
  `portal_url`.
- Audit transform names `allowlist` and `aws_auth` are kept for R1 log compatibility; gate
  rejects now use reason `gate`. The flake generator emits an oauth2 stub gate rule to keep
  the old GCP token-endpoint stub response byte-exact.

## R2 Put attach

- Put runtime implemented in `src/transforms/put.blood`: file cache with TTL + last-good
  fallback (never-loaded -> 500 secret_unavailable), literal source, Whole/Literal x
  header/all_headers/query/query_string, format `{value}` pre-parsed, on_missing
  fail -> 403 secret_required / ignore. Query values are URL-encoded via
  `std.url.encode_component`. Audit records the auth entry name and action/skip/reject,
  never values. OAuth2/GCP sources fail closed at config load ("source type not
  implemented until R4"); Hmac remains rejected until R5.
- `PutCache.wipe` zeroizes values and clears cached state; flake asserts heme gcpAuth
  remains blocked until R4 while swaps map to file [`auth.put`] entries.

## R4 OAuth2 + GCP ADC token sources

- `src/transforms/token.blood` adds TokenCache (per-entry access token, rotated refresh
  token kept in memory only, expiry actual + 60s early refresh window, mutex snapshot/
  store pattern like AWS); client_credentials and refresh_token grants post form-encoded
  bodies to https-only token endpoints; secret sub-values resolve through PutCache
  file/literal TTL+last-good cache; rotated refresh tokens are never written back to
  files and the configured file is tried as fallback if the rotated token fails.
- GCP ADC authorized_user flow reads ADC JSON (client_id/client_secret/refresh_token,
  token_uri or default https://oauth2.googleapis.com/token) on refresh; service_account
  remains rejected at parse.
- Fail-closed: never-loaded or expired token with failed refresh -> None -> listener 500
  token_unavailable; still-valid last good is returned if early refresh fails; expired
  tokens are never forwarded. Audit records entry name/action only; TokenCache.wipe
  zeroizes access + refresh tokens (intermediate clones not zeroized, as before).
- Listener gained a TokenCache mutex wiped on release; Put OAuth2/GCP sources resolve
  via TokenCache; file/literal Put unchanged. Flake gcpAuth assertion removed (generator
  already emitted gcp put entries); local check script tests client_credentials,
  refresh_token rotation, short-lived expiry/failure, GCP ADC token_uri via test CA, and
  secret/token leak checks.

## R5 HMAC attach

- `src/transforms/hmac.blood` implements decode_hmac_key (raw/hex/base64; malformed
  decodes fail closed), resolve_hmac_key_cached via PutCache file TTL/last-good (wiped on
  release) or literal, render_hmac_message ({method}/{path}/{timestamp}/{body_sha256}),
  compute_hmac (std.crypto hmac_sha256/hmac_sha512, hex/base64), and pure apply_hmac:
  unix seconds timestamp from Clock edge, body sha256 hex, 413 body_too_large cap,
  timestamp+signature headers set via set_header_whole (no duplicates), audit entry name
  + hmac action, never key material.
- Listener Hmac branch resolves key cache; missing/undecodable -> 500
  hmac_key_unavailable. Config validation accepts Hmac (removed R5 rejection), rejects
  identical timestamp/signature headers. Flake: no hmac option surface yet (hand-written
  TOML); generator unchanged for personal/anymind. Local check script validates HMAC
  signature+timestamp against a Python oracle and checks key leaks.

## Performance pass (post-R5)

- Added bounded LRU leaf certificate cache (`src/tls/leaf_cache.blood`, 256 entries,
  1h TTL, wiped on HTTPS server release): avoids P-256 leaf keygen/ECDSA sign/PEM
  encode per TLS connection; cache keyed by SNI host, entries cloned (~KB) on hit.
- HTTPS MITM frontend is event-driven (`src/proxy/https_loop.blood`): 2–8 worker loops
  (`max(2, min(8, cpus))`), each owning one poller and multiplexing many nonblocking
  connections through SNI parsing, TLS handshake, upstream connect, relay, and graceful
  close state machines. Accepted fds are handed to workers through a bounded channel;
  the frontend wakes registered workers via `std.sys.Waker`. Per-connection deadlines
  use `std.sys.TimerHeap`/`Poll.wait_timers`, and poll interest changes are deduplicated.
- Relays use `tls.io.Stream`/`tls.ServerHandshake` directly with nonblocking connect
  (`connect_start`/`connect_finish`) and bounded 16 KiB buffers; the backend HTTP
  `BoundServer` remains the existing event-driven `pkg/http` reactor.
- Note: Blood 0.0.26 `PoolTasks` is OS-thread backed, so the event-loop workers are
  still OS threads, but each thread now serves many TLS connections instead of one;
  pkg/http already prefers io_uring on Linux where supported.

## R7 — SNI passthrough + hardening

- `GateAction.Passthrough` / TOML `action = "passthrough"` is host-only: config rejects
  `methods`, `paths`, `path_regex`, `access_key_ids`, and `stub` on it. HTTPS SNI handling
  checks passthrough rules first (independent of warn/enforce), then falls back to the
  existing MITM allow check.
- Passthrough uses new `RawConnecting`/`RawRelay` states over plain client/upstream fds
  (reusing 16 KiB relay buffers and half-close propagation), no leaf mint or TLS
  termination. Upstream dial reuses `resolve_for_check` + `addrs_allowed` and connects to
  the selected resolved IP on port 443. Closing a raw connection writes one connection
  audit line with host, `action: "passthrough"`, and duration.
- `ProxyConfig` gains core defaults `relay_idle_timeout_ms = 300000` (0 off) and
  `max_connections_per_worker = 1024`. Relay and RawRelay idle deadlines use the worker
  TimerHeap and reset on poll activity; admission rejects/close fds at the worker cap.
- Poll interest cache updates `wants[slot]` only after successful `modify_fd`.
  Failed token refresh re-looks up the token cache under mutex and returns a still-valid
  token stored by another request instead of `None`.
- Pure laws live in `src/proxy/relay_core.blood` with tests (idle due/reset, cap, both
  raw half-close directions, interest cache). Local check script proves passthrough with
  an upstream cert outside the heme CA, MITM rejection, audit, and idle close; it uses a
  private user+net namespace when non-root cannot bind real port 443.

## Blocking-call refactor (reactor/frontend isolation)

- Reactor/frontend loops no longer perform DNS, secret-file reads, token/SSO refresh HTTP, or
  audit stdout writes:
  - `DnsCacheLive` + `dns_cache_worker` resolve asynchronously; request paths call only
    `DnsCache.lookup` (cached/stale answer, queued miss, or cached reject/failure). `PipeLane`
    uses `CachedVettedHostLookup`; backend builds requests with `build_upstream_request_cached`;
    HTTPS SNI waits in `TlsResolving` for a cache answer before MITM handshake, and passthrough
    waits in `RawResolving`, so wildcard hosts work on the first HTTPS request without blocking
    a worker loop. Startup prewarms concrete configured hosts; a first plain-HTTP request to an
    unresolved wildcard host fails closed with 503 `dns_unavailable` until the background answer
    lands.
  - Auth caches are `Shared<Mutex<...>>`: request paths use `peek_*` only. File secrets/HMAC keys
    prewarm at startup and refresh in the background; OAuth2/GCP/SSO refresh runs in
    `auth_refresh_worker` (fast 25ms retry burst only while every network attempt fails, then 1s).
    Startup prewarm is file-only (no network calls); first requests use cache and fail closed 500
    until the background worker fills it.
  - Audit lines enqueue to a bounded 4096-entry `Channel<str>`; `audit_writer` is the only proxy
    path touching stdout. If the queue is full, audit lines are dropped rather than stalling a loop.
  - Upstream TLS roots are loaded once at startup into `PreloadedTlsRoots`; `PipeLane` never reads
    CA files on the reactor thread.
- Remaining synchronous calls are intentionally off-loop/startup/background only: config/CA/root
  file reads and listener setup at startup, the background DNS/auth/audit worker tasks, and direct
  test helpers (`build_upstream_request`, `VettedHostLookup`, `resolve_for_check`).
- Verification: `blood check`, `blood test` (166 tests), `blood build`, `scripts/smoke.sh`, and
  `my-nix-flake/scripts/check-agent-egress.sh local` all pass; secret/config invariants unchanged.
