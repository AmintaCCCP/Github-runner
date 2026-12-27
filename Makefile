.PHONY: build test run app bundle open-xcode clean

build:
	swift build

test:
	swift test

run:
	swift run GithubRunnerApp

app: bundle

bundle:
	chmod +x scripts/build-app.sh
	./scripts/build-app.sh

open-xcode:
	open Package.swift

clean:
	swift package clean
	rm -rf dist
