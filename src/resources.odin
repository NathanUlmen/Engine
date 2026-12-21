package main

import "base:intrinsics"
import "dispatcher"

import hm "core:container/handle_map"
import list "core:container/intrusive/list"
import "core:encoding/uuid"
import "core:fmt"
import "core:math/bits"
_ :: bits
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
_ :: fmt
import "core:log"
_ :: log
import "core:mem"
import "core:path/filepath"


Rs_Category_Id :: u32

//Increase this if large amounts of loaded items are being delt with at a time.
HM_SEGMENTS :: 32

/*
Used to configure a resource category.
    - category_budget_bytes: The budget in bytes that the given category is alloted. The Resource_Store asserts that this value is not exceeded.
    - cache_budget_bytes: The number of bytes that can be used to cache resources in this category. Resrouces are moved to the cache when they have zero references to them. They are evicted using an LRU strategy.
    - category_id: Denotes the category. It's recommended to use an enum for this.
*/
Rs_Category_Configuration :: struct {
	category_budget_bytes: u64,
	cache_budget_bytes:    u64,
	category_id:           Rs_Category_Id,
}


Resource_Store :: struct {
	marshallers:        map[string]Resource_Marshaller,
	id_to_artifact:     map[Rs_Id]Resource_Artifact,
	id_to_loaded:       map[Rs_Id]hm.Handle64,
	categories:         map[Rs_Category_Id]Resource_Category,
	in_flight_requests: map[Rs_Id]Requests_Record,
	in_flight_lock:     sync.RW_Mutex,
	sys_allocator:      mem.Allocator,
	handle_map:         hm.Dynamic_Handle_Map(Resource_Slot, hm.Handle64),
	pool:               ^thread.Pool,
	marshaller_lock:    sync.RW_Mutex,
	artficats_lock:     sync.RW_Mutex,
	loaded_lock:        sync.RW_Mutex,
	categories_lock:    sync.RW_Mutex,
	hm_lock_fragments:  [HM_SEGMENTS]sync.RW_Mutex,
}

Resource_Error :: enum u8 {
	None,
	Not_Loaded,
	Missing_Marshaller,
	Invalid_File,
	Extraction_Error,
	Handle_Error,
	Allocator_Error,
	Missing_Artifact,
	Marshaller_Error,
	Missing_File,
	Type_Missmatch,
	Category_Missmatch,
	Category_Bugdet_Exceeded,
	Missing_Rs_Category,
	Import_Error,
	Creation_Error,
	Resource_Missing_Destructor,
	Resource_Data_Nil,
}

Rs_Id :: uuid.Identifier

Rs_Handle :: struct($T: typeid) {
	using handle: hm.Handle64,
}

//TODO: implement this
Rs_Priority :: enum {
	Low,
	Normal,
	High,
	Critical,
}

Resource :: struct {
	type:            typeid,
	data:            rawptr,
	data_size_bytes: u64,
	//We pass in rs as current resources might have dependencies it needs to free.
	destructor:      proc(to_free: rawptr, rs: ^Resource_Store),
}

Resource_Slot :: struct {
	using resource: Resource,
	handle:         hm.Handle64,
	ref_count:      u32,
	id:             Rs_Id,
	status:         Load_Status,
	//linked list pointers
	node:           list.Node,
}

/*
Describes the status of a resource.
    - NOT_REQUESTED: Resource is not loaded at all.
    - SCHEDULED: Request is in the queue and awaits processing
    - IN_PROGRESS: Resource is currently being loaded.
    - COMPLETED: Resource has been loaded and its callback has been dispatched.
    - CANCELED: Resource has been canceled and no longer being loaded
    - ERROR: Resource encountered an error while loading. Callback is dispatched but must handle/react to the error.
*/
Load_Status :: enum u8 {
	Not_Loaded,
	Scheduled,
	In_Progress,
	Loaded,
	Canceled,
	Error,
}

Batch_Request :: struct {
	type: typeid,
	id:   Rs_Id,
}


Requests_Record :: struct {
	requests: [dynamic]Rs_Request(any),
	lock:     sync.Mutex,
}

/*
A future to a resource that is being 

*/
Resource_Future :: struct {
	status: Load_Status,
	error:  Resource_Error,
}

Rs_Request :: struct($T: typeid) {
	target_id:      Rs_Id,
	using callback: ^Resource_Callback(T),
	priority:       Rs_Priority,
	future:         ^Resource_Future,
}

Resource_Callback :: struct($T: typeid) {
	user_data:  rawptr,
	user_index: int,
	handle:     Rs_Handle(T),
	allocator:  mem.Allocator,
	dispatcher: ^dispatcher.Dispatcher,
	cb:         proc(user_data: ^Resource_Callback(T)),
}

Marshaller_Context :: struct {
	user_data:                  rawptr,
	destroy_marshaller_context: proc(user_data: rawptr, allocator: mem.Allocator),
}

