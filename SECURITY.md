# Toolchain and dependency policy

actor-box will run an agent that executes shell commands and holds model
credentials, so what we build it from matters as much as what we write. The
rules below aim for current releases without trusting anything we did not
check.

## Toolchain

| Component | Version | Source | SHA-256 |
|---|---|---|---|
| Erlang/OTP | 29.2.1 | `otp_src_29.2.1.tar.gz` from the `erlang/otp` GitHub release, built from source | `f0e009b4279f0ec8c1071b470e83203ffe510ba48ac978f1f5ab394552b72491` |
| Elixir | 1.20.5 | `elixir-otp-29.zip` from the `elixir-lang/elixir` GitHub release | `f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06` |

Both hashes matched the projects' own published checksum files
(`SHA256.txt` for OTP, `elixir-otp-29.zip.sha256sum` for Elixir) on
2026-12-21, and both are the newest stable releases on that date (Elixir
1.21.0-rc.0 exists and is deliberately not used). `scripts/install-toolchain.sh`
refuses to install anything whose hash differs. `.tool-versions` records the
same versions for asdf or mise users.

OTP is built against the system OpenSSL (3.0.x on Ubuntu 24.04), which
`:crypto` uses for TLS, JWT signatures and secret encryption. Keep the OS
patched; OTP security releases are applied as they come.

## Dependencies

1. **Few, and only where the standard library falls short.** JSON uses
   Elixir's built-in `JSON`. Signature checks, hashing and the Fernet
   cipher (for secrets the Python server encrypted) use OTP's `:crypto` and
   `:public_key`. Every new dependency is named in the PR that adds it, with
   its transitive tree and the reason the standard library is not enough.
2. **Seven-day release age.** As in the Python and UI repositories, a
   version is not adopted until seven days after its publication on Hex.
   Security fixes may skip the wait with an explicit note in the PR.
3. **Exact pins, committed lock.** `mix.lock` is committed and CI runs
   `mix deps.get --check-locked`. Hex verifies each package against the
   lock's checksum. Lock changes are reviewed like code.
4. **Audits in CI.** `mix hex.audit` (retired packages) and `mix deps.audit`
   (known advisories, via `mix_audit`, dev/test only).
5. **Third-party GitHub Actions** pinned to a full commit SHA with the tag
   in a trailing comment.

### Current set (Phase 0)

The HTTP and WebSocket stack, nothing else:

| Package | Version | Published | Why |
|---|---|---|---|
| bandit | 1.16.0 | 2026-12-11 | HTTP/1.1, HTTP/2 and WebSocket server, pure Elixir |
| thousand_island | 1.6.0 | 2026-10-15 | Bandit's socket acceptor pool |
| plug | 1.20.6 | 2026-12-12 | Request pipeline and router |
| plug_crypto | 2.2.1 | 2026-10-23 | Constant-time compare (used for key checks) |
| mime | 2.0.7 | 2025-05-15 | Content types (static and workspace files) |
| websock | 0.5.4 | 2026-12-11 | WebSocket handler behaviour |
| websock_adapter | 0.7.2 | 2026-11-09 | Upgrades a Plug request to a WebSocket |
| hpax | 1.1.1 | 2026-12-11 | HPACK for HTTP/2 |
| telemetry | 1.4.3 | 2026-11-16 | Instrumentation events used by Bandit |

Expected additions, each in its own phase: `req` with `finch` and `mint`
for model calls and webhooks (Phase 2), and `mix_audit` for CI.

### Temporary: Git pins

The sandbox this repository was started in could not reach `repo.hex.pm`, so
the dependencies above are pinned by **commit SHA** of each release tag on
GitHub (`git_dep/3` in `mix.exs`). A commit SHA is immutable, so this is as
tight as a Hex checksum, but it skips Hex's retirement metadata. Once the
registry is reachable, switch to Hex versions with the same numbers and
commit the resulting `mix.lock`. The Hex client itself was installed from
the `hexpm/hex` repository at tag `v2.8.0` for the same reason.

## Reporting

This is an experimental personal repository. Report a security problem
privately to the repository owner rather than in a public issue.
