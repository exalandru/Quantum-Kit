.PHONY: help test

help:
	@echo "make test   run the test suite (debug, then release) through scripts/swift-test-guarded.sh"
	@echo "make help   show this help"

test:
	TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh
	TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh -c release
