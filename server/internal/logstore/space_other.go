//go:build !unix

package logstore

import "errors"

func statfs(string) (Space, error) {
	return Space{}, errors.New("logstore: the free space of the logs disk is read on Linux only")
}
