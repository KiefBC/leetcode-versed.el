#!/bin/sh
# Exercise the distributed files, never the loose developer build.
set -eu

sha256_check() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c "$1"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -c "$1"
    else
        echo 'Need sha256sum or shasum to verify SHA256SUMS' >&2
        exit 1
    fi
}

repo=$PWD
version=$(sed -n 's/^;; Version: //p' leetcode-versed.el)
dist=${VERSED_DIST:-$repo/core/target/dist/preview/$version}
temp=$(mktemp -d "${TMPDIR:-/tmp}/versed-check.XXXXXXXX")
cleanup() {
    chmod -R u+rwx "$temp" 2>/dev/null || true
    rm -rf "$temp"
}
trap cleanup EXIT

cd "$dist"
sha256_check SHA256SUMS
bundle=$(awk '/\.tar\.gz$/ { f = $2; sub(/^\*/, "", f); print f }' SHA256SUMS)
package=$(awk '/\.tar$/ { f = $2; sub(/^\*/, "", f); print f }' SHA256SUMS)
tar -xzf "$bundle" -C "$temp"
bundle_dir=$temp/${bundle%.tar.gz}
installer=$bundle_dir/install.sh

case "${1:-}" in
    install)
        [ $# -ge 2 ] || { echo 'Usage: distribution.sh install PREFIX' >&2; exit 2; }
        sh "$installer" "$2"
        exit
        ;;
    verify|verify-sandbox) ;;
    *) exit 2 ;;
esac

# Validate package identity and archive layout.
if [ "$package" != "leetcode-versed-$version.tar" ]; then
    echo "Expected package archive leetcode-versed-$version.tar, got: $package" >&2
    exit 1
fi
case "$bundle" in
    "leetcode-versed-$version-"*.tar.gz) ;;
    *) echo "Unexpected bundle archive: $bundle" >&2; exit 1 ;;
esac

pkg_entries=$(tar -tf "$dist/$package")
printf '%s\n' "$pkg_entries" | grep -Fxq "leetcode-versed-$version/leetcode-versed-pkg.el" || {
    echo "Package archive missing leetcode-versed-pkg.el" >&2
    exit 1
}
printf '%s\n' "$pkg_entries" | grep -Fxq "leetcode-versed-$version/leetcode-versed-compat.el" || {
    echo "Package archive missing leetcode-versed-compat.el" >&2
    exit 1
}
if printf '%s\n' "$pkg_entries" | grep -Eq '(^|/)leetcode(-pkg)?\.el$'; then
    echo "Package archive must not contain legacy leetcode.el or leetcode-pkg.el" >&2
    exit 1
fi

emacs=$(command -v "${EMACS:-emacs}")
lisp_rel=share/emacs/site-lisp/leetcode-versed
data_rel=share/leetcode-versed

# Verify Cask aligns with leetcode-versed package identity.
VERSED_CASK="$repo/Cask" "$emacs" -Q --batch -l "$repo/test/versed-package.el" \
    --eval '(versed-test-cask (getenv "VERSED_CASK"))'

# 1. Clean scratch installation (prefix with spaces).
prefix="$temp/clean install"
sh "$installer" "$prefix"
[ -f "$prefix/$lisp_rel/leetcode-versed.el" ]
[ -f "$prefix/$lisp_rel/leetcode-versed-compat.el" ]
[ ! -e "$prefix/$lisp_rel/leetcode.el" ]
[ -f "$prefix/$data_rel/MANIFEST" ]

if [ "$1" = verify-sandbox ]; then
    # Keep the Docker CLI and its context, hide all host compilers.
    "$prefix/bin/leetcode-versed-core" --build-sandbox
    ln -s "$(command -v docker)" "$prefix/bin/docker"
    mkdir -p "$temp/sandbox-home"
    cd "$temp/sandbox-home"
    DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}" HOME="$PWD" PATH="$prefix/bin" \
        "$emacs" -Q --batch -L "$prefix/$lisp_rel" -L "$repo/test" \
        -l versed-sandbox --eval '(ert-run-tests-batch-and-exit "versed-sandbox-")'
    exit
fi

