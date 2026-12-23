package host

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// swapDir has a program in place and a new one beside it.
func swapDir(t *testing.T) (src, dst, keep string) {
	t.Helper()
	dir := t.TempDir()
	src, dst, keep = filepath.Join(dir, "agent.new"), filepath.Join(dir, "agent"), filepath.Join(dir, "agent.old")
	for name, content := range map[string]string{src: "new", dst: "old"} {
		if err := os.WriteFile(name, []byte(content), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	return src, dst, keep
}

func content(name string) string {
	b, err := os.ReadFile(name) //nolint:gosec // test files
	if err != nil {
		return ""
	}
	return string(b)
}

// TestSwapExecutableNeverLeavesNothing: at every step the program's name
// holds the old program or the new one, with and without hard links.
func TestSwapExecutableNeverLeavesNothing(t *testing.T) {
	for name, link := range map[string]func(string, string) error{
		"hard link": os.Link,
		"copy":      func(string, string) error { return errors.New("no hard links here") },
	} {
		t.Run(name, func(t *testing.T) {
			defer func(was func(string, string) error) { linkFile = was }(linkFile)
			linkFile = link
			src, dst, keep := swapDir(t)
			if err := os.WriteFile(keep, []byte("older"), 0o700); err != nil { //nolint:gosec // a test file
				t.Fatal(err)
			}
			var steps []string
			err := SwapExecutable(src, dst, keep, func(step string) {
				steps = append(steps, step)
				want := map[string]string{SwapKept: "old", SwapReplaced: "new"}[step]
				if content(dst) != want || content(keep) != "old" {
					t.Errorf("after %s: dst %q, keep %q", step, content(dst), content(keep))
				}
			})
			if err != nil || len(steps) != 2 || content(dst) != "new" || content(keep) != "old" {
				t.Fatalf("%v %v: dst %q, keep %q", err, steps, content(dst), content(keep))
			}
		})
	}
}

func TestSwapExecutableFails(t *testing.T) {
	src, dst, keep := swapDir(t)
	if err := os.Remove(src); err != nil {
		t.Fatal(err)
	}
	if err := SwapExecutable(src, dst, keep, nil); err == nil || content(dst) != "old" || content(keep) != "" {
		t.Errorf("a missing new program: %v, dst %q, keep %q", err, content(dst), content(keep))
	}
	if err := os.Remove(dst); err != nil {
		t.Fatal(err)
	}
	if err := SwapExecutable(src, dst, keep, nil); err == nil {
		t.Error("swapped where nothing was")
	}
}

// swapHelperEnv makes the test binary wait, as a running agent.
const swapHelperEnv = "EASYRMM_TEST_SWAP_HELPER"

func TestSwapHelper(t *testing.T) {
	if os.Getenv(swapHelperEnv) != "" {
		time.Sleep(time.Minute)
	}
}

// TestSwapExecutableWhileItRuns: the program that runs is replaced, as an
// update does, and replaced again, as its undoing does. Windows refuses to
// delete or overwrite a running program's only name; this is what proves it
// allows the swap.
func TestSwapExecutableWhileItRuns(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(self) //nolint:gosec // the test binary
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	exe := filepath.Join(dir, "agent.exe")
	newer := append(append([]byte{}, b...), "a newer build"...)
	write := func(name string, content []byte) {
		if err := os.WriteFile(name, content, 0o700); err != nil { //nolint:gosec // a test executable
			t.Fatal(err)
		}
	}
	run := func() {
		cmd := exec.Command(exe, "-test.run=^TestSwapHelper$") //nolint:gosec,noctx // a copy of the test binary
		cmd.Env = append(os.Environ(), swapHelperEnv+"=1")
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		})
	}
	write(exe, b)
	run()
	write(exe+".new", newer)
	if err := SwapExecutable(exe+".new", exe, exe+".old", nil); err != nil {
		t.Fatalf("replacing the running program: %v", err)
	}
	if content(exe) != string(newer) || content(exe+".old") != string(b) {
		t.Fatal("not swapped")
	}
	run()
	if err := SwapExecutable(exe+".old", exe, exe+".failed", nil); err != nil {
		t.Fatalf("putting the previous program back over the running one: %v", err)
	}
	if content(exe) != string(b) || content(exe+".failed") != string(newer) {
		t.Fatal("not put back")
	}
	run()

	// A repair or an install puts a program over one that runs, too.
	write(exe+".src", newer)
	if _, err := InstallExecutable(exe+".src", exe); err != nil || content(exe) != string(newer) {
		t.Fatalf("installing over the running program: %v", err)
	}
}
