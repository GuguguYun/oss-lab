// Go SDK stdio client: start a port_forward, check it answers, then session.Close() (the SDK's
// own shutdown: close stdin, wait, then signal). usage: client PORT CMD ARGS...
package main

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func main() {
	port, _ := strconv.Atoi(os.Args[1])
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	client := mcp.NewClient(&mcp.Implementation{Name: "go-pf", Version: "0"}, nil)
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: exec.Command(os.Args[2], os.Args[3:]...)}, nil)
	if err != nil {
		fmt.Printf("FAILED: connect: %.140s\n", err.Error())
		return
	}
	out := ""
	res, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "port_forward", Arguments: map[string]any{
		"resourceType": "pod", "resourceName": "web", "localPort": port, "targetPort": 80, "namespace": "default"}})
	if err != nil {
		out = fmt.Sprintf("FAILED: tools/call: %.140s", err.Error())
	} else {
		text := ""
		if len(res.Content) > 0 {
			if t, ok := res.Content[0].(*mcp.TextContent); ok {
				text = t.Text
			}
		}
		reach := "no"
		if r, err := (&http.Client{Timeout: 5 * time.Second}).Get(fmt.Sprintf("http://127.0.0.1:%d/", port)); err == nil {
			if r.StatusCode == 200 {
				reach = "yes"
			}
			r.Body.Close()
		}
		if res.IsError {
			if len(text) > 90 {
				text = text[:90]
			}
			out = "port_forward ERROR: " + text + "; reachable during session: " + reach
		} else {
			out = "port_forward ok; reachable during session: " + reach
		}
	}
	t0 := time.Now()
	session.Close()
	fmt.Printf("%s; close took %d ms\n", out, time.Since(t0).Milliseconds())
}