/*
An "interface" used by the ResourceStore.
    Fields:
    - user_data: custom user data field 
    - extension: file extension that this serializer is capable of handling. Must include the '.' EX: ".txt"
    - import_resource: procedure that reads in a file and then writes the transformed elements to disk. Must return resources artifacts
    - create_resource: procedure that is responsible for transforming the file bytes of the artifact into useful data.
    - destroy_resource: destroy a resource created by this serializer.
*/
Resource_Marshaller :: struct {
	using serializer_context: Marshaller_Context,
	extension:                string,
	import_resource:          proc(user_data: rawptr, file_path: string, store_allocator: mem.Allocator) -> (a: []Resource_Artifact, ok: bool),
	create_resource:          proc(user_data: rawptr, file_path: string, rs: ^Resource_Store, store_allocator: mem.Allocator) -> (resource: Resource, ok: bool),
}

/*
    Fields:
    - id: stable id that is associated with this resource.
    - dependencies: ResourceArtifacts of other resources that this resource depends on.
    - category_id: Category that this resource belongs to. By default will zero initialize to the default category defined above.
    - baked_file_path: the file path to the baked resource data
    - name: Name associated with artifact
    - progenitor_file_path: path to the file that this artifact was derived/produced from.
    - _extension: Used to select the serializer to resolve this artifact.
    - import_version: uhhh

*/
Resource_Artifact :: struct {
	stable_id:            Rs_Id, //maybe we can handle this for the user?
	dependencies:         []Rs_Id,
	baked_file_path:      string,
	name:                 string,
	progenitor_file_path: string, //we can handle
	_extension:           string, //we can handle
	category_id:          Rs_Category_Id,
	import_version:       u16,
}

/*
Initializes all the fields of the Resource_System. 

Inputs:
    - rs: 
    - allocator: The allocator that the Resource_Store will use for all allocations.
    - thread_count: The number of threads available to use for asynchronous loading.
*/
resource_store_init :: proc(rs: ^Resource_Store, allocator: mem.Allocator, categories: []Rs_Category_Configuration = nil, thread_count: int = 1) -> (ok: bool) {
	//TODO: should you be able to create a store without any categories?
	//TODO: better error
	if categories == nil || thread_count < 1 {
		return false
	}

	//TODO: figure out how to assert random generation is enabled/init.
	rs.sys_allocator = allocator
	rs.marshallers = make(map[string]Resource_Marshaller, rs.sys_allocator)
	rs.id_to_artifact = make(map[Rs_Id]Resource_Artifact, rs.sys_allocator)
	rs.id_to_loaded = make(map[Rs_Id]hm.Handle64, rs.sys_allocator)
	rs.categories = make(map[Rs_Category_Id]Resource_Category, rs.sys_allocator)

	assert(categories != nil)
	for config in categories {
		init_categories(rs, config)
	}

	hm.dynamic_init(&rs.handle_map, rs.sys_allocator)
	rs.pool = new(thread.Pool)
	thread.pool_init(rs.pool, rs.sys_allocator, thread_count)
	return true
}

/*
Frees all resources stored stored inside the Resource_Store. Shutsdown thread pool by joining.
    Inputs:
    - rs: The system that will be freed. 
*/
resource_store_destroy :: proc(rs: ^Resource_Store) {
	thread.pool_join(rs.pool)
	thread.pool_destroy(rs.pool)
	free(rs.pool)

	iterator := hm.iterator_make(&rs.handle_map)
	for slot, _ in hm.iterate(&iterator) {
		resource_remove(rs, slot)
	}

	hm.dynamic_destroy(&rs.handle_map)

	for _, marshaller in rs.marshallers {
		//TODO: should warn if user data is not nil and destructor is nil
		if marshaller.user_data != nil && marshaller.destroy_marshaller_context != nil {
			marshaller.destroy_marshaller_context(marshaller.user_data, rs.sys_allocator)
		}
	}

	delete(rs.id_to_loaded)
	delete(rs.categories)
	for _, &artifact in rs.id_to_artifact {
		artifact_destroy(rs, &artifact)
	}
	delete(rs.marshallers)
	delete(rs.id_to_artifact)
}

artifact_destroy :: proc(rs: ^Resource_Store, artifact: ^Resource_Artifact) {
	delete(artifact.dependencies, rs.sys_allocator)
	delete(artifact.baked_file_path, rs.sys_allocator)
	delete(artifact.name, rs.sys_allocator)
	delete(artifact.progenitor_file_path, rs.sys_allocator)
	delete(artifact._extension, rs.sys_allocator)
}

