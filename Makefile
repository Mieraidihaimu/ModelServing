SHELL := /bin/bash
.PHONY: build worker package run test smoke
build: worker package

worker:
	cd Worker && xcodebuild -scheme InferenceWorker -configuration Release \
		-destination 'platform=macOS,arch=arm64' -derivedDataPath "$$PWD/../.build" \
		-onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build

package: | worker
	mkdir -p .build/bin
	cd .build/Build/Products/Release && \
		cp InferenceWorker ../../../bin/ && \
		for item in PackageFrameworks *.bundle; do ditto "$$item" "../../../bin/$$item"; done
	go build -o .build/bin/modelserving .

run: build
	.build/bin/modelserving

test:
	go test -race ./...

smoke: build
	bash scripts/smoke.sh

.PHONY: start stop
start:
	bash scripts/agent.sh start

stop:
	bash scripts/agent.sh stop
