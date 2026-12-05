# Makefile - build the guide and check the scripts.
#
#   make            docs/loading-kernel-linux-using-kexec.pdf
#   make lint       shellcheck the scripts
#   make test       quick self-tests of the scripts (no network, no root)
#   make clean      remove documentation build intermediates

DOC_MD  := docs/loading-kernel-linux-using-kexec.md
DOC_PDF := docs/loading-kernel-linux-using-kexec.pdf
SCRIPTS := $(wildcard scripts/*.sh)

.PHONY: all pdf lint test clean

all: pdf

pdf: $(DOC_PDF)

$(DOC_PDF): $(DOC_MD) docs/style.css docs/build-pdf.sh $(wildcard docs/diagrams/*.dot) $(SCRIPTS) $(wildcard configs/fragments/*.config)
	docs/build-pdf.sh $(DOC_MD) $@

lint:
	shellcheck $(SCRIPTS) docs/build-pdf.sh tests/selftest.sh

test: lint
	@for s in $(SCRIPTS); do sh $$s --help >/dev/null || { echo "FAIL: $$s --help"; exit 1; }; done
	@sh tests/selftest.sh

clean:
	rm -rf docs/build
