//go:build !unix

package officepayload

// freeSpace is unknown off Unix; the cache cap still holds.
func freeSpace(string) (int64, bool) { return 0, false }
