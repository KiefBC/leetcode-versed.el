#!/bin/sh
# Optional standalone integration test for real in-place preview upgrades and
# forced rollback using disposable scratch prefixes, HOME, XDG dirs, and dists.
#
# Never modifies real installations, default preview bundles, or user config.
set -eu

usage() {
    cat <<'EOF'
Usage: test/versed-upgrades.sh [OPTIONS]

Exercise real in-place upgrades and forced rollback from historical preview
archives to a target release bundle using isolated scratch paths.

Options:
  --old PATH        Historical preview dist directory (with SHA256SUMS) or
                    .tar.gz bundle archive. May be passed multiple times.
                    Defaults under core/target/dist/preview include the
                    original preview, 0.5.0, 0.5.1 and 0.6.0 when present.
  --new PATH        Target release dist directory (with SHA256SUMS) or
                    .tar.gz bundle archive.
                    Default: builds into a unique scratch VERSED_DIST via
                    `VERSED_DIST=<scratch> make release`.
  --emacs PATH      Emacs binary to invoke (default: $EMACS or emacs).
  --keep-temp       Keep the disposable scratch directory on exit.
  -h, --help        Show this help message.
EOF
}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

note() {
    printf '==> %s\n' "$*"
}

sha256_check() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c "$1"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -c "$1"
    else
        fail 'Need sha256sum or shasum to verify SHA256SUMS'
    fi
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    else
        fail 'Need sha256sum or shasum to hash files'
    fi
}

orig_pwd=$PWD
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH='' cd -- "$script_dir/.." && pwd)

resolve_path() {
    case "$1" in
        *"
"*) fail 'Paths must not contain newlines' ;;
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "$orig_pwd" "$1" ;;
    esac
}

emacs_arg=${EMACS:-emacs}
new_spec=''
keep_temp=0

temp=$(mktemp -d "${TMPDIR:-/tmp}/versed-upgrades.XXXXXXXX")
cleanup() {
    status=$?
    if [ "$keep_temp" -eq 0 ] && [ -n "${temp:-}" ] && [ -d "$temp" ]; then
        chmod -R u+rwx "$temp" 2>/dev/null || true
        rm -rf "$temp"
    elif [ "$keep_temp" -eq 1 ] && [ -n "${temp:-}" ]; then
        printf 'Scratch directory kept at: %s\n' "$temp" >&2
    fi
    exit "$status"
}
trap cleanup EXIT

old_list=$temp/old-archives.list
: > "$old_list"
explicit_old=0

while [ $# -gt 0 ]; do
    case "$1" in
        --old)
            [ $# -ge 2 ] || fail '--old requires a path argument'
            resolve_path "$2" >> "$old_list"
            explicit_old=1
            shift 2
            ;;
        --new)
            [ $# -ge 2 ] || fail '--new requires a path argument'
            new_spec=$(resolve_path "$2")
            shift 2
            ;;
        --emacs)
            [ $# -ge 2 ] || fail '--emacs requires a path argument'
            emacs_arg=$2
            shift 2
            ;;
        --keep-temp)
            keep_temp=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

emacs=$(command -v "$emacs_arg" 2>/dev/null || true)
[ -n "$emacs" ] && [ -x "$emacs" ] || fail "Emacs executable not found: $emacs_arg"

if [ "$explicit_old" -eq 0 ]; then
    for candidate in "$repo/core/target/dist/preview" \
                     "$repo/core/target/dist/preview/0.5.0" \
                     "$repo/core/target/dist/preview/0.5.1" \
                     "$repo/core/target/dist/preview/0.6.0"; do
        if [ -f "$candidate/SHA256SUMS" ]; then
            printf '%s\n' "$candidate" >> "$old_list"
        fi
    done
    if [ ! -s "$old_list" ]; then
        fail 'No default historical preview archives found; pass one or more --old PATH arguments.'
    fi
fi

lisp_rel=share/emacs/site-lisp/leetcode-versed
data_rel=share/leetcode-versed

