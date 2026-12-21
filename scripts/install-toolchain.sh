#!/usr/bin/env bash
# Install the pinned Erlang/OTP and Elixir into /opt, verifying every download
# against a SHA-256 recorded here. A mismatch stops the script.
#
# OTP is built from the release's source tarball; Elixir uses the release's
# precompiled zip for this OTP major. To move to a new release, update the
# versions and hashes together, after checking them against the project's
# published SHA256 files (see SECURITY.md).
set -euo pipefail

OTP_VERSION=29.2.1
OTP_SHA256=f0e009b4279f0ec8c1071b470e83203ffe510ba48ac978f1f5ab394552b72491
ELIXIR_VERSION=1.20.5
ELIXIR_SHA256=f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06
PREFIX=${PREFIX:-/opt}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch() { # url sha256 dest
  curl -sSfL "$1" -o "$3"
  echo "$2  $3" | sha256sum --check --strict -
}

if [ ! -x "$PREFIX/otp-$OTP_VERSION/bin/erl" ]; then
  fetch "https://github.com/erlang/otp/releases/download/OTP-$OTP_VERSION/otp_src_$OTP_VERSION.tar.gz" \
    "$OTP_SHA256" "$work/otp.tar.gz"
  tar -xzf "$work/otp.tar.gz" -C "$work"
  (cd "$work/otp_src_$OTP_VERSION" &&
    ./configure --prefix="$PREFIX/otp-$OTP_VERSION" --without-javac --without-wx \
      --without-odbc --without-debugger --without-observer --without-et >/dev/null &&
    make -j"$(nproc)" >/dev/null && make install >/dev/null)
fi

if [ ! -x "$PREFIX/elixir-$ELIXIR_VERSION/bin/elixir" ]; then
  otp_major=${OTP_VERSION%%.*}
  fetch "https://github.com/elixir-lang/elixir/releases/download/v$ELIXIR_VERSION/elixir-otp-$otp_major.zip" \
    "$ELIXIR_SHA256" "$work/elixir.zip"
  mkdir -p "$PREFIX/elixir-$ELIXIR_VERSION"
  unzip -q "$work/elixir.zip" -d "$PREFIX/elixir-$ELIXIR_VERSION"
fi

cat <<MSG
Installed. Add to your shell:
  export PATH=$PREFIX/otp-$OTP_VERSION/bin:$PREFIX/elixir-$ELIXIR_VERSION/bin:\$PATH
  export LANG=C.UTF-8 ELIXIR_ERL_OPTIONS=+fnu
MSG
