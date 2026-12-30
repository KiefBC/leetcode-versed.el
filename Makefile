CARGO ?= cargo
EMACS ?= emacs
RUSTC ?= rustc
PREFIX ?= $(HOME)/.local
TARGET_TRIPLE = $(shell $(RUSTC) -vV | sed -n 's/^host: //p')
CORE = core/target/debug/leetcode-versed-core
FRONTEND = leetcode-versed-rpc.el leetcode-versed-attempt.el leetcode-versed.el \
           leetcode-versed-dashboard.el leetcode-versed-quest.el leetcode-versed-evil.el \
           leetcode-versed-practice.el leetcode-versed-collections.el leetcode-versed-review.el \
           leetcode-versed-sessions.el leetcode-versed-learning.el leetcode-versed-compat.el \
           leetcode-versed-backup.el
TESTS = $(wildcard test/leetcode-versed*-tests.el)
ERT_FLAGS = --batch --eval '(setq leetcode-versed-database-file nil leetcode-versed-profile "local" leetcode-versed-solution-directory nil)' \
            $(addprefix -l ,$(TESTS)) -f ert-run-tests-batch-and-exit
# A graphical Emacs can start in HOME regardless of make's working directory.
export LEETCODE_VERSED_ROOT := $(CURDIR)
VERSED_EMACS = $(EMACS) -Q -L "$(CURDIR)" --eval '(setq leetcode-versed-executable (expand-file-name "$(CORE)" (getenv "LEETCODE_VERSED_ROOT")))'
ifdef PROFILE
export LEETCODE_VERSED_PROFILE := $(PROFILE)
endif
ifdef DATA_DIR
export LEETCODE_VERSED_DATA_DIR := $(DATA_DIR)
PRACTICE_ARGS = --eval '(setq leetcode-versed-database-file (expand-file-name "practice.sqlite3" (getenv "LEETCODE_VERSED_DATA_DIR")))'
endif

.PHONY: build sandbox test-sandbox test test-evil lint dev demo practice release verify-release verify-sandbox verify-upgrades install

build:
	cd core && $(CARGO) build --locked

sandbox: build
	$(CORE) --build-sandbox

test-sandbox: sandbox
	cd core && $(CARGO) test --locked docker_ -- --ignored --test-threads=1

test: build
	cd core && $(CARGO) test --locked
	$(VERSED_EMACS) $(ERT_FLAGS)

# EVIL_LOAD_PATH lists the Evil and goto-chg directories, separated by a colon.
test-evil: build
	EMACSLOADPATH="$(EVIL_LOAD_PATH):" $(VERSED_EMACS) \
		--eval '(progn (require (quote evil)) (evil-mode 1))' $(ERT_FLAGS)

lint:
	cd core && $(CARGO) fmt --check
	cd core && rustfmt --edition 2024 --check src/runner/worker.rs
	mkdir -p core/target
	cd core && $(RUSTC) --edition=2024 -D warnings --emit=metadata src/runner/worker.rs -o target/worker.rmeta
	cd core && $(CARGO) clippy --all-targets --locked -- -D warnings
	mkdir -p core/target/lisp
	$(EMACS) -Q --batch -L . -L test --eval '(setq byte-compile-error-on-warn t)' \
		--eval '(setq byte-compile-dest-file-function (lambda (src) (expand-file-name (concat (file-name-nondirectory src) "c") "core/target/lisp")))' \
		-f batch-byte-compile $(FRONTEND) $(TESTS) \
		test/leetcode-versed-demo.el test/versed-package.el test/versed-release-smoke.el test/versed-sandbox.el

dev: build
	$(VERSED_EMACS) --eval '(setq leetcode-versed-database-file (expand-file-name "core/target/dev/practice.sqlite3" (getenv "LEETCODE_VERSED_ROOT")))' \
		-l leetcode-versed

demo: build
	$(VERSED_EMACS) -l "$(CURDIR)/test/leetcode-versed-demo.el" -f leetcode-versed

# Same workspace, with local progress kept across Emacs sessions.
practice: build
	$(VERSED_EMACS) $(PRACTICE_ARGS) -l leetcode-versed -f leetcode-versed

# Stage a local build for the host. Nothing is installed or published.
release:
	cd core && sh ../packaging/build-release.sh $(CARGO) build --release --locked
	sh packaging/release.sh core/target/release/leetcode-versed-core "$(TARGET_TRIPLE)" $(FRONTEND)

verify-release: release
	EMACS="$(EMACS)" sh packaging/distribution.sh verify

verify-sandbox: release
	EMACS="$(EMACS)" sh packaging/distribution.sh verify-sandbox

verify-upgrades:
	EMACS="$(EMACS)" sh test/versed-upgrades.sh

install: release
	sh packaging/distribution.sh install "$(PREFIX)"
