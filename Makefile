ifdef PREFIX
BIN_DIR ?= $(PREFIX)/bin
else
BIN_DIR ?= $(HOME)/Developer/tools
endif

# With AgentLease, builds and tests take turns with the other ones on this Mac.
ifneq ($(shell command -v agentlease),)
COMPILE = agentlease run --kind compile --label 'Compile simlease' --
TEST = agentlease run --kind parallel-test --label 'Test simlease' --
endif

build:
	$(COMPILE) swift build -c release

test:
	$(COMPILE) swift build --build-tests
	$(TEST) swift test --skip-build

lint:
	swiftlint lint --strict

install: build
	install -d "$(BIN_DIR)"
	install .build/release/simlease "$(BIN_DIR)/simlease"

app:
	./scripts/make-app.sh

.PHONY: app build install lint test
