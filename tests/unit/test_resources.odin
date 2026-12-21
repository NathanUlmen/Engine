package tests
import "../../src"
import "../../src/dispatcher"
import "base:runtime"
import "core:c/libc/tests"
import hm "core:container/handle_map"
import "core:crypto"
import "core:encoding/uuid"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

DEFAULT_CATEGORY :: src.Rs_Category_Id(0)

Callback_Data :: struct {
	count:  ^int,
	handle: src.Rs_Handle(string),
	t:      ^testing.T,
}

destroy_callback_data :: proc(data: ^Callback_Data) {
	free(data.count)
	free(data)
}

await_resource_tasks :: proc(rs: ^src.Resource_Store) {
	for thread.pool_num_outstanding(rs.pool) > 0 {
		thread.yield()
	}
}

run_callback_immediately :: proc(_: ^dispatcher.Dispatcher, task: thread.Task) {
	task->procedure()
}

create_test_rs_store :: proc() -> ^src.Resource_Store {
	rs := new(src.Resource_Store)
	categories := []src.Rs_Category_Configuration{{100 * mem.Megabyte, 20 * mem.Megabyte, DEFAULT_CATEGORY}}
	src.resource_store_init(rs, context.allocator, categories)
	return rs
}

init_rs_store_with_txt_serializer :: proc() -> ^src.Resource_Store {
	rs := create_test_rs_store()
	src.resource_store_register_marshaller(rs, src.txt_default_marshaller())
	return rs
}

init_rs_store_with_data :: proc() -> ^src.Resource_Store {
	rs := init_rs_store_with_txt_serializer()
	err := src.resource_store_import_file(rs, "testData.txt")
	assert(err == .None)
	return rs
}

ref_count :: proc(rs: ^src.Resource_Store, id: src.Rs_Id) -> u32 {
	return hm.get(&rs.handle_map, rs.id_to_loaded[id]).ref_count
}

/*
asserts the expected state of the resource store given list of resources that were loaded. This list must be comprehensive/not leave any items out.
*/
validate_loaded_state :: proc(rs: ^src.Resource_Store, t: ^testing.T, loaded: []src.Rs_Id) {
	total_loaded_bytes: u64 = 0
	referenced_category_bytes := make(map[src.Rs_Category_Id]u64)
	cache_category_bytes := make(map[src.Rs_Category_Id]u64)
	defer {
		delete(referenced_category_bytes)
		delete(cache_category_bytes)
	}
	for id in loaded {
		//assert that the resource is loaded.
		status := src.resource_load_status(rs, id)
		testing.expectf(t, status == .Loaded, "Expected resource status to be %v, got %v", src.Load_Status.Loaded, status)

		handle, has := rs.id_to_loaded[id]
		testing.expectf(t, has, "Supplied resource id %v was is not loaded.", id)

		slot, hm_contained := hm.get(&rs.handle_map, handle)
		testing.expectf(t, hm_contained, "Handle Map did not contain handle to resource with id: %v", id)

		testing.expectf(t, slot.data_size_bytes > 0, "Expected data size > 0, got %v", slot.data_size_bytes)
		total_loaded_bytes += slot.data_size_bytes

		artifact, has_artifact := rs.id_to_artifact[id]
		testing.expectf(t, has_artifact, "Missing artifact for resource with id: %v", id)

		category, has_category := rs.categories[artifact.category_id]
		testing.expectf(t, has_category, "Missing category with id: %v", artifact.category_id)

		if slot.ref_count > 0 {
			referenced_category_bytes[artifact.category_id] += slot.data_size_bytes
		} else if slot.ref_count == 0 { 	//item is in cache
			cache_category_bytes[artifact.category_id] += slot.data_size_bytes
		}
	}

	referenced_sum: u64 = 0
	for category, size in referenced_category_bytes {
		store_category, has := rs.categories[category]
		testing.expect(t, has)

		testing.expectf(t, store_category.current_size_bytes == size, "Expected %v bytes, got %v", size, store_category.current_size_bytes)
		testing.expect(t, store_category.budget_bytes >= size)
		referenced_sum += size
	}

	cached_sum: u64 = 0
	for category, size in cache_category_bytes {
		store_category, has := rs.categories[category]
		testing.expect(t, has)

		testing.expectf(t, store_category.cache_current_size_bytes == size, "Expected %v bytes, got %v", size, store_category.cache_current_size_bytes)
		testing.expect(t, store_category.cache_max_size_bytes >= size)
		cached_sum += size
	}

	total := cached_sum + referenced_sum
	testing.expectf(t, total_loaded_bytes == cached_sum + referenced_sum, "Expected %v bytes, got %v", total_loaded_bytes, total)

}

