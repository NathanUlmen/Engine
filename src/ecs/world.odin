package ecs

import "base:runtime"
import "core:mem"

Family_Id :: u64

CHUNK_SIZE_BYTES :: 16384


Component_Id :: union #no_nil {
	typeid,
	u64,
}

Entity_Id :: struct {
	handle: u64,
}

Record :: struct {
	row:          u64,
	using family: ^Family,
}

Component_Column :: struct {
	type:               typeid,
	element_size_bytes: u64,
	chunk_count:        u64,
	chunks:             [dynamic]^Component_Chunk,
}

Component_Chunk :: struct {
	elements: [CHUNK_SIZE_BYTES]u8,
	next:     ^Component_Chunk,
}

Family_Edge :: struct {
	add:    ^Family,
	remove: ^Family,
}

Family :: struct {
	id:         Family_Id,
	type:       [dynamic]Component_Id,
	components: [dynamic]Component_Column,
	edges:      map[Component_Id]Family_Edge,
}

Family_Record :: struct {
	column: u64,
}

ECS_World :: struct {
	entity_index:    map[Entity_Id]Record,
	component_index: map[Component_Id]map[Family_Id]Family_Record,
	family_index:    map[Family_Id]Family,
	allocator:       mem.Allocator,
	counter:         u64,
}

ecs_init :: proc(world: ^ECS_World, allocator: mem.Allocator) {
	world.allocator = allocator
	context.allocator = world.allocator
	world.entity_index = make(map[Entity_Id]Record)
	world.component_index = make(map[Component_Id]map[Family_Id]Family_Record)
	world.family_index = make(map[Family_Id]Family)
}

ecs_destroy :: proc(world: ^ECS_World) {

	// delete(world.entity_index, world.allocator)
	// delete(world.component_index, world.allocator)
	// delete(world.family_index, world.allocator)
}

entity_create :: proc(world: ^ECS_World, components: []Component_Id) -> Entity_Id {
	entity_identifier := world.counter
	world.counter += 1

	id := hash_components(components)
	family, has := &world.family_index[id]
	if !has {
		create_family(family, components, world.allocator)
		world.family_index[id] = family^
	}


	return {entity_identifier}
}

@(private)
hash_components :: proc(components: []Component_Id) -> u64 {
	return 0
}

@(private)
create_family :: proc(family: ^Family, components: []Component_Id, allocator: mem.Allocator) {
	id := hash_components(components)
	types := make([dynamic]Component_Id, len(components), allocator)
	append(&types, ..components)
	components := make([dynamic]Component_Column, len(types), allocator)
	edges := make(map[Component_Id]Family_Edge, allocator)

	family^ = {
		id,
		types,
		components,
		edges,
	}

	//TODO: init columns

}

get :: proc(column: Component_Column, target: Record) -> rawptr {
	row := target.row
	size_bytes := column.element_size_bytes

	chunk_pos := ((row * size_bytes) / column.chunk_count)
	current_pos: u64 = 0
	target_chunk: ^Component_Chunk = column.chunks[chunk_pos]

	//this can be made by store in column...
	elements_per_chunk := CHUNK_SIZE_BYTES / size_bytes
	stored_prev := elements_per_chunk * (column.chunk_count - chunk_pos)
	relative_idx := stored_prev - row
	return &target_chunk.elements[relative_idx]
}


entity_remove :: proc() {

}

//we will have a couple of these ()
entity_add :: proc() {

}

component_get :: proc(world: ^ECS_World, target: Entity_Id, component: Component_Id) -> rawptr {
	return nil
}

component_add :: proc() {

}

world_query :: proc(world: ^ECS_World) {}

@(private)
assert_component_not_redundant :: proc(family: Family, component: Component_Id) {
}


main :: proc() {
	Position :: distinct [3]f32
	Velocity :: distinct [3]f32
	world: ECS_World
	ecs_init(&world, context.allocator)

	entity_handle := entity_create(&world, {typeid_of(Position), typeid_of(Velocity)})

}