/*
Adds a Resource_Marshaller to the resource system. Marshallers are used by the resource store to read resource data from files into memory.
They are also used to produce Resource_Artifacts which is a container that stores info about a Resource. Resource_Artifacts are used like a manifest.
Marshallers are invoked/used based on file extension.
    Inputs
    - rs:
    - serializer:
*/
resource_store_register_marshaller :: proc(rs: ^Resource_Store, serializer: Resource_Marshaller) {
	//TODO: define own flag so that we arent coupled to this one.
	when ODIN_DEBUG {
		if _, contains := rs.marshallers[serializer.extension]; contains {
			log.warnf("Replaced existing serializer responsible for extension %v", serializer.extension)
		}
	}
	assert(len(serializer.extension) > 0)
	to_replace, contained := rs.marshallers[serializer.extension]
	if contained {
		to_replace.destroy_marshaller_context(to_replace.user_data, rs.sys_allocator)
	}
	rs.marshallers[serializer.extension] = serializer
}

/*
The Resource_Store produces Resource_Artifact(s) by invoking a user registered Marshaller. The Marshaller to invoke
is determiend by the file extension of the file to be imported. The Resource_Artifact(s) produced by the Marshaller added to a 
manifest that the Resource_Store uses to handle loading and .. TODO.
    Inputs:
    - rs: The Resource_Store that will have the 
    - target_file: file to be imported.
    Returns:
    - err: A Missing_Serializer when a Marshaller is not present or a Serialization_Error when something goes wrong during the import
    process in the Marshallers import_resource procedure.
*/
resource_store_import_file :: proc(rs: ^Resource_Store, target_file: string) -> (err: Resource_Error) {
	//Retrieve serializer
	extension := filepath.ext(target_file)
	serializer, contains := rs.marshallers[extension]
	if !contains {
		return .Missing_Marshaller
	}

	if !os.exists(target_file) {
		return .Missing_File
	}

	//TODO: more verbose/specific error here.
	artifacts, ok := serializer.import_resource(serializer.user_data, target_file, rs.sys_allocator)
	if !ok {
		return .Marshaller_Error
	}

	//TODO: we can do this more efficiently
	//make sure all artifacts belong to a category.
	for artifact in artifacts {
		if _, contained := rs.categories[artifact.category_id]; !contained {
			for &a in artifacts {
				artifact_destroy(rs, &a)
			}
			return .Missing_Rs_Category
		}
	}

	//update the extension for the user.
	for &artifact in artifacts {
		artifact._extension = strings.clone(extension, rs.sys_allocator)
		if old, has := rs.id_to_artifact[artifact.stable_id]; has {
			artifact_destroy(rs, &old)
		}
		rs.id_to_artifact[artifact.stable_id] = artifact
	}

	return .None
}

resource_store_import_artifacts :: proc(rs: ^Resource_Store, artifacts: []Resource_Artifact) -> (ok: bool) {
	sync.rw_mutex_lock(&rs.artficats_lock)
	for artifact in artifacts {
		rs.id_to_artifact[artifact.stable_id] = artifact
	}
	sync.rw_mutex_unlock(&rs.artficats_lock)
	return true
}

/*
Acquires a handle to an already loaded resource. If the resource state is not LOADED it will return an error. This operations is 
relatively expensive compared to handle_duplicate.
    Inputs:
    - rs: The Resource_Store to 
    - id: The stable id to the resource you wish to read from memory.
    Returns:
    - ResourceHandle: A handle to the resource.
    - Resource_Error: 
*/
handle_acquire :: proc(rs: ^Resource_Store, id: Rs_Id, $T: typeid) -> (Rs_Handle(T), Resource_Error) {
	sync.rw_mutex_shared_lock(&rs.loaded_lock)
	handle := rs.id_to_loaded[id]
	sync.rw_mutex_shared_unlock(&rs.loaded_lock)

	sync.rw_mutex_lock(get_lock_seg(rs, handle))
	target_slot, contained := hm.get(&rs.handle_map, handle)

	if contained && target_slot.status == .Loaded {
		if target_slot.type != T {
			sync.rw_mutex_unlock(get_lock_seg(rs, handle))
			return {}, .Type_Missmatch
		}

		//our resource was in cache, we need to remove it now.
		if target_slot.ref_count == 0 {
			sync.rw_mutex_shared_lock(&rs.artficats_lock)
			category_id := rs.id_to_artifact[id].category_id
			sync.rw_mutex_shared_unlock(&rs.artficats_lock)

			sync.rw_mutex_lock(&rs.categories_lock)
			category := &rs.categories[category_id]
			category.current_size_bytes += target_slot.data_size_bytes
			sync.rw_mutex_unlock(&rs.categories_lock)

			sync.rw_mutex_unlock(get_lock_seg(rs, handle))
			cache_take_entry(rs, category, target_slot)
		} else {
			sync.rw_mutex_unlock(get_lock_seg(rs, handle))
		}

		sync.rw_mutex_lock(get_lock_seg(rs, handle))
		target_slot.ref_count += 1
		sync.rw_mutex_unlock(get_lock_seg(rs, handle))
		//should we check for overflow here?
		return Rs_Handle(T){handle = target_slot.handle}, .None
	}
	sync.rw_mutex_unlock(get_lock_seg(rs, handle))
	return {}, .Not_Loaded
}