cleanup_rs_store :: proc(data: rawptr) {
	rs := cast(^src.Resource_Store)data
	src.resource_store_destroy(rs)
	free(rs)
}

@(test)
test_acquire_handle_non_loaded :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()

	file_bytes, _ := os.read_entire_file("testData.txt", context.allocator)
	defer {
		delete(file_bytes)
		cleanup_rs_store(rs)
	}

	string_data := strings.split_lines(string(file_bytes))
	defer delete(string_data)
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i := 0
	for id in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
		//acqurie handle
		handle, error := src.resource_load(rs, id, string)
		testing.expect(t, error == .None)

		//resolve out handle and get the data.
		data, e := src.handle_resolve(rs, handle)

		testing.expect(t, e == .None)
		testing.expect(t, data != nil)

		//verify our data is correct
		found := false
		for s in string_data {
			if s == data^ {
				found = true
				break
			}
		}
		testing.expect(t, found)

		//release handle, should go into the cache now
		src.handle_release(rs, &handle)

		//assert the resource is in the cache
		status := src.resource_load_status(rs, id)
		testing.expect(t, status == .Loaded)
	}
	validate_loaded_state(rs, t, loaded_ids)

}

@(test)
test_invalid_free :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	for id, _ in rs.id_to_artifact {
		err := src.handle_release(rs, &src.Rs_Handle(string){})
		testing.expect(t, err == .Handle_Error)

		handle, _ := src.resource_load(rs, id, string)

		err = src.handle_release(rs, &handle)
		testing.expect(t, err == .None)

		// testing.expect_assert(t, "Invalid Frees have occurred!")
		err = src.handle_release(rs, &handle)
		testing.expect(t, err == .Handle_Error)
	}
}

@(test)
test_acquire_loaded_resource :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}
	for id, _ in rs.id_to_artifact {
		_, err := src.handle_acquire(rs, id, string)
		testing.expect(t, err == .Not_Loaded)

		status := src.resource_load_status(rs, id)
		testing.expect(t, status == .Not_Loaded)

		loaded, _ := src.resource_load(rs, id, string)
		testing.expect(t, src.resource_load_status(rs, id) == .Loaded)

		other, _ := src.handle_acquire(rs, id, string)
		testing.expect(t, ref_count(rs, id) == 2)

		src.handle_release(rs, &loaded)
		src.handle_release(rs, &other)

		testing.expect(t, ref_count(rs, id) == 0)
	}
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i := 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
	}
	validate_loaded_state(rs, t, loaded_ids)
}

@(test)
test_duplicate_handle :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	for id, _ in rs.id_to_artifact {
		_, err := src.handle_duplicate(rs, src.Rs_Handle(string){})
		testing.expect(t, err == .Handle_Error)
		og, _ := src.resource_load(rs, id, string)
		for i in 0 ..< 5 {
			tmp, _ := src.handle_duplicate(rs, og)
			testing.expect(t, ref_count(rs, id) == u32(i + 2))
			data, _ := src.handle_resolve(rs, tmp)
			testing.expect(t, data != nil)
		}
		testing.expect(t, ref_count(rs, id) == u32(6))
	}
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i := 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
	}
	validate_loaded_state(rs, t, loaded_ids)

}

@(test)
test_invalid_id :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_txt_serializer()
	defer {
		src.resource_store_destroy(rs)
		free(rs)
	}

	err := src.resource_store_import_file(rs, "testData.txt")
	testing.expect(t, err == .None)

	_, err = src.resource_load(rs, {}, bool)

	testing.expect(t, err == .Missing_Artifact)

}

@(test)
test_type_validation :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	for id, _ in rs.id_to_artifact {
		bad_handle, err := src.resource_load(rs, id, bool)
		testing.expect(t, err == .Type_Missmatch)
	}

}