# Empty or relative environment overrides must never put state under cwd.
mkdir -p "$temp/defaults"
for invalid_dir in "" "some-relative-directory"; do
    HOME="$temp/defaults" XDG_DATA_HOME="$invalid_dir" LEETCODE_VERSED_PROFILE="" \
        "$emacs" -Q --batch -L "$prefix/$lisp_rel" -l leetcode-versed-rpc \
        --eval '(unless (and (equal leetcode-versed-profile "local")
                             (equal leetcode-versed-database-file
                                    (expand-file-name "~/.local/share/leetcode-versed/practice.sqlite3")))
                  (error "Unsafe practice defaults in a clean Emacs process"))'
done

# 2. Corruption checks: damaged payload and stripped SHA256SUMS entry must fail cleanly.
corrupt_bundle="$temp/corrupt-bundle"
cp -R "$bundle_dir" "$corrupt_bundle"
printf '\ncorrupt\n' >> "$corrupt_bundle/$data_rel/campaign.json"
if sh "$corrupt_bundle/install.sh" "$temp/rejected" >/dev/null 2>&1 || [ -e "$temp/rejected" ]; then
    echo 'Corrupt bundle was not rejected before installation' >&2
    exit 1
fi
# Corrupt bundle against an existing prefix must leave it untouched.
before_campaign=$(cat "$prefix/$data_rel/campaign.json")
if sh "$corrupt_bundle/install.sh" "$prefix" >/dev/null 2>&1; then
    echo 'Corrupt bundle was not rejected on upgrade' >&2
    exit 1
fi
[ "$(cat "$prefix/$data_rel/campaign.json")" = "$before_campaign" ]

stripped_bundle="$temp/stripped-bundle"
cp -R "$bundle_dir" "$stripped_bundle"
grep -v "$data_rel/campaign.json" "$stripped_bundle/SHA256SUMS" > "$stripped_bundle/SHA256SUMS.new"
mv "$stripped_bundle/SHA256SUMS.new" "$stripped_bundle/SHA256SUMS"
printf '\ntampered\n' >> "$stripped_bundle/$data_rel/campaign.json"
if sh "$stripped_bundle/install.sh" "$temp/rejected-stripped" >/dev/null 2>&1 || [ -e "$temp/rejected-stripped" ]; then
    echo 'Bundle with missing SHA256SUMS entry was not rejected' >&2
    exit 1
fi

# 3. Scratch upgrade regression: stale .elc shadowing, obsolete owned files, and user file preservation.
upgrade_prefix="$temp/upgrade prefix"
sh "$installer" "$upgrade_prefix"

# Plant stale bytecode .elc that would shadow the upgraded .el source.
cat > "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el" <<'EOF'
;;; leetcode-versed-rpc.el --- Stale prior version -*- lexical-binding: t; -*-
(defconst leetcode-versed-version "0.0.1-stale")
(provide 'leetcode-versed-rpc)
EOF
"$emacs" -Q --batch -f batch-byte-compile "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el"
[ -f "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.elc" ]

# Confirm stale .elc actually shadows before upgrade.
stale_ver=$("$emacs" -Q --batch -L "$upgrade_prefix/$lisp_rel" \
    --eval '(progn (require '\''leetcode-versed-rpc) (princ leetcode-versed-version))')
[ "$stale_ver" = "0.0.1-stale" ]

