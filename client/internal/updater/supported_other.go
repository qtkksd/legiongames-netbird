//go:build !windows && !darwin && !linux

package updater

func isAutoUpdateSupported() bool {
	return false
}