/*
Copies a handle to a resource, incrementing the ref_count in the process. 
    Inuts:
    - rs:
    - handle:
    Returns:
    - a copied resource handle that is reference counted
*/
handle_duplicate :: proc(rs: ^Resource_Store, handle: Rs_Handle($T)) -> (Rs_Handle(T), Resource_Error) {
	sync.rw_mutex_lock(get_lock_seg(rs, handle))
	defer sync.rw_mutex_unlock(get_lock_seg(rs, handle))
	result, ok := hm.get(&rs.handle_map, handle)
	//TODO: better error
	if !ok {
		return Rs_Handle(T){}, .Handle_Error
	}
	result.ref_count += 1
	return handle, .None
}

/*
Releases he handle to the associated Resource, decreasing the ref_count by one. Also destroys the handle, making it no longer reference the element.
    Inputs:
    - rs: The Resource_Store that the handle was produced by.
    - handle: the handle that will be freed
    Returns:
    - err: 
*/
handle_release :: proc(rs: ^Resource_Store, handle: ^Rs_Handle($T)) -> Resource_Error {
	copy_handle: Rs_Handle(T) = handle^
	sync.rw_mutex_lock(get_lock_seg(rs, copy_handle))
	slot, ok := hm.get(&rs.handle_map, copy_handle)

	if !ok {
		sync.rw_mutex_unlock(get_lock_seg(rs, copy_handle))
		return .Handle_Error
	}

	//destroy handle
	handle.handle = {}

	slot.ref_count -= 1
	assert(slot.ref_count != bits.U32_MAX, "Invalid Frees have occurred!")


	//give ownership to the cache
	if slot.ref_count == 0 {
		sync.rw_mutex_unlock(get_lock_seg(rs, copy_handle))

		sync.rw_mutex_shared_lock(&rs.artficats_lock)
		artifact, contained := rs.id_to_artifact[slot.id]
		sync.rw_mutex_shared_unlock(&rs.artficats_lock)
		//this means a resource was registered and thus should not be cached.
		if !contained {
			return resource_remove(rs, slot)
		}

		sync.rw_mutex_lock(&rs.categories_lock)
		category, category_contained := &rs.categories[artifact.category_id]
		if !category_contained {
			//TODO: might want to revist this later as error from resource_remove is not handled...
			resource_remove(rs, slot)
			sync.rw_mutex_unlock(&rs.categories_lock)
			return .Missing_Rs_Category
		}
		sync.rw_mutex_unlock(&rs.categories_lock)
		category.current_size_bytes -= slot.resource.data_size_bytes
		cache_add_entry(rs, &category.cache, slot)
	} else {
		sync.rw_mutex_unlock(get_lock_seg(rs, copy_handle))
	}

	return .None
}

/*
Resolves/dereferrences what ever the resource handle points to, this is used to get the raw data that is stored.
    Inputs:
    - rs:
    - handle:
    Returns:
    - rawptr: pointer to the actual data stored inside the store 
*/
handle_resolve :: proc(rs: ^Resource_Store, handle: Rs_Handle($T)) -> (^T, Resource_Error) {
	lock := get_lock_seg(rs, handle)
	sync.rw_mutex_shared_lock(lock)
	defer sync.rw_mutex_shared_unlock(lock)
	slot, ok := hm.get(&rs.handle_map, handle)
	if !ok {
		return nil, .Handle_Error
	}
	assert(slot.ref_count > 0, "You are resolving a handle that you already freed or improperly duplicated!!")

	if slot.type != T {
		return nil, .Type_Missmatch
	}

	return cast(^T)slot.data, .None
}

/*
Loads a resource in a synchronous/blocking fashion and gives you a handle to it. If the resource is already 
loaded you will recieve a hanlde to it
    Inputs:
    - rs:
    - id:
    Returns:
    - RsrcHandle:
    - Resource_Error:
*/
resource_load :: proc(rs: ^Resource_Store, id: Rs_Id, $T: typeid) -> (Rs_Handle(T), Resource_Error) {
	handle, error := handle_acquire(rs, id, T)
	//TODO: Handle scenario where the resource is in progress or scheduled.
	#partial switch error {
	case .Not_Loaded:
		slot_handle, _, slot_error := add_new_slot(rs, id, {}, T, .In_Progress)
		if slot_error != .None {
			return Rs_Handle(T){}, slot_error
		}
		sync.rw_mutex_shared_lock(get_lock_seg(rs, slot_handle))
		slot, has := hm.get(&rs.handle_map, slot_handle)
		assert(has)
		sync.rw_mutex_shared_unlock(get_lock_seg(rs, slot_handle))

		err := load_into_slot(rs, id, slot, T)
		if err != .None {
			remove_err := resource_remove(rs, slot)
			assert(remove_err == .None)
			return Rs_Handle(T){}, err
		}
		return slot_handle, .None
	case:
		return handle, error
	}
}

