#!/bin/sh
# Rust embeds paths in panic locations even in optimized builds. Pass each
# mapping as one flag, including when the checkout or HOME contains spaces.
set -eu

separator=$(printf '\037')
flags=${CARGO_ENCODED_RUSTFLAGS-}
if [ -z "${CARGO_ENCODED_RUSTFLAGS+x}" ]; then
    flags=$(printf '%s' "${RUSTFLAGS-${CARGO_BUILD_RUSTFLAGS-}}" | tr -s '[:space:]' '\037')
fi
remap() {
    [ -n "$1" ] && [ "$1" != / ] || return 0
    flags="${flags:+$flags$separator}--remap-path-prefix=$1=/build/$2"
}
# rustc chooses the last matching prefix.
remap "${HOME-}" home
remap "${CARGO_HOME-}" cargo
remap "${RUSTUP_HOME-}" rustup
remap "$(dirname "$PWD")" leetcode-versed
remap "$(dirname "$(pwd -P)")" leetcode-versed
export CARGO_ENCODED_RUSTFLAGS="$flags"
exec "$@"
