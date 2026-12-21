package fuzz

import "../../src"
import "core:crypto"
import "core:fmt"
import rand "core:math/rand"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

THREAD_COUNT :: 3
ARTIFACT_COUNT :: 2048

create_rs_store :: proc() -> ^src.Resource_Store {
	rs := new(src.Resource_Store)
	categories := []src.Rs_Category_Configuration{{100 * mem.Megabyte, 50 * mem.Megabyte, src.TEXT_CATEGORY}}

	ok := src.resource_store_init(rs, context.allocator, categories, THREAD_COUNT)
	assert(ok)

	src.resource_store_register_marshaller(rs, src.txt_default_marshaller())
	return rs
}

generate_test_data :: proc(rs: ^src.Resource_Store, count: int) {
	builder := strings.Builder{}
	strings.builder_init(&builder)
	defer strings.builder_destroy(&builder)

	for i in 0 ..< count {
		fmt.sbprintf(&builder, "%v", rand.int31(), newline = i + 1 < count)
	}

	file, create_err := os.create_temp_file("", "game-engine-fuzz-*.txt")
	assert(create_err == nil)
	file_path := strings.clone(os.name(file))
	defer delete(file_path)
	defer os.remove(file_path)

	data := transmute([]u8)strings.to_string(builder)
	written, write_err := os.write(file, data)
	close_err := os.close(file)
	assert(write_err == nil && written == len(data))
	assert(close_err == nil)

	import_err := src.resource_store_import_file(rs, file_path)
	assert(import_err == .None)
}

@(test)
test_import_generated_artifacts :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := create_rs_store()
	defer {
		src.resource_store_destroy(rs)
		free(rs)
	}

	generate_test_data(rs, ARTIFACT_COUNT)
	testing.expect_value(t, len(rs.id_to_artifact), ARTIFACT_COUNT)
}