# Plant an obsolete module and a locally modified copy of the old preview shim.
cat > "$upgrade_prefix/$lisp_rel/leetcode-versed-obsolete.el" <<'EOF'
;;; leetcode-versed-obsolete.el --- Removed module -*- lexical-binding: t; -*-
(provide 'leetcode-versed-obsolete)
EOF
"$emacs" -Q --batch -f batch-byte-compile "$upgrade_prefix/$lisp_rel/leetcode-versed-obsolete.el"
printf '%s\n' "$lisp_rel/leetcode-versed-obsolete.el" >> "$upgrade_prefix/$data_rel/MANIFEST"

cat > "$upgrade_prefix/$lisp_rel/leetcode.el" <<'EOF'
;;; leetcode.el --- Compatibility commands for the Versed preview -*- lexical-binding: t; -*-
(defconst my-legacy-preference t)
(provide 'leetcode)
EOF
"$emacs" -Q --batch -f batch-byte-compile "$upgrade_prefix/$lisp_rel/leetcode.el"

# Plant user-owned files across all three directories (including user .elc).
cat > "$upgrade_prefix/$lisp_rel/user-helper.el" <<'EOF'
;;; user-helper.el --- User file -*- lexical-binding: t; -*-
(defconst user-helper-sentinel 'preserved)
(provide 'user-helper)
EOF
"$emacs" -Q --batch -f batch-byte-compile "$upgrade_prefix/$lisp_rel/user-helper.el"
printf '#!/bin/sh\necho user-tool\n' > "$upgrade_prefix/bin/user-tool"
chmod 755 "$upgrade_prefix/bin/user-tool"
printf 'keep my notes\n' > "$upgrade_prefix/$data_rel/user-notes.txt"

# Run the upgrade.
sh "$installer" "$upgrade_prefix"

# Stale .elc and obsolete owned files must be gone; fresh source must load.
[ ! -e "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.elc" ]
[ ! -e "$upgrade_prefix/$lisp_rel/leetcode-versed-obsolete.el" ]
[ ! -e "$upgrade_prefix/$lisp_rel/leetcode-versed-obsolete.elc" ]
[ -f "$upgrade_prefix/$lisp_rel/leetcode.elc" ]
grep -Fxq '(defconst my-legacy-preference t)' "$upgrade_prefix/$lisp_rel/leetcode.el"
upgraded_ver=$("$emacs" -Q --batch -L "$upgrade_prefix/$lisp_rel" \
    --eval '(progn (require '\''leetcode-versed-rpc) (princ leetcode-versed-version))')
[ "$upgraded_ver" = "$version" ]

# User files (including their .elc) must remain intact.
[ -f "$upgrade_prefix/$lisp_rel/user-helper.el" ]
[ -f "$upgrade_prefix/$lisp_rel/user-helper.elc" ]
[ -x "$upgrade_prefix/bin/user-tool" ]
[ "$(cat "$upgrade_prefix/$data_rel/user-notes.txt")" = "keep my notes" ]

# A non-Versed user-created leetcode.el in site-lisp must NOT be deleted.
printf ';;; leetcode.el --- User custom file\n' > "$upgrade_prefix/$lisp_rel/leetcode.el"
sh "$installer" "$upgrade_prefix"
[ -f "$upgrade_prefix/$lisp_rel/leetcode.el" ]
grep -Fxq ';;; leetcode.el --- User custom file' "$upgrade_prefix/$lisp_rel/leetcode.el"

# Invalid path traversal in MANIFEST must be rejected without deleting outside files.
printf 'outside-keep\n' > "$upgrade_prefix/outside-keep"
cp "$upgrade_prefix/$data_rel/MANIFEST" "$temp/saved-manifest"
printf '../outside-keep\n' >> "$upgrade_prefix/$data_rel/MANIFEST"
if sh "$installer" "$upgrade_prefix" >/dev/null 2>&1; then
    echo 'Installer did not reject invalid path traversal in MANIFEST' >&2
    exit 1
fi
[ -f "$upgrade_prefix/outside-keep" ]
mv "$temp/saved-manifest" "$upgrade_prefix/$data_rel/MANIFEST"

# A corrupt old manifest must never claim user files, even in package directories.
for unowned in "$lisp_rel/user-helper.el" "$data_rel/user-notes.txt" "$lisp_rel/leetcode.el"; do
    cp "$upgrade_prefix/$data_rel/MANIFEST" "$temp/saved-manifest"
    printf '%s\n' "$unowned" >> "$upgrade_prefix/$data_rel/MANIFEST"
    if sh "$installer" "$upgrade_prefix" >/dev/null 2>&1; then
        echo "Installer accepted an unrelated file in MANIFEST: $unowned" >&2
        exit 1
    fi
    [ -f "$upgrade_prefix/$unowned" ]
    mv "$temp/saved-manifest" "$upgrade_prefix/$data_rel/MANIFEST"
done

# Renaming a file onto a directory symlink can silently write outside the prefix.
mkdir "$temp/unrelated"
mv "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el" "$temp/saved-rpc"
ln -s "$temp/unrelated" "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el"
if sh "$installer" "$upgrade_prefix" >/dev/null 2>&1; then
    echo 'Installer accepted a directory symlink as a Lisp destination' >&2
    exit 1
fi
[ -z "$(ls -A "$temp/unrelated")" ]
unlink "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el"
mv "$temp/saved-rpc" "$upgrade_prefix/$lisp_rel/leetcode-versed-rpc.el"

# 4. Mid-commit rollback regression test (when running non-root).
if [ "$(id -u)" -ne 0 ]; then
    rollback_prefix="$temp/rollback prefix"
    sh "$installer" "$rollback_prefix"
    printf ';;; prior-rpc-sentinel\n' > "$rollback_prefix/$lisp_rel/leetcode-versed-rpc.el"
    printf 'prior-elc-sentinel\n' > "$rollback_prefix/$lisp_rel/leetcode-versed-rpc.elc"
    printf ';;; prior-old-sentinel\n' > "$rollback_prefix/$lisp_rel/leetcode-versed-old.el"
    printf 'prior-old-elc-sentinel\n' > "$rollback_prefix/$lisp_rel/leetcode-versed-old.elc"
    printf '%s\n' "$lisp_rel/leetcode-versed-old.el" >> "$rollback_prefix/$data_rel/MANIFEST"
    printf ';;; user-stay\n' > "$rollback_prefix/$lisp_rel/user-stay.el"
    cp "$rollback_prefix/$data_rel/MANIFEST" "$temp/rollback-manifest-before"

    # Make bin read-only so staging/lisp/data commits run and then bin commit fails.
    chmod 500 "$rollback_prefix/bin"
    if sh "$installer" "$rollback_prefix" >/dev/null 2>&1; then
        chmod 755 "$rollback_prefix/bin"
        echo 'Installer unexpectedly succeeded with read-only bin directory' >&2
        exit 1
    fi
    chmod 755 "$rollback_prefix/bin"

    # Every prior package file, stale .elc, obsolete file, MANIFEST, and user file must be intact.
    [ "$(cat "$rollback_prefix/$lisp_rel/leetcode-versed-rpc.el")" = ";;; prior-rpc-sentinel" ]
    [ "$(cat "$rollback_prefix/$lisp_rel/leetcode-versed-rpc.elc")" = "prior-elc-sentinel" ]
    [ "$(cat "$rollback_prefix/$lisp_rel/leetcode-versed-old.el")" = ";;; prior-old-sentinel" ]
    [ "$(cat "$rollback_prefix/$lisp_rel/leetcode-versed-old.elc")" = "prior-old-elc-sentinel" ]
    [ "$(cat "$rollback_prefix/$lisp_rel/user-stay.el")" = ";;; user-stay" ]
    cmp -s "$rollback_prefix/$data_rel/MANIFEST" "$temp/rollback-manifest-before"
    # No leftover staging directories.
    if find "$rollback_prefix" -name '.install-stage.*' | grep -q .; then
        echo 'Leftover install staging directory after rollback' >&2
        exit 1
    fi
fi

# 5. Isolated package.el verification: clean install + two-process legacy coexistence.
export XDG_DATA_HOME="$temp/data" XDG_CONFIG_HOME="$temp/config"
export LEETCODE_VERSED_PROFILE=local
unset LEETCODE_VERSED_ROOT EMACSLOADPATH
export VERSED_BIN="$prefix/bin" TMPDIR="$temp/tmp"
mkdir -p "$temp/home-clean" "$temp/home-coexist" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$TMPDIR"

HOME="$temp/home-clean" VERSED_PACKAGE="$dist/$package" \
    sh -c 'cd "$HOME" && exec "$1" -Q --batch -l "$2/test/versed-package.el" --eval "(versed-test-package (getenv \"VERSED_PACKAGE\"))"' \
    _ "$emacs" "$repo"

# Two fresh Emacs processes sharing a package-user-dir with an inert date-versioned legacy leetcode package.
HOME="$temp/home-coexist" VERSED_PACKAGE="$dist/$package" \
    sh -c 'cd "$HOME" && exec "$1" -Q --batch -l "$2/test/versed-package.el" --eval "(versed-test-coexistence-install (getenv \"VERSED_PACKAGE\"))"' \
    _ "$emacs" "$repo"

HOME="$temp/home-coexist" \
    sh -c 'cd "$HOME" && exec "$1" -Q --batch -l "$2/test/versed-package.el" --eval "(versed-test-coexistence-reload)"' \
    _ "$emacs" "$repo"

# 6. End-to-end release smoke tests against the installed site-lisp and PATH core.
export HOME="$temp/home-smoke"
mkdir -p "$HOME"
cd "$HOME"
PATH="$prefix/bin" "$emacs" -Q --batch -L "$prefix/$lisp_rel" \
    -l "$repo/test/versed-release-smoke.el" -f ert-run-tests-batch-and-exit