/*
Acquires a handle to a resource in an asynchronous manner. If the requested resource is not 
yet loaded it is loaded asynchronously using a working thread from a thread pool. Once the resource is loaded successfully 
the callback is posted to the dispatcher the caller provides. If the requested resource is already in memory 
the callback is posted to the dispatcher immediately. 
    Inputs:
    - rs: the ResourceStore to 
    - id: The stable id to the resource you wish to read from memory.
    - callback: the procedure to execute once the resource has been acquired.
    - dispatcher: responsible for routing/scheduling the execution of the callback.
*/
resource_load_async :: proc(rs: ^Resource_Store, request: Rs_Request($T)) {
	/*
    Possiblities/paths
    1. check to see if loaded.
    2. check to see if in progress or scheduled
    3. create a task ourselves
    */

	//1. The resource is loaded
	post_loaded :: proc(rs: ^Resource_Store, request: Rs_Request($T)) -> (do_return: bool) {
		sync.rw_mutex_shared_lock(&rs.loaded_lock)
		handle, has := rs.id_to_loaded[request.target_id]
		sync.rw_mutex_shared_unlock(&rs.loaded_lock)
		if has {
			sync.rw_mutex_lock(get_lock_seg(rs, handle))
			slot := hm.get(&rs.handle_map, handle)
			slot.ref_count += 1
			sync.rw_mutex_unlock(get_lock_seg(rs, handle))
			request.handle = {handle}
			request.future^ = {.Loaded, .None}
			post_callback(request)
		}
		return has
	}

	if post_loaded(rs, request) do return

    //---

	//2. check in progress or scheduled
	if req_record, has := rs.in_flight_requests[request.target_id]; has {
		sync.lock(&req_record.lock)
		defer sync.unlock(&req_record.lock)
		if req_record.requests != nil {
			transformed := transmute(Rs_Request(any))request
			append(&req_record.requests, transformed)
		} else {
			//requests were processed and now resource should actually be loaded.
			do_return := post_loaded(rs, request)
			fmt.assertf(do_return, "State shoudl not be this way in load_async!!")
		}
		return
	}

	//3. first request for the resource, need to create the task ourselves
	add_in_flight(rs, request)
	request.future^ = {.Scheduled, .None}

	Callback_Context :: struct {
		rs:      ^Resource_Store, //for us
		request: Rs_Request(T),
	}

	cb_context := new(Callback_Context)
	cb_context^ = {rs, request}

	load :: proc(task: thread.Task) {
		load_context := cast(^Callback_Context)task.data
		request := load_context.request
		rs := load_context.rs
		future := load_context.request.future
		sync.rw_mutex_lock(&rs.in_flight_lock)
		requests_record, has := load_context.rs.in_flight_requests[request.target_id]
		sync.rw_mutex_unlock(&rs.in_flight_lock)
		fmt.assertf(has, "no in flight for async resource with id %v", request.target_id)

		sync.lock(&requests_record.lock)
		for request in requests_record.requests {
			request.future.status = .In_Progress
		}
		sync.unlock(&requests_record.lock)
		handle, rs_load_err := resource_load(rs, request.target_id, T)

		sync.lock(&requests_record.lock)

		defer {
			sync.rw_mutex_lock(&rs.in_flight_lock)
			delete_key(&rs.in_flight_requests, request.target_id)
			delete(requests_record.requests)
			sync.rw_mutex_unlock(&rs.in_flight_lock)
			sync.unlock(&requests_record.lock)
			free(load_context)
		}

		//there was an error with loading so we cancel all future requests to the same resource.
		if rs_load_err != .None {
			for request in requests_record.requests {
				request.future^ = {.Error, rs_load_err}
			}
			return
		}

		for request in requests_record.requests {
			request.future^ = {.Loaded, .None}
			//increase ref count.
			request.callback.handle = transmute(Rs_Handle(any))handle
			post_callback(request)
		}
	}

	// load :: proc(task: thread.Task) {
	// 	cb_context := cast(^Callback_Context)task.data
	// 	defer free(cb_context)
	//
	// 	future := cb_context.request.future
	//
	// 	sync.rw_mutex_lock(get_lock_seg(cb_context.rs, cb_context.slot.handle))
	// 	cb_context.slot.status = .In_Progress
	// 	sync.rw_mutex_unlock(get_lock_seg(cb_context.rs, cb_context.slot.handle))
	// 	future.status = .In_Progress
	//
	// 	error := load_into_slot(cb_context.rs, cb_context.slot.id, cb_context.slot, T)
	// 	if error != .None {
	// 		resource_remove(cb_context.rs, cb_context.slot)
	// 		//TODO cleanup slot here
	// 		//TODO handle callbacks here...
	// 		future^ = {.Error, error}
	// 		return
	// 	}
	//
	// 	sync.rw_mutex_lock(&cb_context.rs.in_flight_lock)
	// 	requests := cb_context.rs.in_flight_requests[cb_context.slot.id]
	// 	for request in requests {
	// 		post_callback(request)
	// 		request.future^ = {.Loaded, .None}
	// 	}
	// 	delete(requests)
	// 	delete_key(&cb_context.rs.in_flight_requests, cb_context.slot.id)
	// 	sync.rw_mutex_unlock(&cb_context.rs.in_flight_lock)
	// }

	thread.pool_add_task(rs.pool, rs.sys_allocator, load, cb_context)
	thread.pool_start(rs.pool)
}

