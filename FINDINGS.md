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
