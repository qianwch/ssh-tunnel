.PHONY: build test app

build:
	swift build

test:
	swift test

app:
	bash scripts/make_app.sh