@(private)
add_in_flight :: proc(rs: ^Resource_Store, request: Rs_Request($T)) {
	sync.rw_mutex_lock(&rs.in_flight_lock)
	if request.target_id not_in rs.in_flight_requests {
		rs.in_flight_requests[request.target_id] = {requests = make([dynamic]Rs_Request(any))}
	}
	record_requests := &rs.in_flight_requests[request.target_id]
	append(&record_requests.requests, transmute(Rs_Request(any))request)
	sync.rw_mutex_unlock(&rs.in_flight_lock)
}

@(private)
load_into_slot :: proc(rs: ^Resource_Store, id: Rs_Id, slot: ^Resource_Slot, $T: typeid) -> Resource_Error {
	//retrieve artifact
	sync.rw_mutex_shared_lock(&rs.artficats_lock)
	artifact, contains := rs.id_to_artifact[id]
	sync.rw_mutex_shared_unlock(&rs.artficats_lock)
	if !contains {
		return .Missing_Artifact
	}

	//retrieve serializer
	sync.rw_mutex_shared_lock(&rs.marshaller_lock)
	serializer, ok := rs.marshallers[artifact._extension]
	sync.rw_mutex_shared_unlock(&rs.marshaller_lock)
	if !ok {
		return .Missing_Marshaller
	}

	//load dependencies
	dependent_handles := make([dynamic]Rs_Handle(any), len(artifact.dependencies), rs.sys_allocator)
	defer {
		for &d_handle in dependent_handles {
			handle_release(rs, &d_handle)
		}
		delete(dependent_handles)
	}
	load_dependencies(rs, &dependent_handles, artifact)

	//load resource and validate
	resource, create_ok := serializer.create_resource(serializer.user_data, artifact.baked_file_path, rs, rs.sys_allocator)
	if !create_ok {
		return .Marshaller_Error
	}
	if T != resource.type {
		resource.destructor(resource.data, rs)
		return .Type_Missmatch
	}

	//update category info
	sync.rw_mutex_lock(&rs.categories_lock)
	category, contained := &rs.categories[artifact.category_id]
	fmt.assertf(contained, "No category for artifact %v", artifact)
	category.current_size_bytes += resource.data_size_bytes
	over_budget := category.current_size_bytes > category.budget_bytes
	fmt.assertf(!over_budget, "Budget of %v bytes for Category with id %v exceeded.", category.budget_bytes, category.category_id)
	sync.rw_mutex_unlock(&rs.categories_lock)

	//write in our resource
	sync.rw_mutex_lock(get_lock_seg(rs, slot.handle))
	slot.resource = resource
	slot.status = .Loaded
	sync.rw_mutex_unlock(get_lock_seg(rs, slot.handle))
	return .None
}

@(private)
load_dependencies :: proc(rs: ^Resource_Store, handles: ^[dynamic]Rs_Handle(any), artifact: Resource_Artifact) {
	for dependency in artifact.dependencies {
		handle, err := resource_load(rs, dependency, any)
		assert(err == .None)
		append(handles, handle)
		sync.rw_mutex_shared_lock(&rs.artficats_lock)
		dependency_artifact := rs.id_to_artifact[dependency]
		sync.rw_mutex_shared_unlock(&rs.artficats_lock)
		load_dependencies(rs, handles, dependency_artifact)
	}
}

/*
Loads a group of requested resources asynchronously in the same manner as resource_load_async.
Doesnt complete until all requested resources have loaded successfully. 
*/
resources_batch_load_async :: proc(rs: ^Resource_Store, requests: []Rs_Request(any), future: ^Resource_Future) {
	assert(requests != nil)

	futures := make([dynamic]Resource_Future, len(requests))
	idx := 0

	for request in requests {
		request := request
		request.future = &futures[idx]
		resource_load_async(rs, request)
		idx += 1
	}

	panic("TODO: implement resources_batch_load_async")

}

