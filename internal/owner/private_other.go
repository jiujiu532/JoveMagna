//go:build !windows

package owner

import "os"

func createPrivateTemp(dir string) (*os.File, error) {
	// CreateTemp 以 0600 独占创建文件，不修改已有数据目录的权限。
	return os.CreateTemp(dir, ".owner-*.tmp")
}
