.PHONY: build test run bundle open-xcode clean

build:
	swift build

test:
	swift test

run:
	swift run GithubRunnerApp

bundle:
	chmod +x scripts/bundle-app.sh
	./scripts/bundle-app.sh

open-xcode:
	open Package.swift

clean:
	swift package clean
	rm -rf dist