//Should we make this take a handle to prevent bugs where we forget to set the callbacks handle
@(private)
post_callback :: proc(request: Rs_Request($T)) {
	to_task :: proc(callback: ^Resource_Callback($T)) -> thread.Task {
		converted_proc :: proc(task: thread.Task) {
			cb := cast(^Resource_Callback(T))task.data
			cb.cb(cb)
		}
		return thread.Task{procedure = converted_proc, data = callback, user_index = callback.user_index, allocator = callback.allocator}
	}


	task: thread.Task = to_task(request.callback)
	request.dispatcher.post(request.dispatcher, task)
}

/*
Creates a new entry in the Resource_Store and stores the 'to_register' resource inside of the store. This procedure assumes that the 
'to_register' resource was allocated using same allocator as 'rs.sys_allocator'. Resources registered this way are NOT cached, and will be unloaded/freed the
moment their ref_count hits 0.
    Inputs:
    - rs: The Resource_Store that will take ownership of 'to_register'
    - to_register:
    Returns:
    - The id to this resource. This Id is not a stable identifier.
    - Handle to the registered resource
    - Error status
*/
resource_register :: proc(rs: ^Resource_Store, to_register: Resource, $T: typeid) -> (Rs_Handle(T), Resource_Error) {
	id := uuid.generate_v7(nil)
	if to_register.type != T {
		return {}, .Type_Missmatch
	}
	slot_handle, _, err := add_new_slot(rs, id, to_register, T)
	if err != .None {
		return {}, err
	}
	return slot_handle, .None
}

/*

*/
resource_load_status :: proc(rs: ^Resource_Store, id: Rs_Id) -> Load_Status {
	sync.rw_mutex_shared_lock(&rs.loaded_lock)
	handle, contained := rs.id_to_loaded[id]
	sync.rw_mutex_shared_unlock(&rs.loaded_lock)
	if contained {
		sync.rw_mutex_shared_lock(get_lock_seg(rs, handle))
		status := hm.get(&rs.handle_map, handle).status
		sync.rw_mutex_shared_unlock(get_lock_seg(rs, handle))
		return status
	} else {
		return .Not_Loaded
	}
}


@(private)
add_new_slot :: proc(rs: ^Resource_Store, id: Rs_Id, resource: Resource, $T: typeid, status: Load_Status = .Loaded) -> (h: Rs_Handle(T), created: bool, e: Resource_Error) {
	slot: Resource_Slot = {
		resource  = resource,
		ref_count = 1,
		id        = id,
		status    = status,
	}

	/*
    we only have to lock the whole map when its map is about to grow.
    for adds that dont grow the list we can be more clever
    */
	for &lock in rs.hm_lock_fragments {
		sync.rw_mutex_lock(&lock)
	}

	defer {
		for &lock in rs.hm_lock_fragments {
			sync.rw_mutex_unlock(&lock)
		}
	}

	sync.rw_mutex_lock(&rs.loaded_lock)
	defer sync.rw_mutex_unlock(&rs.loaded_lock)

	if existing, has := rs.id_to_loaded[id]; has {
		return Rs_Handle(T){existing}, false, .None
	}

	handle, alloc_err := hm.add(&rs.handle_map, slot)
	assert(alloc_err == nil)


	added_slot, _ := hm.get(&rs.handle_map, handle)
	added_slot.handle = handle

	rs.id_to_loaded[id] = handle


	return Rs_Handle(T){handle}, true, .None
}


@(private)
init_categories :: proc(rs: ^Resource_Store, config: Rs_Category_Configuration) {
	category: Resource_Category = {
		category_id          = config.category_id,
		budget_bytes         = config.category_budget_bytes,
		cache_max_size_bytes = config.cache_budget_bytes,
	}
	rs.categories[config.category_id] = category
	cache_init(&rs.categories[config.category_id], config.cache_budget_bytes)
}

@(private)
get_lock_seg :: proc(rs: ^Resource_Store, handle: hm.Handle64) -> ^sync.RW_Mutex {
	return &rs.hm_lock_fragments[handle.idx % HM_SEGMENTS]
}

/*
*/
resource_remove :: proc(rs: ^Resource_Store, removed_slot: ^Resource_Slot) -> Resource_Error {
	for &lock in rs.hm_lock_fragments {
		sync.rw_mutex_lock(&lock)
	}

	// when ODIN_DEBUG {
	//     if removed_slot.destructor == nil {
	//         log.warnf("Destructor nil for slot with id %v", removed_slot.id)
	//     }
	// }

	destructor := removed_slot.destructor
	data := removed_slot.data

	found, _ := hm.remove(&rs.handle_map, removed_slot.handle)

	sync.rw_mutex_lock(&rs.loaded_lock)
	delete_key(&rs.id_to_loaded, removed_slot.id)
	sync.rw_mutex_unlock(&rs.loaded_lock)

	for &lock in rs.hm_lock_fragments {
		sync.rw_mutex_unlock(&lock)
	}

	if destructor != nil {
		destructor(data, rs)
	}

	if !found {
		return .Handle_Error
	}
	return .None
}

