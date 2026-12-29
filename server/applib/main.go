package main

// #include <stdlib.h>
import "C"

import (
	"runtime"
	"runtime/debug"
	"sync/atomic"
	"unsafe"
)

var active atomic.Int32

func init() {
	// Trade time for memory on the few feeds that would need more.
	debug.SetMemoryLimit(256 << 20)
}

//export easypodcast_call
func easypodcast_call(method, request *C.char) *C.char {
	active.Add(1)
	reply := (*C.char)(C.CBytes(append(app.call(C.GoString(method), C.GoString(request)), 0)))
	if active.Add(-1) == 0 {
		releaseMemory()
	}
	return reply
}

// The runtime alone would hold the memory of a refresh for minutes.
func releaseMemory() {
	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)
	if mem.HeapSys-mem.HeapReleased > 32<<20 {
		// The JSON encoder's pooled buffer survives one collection.
		runtime.GC()
		debug.FreeOSMemory()
	}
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
