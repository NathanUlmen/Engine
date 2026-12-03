package app

import "core:fmt"
import "core:log"
import "core:os"
import "core:thread"
import "core:time"
import gl "vendor:OpenGL"
import sdl "vendor:sdl3"
import "../dispatcher"

/*
*/
Application :: struct {
	#subtype input: Input_State,
	graphics:       Graphics,
	dispatcher:     ^dispatcher.Dispatcher,
}


Game :: struct($T: typeid) {
	ctx: T,
	game_ctx_init:  proc(game_context: T) -> bool,
	game_ctx_destroy: proc(game_context: T),
	update:       proc(app: ^Application, deltaT: f32, game_context: ^T) -> (ok: bool),
}

/*

*/
application_init :: proc(app: ^Application) {
	app.dispatcher = dispatcher.default_dispatcher()

	if !sdl.Init({.VIDEO}) {
		log.error("Failed to init video using sdl. ", sdl.GetError())
	}

	flags := sdl.WindowFlags{.OPENGL}
	app.graphics.window = sdl.CreateWindow("PLACE HOLDER", 960, 960, flags)
	if app.graphics.window == nil {
		log.error("Failed to create Window", sdl.GetError())
	}

	app.graphics.gl_context = sdl.GL_CreateContext(app.graphics.window)

	gl.load_up_to(4, 3, sdl.gl_set_proc_address)

}

/*
Posts a task to the application dispatcher, which is processed at the beginning of every frame.
*/
application_post_task :: proc(app: ^Application, task: thread.Task) {
	app.dispatcher->post(task)
}

/*

*/
loop :: proc(app: ^Application, game: ^Game($T)) {
	if game.game_ctx_init != nil {
		ok := game.game_ctx_init(game.ctx)
		fmt.assertf(ok, "Failed to create")
	}

	fps_accumulator: f32 = 0.0
	frame_counter := 0
	current := time.tick_now()
	for {
		app.dispatcher->process()
		//calculate our delta time
		now := time.tick_now()
		duration := time.tick_diff(current, now)
		current = now
		app.graphics.deltaT = f32(time.duration_seconds(duration))

		//update fps - this approach is gremlin but is good enough for now
		fps_accumulator += app.graphics.deltaT
		frame_counter += 1
		if fps_accumulator >= 1.0 {
			app.graphics.fps = f32(frame_counter)
			frame_counter = 0
			fps_accumulator = 0
		}

		//update state of our just pressed keys to held.
		input_state_update(&app.input)

		//update mouse position
		_ = sdl.GetMouseState(&app.input.mouse_pos[0], &app.input.mouse_pos[1])

		//poll events
		event: sdl.Event
		for sdl.PollEvent(&event) {
			#partial switch event.type {
			case .KEY_DOWN:
				{
					if !event.key.repeat {
						app.input.keys[Input_Code(event.key.scancode)] = .JUST_PRESSED
					}
				}
			case .KEY_UP:
				{
					app.input.keys[Input_Code(event.key.scancode)] = .NONE
				}
			case .MOUSE_BUTTON_DOWN:
				app.input.keys[Input_Code(-i32(event.button.button))] = .JUST_PRESSED
			case .MOUSE_BUTTON_UP:
				app.input.keys[Input_Code(-i32(event.button.button))] = .NONE
			case .WINDOW_HIDDEN:
				{
					//TODO: post event to user code.
				}
			case .WINDOW_RESIZED:
				{
					//TODO: post event to user code.
				}

			case .QUIT:
				os.exit(0)
			//post to engine to shutdown.
			}
		}

		//user code update, exit if error
		if !game.update(app, app.graphics.deltaT, &game.ctx) do return

		sdl.GL_SwapWindow(app.graphics.window)

	}
}


//-- input handling stuff


