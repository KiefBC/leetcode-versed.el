#!/bin/sh
# Run from the unpacked preview. No downloads and no edits to editor config.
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

verify_in_sums() {
    awk -v target="$1" '
        {
            file = $0
            sub(/^[0-9a-fA-F]+[[:space:]]+\*?/, "", file)
            if (file == target) found = 1
        }
        END { exit (found ? 0 : 1) }
    ' SHA256SUMS
}

validate_owned_rel() {
    case "$1" in
        bin/leetcode-versed-core|"$data/LICENSE"|"$data/campaign.json") return 0 ;;
        "$lisp/leetcode-versed.el"|"$lisp"/leetcode-versed-*.el)
            # A shell glob can also match path separators.
            case "${1#"$lisp"/}" in
                *[!A-Za-z0-9._-]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

list_contains() {
    grep -Fxq -- "$1" "$2" 2>/dev/null
}

prefix=${1-"$HOME/.local"}
case "$prefix" in
    /*) ;;
    *) echo 'Use an absolute installation prefix.' >&2; exit 1 ;;
esac
case "$prefix" in
    *"
"*) echo 'Installation prefix must not contain newlines.' >&2; exit 1 ;;
esac

cd "$(dirname "$0")"
if [ ! -f SHA256SUMS ]; then
    echo 'Missing SHA256SUMS in bundle.' >&2
    exit 1
fi
sha256_check SHA256SUMS

lisp=share/emacs/site-lisp/leetcode-versed
data=share/leetcode-versed
manifest_rel=$data/MANIFEST

if [ -e "$lisp/leetcode.el" ]; then
    echo 'Bundle must not install legacy leetcode.el.' >&2
    exit 1
fi

for required in bin/leetcode-versed-core "$lisp/leetcode-versed.el" \
    "$lisp/leetcode-versed-rpc.el" "$data/campaign.json" "$data/LICENSE"; do
    if [ ! -f "$required" ]; then
        echo "Missing required bundle file: $required" >&2
        exit 1
    fi
done

for src in "$lisp"/*.el; do
    base=${src##*/}
    case "$base" in
        leetcode-versed.el|leetcode-versed-*.el) ;;
        *) echo "Unexpected Lisp file in bundle: $src" >&2; exit 1 ;;
    esac
    if ! verify_in_sums "$src"; then
        echo "Bundle file missing from SHA256SUMS: $src" >&2
        exit 1
    fi
done

for required in bin/leetcode-versed-core "$data/campaign.json" "$data/LICENSE"; do
    if ! verify_in_sums "$required"; then
        echo "Bundle file missing from SHA256SUMS: $required" >&2
        exit 1
    fi
done

# Validate any prior installed MANIFEST before writing to prefix.
old_manifest=$prefix/$manifest_rel
if [ -e "$old_manifest" ] || [ -L "$old_manifest" ]; then
    if [ ! -f "$old_manifest" ] || [ -L "$old_manifest" ]; then
        echo "Existing manifest is not a regular file: $old_manifest" >&2
        exit 1
    fi
    while IFS= read -r rel || [ -n "$rel" ]; do
        [ -n "$rel" ] || continue
        if ! validate_owned_rel "$rel"; then
            echo "Refusing to process invalid manifest entry: $rel" >&2
            exit 1
        fi
    done < "$old_manifest"
fi