@(test)
test_cache_resize :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	//iterate through and move everything to cache
	for id, _ in rs.id_to_artifact {
		rs_handle, err := src.resource_load(rs, id, string)
		testing.expect(t, err == .None)

		err = src.handle_release(rs, &rs_handle)
		testing.expect(t, err == .None)
	}

	//assert that each item we loaded is now in cache
	testing.expect(t, len(rs.id_to_loaded) == len(rs.id_to_artifact))

	//assert that release worked an are no longer referenced
	iterator := hm.iterator_make(&rs.handle_map)
	for slot, _ in hm.iterate(&iterator) {
		testing.expect(t, slot.ref_count == 0)
	}
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i := 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
	}
	validate_loaded_state(rs, t, loaded_ids)

	//test that cache_resize to larger size is non-destructive and that values are set
	old_size := rs.categories[src.TEXT_CATEGORY].cache_current_size_bytes
	old_loaded := len(rs.id_to_loaded)
	src.cache_configure(rs, 0, 2048)
	testing.expect(t, rs.categories[src.TEXT_CATEGORY].cache_current_size_bytes == old_size)
	testing.expect(t, rs.categories[src.TEXT_CATEGORY].cache_max_size_bytes == 2048)
	testing.expect(t, len(rs.id_to_loaded) == old_loaded)

	//assert that a cache-resize to zero evicts all entries
	src.cache_configure(rs, src.TEXT_CATEGORY, 0)

	//assert that items were deleted.
	testing.expect(t, len(rs.id_to_loaded) == 0)
}

@(test)
test_resource_register :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_txt_serializer()
	defer {
		src.resource_store_destroy(rs)
		free(rs)
	}

	data := new(string, rs.sys_allocator)
	resource := src.Resource {
		string,
		data,
		1,
		proc(data: rawptr, rs: ^src.Resource_Store) {
			free(data)
		},
	}
	registered_handle, err := src.resource_register(rs, resource, string)
	testing.expect(t, err == .None)

	duplicated, duplication_error := src.handle_duplicate(rs, registered_handle)
	testing.expect(t, duplication_error == .None)

	testing.expect(t, src.handle_release(rs, &duplicated) == .None)


	for id, _ in rs.id_to_loaded {
		testing.expect(t, ref_count(rs, id) == 1)
	}

	testing.expect(t, src.handle_release(rs, &registered_handle) == .None)

	testing.expect(t, len(rs.id_to_loaded) == 0)
}

@(test)
test_fails_when_category_budget_exceeded :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	for id, _ in rs.id_to_artifact {
		src.resource_load(rs, id, string)
	}

	testing.expect_assert(t, "Budget size exceeded after resize.")
	testing.cleanup(t, cleanup_rs_store, rs)
	src.category_resize(rs, DEFAULT_CATEGORY, 1)
}

@(test)
test_cache_clean :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	handles := make([]src.Rs_Handle(string), len(rs.id_to_artifact))
	defer delete(handles)
	idx := 0
	for id, _ in rs.id_to_artifact {
		handle, _ := src.resource_load(rs, id, string)
		handles[idx] = handle
		idx += 1
	}


	for &handle in handles {
		src.handle_release(rs, &handle)
	}
	loaded := len(rs.id_to_loaded)
	testing.expect(t, loaded == len(rs.id_to_artifact))
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	idx = 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[idx] = id
		idx += 1
	}
	validate_loaded_state(rs, t, loaded_ids)
	src.cache_clean(rs, DEFAULT_CATEGORY)
	testing.expect(t, len(rs.id_to_loaded) == 0)
	testing.expect(t, rs.categories[DEFAULT_CATEGORY].cache_current_size_bytes == 0)
}

@(test)
test_category_resize :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer cleanup_rs_store(rs)

	src.category_resize(rs, DEFAULT_CATEGORY, 2000)
	testing.expect(t, rs.categories[DEFAULT_CATEGORY].budget_bytes == 2000)
}

@(test)
test_error_on_missing_file :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_txt_serializer()
	defer {
		cleanup_rs_store(rs)
	}

	err := src.resource_store_import_file(rs, "foobar.txt")
	testing.expect(t, err == .Missing_File)
}

test_fails_when_resource_size_zero :: proc(t: ^testing.T) {}

