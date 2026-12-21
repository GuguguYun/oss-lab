package server

// Probe (oss-lab): does MCPServer keep the tasks of sessions that are gone?
// Prints RESULT lines; never fails on the numbers.

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/mark3labs/mcp-go/mcp"
)

func probeTaskServer(payload int) *MCPServer {
	srv := NewMCPServer("probe", "1.0.0", WithTaskCapabilities(true, true, true))
	text := strings.Repeat("x", payload)
	srv.AddTool(mcp.NewTool("work", mcp.WithTaskSupport(mcp.TaskSupportOptional)),
		func(ctx context.Context, request mcp.CallToolRequest) (*mcp.CallToolResult, error) {
			return mcp.NewToolResultText(text), nil
		})
	return srv
}

func probeHeap() (heapMB float64, goroutines int) {
	runtime.GC()
	runtime.GC()
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	return float64(ms.HeapAlloc+ms.StackInuse) / (1 << 20), runtime.NumGoroutine()
}

func probeCounts(srv *MCPServer) (tasks, sessions int) {
	srv.tasksMu.RLock()
	tasks = len(srv.tasks)
	srv.tasksMu.RUnlock()
	srv.sessions.Range(func(_, _ any) bool { sessions++; return true })
	return tasks, sessions
}

func probeMsg(t *testing.T, id int, method string, params any) []byte {
	t.Helper()
	b, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// One session per task, as many clients would: register, run a task-augmented
// tools/call to completion, read its result, unregister.
func probeRunSessions(t *testing.T, srv *MCPServer, from, to int, task map[string]any) {
	t.Helper()
	for i := from; i < to; i++ {
		session := NewInProcessSession(fmt.Sprintf("session-%d", i), nil)
		if err := srv.RegisterSession(context.Background(), session); err != nil {
			t.Fatal(err)
		}
		ctx := srv.WithContext(context.Background(), session)
		resp := srv.HandleMessage(ctx, probeMsg(t, 1, "tools/call", map[string]any{"name": "work", "task": task}))
		r, ok := resp.(mcp.JSONRPCResponse)
		if !ok {
			t.Fatalf("tools/call: %#v", resp)
		}
		raw, _ := json.Marshal(r.Result)
		var created struct {
			Task struct {
				TaskID string `json:"taskId"`
			} `json:"task"`
		}
		if err := json.Unmarshal(raw, &created); err != nil || created.Task.TaskID == "" {
			t.Fatalf("tools/call result: %s", raw)
		}
		res := srv.HandleMessage(ctx, probeMsg(t, 2, "tasks/result", map[string]any{"taskId": created.Task.TaskID}))
		if _, ok := res.(mcp.JSONRPCResponse); !ok {
			t.Fatalf("tasks/result: %#v", res)
		}
		srv.UnregisterSession(context.Background(), session.SessionID())
	}
}

func TestProbeTaskRetentionInProcess(t *testing.T) {
	cases := []struct {
		name string
		task map[string]any
	}{
		{"no-ttl", map[string]any{}},
		{"ttl-10min", map[string]any{"ttl": 600000}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := probeTaskServer(4096)
			heap0, g0 := probeHeap()
			done := 0
			for _, n := range []int{1000, 10000, 50000} {
				probeRunSessions(t, srv, done, n, tc.task)
				done = n
				tasks, sessions := probeCounts(srv)
				heap, g := probeHeap()
				// tasks/list from a brand-new session that owns no task.
				fresh := NewInProcessSession("fresh", nil)
				ctx := srv.WithContext(context.Background(), fresh)
				const reps = 50
				start := time.Now()
				for range reps {
					srv.HandleMessage(ctx, probeMsg(t, 3, "tasks/list", map[string]any{}))
				}
				perList := time.Since(start) / reps
				t.Logf("RESULT inprocess %s sessions_ended=%d live_sessions=%d tasks_kept=%d heap+stack_growth=%.1fMB goroutine_growth=%d tasks/list(empty session)=%v",
					tc.name, n, sessions, tasks, heap-heap0, g-g0, perList)
			}
		})
	}
}

func TestProbeTaskRetentionStreamableHTTP(t *testing.T) {
	srv := probeTaskServer(4096)
	httpSrv := NewStreamableHTTPServer(srv, WithStateful(true))
	ts := httptest.NewServer(httpSrv)
	defer ts.Close()

	post := func(sessionID string, body []byte) (*http.Response, []byte) {
		req, _ := http.NewRequest(http.MethodPost, ts.URL, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		req.Header.Set(mcp.HeaderProtocolVersion, mcp.ProtocolVersion20251125)
		if sessionID != "" {
			req.Header.Set(HeaderKeySessionID, sessionID)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		return resp, b
	}

	heap0, g0 := probeHeap()
	const n = 3000
	for i := 0; i < n; i++ {
		resp, body := post("", probeMsg(t, 1, "initialize", map[string]any{
			"protocolVersion": mcp.ProtocolVersion20251125,
			"capabilities":    map[string]any{},
			"clientInfo":      map[string]any{"name": "probe", "version": "1"},
		}))
		sid := resp.Header.Get(HeaderKeySessionID)
		if sid == "" {
			t.Fatalf("initialize: %d %s", resp.StatusCode, body)
		}
		post(sid, []byte(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
		_, body = post(sid, probeMsg(t, 2, "tools/call", map[string]any{"name": "work", "task": map[string]any{}}))
		var created struct {
			Result struct {
				Task struct {
					TaskID string `json:"taskId"`
				} `json:"task"`
			} `json:"result"`
		}
		// The reply is JSON or an SSE stream (a task status notification
		// can come first); take the message that carries the result.
		for _, line := range strings.Split(string(body), "\n") {
			line = strings.TrimPrefix(line, "data: ")
			if strings.Contains(line, `"result"`) {
				_ = json.Unmarshal([]byte(line), &created)
			}
		}
		if created.Result.Task.TaskID == "" {
			t.Fatalf("tools/call: %s", body)
		}
		_, body = post(sid, probeMsg(t, 3, "tasks/result", map[string]any{"taskId": created.Result.Task.TaskID}))
		if !bytes.Contains(body, []byte("xxxx")) {
			t.Fatalf("tasks/result: %.200s", body)
		}
		req, _ := http.NewRequest(http.MethodDelete, ts.URL, nil)
		req.Header.Set(HeaderKeySessionID, sid)
		req.Header.Set(mcp.HeaderProtocolVersion, mcp.ProtocolVersion20251125)
		dresp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		dresp.Body.Close()
		if dresp.StatusCode != http.StatusOK {
			t.Fatalf("DELETE: %d", dresp.StatusCode)
		}
	}
	http.DefaultClient.CloseIdleConnections()
	tasks, sessions := probeCounts(srv)
	heap, g := probeHeap()
	t.Logf("RESULT streamable-http stateful sessions_deleted=%d live_sessions=%d tasks_kept=%d heap+stack_growth=%.1fMB goroutine_growth=%d",
		n, sessions, tasks, heap-heap0, g-g0)
}
