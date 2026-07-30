EMACS ?= emacs
SOURCES := wokwi.el wokwi-elements.el wokwi-mcp.el wokwi-canvas.el \
           wokwi-build.el wokwi-diagram.el wokwi-debug.el wokwi-transient.el
OBJECTS := $(SOURCES:.el=.elc)
CATALOG := wokwi-elements.json

.PHONY: all compile test check clean catalog help

all: compile

## compile: byte-compile the package, treating warnings as failures
compile: clean
	$(EMACS) -Q --batch -L . \
	  --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(SOURCES)

## test: run the offline test suite
test:
	$(EMACS) -Q --batch -L . -L test \
	  -l test/wokwi-tests.el -f ert-run-tests-batch-and-exit

## check: compile and test
check: compile test

## catalog: regenerate the part artwork from @wokwi/elements
catalog:
	cd tools && npm install && node extract-elements.mjs

clean:
	rm -f $(OBJECTS)

help:
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/^## /  /'