@(test)
test_category_byte_counts_accurate :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer cleanup_rs_store(rs)

	i: u64 = 0 //our resources are all 1 byte in size. Also use this as our index
	handles := make([]src.Rs_Handle(string), len(rs.id_to_artifact))
	defer delete(handles)
	for id, _ in rs.id_to_artifact {
		handle, _ := src.resource_load(rs, id, string)
		testing.expect(t, rs.categories[DEFAULT_CATEGORY].current_size_bytes == i + 1)
		handles[i] = handle
		i += 1
	}
	starting_size := rs.categories[DEFAULT_CATEGORY].current_size_bytes
	i = 1
	for &handle in handles {
		src.handle_release(rs, &handle)
		testing.expect(t, rs.categories[DEFAULT_CATEGORY].current_size_bytes == starting_size - i)
		testing.expect(t, rs.categories[DEFAULT_CATEGORY].cache_current_size_bytes == i)
		i += 1
	}
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i = 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
	}
	validate_loaded_state(rs, t, loaded_ids)

}

@(test)
test_id_from_handle :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	defer {
		cleanup_rs_store(rs)
	}

	for id, _ in rs.id_to_artifact {
		handle, err := src.resource_load(rs, id, string)
		testing.expect(t, err == .None)
		id_from_handle, handle_err := src.id_from_handle(rs, handle)
		testing.expect(t, handle_err == .None)
		testing.expect(t, id == id_from_handle)
	}
}

@(test)
test_init_no_category :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs: src.Resource_Store

	ok := src.resource_store_init(&rs, context.allocator, {})
	testing.expect(t, !ok)
}

@(test)
test_init_bad_threads :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs: src.Resource_Store

	ok := src.resource_store_init(&rs, context.allocator, {{1 * mem.Megabyte, 50 * mem.Kilobyte, DEFAULT_CATEGORY}}, 0)
	testing.expect(t, !ok)
}

@(test)
test_load_with_non_present_category_errors :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs: src.Resource_Store
	made_up_category: u32 = 1
	ok := src.resource_store_init(&rs, context.allocator, {{100, 100, made_up_category}}, 1)
	testing.expect(t, ok)
	defer {
		src.resource_store_destroy(&rs)
	}

	src.resource_store_register_marshaller(&rs, src.txt_default_marshaller())

	err := src.resource_store_import_file(&rs, "testData.txt")
	testing.expect(t, err == .Missing_Rs_Category)

	//no artifacts should have been loaded.
	testing.expect(t, len(rs.id_to_artifact) == 0)
}

test_loading_of_unloaded_dependencies :: proc(t: ^testing.T) {

}

test_loading_of_loaded_dependencies :: proc(t: ^testing.T) {

}

test_loading_of_cyclic_dependencies :: proc(t: ^testing.T) {

}

//----Async Operation tests---

@(test)
test_resource_load_async_on_non_loaded :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	cb_data := new(int)
	cb_data^ = 0
	defer {
		cleanup_rs_store(rs)
		free(cb_data)
	}

	validation_callback :: proc(data: ^src.Resource_Callback(string)) {
		callback_data := cast(^Callback_Data)data.user_data
		testing.expectf(callback_data.t, data.handle != src.Rs_Handle(string){}, "Expected %v, got %v", callback_data.handle, data.handle)
		sync.atomic_add(callback_data.count, 1)
	}

	callback_dispatcher := dispatcher.Dispatcher {
		post = run_callback_immediately,
	}

	callback_data := new(Callback_Data)
	defer free(callback_data)
	callback_data^ = {cb_data, {}, t}
	for id, _ in rs.id_to_artifact {
		callback := src.Resource_Callback(string) {
			user_data  = callback_data,
			dispatcher = &callback_dispatcher,
			cb         = validation_callback,
		}
		future := new(src.Resource_Future)
		defer free(future)
		src.resource_load_async(rs, src.Rs_Request(string){id, &callback, .Normal, future})
		await_resource_tasks(rs)
	}

	testing.expectf(t, cb_data^ == len(rs.id_to_artifact), "Expected callback count to be %v, recieved %v", len(rs.id_to_artifact), cb_data^)

	for id, _ in rs.id_to_artifact {
		callback := src.Resource_Callback(string) {
			user_data  = callback_data,
			dispatcher = &callback_dispatcher,
			cb         = validation_callback,
		}

		future := new(src.Resource_Future)
		defer free(future)
		src.resource_load_async(rs, src.Rs_Request(string){id, &callback, .Normal, future})
		await_resource_tasks(rs)
		testing.expect(t, future.status == .Loaded)
		testing.expect_value(t, ref_count(rs, id), 2)
	}

	category, has := rs.categories[DEFAULT_CATEGORY]
	testing.expect(t, has)
	testing.expectf(t, category.current_size_bytes == u64(len(rs.id_to_loaded)), "Expected %v bytes, got %v", len(rs.id_to_loaded), category.current_size_bytes)
	loaded_ids := make([]src.Rs_Id, len(rs.id_to_artifact))
	defer delete(loaded_ids)
	i := 0
	for id, _ in rs.id_to_artifact {
		loaded_ids[i] = id
		i += 1
	}
	validate_loaded_state(rs, t, loaded_ids)
}