# Ensure no target file path is a real directory before modifying anything.
for target_rel in bin/leetcode-versed-core "$lisp"/*.el "$data/campaign.json" "$data/LICENSE" "$manifest_rel"; do
    if [ -L "$prefix/$target_rel" ] || { [ -e "$prefix/$target_rel" ] && [ ! -f "$prefix/$target_rel" ]; }; then
        echo "Expected a regular file at $prefix/$target_rel" >&2
        exit 1
    fi
done

created_dirs=''
stage=''
committed=0

ensure_dir() {
    target_dir=$1
    [ -d "$target_dir" ] && return 0
    missing=''
    cur=$target_dir
    while [ ! -d "$cur" ]; do
        missing="$cur
$missing"
        next=$(dirname "$cur")
        [ "$next" = "$cur" ] && break
        cur=$next
    done
    old_ifs=$IFS
    IFS='
'
    set -f
    for d in $missing; do
        set +f
        IFS=$old_ifs
        [ -n "$d" ] || continue
        mkdir "$d"
        created_dirs="$d
$created_dirs"
        IFS='
'
        set -f
    done
    set +f
    IFS=$old_ifs
}

cleanup_or_rollback() {
    status=$?
    trap - EXIT INT HUP TERM
    set +e
    rollback_failed=0
    if [ "$committed" -eq 0 ] && [ -n "$stage" ] && [ -d "$stage" ]; then
        if [ -f "$stage/backed-up.list" ]; then
            while IFS= read -r rel || [ -n "$rel" ]; do
                [ -n "$rel" ] || continue
                bak=$stage/backup/$rel
                dst=$prefix/$rel
                if [ -e "$bak" ] || [ -L "$bak" ]; then
                    if [ ! -L "$bak" ] && [ -f "$dst" ] && [ ! -L "$dst" ] && cmp -s "$bak" "$dst"; then
                        continue
                    fi
                    mv -f "$bak" "$dst" || rollback_failed=1
                fi
            done < "$stage/backed-up.list"
        fi
        if [ -f "$stage/created.list" ]; then
            while IFS= read -r rel || [ -n "$rel" ]; do
                [ -n "$rel" ] || continue
                dst=$prefix/$rel
                if [ -e "$dst" ] || [ -L "$dst" ]; then
                    rm -f "$dst" || rollback_failed=1
                fi
            done < "$stage/created.list"
        fi
    fi
    if [ -n "$stage" ] && [ -d "$stage" ]; then
        if [ "$rollback_failed" -ne 0 ]; then
            echo "Could not fully restore previous installation. Backups kept at $stage/backup" >&2
            exit 1
        fi
        rm -rf "${stage:?}"
    fi
    if [ "$committed" -eq 0 ] && [ -n "$created_dirs" ]; then
        printf '%s' "$created_dirs" | while IFS= read -r dir; do
            [ -n "$dir" ] && rmdir "$dir" 2>/dev/null || true
        done
    fi
    exit "$status"
}
trap cleanup_or_rollback EXIT
trap 'exit 1' INT HUP TERM

ensure_dir "$prefix/bin"
ensure_dir "$prefix/$lisp"
ensure_dir "$prefix/$data"

stage=$(mktemp -d "$prefix/$data/.install-stage.XXXXXXXX")
: > "$stage/lisp.list"
: > "$stage/other.list"
: > "$stage/manifest.new"
: > "$stage/remove.list"
: > "$stage/backed-up.list"
: > "$stage/created.list"

for src in "$lisp"/*.el; do
    printf '%s\n' "$src" >> "$stage/lisp.list"
    printf '%s\n' "$src" >> "$stage/manifest.new"
done
for rel in "$data/campaign.json" "$data/LICENSE" bin/leetcode-versed-core; do
    printf '%s\n' "$rel" >> "$stage/other.list"
    printf '%s\n' "$rel" >> "$stage/manifest.new"
done
printf '%s\n' "$manifest_rel" >> "$stage/other.list"

add_remove_if_present() {
    cand=$1
    if [ -e "$prefix/$cand" ] || [ -L "$prefix/$cand" ]; then
        if [ -d "$prefix/$cand" ] && [ ! -L "$prefix/$cand" ]; then
            echo "Refusing to remove directory: $prefix/$cand" >&2
            exit 1
        fi
        if ! list_contains "$cand" "$stage/remove.list"; then
            printf '%s\n' "$cand" >> "$stage/remove.list"
        fi
    fi
}

# Remove matched stale .elc bytecode for every Lisp file in this release.
while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    add_remove_if_present "${rel}c"
done < "$stage/lisp.list"

# Remove obsolete package-owned files (and their matched .elc) from prior MANIFEST.
if [ -f "$old_manifest" ]; then
    while IFS= read -r rel || [ -n "$rel" ]; do
        [ -n "$rel" ] || continue
        if ! list_contains "$rel" "$stage/manifest.new"; then
            add_remove_if_present "$rel"
        fi
        case "$rel" in
            *.el) add_remove_if_present "${rel}c" ;;
        esac
    done < "$old_manifest"
fi

# Retire only the exact old Versed preview shim leetcode.el (never a user file).
old_shim_rel=$lisp/leetcode.el
if [ -f "$prefix/$old_shim_rel" ] && [ ! -L "$prefix/$old_shim_rel" ]; then
    # Both 0.1.0 and 0.5.0 shipped this file. Preserve locally edited copies.
    shim_hash=2fad0e1c2b2f22d0bea7b5df52790e0fe8dcb7932d14e3c3d594e70b9932ede2
    if (cd "$prefix" && printf '%s  %s\n' "$shim_hash" "$old_shim_rel" | sha256_check -) >/dev/null 2>&1; then
        add_remove_if_present "$old_shim_rel"
        add_remove_if_present "${old_shim_rel}c"
    fi
fi

# Stage all new files into $stage/new before modifying any live file in $prefix.
while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    mkdir -p "$stage/new/$(dirname "$rel")"
    install -m 644 "$rel" "$stage/new/$rel"
done < "$stage/lisp.list"

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    mkdir -p "$stage/new/$(dirname "$rel")"
    if [ "$rel" = "$manifest_rel" ]; then
        install -m 644 "$stage/manifest.new" "$stage/new/$rel"
    elif [ "$rel" = bin/leetcode-versed-core ]; then
        install -m 755 "$rel" "$stage/new/$rel"
    else
        install -m 644 "$rel" "$stage/new/$rel"
    fi
done < "$stage/other.list"

# Back up every matched existing file before committing any change.
backup_if_present() {
    rel=$1
    if [ -e "$prefix/$rel" ] || [ -L "$prefix/$rel" ]; then
        if ! list_contains "$rel" "$stage/backed-up.list"; then
            mkdir -p "$stage/backup/$(dirname "$rel")"
            cp -pP "$prefix/$rel" "$stage/backup/$rel"
            printf '%s\n' "$rel" >> "$stage/backed-up.list"
        fi
    fi
}

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    backup_if_present "$rel"
done < "$stage/lisp.list"

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    backup_if_present "$rel"
done < "$stage/other.list"

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    backup_if_present "$rel"
done < "$stage/remove.list"

# Commit phase: move staged Lisp, remove matched obsolete/stale bytecode, then data/bin/MANIFEST.
commit_file() {
    rel=$1
    if ! list_contains "$rel" "$stage/backed-up.list"; then
        printf '%s\n' "$rel" >> "$stage/created.list"
    fi
    mv -f "$stage/new/$rel" "$prefix/$rel"
}

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    commit_file "$rel"
done < "$stage/lisp.list"

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    rm -f "$prefix/$rel"
done < "$stage/remove.list"

while IFS= read -r rel || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    commit_file "$rel"
done < "$stage/other.list"

committed=1
printf 'Add %s/bin to PATH. In Emacs, add %s/%s to load-path and load leetcode-versed.\n' "$prefix" "$prefix" "$lisp"
