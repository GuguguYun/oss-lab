// Go SDK (github.com/modelcontextprotocol/go-sdk) stdio client: connect, tools/list, tools/call test_simple_text.
package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	client := mcp.NewClient(&mcp.Implementation{Name: "go-probe", Version: "0"}, nil)
	cmd := exec.Command(os.Args[1], os.Args[2:]...)
	session, err := client.Connect(ctx, &mcp.CommandTransport{Command: cmd}, nil)
	if err != nil {
		fmt.Printf("FAILED: connect: %.160s\n", err.Error())
		return
	}
	defer session.Close()
	tools, err := session.ListTools(ctx, nil)
	if err != nil {
		fmt.Printf("FAILED: tools/list: %.160s\n", err.Error())
		return
	}
	res, err := session.CallTool(ctx, &mcp.CallToolParams{Name: "test_simple_text", Arguments: map[string]any{}})
	if err != nil {
		fmt.Printf("FAILED: tools/call: %.160s\n", err.Error())
		return
	}
	text := ""
	if len(res.Content) > 0 {
		if t, ok := res.Content[0].(*mcp.TextContent); ok {
			text = t.Text
		}
	}
	if len(text) > 30 {
		text = text[:30]
	}
	fmt.Printf("connected, %d tools, test_simple_text -> %q\n", len(tools.Tools), text)
}