/*

*/
id_from_handle :: proc(rs: ^Resource_Store, handle: Rs_Handle($T)) -> (Rs_Id, Resource_Error) {
	sync.rw_mutex_shared_lock(get_lock_seg(rs, handle))
	slot, contained := hm.get(&rs.handle_map, handle)
	sync.rw_mutex_shared_unlock(get_lock_seg(rs, handle))
	if !contained {
		return {}, .Handle_Error
	}
	return slot.id, .None
}

/*

*/
artifacts_write_to_disk :: proc(rs: Resource_Store, output_path: string) -> Resource_Error {
	panic("TODO write_registry_to_disk Unimplemented")
}

/*

*/
artifacts_read_from_disk :: proc(rs: ^Resource_Store, file_path: string) -> Resource_Error {
	panic("TODO read_reg_from_disk Unimplemented")
}


/*

*/
cache_clean :: proc(rs: ^Resource_Store, target_category: Rs_Category_Id) {
	category, contained := &rs.categories[target_category]
	assert(contained)
	cache_ensure_limit(rs, &category.cache, 0)
}

/*

*/
cache_resize :: proc(rs: ^Resource_Store, target_category: Rs_Category_Id, new_size_bytes: u64) {
	category, contained := &rs.categories[target_category]
	assert(contained)
	category.cache_max_size_bytes = new_size_bytes
	cache_ensure_limit(rs, &category.cache)
}

category_resize :: proc(rs: ^Resource_Store, target_category: Rs_Category_Id, new_size_bytes: u64) {
	category, contained := &rs.categories[target_category]
	assert(contained)
	category.budget_bytes = new_size_bytes
	assert(category.current_size_bytes <= category.budget_bytes, "Budget size exceeded after resize.")
}

/*

*/
resource_exists :: proc(rs: ^Resource_Store, id: Rs_Id) -> (has: bool, err: Resource_Error) {
	return true, .None
}


//-------CACHE IMPLEMENTATION-------------


/*
Cache implementation for the resource store.

Requirements:
- Thread safety that goes well with the resource sys
- dynamic/adjustable max size

*/
Resource_Category :: struct {
	budget_bytes:       u64,
	current_size_bytes: u64,
	using cache:        CacheLRU,
	category_id:        Rs_Category_Id,
}


CacheLRU :: struct {
	lock:                     sync.Mutex,
	cache_current_size_bytes: u64,
	cache_max_size_bytes:     u64,
	linked_list:              list.List,
}

cache_init :: proc(cache: ^CacheLRU, max_size_bytes: u64) {
	cache.cache_max_size_bytes = max_size_bytes
	cache.cache_current_size_bytes = 0
}

cache_add_entry :: proc(rs: ^Resource_Store, cache: ^CacheLRU, slot: ^Resource_Slot) {
	sync.lock(&cache.lock)
	cache.cache_current_size_bytes += slot.data_size_bytes
	list.push_front(&cache.linked_list, &slot.node)
	sync.unlock(&cache.lock)
	cache_ensure_limit(rs, cache)
}

cache_take_entry :: proc(rs: ^Resource_Store, cache: ^CacheLRU, slot: ^Resource_Slot) {
	sync.lock(&cache.lock)
	cache.cache_current_size_bytes -= slot.data_size_bytes
	list.remove(&cache.linked_list, &slot.node)
	sync.unlock(&cache.lock)
}

cache_ensure_limit :: proc {
	cache_ensure_limit_max_size,
	cache_ensure_limit_to_size,
}

cache_ensure_limit_to_size :: proc(rs: ^Resource_Store, cache: ^CacheLRU, target_size: u64) {
	sync.lock(&cache.lock)
	for cache.cache_current_size_bytes > target_size {
		removed_node := list.pop_back(&cache.linked_list)
		assert(removed_node != nil)
		removed_slot := container_of(removed_node, Resource_Slot, "node")
		err := resource_remove(rs, removed_slot)
		assert(err == .None)
		cache.cache_current_size_bytes -= removed_slot.data_size_bytes
	}
	sync.unlock(&cache.lock)
}

cache_ensure_limit_max_size :: proc(rs: ^Resource_Store, cache: ^CacheLRU) {
	cache_ensure_limit_to_size(rs, cache, cache.cache_max_size_bytes)
}

cache_configure :: proc(rs: ^Resource_Store, cache_id: Rs_Category_Id, max_size_bytes: u64) {
	cache, _ := &rs.categories[cache_id]
	cache.cache_max_size_bytes = max_size_bytes
	cache_ensure_limit(rs, cache)
}