# Verify outer SHA256SUMS (when present), extract .tar.gz into a disposable dir,
# verify internal SHA256SUMS, and set prepared_version / prepared_bundle_dir.
prepare_bundle() {
    spec=$1
    extract_root=$2
    mkdir -p "$extract_root"

    if [ -d "$spec" ]; then
        [ -f "$spec/SHA256SUMS" ] || fail "Missing SHA256SUMS in archive directory: $spec"
        note "Verifying outer SHA256SUMS in $spec"
        (cd "$spec" && sha256_check SHA256SUMS)
        bundle_name=$(awk '/\.tar\.gz$/ { f = $2; sub(/^\*/, "", f); print f }' "$spec/SHA256SUMS")
        bundle_count=$(printf '%s\n' "$bundle_name" | awk 'NF { c++ } END { print c + 0 }')
        [ "$bundle_count" -eq 1 ] || fail "Expected exactly one .tar.gz entry in $spec/SHA256SUMS"
        archive=$spec/$bundle_name
        [ -f "$archive" ] || fail "Archive listed in SHA256SUMS not found: $archive"
    elif [ -f "$spec" ]; then
        archive=$spec
        parent_dir=$(dirname "$archive")
        base_name=$(basename "$archive")
        if [ -f "$parent_dir/SHA256SUMS" ]; then
            entry_file=$extract_root/outer.sha256
            awk -v target="$base_name" '
                {
                    f = $0
                    sub(/^[0-9a-fA-F]+[[:space:]]+\*?/, "", f)
                    if (f == target) print $0
                }
            ' "$parent_dir/SHA256SUMS" > "$entry_file"
            if [ -s "$entry_file" ]; then
                note "Verifying sibling SHA256SUMS entry for $base_name"
                (cd "$parent_dir" && sha256_check "$entry_file")
            fi
        fi
    else
        fail "Archive path not found: $spec"
    fi

    tar -xzf "$archive" -C "$extract_root"
    bundle_dir=''
    dir_count=0
    for d in "$extract_root"/*; do
        if [ -d "$d" ]; then
            bundle_dir=$d
            dir_count=$((dir_count + 1))
        fi
    done
    [ "$dir_count" -eq 1 ] || fail "Expected one top-level directory inside $archive"
    [ -f "$bundle_dir/SHA256SUMS" ] || fail "Missing internal SHA256SUMS in $bundle_dir"
    [ -f "$bundle_dir/install.sh" ] || fail "Missing install.sh in $bundle_dir"
    [ -x "$bundle_dir/bin/leetcode-versed-core" ] || fail "Missing core binary in $bundle_dir"

    note "Verifying internal SHA256SUMS in $(basename "$bundle_dir")"
    (cd "$bundle_dir" && sha256_check SHA256SUMS)

    rpc_file=$bundle_dir/$lisp_rel/leetcode-versed-rpc.el
    [ -f "$rpc_file" ] || fail "Missing $lisp_rel/leetcode-versed-rpc.el in $bundle_dir"
    ver=$(sed -n 's/^(defconst leetcode-versed-version "\([^"]*\)".*/\1/p' "$rpc_file")
    [ -n "$ver" ] || fail "Could not parse leetcode-versed-version from $rpc_file"

    core_ver=$("$bundle_dir/bin/leetcode-versed-core" --version)
    [ "$core_ver" = "leetcode-versed-core $ver" ] || \
        fail "Core --version ($core_ver) does not match Lisp version ($ver) in $bundle_dir"

    prepared_version=$ver
    prepared_bundle_dir=$bundle_dir
}

snapshot_tree() {
    dir=$1
    out=$2
    (
        cd "$dir"
        find . ! -path . | LC_ALL=C sort | while IFS= read -r entry; do
            if [ -L "$entry" ]; then
                printf 'L %s -> %s\n' "$entry" "$(readlink "$entry")"
            elif [ -d "$entry" ]; then
                printf 'D %s\n' "$entry"
            elif [ -f "$entry" ]; then
                hash=$(sha256_file "$entry")
                if [ -x "$entry" ]; then
                    exec_flag=x
                else
                    exec_flag=-
                fi
                printf 'F %s %s %s\n' "$exec_flag" "$hash" "$entry"
            else
                printf 'O %s\n' "$entry"
            fi
        done
    ) > "$out"
}

run_emacs_isolated() {
    scratch_home=$1
    xdg_data=$2
    xdg_config=$3
    scratch_tmp=$4
    prefix=$5
    shift 5
    (
        cd "$scratch_home"
        env -u LEETCODE_VERSED_ROOT -u EMACSLOADPATH \
            HOME="$scratch_home" \
            XDG_DATA_HOME="$xdg_data" \
            XDG_CONFIG_HOME="$xdg_config" \
            TMPDIR="$scratch_tmp" \
            LEETCODE_VERSED_PROFILE=local \
            PATH="$prefix/bin:/usr/bin:/bin" \
            "$emacs" -Q --batch -L "$prefix/$lisp_rel" "$@"
    )
}

