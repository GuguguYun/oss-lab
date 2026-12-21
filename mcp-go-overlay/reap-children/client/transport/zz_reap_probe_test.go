package transport

// Probe (oss-lab): after the tests that spawn a child with the test context
// have run, how many os/exec watchCtx goroutines and zombie children remain?
// Runs last in each -count iteration (file sorts last); prints RESULT lines.

import (
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestZZProbeLeakedChildren(t *testing.T) {
	time.Sleep(300 * time.Millisecond)
	buf := make([]byte, 64<<20)
	n := runtime.Stack(buf, true)
	watch := strings.Count(string(buf[:n]), "os/exec.(*Cmd).watchCtx")

	zombies := 0
	me := strconv.Itoa(os.Getpid())
	stats, _ := filepath.Glob("/proc/[0-9]*/stat")
	for _, p := range stats {
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		s := string(b)
		i := strings.LastIndexByte(s, ')')
		if i < 0 {
			continue
		}
		f := strings.Fields(s[i+1:])
		if len(f) >= 2 && f[0] == "Z" && f[1] == me {
			zombies++
		}
	}
	t.Logf("RESULT watchCtx_goroutines=%d zombie_children=%d goroutines=%d", watch, zombies, runtime.NumGoroutine())
}
