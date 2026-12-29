package server

// Probe (oss-lab): after a Streamable HTTP session is deleted, does a GET that
// carries the same Mcp-Session-Id receive the status of a task the deleted
// session left running? Default NewStreamableHTTPServer options. Prints
// RESULT lines; never fails on the outcome.

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mark3labs/mcp-go/mcp"
)

func TestProbeTaskStatusReusedSessionID(t *testing.T) {
	cases := []struct {
		name string
		task map[string]any
		// ttlWait, when set, lets the task's TTL expire before the DELETE.
		ttlWait time.Duration
	}{
		{name: "no-ttl", task: map[string]any{}},
		{name: "ttl-expired-while-running", task: map[string]any{"ttl": 200}, ttlWait: 600 * time.Millisecond},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			release := make(chan struct{})
			srv := NewMCPServer("probe", "1.0.0", WithTaskCapabilities(true, true, true))
			// The handler does not watch its context, as blocking work often
			// does not, so it returns only when released.
			srv.AddTool(mcp.NewTool("work", mcp.WithTaskSupport(mcp.TaskSupportOptional)),
				func(ctx context.Context, request mcp.CallToolRequest) (*mcp.CallToolResult, error) {
					<-release
					return mcp.NewToolResultText("done"), nil
				})
			ts := httptest.NewServer(NewStreamableHTTPServer(srv))
			defer ts.Close()
			defer func() {
				select {
				case <-release:
				default:
					close(release)
				}
			}()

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
			msg := func(id int, method string, params any) []byte {
				b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
				return b
			}
			registered := func(sid string) bool {
				_, ok := srv.sessions.Load(sid)
				return ok
			}
			stored := func(taskID string) bool {
				srv.tasksMu.RLock()
				defer srv.tasksMu.RUnlock()
				_, ok := srv.tasks[taskID]
				return ok
			}

			resp, body := post("", msg(1, "initialize", map[string]any{
				"protocolVersion": mcp.ProtocolVersion20251125,
				"capabilities":    map[string]any{},
				"clientInfo":      map[string]any{"name": "probe", "version": "1"},
			}))
			sid := resp.Header.Get(HeaderKeySessionID)
			if sid == "" {
				t.Fatalf("initialize: %d %s", resp.StatusCode, body)
			}
			post(sid, []byte(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
			_, body = post(sid, msg(2, "tools/call", map[string]any{"name": "work", "task": tc.task}))
			var created struct {
				Result struct {
					Task struct {
						TaskID string `json:"taskId"`
					} `json:"task"`
				} `json:"result"`
			}
			for _, line := range strings.Split(string(body), "\n") {
				line = strings.TrimPrefix(line, "data: ")
				if strings.Contains(line, `"result"`) {
					_ = json.Unmarshal([]byte(line), &created)
				}
			}
			taskID := created.Result.Task.TaskID
			if taskID == "" {
				t.Fatalf("tools/call: %s", body)
			}
			if tc.ttlWait > 0 {
				time.Sleep(tc.ttlWait)
			}
			storedAtDelete := stored(taskID)

			req, _ := http.NewRequest(http.MethodDelete, ts.URL, nil)
			req.Header.Set(HeaderKeySessionID, sid)
			req.Header.Set(mcp.HeaderProtocolVersion, mcp.ProtocolVersion20251125)
			dresp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			dresp.Body.Close()
			registeredAfterDelete := registered(sid)

			// A GET that carries the deleted session's ID.
			getCtx, cancelGet := context.WithCancel(context.Background())
			defer cancelGet()
			greq, _ := http.NewRequestWithContext(getCtx, http.MethodGet, ts.URL, nil)
			greq.Header.Set("Accept", "text/event-stream")
			greq.Header.Set(mcp.HeaderProtocolVersion, mcp.ProtocolVersion20251125)
			greq.Header.Set(HeaderKeySessionID, sid)
			gresp, err := http.DefaultClient.Do(greq)
			if err != nil {
				t.Fatal(err)
			}
			defer gresp.Body.Close()
			lines := make(chan string, 64)
			go func() {
				sc := bufio.NewScanner(gresp.Body)
				for sc.Scan() {
					lines <- sc.Text()
				}
				close(lines)
			}()
			deadline := time.Now().Add(2 * time.Second)
			for !registered(sid) && time.Now().Before(deadline) {
				time.Sleep(10 * time.Millisecond)
			}
			registeredByGet := registered(sid)

			close(release)
			got := "none"
			timeout := time.After(2 * time.Second)
		read:
			for {
				select {
				case line, ok := <-lines:
					if !ok {
						break read
					}
					if strings.Contains(line, "notifications/tasks/status") && strings.Contains(line, taskID) {
						got = strings.TrimPrefix(line, "data: ")
						break read
					}
				case <-timeout:
					break read
				}
			}
			t.Logf("RESULT %s task_stored_at_delete=%v delete=%d registered_after_delete=%v get=%d get_registered_same_id=%v old_task_status_on_new_stream=%s",
				tc.name, storedAtDelete, dresp.StatusCode, registeredAfterDelete, gresp.StatusCode, registeredByGet, got)
		})
	}
}
