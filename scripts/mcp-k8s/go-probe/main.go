// Go SDK (github.com/modelcontextprotocol/go-sdk) client against an HTTP MCP server
// (Streamable HTTP at .../mcp, SSE at .../sse). usage: client URL ROUNDS -> one JSON line.
// Each round sends tools/list, prompts/list, resources/list, 2x resources/read, 2x tools/call ping,
// tools/list at once.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func main() {
	url := os.Args[1]
	rounds, _ := strconv.Atoi(os.Args[2])
	var mu sync.Mutex
	ok, failed := map[string]int{}, map[string]int{}
	var samples []string
	record := func(name string, err error) {
		mu.Lock()
		defer mu.Unlock()
		if err == nil {
			ok[name]++
			return
		}
		failed[name]++
		if len(samples) < 3 {
			s := err.Error()
			if len(s) > 110 {
				s = s[:110]
			}
			samples = append(samples, s)
		}
	}
	out := func() {
		sum := func(m map[string]int) (n int) {
			for _, v := range m {
				n += v
			}
			return
		}
		b, _ := json.Marshal(map[string]any{"ok": sum(ok), "failed": sum(failed), "failedBy": failed, "samples": samples})
		fmt.Println(string(b))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 240*time.Second)
	defer cancel()
	var transport mcp.Transport = &mcp.StreamableClientTransport{Endpoint: url}
	if strings.HasSuffix(url, "/sse") {
		transport = &mcp.SSEClientTransport{Endpoint: url}
	}
	client := mcp.NewClient(&mcp.Implementation{Name: "go-probe", Version: "0"}, nil)
	cctx, ccancel := context.WithTimeout(ctx, 10*time.Second)
	session, err := client.Connect(cctx, transport, nil)
	ccancel()
	if err != nil {
		record("connect", err)
		out()
		return
	}
	defer session.Close()
	call := func(name string, f func(context.Context) error) func() {
		return func() {
			rctx, rcancel := context.WithTimeout(ctx, 15*time.Second)
			defer rcancel()
			record(name, f(rctx))
		}
	}
	for r := 0; r < rounds; r++ {
		reqs := []func(){
			call("tools/list", func(c context.Context) error { _, err := session.ListTools(c, nil); return err }),
			call("prompts/list", func(c context.Context) error { _, err := session.ListPrompts(c, nil); return err }),
			call("resources/list", func(c context.Context) error { _, err := session.ListResources(c, nil); return err }),
			call("resources/read", func(c context.Context) error {
				_, err := session.ReadResource(c, &mcp.ReadResourceParams{URI: "k8s://default/pods"})
				return err
			}),
			call("resources/read", func(c context.Context) error {
				_, err := session.ReadResource(c, &mcp.ReadResourceParams{URI: "k8s://namespaces"})
				return err
			}),
			call("tools/call ping", func(c context.Context) error {
				_, err := session.CallTool(c, &mcp.CallToolParams{Name: "ping", Arguments: map[string]any{}})
				return err
			}),
			call("tools/call ping", func(c context.Context) error {
				_, err := session.CallTool(c, &mcp.CallToolParams{Name: "ping", Arguments: map[string]any{}})
				return err
			}),
			call("tools/list", func(c context.Context) error { _, err := session.ListTools(c, nil); return err }),
		}
		var wg sync.WaitGroup
		for _, f := range reqs {
			wg.Add(1)
			go func(f func()) { defer wg.Done(); f() }(f)
		}
		wg.Wait()
	}
	out()
}
