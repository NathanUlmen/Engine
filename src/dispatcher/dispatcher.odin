package dispatcher

import "core:container/queue"
import "core:sync"
import "core:thread"

Dispatcher :: struct {
	lock:    sync.Mutex,
	queue:   queue.Queue(thread.Task),
	post:    proc(self: ^Dispatcher, task: thread.Task),
	process: proc(self: ^Dispatcher),
}

default_dispatcher :: proc() -> ^Dispatcher {
	dis := new(Dispatcher)
	dis^ = {
		lock    = {},
		post    = post_task,
		process = process_tasks,
	}
	queue.init(&dis.queue)
	return dis
}

post_task :: proc(dis: ^Dispatcher, callback: thread.Task) {
	sync.lock(&dis.lock)
	queue.push_back(&dis.queue, callback)
	sync.unlock(&dis.lock)
}

process_tasks :: proc(dis: ^Dispatcher) {
	sync.lock(&dis.lock)
	for queue.len(dis.queue) > 0 {
		task := queue.pop_front(&dis.queue)
		task.procedure(task)
	}
	sync.unlock(&dis.lock)
}
