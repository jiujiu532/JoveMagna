package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"sync"
	"unsafe"

	"jovecomic/internal/mobilecore"
)

var (
	coreMu     sync.Mutex
	coreServer *mobilecore.Server
)

//export JoveCoreStart
func JoveCoreStart(dataDirC *C.char) *C.char {
	dataDir := C.GoString(dataDirC)

	coreMu.Lock()
	defer coreMu.Unlock()

	if coreServer != nil {
		out, _ := json.Marshal(map[string]string{
			"addr":  coreServer.Addr(),
			"token": coreServer.Token(),
		})
		return C.CString(string(out))
	}

	srv, err := mobilecore.StartServer(mobilecore.ServiceOptions{
		DataDir: dataDir,
	})
	if err != nil {
		out, _ := json.Marshal(map[string]string{"error": err.Error()})
		return C.CString(string(out))
	}
	coreServer = srv
	out, _ := json.Marshal(map[string]string{
		"addr":  srv.Addr(),
		"token": srv.Token(),
	})
	return C.CString(string(out))
}

//export JoveCoreStop
func JoveCoreStop() {
	coreMu.Lock()
	srv := coreServer
	coreServer = nil
	coreMu.Unlock()
	if srv != nil {
		srv.Stop()
	}
}

//export JoveCoreAlloc
func JoveCoreAlloc(size C.int) *C.char {
	if size <= 0 {
		return nil
	}
	return (*C.char)(C.malloc(C.size_t(size)))
}

//export JoveCoreFree
func JoveCoreFree(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
