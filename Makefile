BIN = build/brother-scanner
TESTS = $(shell sed -n 's/^    def \(test_[a-z_]*\).*/\1/p' Tests/test_driver.py)

all: $(BIN)
$(BIN): $(wildcard Sources/*.swift)
	@mkdir -p build
	swiftc -swift-version 5 -O -target arm64-apple-macos13.0 -o build/arm64 $^ & \
	swiftc -swift-version 5 -O -target x86_64-apple-macos13.0 -o build/x86_64 $^ & wait
	lipo -create build/arm64 build/x86_64 -output $@
build/icscan: Tests/icscan.swift
	@mkdir -p build
	swiftc -swift-version 5 -o $@ $^

# Every test launches its own driver and fake scanner, so they can run side by side.
test: $(BIN)
	@printf '%s\n' $(TESTS) | xargs -P 5 -n 1 Tests/run_one.sh

pkg: $(BIN)
	./package.sh
install: $(BIN)
	./install.sh
uninstall:
	./uninstall.sh
clean:
	rm -rf build
.PHONY: all test pkg install uninstall clean