@(test)
test_resource_load_async_of_already_loaded_resource :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	loaded := make([dynamic]src.Rs_Id)
	defer {
		cleanup_rs_store(rs)
		delete(loaded)
	}

	//load first resource then break
	target := src.Rs_Id{}
	handle: src.Rs_Handle(string)
	for id, _ in rs.id_to_artifact {
		handle, _ = src.resource_load(rs, id, string)
		target = id
		break
	}
	append(&loaded, target)


	data := new(Callback_Data)
	data^ = {new(int), handle, t}
	defer destroy_callback_data(data)
	callback_dispatcher := dispatcher.Dispatcher {
		post = run_callback_immediately,
	}
	callback := src.Resource_Callback(string) {
		user_data = data,
		allocator = context.allocator,
		dispatcher = &callback_dispatcher,
		cb = proc(callback: ^src.Resource_Callback(string)) {
			data := cast(^Callback_Data)callback.user_data
			testing.expect(data.t, callback.handle == data.handle)
			data.count^ += 1
		},
	}
	future := src.Resource_Future{}
	request := src.Rs_Request(string){target, &callback, .Normal, &future}
	src.resource_load_async(rs, request)

	await_resource_tasks(rs)

	testing.expect(t, data.count^ == 1)
	testing.expect(t, ref_count(rs, target) == 2)

	validate_loaded_state(rs, t, loaded[:])
}

@(test)
test_resource_load_async_fails_on_missing_artifact :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	loaded := make([dynamic]src.Rs_Id)
	defer {
		cleanup_rs_store(rs)
		delete(loaded)
	}

	future := src.Resource_Future{}
	cb: src.Resource_Callback(string) = {}
	src.resource_load_async(rs, src.Rs_Request(string){{}, &cb, .Normal, &future})
	await_resource_tasks(rs)
	testing.expect(t, future.status == .Error && future.error == .Missing_Artifact)
	testing.expectf(t, hm.len(rs.handle_map) == 0, "Expected %v got %v", 0, hm.len(rs.handle_map))
	validate_loaded_state(rs, t, loaded[:])
}

@(test)
test_resource_load_async_fails_on_missing_marshaller :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	loaded := make([dynamic]src.Rs_Id)
	defer {
		cleanup_rs_store(rs)
		delete(loaded)
	}

	delete_key(&rs.marshallers, ".txt")

	for id, _ in rs.id_to_artifact {
		future := src.Resource_Future{}
		cb: src.Resource_Callback(string) = {}
		src.resource_load_async(rs, src.Rs_Request(string){id, &cb, .Normal, &future})
		await_resource_tasks(rs)
		testing.expect(t, future.status == .Error && future.error == .Missing_Marshaller)
		testing.expectf(t, hm.len(rs.handle_map) == 0, "Expected %v got %v", 0, hm.len(rs.handle_map))
		break
	}

	validate_loaded_state(rs, t, loaded[:])
}

@(test)
test_resource_load_async_fails_on_bad_type :: proc(t: ^testing.T) {
	context.random_generator = crypto.random_generator()
	rs := init_rs_store_with_data()
	loaded := make([dynamic]src.Rs_Id)
	defer {
		cleanup_rs_store(rs)
		delete(loaded)
	}

	for id, _ in rs.id_to_artifact {
		future := src.Resource_Future{}
		callback := src.Resource_Callback(int){}
		request := src.Rs_Request(int){id, &callback, .Normal, &future}

		src.resource_load_async(rs, request)
		await_resource_tasks(rs)

		testing.expect(t, future.status == .Error && future.error == .Type_Missmatch)
		testing.expectf(t, hm.len(rs.handle_map) == 0, "Expected %v got %v", 0, hm.len(rs.handle_map))
		break
	}
	validate_loaded_state(rs, t, loaded[:])
}
