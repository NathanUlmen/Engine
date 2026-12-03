package app

import sdl "vendor:sdl3"
import vk "vendor:vulkan"

Graphics :: struct {
	fps:        f32,
	deltaT:     f32, //in seconds
	window:     ^sdl.Window,
	gl_context: sdl.GLContext,
}

Graphics_Config :: struct {
	width:  int,
	height: int,
	name:   string,
}

graphics_init :: proc(graphics: ^Graphics, config: Graphics_Config) {
	get_instance_proc_addr := sdl.Vulkan_GetVkGetInstanceProcAddr()
	vk.load_proc_addresses_global(rawptr(get_instance_proc_addr))


}

graphics_destroy :: proc() {

}

