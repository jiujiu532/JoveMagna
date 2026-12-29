//go:build !windows

package store

import "errors"

func defaultAlgo() string { return "keyfile" }

func dpapiProtect(data []byte) ([]byte, error) {
	return nil, errors.New("dpapi unsupported on non-windows")
}

func dpapiUnprotect(data []byte) ([]byte, error) {
	return nil, errors.New("dpapi unsupported on non-windows")
}
