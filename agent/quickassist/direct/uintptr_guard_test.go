package direct

import (
	"os"
	"strings"
	"testing"
)

// The Windows COM helper passes the addresses of its callers' variables as
// numbers. Without //go:uintptrescapes on it, such a variable can stay on a
// goroutine stack that the runtime moves before the system call runs, and the
// callee then writes where the variable no longer is: a crash or a nil result
// that appears now and then (it was seen on the test computer as an access
// violation in the first picture). The mistake cannot be seen in a short
// test, so the rule is held here, on every system the tests run on.
func TestComHelperKeepsItsArgumentsOnTheHeap(t *testing.T) {
	src, err := os.ReadFile("dxgi_windows.go")
	if err != nil {
		t.Fatal(err)
	}
	text := string(src)
	i := strings.Index(text, "\nfunc call(")
	if i < 0 {
		t.Fatal("the COM helper is not where this test looks for it")
	}
	before := strings.TrimRight(text[:i], "\n")
	if !strings.HasSuffix(before, "//go:uintptrescapes") {
		t.Fatal("func call in dxgi_windows.go must carry //go:uintptrescapes: its arguments are addresses of local variables")
	}
}
