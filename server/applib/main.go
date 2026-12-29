package main

// #include <stdlib.h>
import "C"

import (
	"runtime"
	"runtime/debug"
	"unsafe"
)

//export easypodcast_call
func easypodcast_call(method, request *C.char) *C.char {
	reply, large := app.call(C.GoString(method), C.GoString(request))
	data := (*C.char)(C.CBytes(append(reply, 0)))
	if large {
		// The JSON encoder's pooled buffer survives one collection.
		runtime.GC()
		debug.FreeOSMemory()
	}
	return data
}

//export easypodcast_free
func easypodcast_free(reply *C.char) {
	C.free(unsafe.Pointer(reply))
}

//export easypodcast_cancel
func easypodcast_cancel() {
	app.cancel()
}

func main() {}
