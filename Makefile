VET_FLAGS := -vet -strict-style -vet-tabs -warnings-as-errors -vet-using-stmt -vet-using-param
TEST_THREAD_COUNT := 1

check:
	odin check src $(VET_FLAGS) 

run:
	odin run src/ -out:out/main -debug $(VET_FLAGS)

build:
	odin build src/ -o:speed -out:prog $(VET_FLAGS)

build-release:
	odin build src/ -o:speed -out:release -disable-assert -vet -no-bounds-check -no-type-assert $(VET_FLAGS)

clean:
	rm prog; rm release

clean-all:
	rm -rf out/*

test:
	odin test tests/unit/ -out:out/unit -debug -define:ODIN_TEST_THREADS=$(TEST_THREAD_COUNT)

test-all:
	odin test tests/unit/ . -debug -define:ODIN_TEST_THREADS=$(TEST_THREAD_COUNT)
	odin test tests/fuzz/ . -debug -define:ODIN_TEST_THREADS=$(TEST_THREAD_COUNT)