run_installer_isolated() {
    installer=$1
    prefix=$2
    scratch_home=$3
    xdg_data=$4
    xdg_config=$5
    scratch_tmp=$6
    (
        cd "$scratch_home"
        env -u LEETCODE_VERSED_ROOT -u EMACSLOADPATH \
            HOME="$scratch_home" \
            XDG_DATA_HOME="$xdg_data" \
            XDG_CONFIG_HOME="$xdg_config" \
            TMPDIR="$scratch_tmp" \
            sh "$installer" "$prefix"
    )
}

if [ -z "$new_spec" ]; then
    scratch_dist=$temp/dist-new
    mkdir -p "$scratch_dist"
    note "Building target release bundle into scratch VERSED_DIST=$scratch_dist"
    VERSED_DIST="$scratch_dist" make -C "$repo" release
    new_spec=$scratch_dist
fi

prepare_bundle "$new_spec" "$temp/unpacked-new"
new_version=$prepared_version
new_bundle=$prepared_bundle_dir
note "Target release ready: version $new_version ($new_bundle)"

elisp_probe=$temp/probe.el
cat > "$elisp_probe" <<'EOF'
;;; probe.el --- Upgrade integration probe -*- lexical-binding: t; -*-
(require 'cl-lib)
(require 'seq)

(defun versed-upgrade-test--rpc (method &optional params)
  (let (reply failure done)
    (leetcode-versed-rpc-request
     method params
     (lambda (r) (setq reply r done t))
     (lambda (e) (setq failure e done t)))
    (let ((deadline (+ (float-time) 15)))
      (while (and (not done) (< (float-time) deadline))
        (accept-process-output nil 0.02)))
    (unless done
      (error "Timed out waiting for RPC %s" method))
    (when failure
      (error "RPC %s failed: %s" method failure))
    reply))

(defun versed-upgrade-test--assert-core-path (expected-prefix)
  (unless (and (boundp 'leetcode-versed-rpc--process)
               (process-live-p leetcode-versed-rpc--process))
    (error "Expected live leetcode-versed-core process"))
  (let ((actual (file-truename (car (process-command leetcode-versed-rpc--process))))
        (expected (file-truename (expand-file-name "bin/leetcode-versed-core" expected-prefix))))
    (unless (equal actual expected)
      (error "Core binary mismatch: got %s, expected %s" actual expected))))

(defun versed-upgrade-test--two-sum-manual-p (dashboard)
  (let ((two-sum (seq-find (lambda (p) (equal (plist-get p :slug) "two-sum"))
                           (append (plist-get dashboard :problems) nil))))
    (and two-sum (eq (plist-get two-sum :manual) t))))

(defun versed-upgrade-test-old (expected-version expected-prefix expect-shim mark-data)
  (let ((rpc-lib (locate-library "leetcode-versed-rpc")))
    (unless (and rpc-lib (string-suffix-p ".elc" rpc-lib))
      (error "Expected old bytecode .elc to load, got: %S" rpc-lib)))
  (when expect-shim
    (let ((shim-lib (locate-library "leetcode")))
      (unless (and shim-lib (string-suffix-p ".elc" shim-lib))
        (error "Expected old preview shim leetcode.elc, got: %S" shim-lib))))
  (require 'leetcode-versed)
  (unless (equal leetcode-versed-version expected-version)
    (error "Expected old version %s, got %s" expected-version leetcode-versed-version))
  (unwind-protect
      (progn
        (when mark-data
          (versed-upgrade-test--rpc
           "quest.manual" (list :profile "local" :slug "two-sum" :completed t)))
        (let ((dash (versed-upgrade-test--rpc "dashboard.get" (list :profile "local"))))
          (versed-upgrade-test--assert-core-path expected-prefix)
          (when mark-data
            (unless (versed-upgrade-test--two-sum-manual-p dash)
              (error "Expected two-sum manual completion in %s dashboard" expected-version))
            (unless (= 1 (plist-get (plist-get dash :quest) :completedProblems))
              (error "Expected 1 completed quest problem in %s" expected-version)))))
    (leetcode-versed-stop)))

(defun versed-upgrade-test-new (expected-version expected-prefix expect-shim-retired)
  (when expect-shim-retired
    (when (locate-library "leetcode")
      (error "Old preview shim leetcode.el was not retired: %S" (locate-library "leetcode"))))
  (let ((rpc-lib (locate-library "leetcode-versed-rpc")))
    (unless (and rpc-lib (string-suffix-p ".el" rpc-lib))
      (error "Expected fresh .el source (no stale .elc), got: %S" rpc-lib)))
  (let ((user-lib (locate-library "user-custom")))
    (unless (and user-lib (string-suffix-p ".elc" user-lib))
      (error "Expected user-custom.elc to survive, got: %S" user-lib)))
  (require 'user-custom)
  (unless (eq user-custom-sentinel 'preserved)
    (error "User Lisp sentinel mismatch: %S" user-custom-sentinel))
  (require 'leetcode-versed)
  (require 'leetcode-versed-compat)
  (when (featurep 'leetcode)
    (error "Upgraded leetcode-versed must not provide legacy leetcode feature"))
  (unless (equal leetcode-versed-version expected-version)
    (error "Expected upgraded version %s, got %s" expected-version leetcode-versed-version))
  (when leetcode-versed-executable
    (error "Expected leetcode-versed-executable to default to nil"))
  (unwind-protect
      (let ((dash (versed-upgrade-test--rpc "dashboard.get" (list :profile "local"))))
        (versed-upgrade-test--assert-core-path expected-prefix)
        (unless (versed-upgrade-test--two-sum-manual-p dash)
          (error "User database progress (two-sum manual completion) did not survive upgrade"))
        (unless (= 1 (plist-get (plist-get dash :quest) :completedProblems))
          (error "User quest progress count did not survive upgrade: %S"
                 (plist-get (plist-get dash :quest) :completedProblems)))
        (when (version<= "0.6.0" expected-version)
          (dolist (language '("rust" "golang" "python3"))
            (let ((new (versed-upgrade-test--rpc "problem.get" (list :slug "392" :language language))))
              (unless (and (equal "is-subsequence" (plist-get new :slug))
                           (stringp (plist-get new :starterCode)))
                (error "Upgraded catalog has no %s starter for 392" language))))))
    (leetcode-versed-stop)))
EOF

plant_user_files() {
    prefix=$1
    xdg_data=$2
    xdg_config=$3

    cat > "$prefix/$lisp_rel/user-custom.el" <<'EOF'
;;; user-custom.el --- User file that must survive upgrade -*- lexical-binding: t; -*-
(defconst user-custom-sentinel 'preserved)
(provide 'user-custom)
EOF
    "$emacs" -Q --batch -L "$prefix/$lisp_rel" -f batch-byte-compile "$prefix/$lisp_rel/user-custom.el" >/dev/null 2>&1
    [ -f "$prefix/$lisp_rel/user-custom.elc" ] || fail 'Failed to byte-compile user-custom.el'

    cat > "$prefix/$lisp_rel/leetcode-versed-user-ext.el" <<'EOF'
;;; leetcode-versed-user-ext.el --- User extension in site-lisp -*- lexical-binding: t; -*-
(defconst leetcode-versed-user-ext-sentinel 'preserved)
(provide 'leetcode-versed-user-ext)
EOF
    "$emacs" -Q --batch -L "$prefix/$lisp_rel" -f batch-byte-compile "$prefix/$lisp_rel/leetcode-versed-user-ext.el" >/dev/null 2>&1
    [ -f "$prefix/$lisp_rel/leetcode-versed-user-ext.elc" ] || fail 'Failed to byte-compile leetcode-versed-user-ext.el'

    cat > "$prefix/bin/user-tool" <<'EOF'
#!/bin/sh
echo "user-tool-intact"
EOF
    chmod 755 "$prefix/bin/user-tool"

    printf 'keep my notes %s\n' "$prefix" > "$prefix/$data_rel/user-notes.txt"

    if [ -n "$xdg_data" ]; then
        mkdir -p "$xdg_data/leetcode-versed/solutions/local"
        printf '// user draft solution\nfn two_sum() {}\n' \
            > "$xdg_data/leetcode-versed/solutions/local/two-sum.rs"
    fi
    if [ -n "$xdg_config" ]; then
        mkdir -p "$xdg_config/leetcode-versed"
        printf ';; user config sentinel\n(setq my-custom-setting t)\n' \
            > "$xdg_config/leetcode-versed/config.el"
    fi
}

case_index=0
while IFS= read -r old_spec || [ -n "$old_spec" ]; do
    [ -n "$old_spec" ] || continue
    case_index=$((case_index + 1))

    prepare_bundle "$old_spec" "$temp/unpacked-old-$case_index"
    old_version=$prepared_version
    old_bundle=$prepared_bundle_dir

    note "=== Upgrade Case $case_index: $old_version -> $new_version ==="

    case_dir=$temp/case-$case_index-$old_version
    prefix="$case_dir/prefix space"
    scratch_home=$case_dir/home
    xdg_data=$case_dir/xdg-data
    xdg_config=$case_dir/xdg-config
    scratch_tmp=$case_dir/tmp
    mkdir -p "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp"

    # 1. Install the real historical archive into the scratch prefix.
    note "Installing historical $old_version archive into scratch prefix"
    run_installer_isolated "$old_bundle/install.sh" "$prefix" \
        "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp"

    old_core_ver=$("$prefix/bin/leetcode-versed-core" --version)
    [ "$old_core_ver" = "leetcode-versed-core $old_version" ] || \
        fail "Installed old core version mismatch: $old_core_ver"

    old_had_shim=0
    if [ -f "$prefix/$lisp_rel/leetcode.el" ]; then
        old_had_shim=1
    fi

    # 2. Byte-compile installed old Lisp so real old .elc bytecode is active.
    note "Byte-compiling installed $old_version Lisp"
    "$emacs" -Q --batch -L "$prefix/$lisp_rel" -f batch-byte-compile "$prefix/$lisp_rel"/*.el >/dev/null 2>&1
    [ -f "$prefix/$lisp_rel/leetcode-versed-rpc.elc" ] || fail 'Missing old leetcode-versed-rpc.elc'
    [ -f "$prefix/$lisp_rel/leetcode-versed.elc" ] || fail 'Missing old leetcode-versed.elc'
    if [ "$old_had_shim" -eq 1 ]; then
        [ -f "$prefix/$lisp_rel/leetcode.elc" ] || fail 'Missing old preview shim leetcode.elc'
    fi

    # 3. Verify old bytecode loads and record real user progress in SQLite DB.
    note "Verifying $old_version bytecode loads and recording user data via RPC"
    if [ "$old_had_shim" -eq 1 ]; then
        shim_lisp=t
    else
        shim_lisp=nil
    fi
    VERSED_TEST_VER="$old_version" VERSED_TEST_PREFIX="$prefix" \
        run_emacs_isolated "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp" "$prefix" \
        -l "$elisp_probe" \
        --eval "(versed-upgrade-test-old (getenv \"VERSED_TEST_VER\") (getenv \"VERSED_TEST_PREFIX\") $shim_lisp t)"

    db_file=$xdg_data/leetcode-versed/practice.sqlite3
    [ -s "$db_file" ] || fail "Expected non-empty practice database created by $old_version at $db_file"

    # 4. Plant user files across prefix and XDG directories, recording checksums.
    plant_user_files "$prefix" "$xdg_data" "$xdg_config"
    h_user_tool=$(sha256_file "$prefix/bin/user-tool")
    h_user_el=$(sha256_file "$prefix/$lisp_rel/user-custom.el")
    h_user_elc=$(sha256_file "$prefix/$lisp_rel/user-custom.elc")
    h_user_ext_el=$(sha256_file "$prefix/$lisp_rel/leetcode-versed-user-ext.el")
    h_user_ext_elc=$(sha256_file "$prefix/$lisp_rel/leetcode-versed-user-ext.elc")
    h_user_notes=$(sha256_file "$prefix/$data_rel/user-notes.txt")
    h_user_sol=$(sha256_file "$xdg_data/leetcode-versed/solutions/local/two-sum.rs")
    h_user_cfg=$(sha256_file "$xdg_config/leetcode-versed/config.el")

    # 5. Upgrade in-place with the target release bundle.
    note "Upgrading scratch prefix from $old_version to $new_version"
    run_installer_isolated "$new_bundle/install.sh" "$prefix" \
        "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp"

    # 6. Verify post-upgrade filesystem invariants.
    new_core_ver=$("$prefix/bin/leetcode-versed-core" --version)
    [ "$new_core_ver" = "leetcode-versed-core $new_version" ] || \
        fail "Upgraded core version mismatch: got $new_core_ver, expected leetcode-versed-core $new_version"
    [ -f "$prefix/$data_rel/MANIFEST" ] && [ -s "$prefix/$data_rel/MANIFEST" ] || \
        fail 'Missing or empty MANIFEST after upgrade'
    [ -f "$prefix/$lisp_rel/leetcode-versed-compat.el" ] || \
        fail 'Missing leetcode-versed-compat.el after upgrade'

    # No stale bytecode for any bundle-shipped leetcode-versed*.el file may remain.
    for src in "$old_bundle/$lisp_rel"/leetcode-versed*.el "$new_bundle/$lisp_rel"/leetcode-versed*.el; do
        [ -f "$src" ] || continue
        base=${src##*/}
        elc=$prefix/$lisp_rel/${base}c
        if [ -e "$elc" ] || [ -L "$elc" ]; then
            fail "Stale bytecode left behind after upgrade: $elc"
        fi
    done

    # Old preview shim (and its .elc) must retire cleanly.
    if [ "$old_had_shim" -eq 1 ]; then
        [ ! -e "$prefix/$lisp_rel/leetcode.el" ] || \
            fail "Old preview shim leetcode.el was not retired during $old_version -> $new_version upgrade"
        [ ! -e "$prefix/$lisp_rel/leetcode.elc" ] || \
            fail "Old preview shim bytecode leetcode.elc was not retired during $old_version -> $new_version upgrade"
    fi

    # User files and user data must survive intact (including user files prefixed with leetcode-versed-).
    [ -x "$prefix/bin/user-tool" ] || fail 'User executable in bin lost executable bit or disappeared'
    [ "$(sha256_file "$prefix/bin/user-tool")" = "$h_user_tool" ] || fail 'User bin/user-tool modified'
    [ "$(sha256_file "$prefix/$lisp_rel/user-custom.el")" = "$h_user_el" ] || fail 'User Lisp source modified'
    [ "$(sha256_file "$prefix/$lisp_rel/user-custom.elc")" = "$h_user_elc" ] || fail 'User Lisp bytecode modified'
    [ "$(sha256_file "$prefix/$lisp_rel/leetcode-versed-user-ext.el")" = "$h_user_ext_el" ] || fail 'User leetcode-versed-user-ext.el modified or deleted'
    [ "$(sha256_file "$prefix/$lisp_rel/leetcode-versed-user-ext.elc")" = "$h_user_ext_elc" ] || fail 'User leetcode-versed-user-ext.elc modified or deleted'
    [ "$(sha256_file "$prefix/$data_rel/user-notes.txt")" = "$h_user_notes" ] || fail 'User data notes modified'
    [ "$(sha256_file "$xdg_data/leetcode-versed/solutions/local/two-sum.rs")" = "$h_user_sol" ] || fail 'User solution draft modified'
    [ "$(sha256_file "$xdg_config/leetcode-versed/config.el")" = "$h_user_cfg" ] || fail 'User config file modified'
    [ -s "$db_file" ] || fail 'User practice database disappeared or emptied'

    # 7. Verify upgraded version, matched core/Lisp handshake, and DB progress in a fresh emacs -Q.
    note "Verifying $new_version version match and persisted user data in fresh emacs -Q"
    VERSED_TEST_VER="$new_version" VERSED_TEST_PREFIX="$prefix" \
        run_emacs_isolated "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp" "$prefix" \
        -l "$elisp_probe" \
        --eval "(versed-upgrade-test-new (getenv \"VERSED_TEST_VER\") (getenv \"VERSED_TEST_PREFIX\") $shim_lisp)"

    "$prefix/bin/leetcode-versed-core" --snapshot "$db_file" "$case_dir/upgraded.sqlite3"
    [ -s "$case_dir/upgraded.sqlite3" ] || fail 'Cannot back up the migrated database'

    # 8. Confirm a locally edited copy of leetcode.el is NOT retired on re-install.
    note "Verifying locally edited leetcode.el is preserved on reinstall"
    cat > "$prefix/$lisp_rel/leetcode.el" <<'EOF'
;;; leetcode.el --- Compatibility commands for the Versed preview -*- lexical-binding: t; -*-
;; Local user customization that must never be deleted.
(provide 'leetcode)
EOF
    "$emacs" -Q --batch -L "$prefix/$lisp_rel" -f batch-byte-compile "$prefix/$lisp_rel/leetcode.el" >/dev/null 2>&1
    h_edited_shim=$(sha256_file "$prefix/$lisp_rel/leetcode.el")
    h_edited_shim_elc=$(sha256_file "$prefix/$lisp_rel/leetcode.elc")

    run_installer_isolated "$new_bundle/install.sh" "$prefix" \
        "$scratch_home" "$xdg_data" "$xdg_config" "$scratch_tmp"

    [ -f "$prefix/$lisp_rel/leetcode.el" ] || fail 'Locally edited leetcode.el was deleted'
    [ -f "$prefix/$lisp_rel/leetcode.elc" ] || fail 'Locally edited leetcode.elc was deleted'
    [ "$(sha256_file "$prefix/$lisp_rel/leetcode.el")" = "$h_edited_shim" ] || fail 'Locally edited leetcode.el changed'
    [ "$(sha256_file "$prefix/$lisp_rel/leetcode.elc")" = "$h_edited_shim_elc" ] || fail 'Locally edited leetcode.elc changed'

    # 9. Forced rollback test from real old installation.
    note "Testing forced rollback from $old_version -> $new_version"
    rollback_prefix="$case_dir/rollback prefix"
    rb_home=$case_dir/rb-home
    rb_data=$case_dir/rb-data
    rb_config=$case_dir/rb-config
    rb_tmp=$case_dir/rb-tmp
    mkdir -p "$rb_home" "$rb_data" "$rb_config" "$rb_tmp"

    run_installer_isolated "$old_bundle/install.sh" "$rollback_prefix" \
        "$rb_home" "$rb_data" "$rb_config" "$rb_tmp"
    "$emacs" -Q --batch -L "$rollback_prefix/$lisp_rel" -f batch-byte-compile "$rollback_prefix/$lisp_rel"/*.el >/dev/null 2>&1
    plant_user_files "$rollback_prefix" '' ''

    snapshot_tree "$rollback_prefix" "$case_dir/pre-rollback.snap"

    if [ "$(id -u)" -eq 0 ]; then
        note "SKIP forced chmod-500 rollback check when running as root"
    else
        # Make bin read-only so staging, Lisp commit, stale .elc/shim removal,
        # and data commits run before bin/leetcode-versed-core fails mid-commit.
        chmod 500 "$rollback_prefix/bin"
        rb_status=0
        run_installer_isolated "$new_bundle/install.sh" "$rollback_prefix" \
            "$rb_home" "$rb_data" "$rb_config" "$rb_tmp" >/dev/null 2>&1 || rb_status=$?
        chmod 755 "$rollback_prefix/bin"

        [ "$rb_status" -ne 0 ] || fail "Installer unexpectedly succeeded with read-only bin ($rollback_prefix/bin)"

        if find "$rollback_prefix" -name '.install-stage.*' | grep -q .; then
            fail "Leftover .install-stage.* directory after forced rollback in $rollback_prefix"
        fi

        snapshot_tree "$rollback_prefix" "$case_dir/post-rollback.snap"
        if ! cmp -s "$case_dir/pre-rollback.snap" "$case_dir/post-rollback.snap"; then
            diff -u "$case_dir/pre-rollback.snap" "$case_dir/post-rollback.snap" >&2 || true
            fail "Prefix tree after forced rollback does not match pre-upgrade $old_version installation"
        fi

        # Demonstrate the prior executable still launches and serves RPC cleanly after rollback.
        rb_core_ver=$("$rollback_prefix/bin/leetcode-versed-core" --version)
        [ "$rb_core_ver" = "leetcode-versed-core $old_version" ] || \
            fail "Rolled-back core --version mismatch: $rb_core_ver"

        VERSED_TEST_VER="$old_version" VERSED_TEST_PREFIX="$rollback_prefix" \
            run_emacs_isolated "$rb_home" "$rb_data" "$rb_config" "$rb_tmp" "$rollback_prefix" \
            -l "$elisp_probe" \
            --eval "(versed-upgrade-test-old (getenv \"VERSED_TEST_VER\") (getenv \"VERSED_TEST_PREFIX\") $shim_lisp nil)"
    fi

    note "PASS: $old_version -> $new_version upgrade, shim retirement, data preservation, and forced rollback"
done < "$old_list"

note "All $case_index upgrade integration case(s) passed!"
