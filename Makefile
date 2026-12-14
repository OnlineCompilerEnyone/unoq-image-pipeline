.PHONY: build plan lint verify clean clean-all

build:
	./build.sh

plan:
	./build.sh --plan

lint:
	./tests/lint.sh

verify:
	./tests/verify-image.sh

clean:
	./build.sh --clean

clean-all:
	./build.sh --clean-all
