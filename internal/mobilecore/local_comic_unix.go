//go:build unix

package mobilecore

import (
	"os"
	"syscall"
)

func singleComicLink(_ *os.File, info os.FileInfo) bool {
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Nlink == 1
}
