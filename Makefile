# goose-discord developer tasks.
#
#   make check            everything CI runs: C warnings, codegen drift, tests, examples
#   make test             build and run every tests/test_*.goose
#   make examples         compile-check the example bots
#   make codegen          regenerate src/gen_*.goose from spec/openapi.json
#
# GOOSE is the compiler (default: `goose` on PATH). GOOSE_ROOT is its source
# checkout, used only for goose.h when compiling the C shim on its own.

GOOSE      ?= goose
# Resolve symlinks (e.g. ~/.local/bin/goose -> <checkout>/build/goose) to find the checkout.
GOOSE_BIN  := $(realpath $(shell command -v $(GOOSE) 2>/dev/null))
GOOSE_ROOT ?= $(abspath $(dir $(GOOSE_BIN))/..)
PYTHON     ?= python3
CC         ?= cc

OPENSSL_CFLAGS := $(shell pkg-config --cflags openssl 2>/dev/null || \
                    (test -d /opt/homebrew/opt/openssl/include && echo -I/opt/homebrew/opt/openssl/include))

TESTS    := $(basename $(notdir $(wildcard tests/test_*.goose)))
EXAMPLES := $(basename $(notdir $(wildcard examples/*.goose)))

.PHONY: check test examples codegen check-codegen cc clean help $(TESTS)

help:
	@sed -n '3,10p' Makefile

check: cc check-codegen test examples

test: $(TESTS)

$(TESTS):
	@echo "==> $@"
	@cd tests && $(GOOSE) build $@.goose && ./$@

examples:
	@for e in $(EXAMPLES); do echo "==> examples/$$e"; (cd examples && $(GOOSE) build $$e.goose) || exit 1; done

codegen:
	$(PYTHON) tools/codegen.py

check-codegen:
	@$(PYTHON) tools/codegen.py
	@git diff --exit-code -- src/gen_models.goose src/gen_endpoints.goose || \
	  (echo "src/gen_*.goose is out of date: run 'make codegen' and commit the result" >&2; exit 1)

cc:
	$(CC) -std=c11 -Wall -Wextra -Werror -c csrc/discord_net.c -I csrc -I $(GOOSE_ROOT)/src/runtime \
	  $(OPENSSL_CFLAGS) -o /dev/null

clean:
	rm -f $(addprefix tests/,$(TESTS)) $(addprefix examples/,$(EXAMPLES))
	rm -rf tools/__pycache__
