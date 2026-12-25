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
