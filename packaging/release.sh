#!/bin/sh
# Build only from the explicit allowlist supplied by Make. Do not package the
# inherited network client, personal data, or stale contents of target/dist.
set -eu
export COPYFILE_DISABLE=1 LC_ALL=C
umask 022

sha256_hash() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$@"
    else
        echo 'Need sha256sum or shasum to generate SHA256SUMS' >&2
        exit 1
    fi
}

if [ $# -lt 3 ]; then
    echo 'Usage: release.sh CORE TARGET SOURCE.el...' >&2
    exit 2
fi

core=$1
target=$2
shift 2

case "$target" in
    *-apple-darwin|*-linux-gnu|*-linux-musl) ;;
    *) echo "Unsupported preview target: $target" >&2; exit 1 ;;
esac

if [ ! -x "$core" ]; then
    echo "Core executable not found or not executable: $core" >&2
    exit 1
fi

version=$("$core" --version)
version=${version#leetcode-versed-core }
case "$version" in
    ''|*[!0-9.]*) echo 'Expected a numeric core version' >&2; exit 1 ;;
esac

rpc_version=$(sed -n 's/^(defconst leetcode-versed-version "\([^"]*\)".*/\1/p' leetcode-versed-rpc.el)
if [ "$rpc_version" != "$version" ] || ! grep -Fxq ";; Version: $version" leetcode-versed.el; then
    echo "Frontend and core must both be version $version" >&2
    exit 1
fi

package_requires=$(sed -n 's/^;; Package-Requires: //p' leetcode-versed.el)
if [ -z "$package_requires" ]; then
    echo 'Missing Package-Requires header in leetcode-versed.el' >&2
    exit 1
fi

dist=${VERSED_DIST:-$PWD/core/target/dist/preview/$version}
stage=$(mktemp -d "${TMPDIR:-/tmp}/versed-preview.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT

name=leetcode-versed-$version-$target
package=leetcode-versed-$version
root=$stage/$name
lisp=share/emacs/site-lisp/leetcode-versed
data=share/leetcode-versed
mkdir -p "$dist" "$root/bin" "$root/$lisp" "$root/$data" "$stage/$package"

install -m 755 packaging/install.sh "$root/install.sh"
install -m 755 "$core" "$root/bin/leetcode-versed-core"

has_main=0
has_rpc=0
has_compat=0
for file in "$@"; do
    if [ ! -f "$file" ]; then
        echo "Missing Lisp source file: $file" >&2
        exit 1
    fi
    base=${file##*/}
    case "$base" in
        leetcode.el)
            echo "Refusing to package legacy leetcode.el: $file" >&2
            exit 1
            ;;
        leetcode-versed.el)
            has_main=1
            ;;
        leetcode-versed-rpc.el)
            has_rpc=1
            ;;
        leetcode-versed-compat.el)
            has_compat=1
            ;;
        leetcode-versed-*.el)
            ;;
        *)
            echo "Unexpected source file outside leetcode-versed namespace: $file" >&2
            exit 1
            ;;
    esac
    if [ -e "$root/$lisp/$base" ]; then
        echo "Duplicate source filename: $base" >&2
        exit 1
    fi
    install -m 644 "$file" "$root/$lisp/$base"
done

if [ "$has_main" -eq 0 ] || [ "$has_rpc" -eq 0 ] || [ "$has_compat" -eq 0 ]; then
    echo 'Source list must include the main, RPC and compatibility libraries' >&2
    exit 1
fi

if [ -e "$root/$lisp/leetcode.el" ]; then
    echo 'Refusing to ship leetcode.el in distribution' >&2
    exit 1
fi

install -m 644 fixtures/campaign.json "$root/$data/campaign.json"
install -m 644 LICENSE "$root/$data/LICENSE"

(
    cd "$root"
    sha256_hash install.sh bin/leetcode-versed-core "$lisp"/*.el "$data"/* > SHA256SUMS
)

cp "$root/$lisp"/*.el LICENSE "$stage/$package/"
printf '%s\n' \
    ';;; -*- lexical-binding: t; no-byte-compile: t; -*-' \
    "(define-package \"leetcode-versed\" \"$version\" \"Offline LeetCode practice workspace\" '$package_requires)" \
    > "$stage/$package/leetcode-versed-pkg.el"

python3 -I packaging/archives.py pack "$stage/$package" "$root"
(
    cd "$stage"
    sha256_hash "$package.tar" "$name.tar.gz" > SHA256SUMS
)
python3 -I test/versed-artifacts.py "$stage"
(
    cd "$stage"
    mv "$package.tar" "$name.tar.gz" "$dist/"
    mv SHA256SUMS "$dist/"
)

printf 'Local preview built in %s\n' "$dist"
