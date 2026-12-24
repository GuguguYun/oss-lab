// mcp-go (github.com/mark3labs/mcp-go) stdio client: connect, tools/list, tools/call test_simple_text.
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/mark3labs/mcp-go/client"
	"github.com/mark3labs/mcp-go/mcp"
)

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	c, err := client.NewStdioMCPClient(os.Args[1], nil, os.Args[2:]...)
	if err != nil {
		fmt.Printf("FAILED: start: %.160s\n", err.Error())
		return
	}
	defer c.Close()
	init := mcp.InitializeRequest{}
	init.Params.ProtocolVersion = mcp.LATEST_PROTOCOL_VERSION
	init.Params.ClientInfo = mcp.Implementation{Name: "mcpgo-probe", Version: "0"}
	if _, err := c.Initialize(ctx, init); err != nil {
		fmt.Printf("FAILED: initialize: %.160s\n", err.Error())
		return
	}
	tools, err := c.ListTools(ctx, mcp.ListToolsRequest{})
	if err != nil {
		fmt.Printf("FAILED: tools/list: %.160s\n", err.Error())
		return
	}
	req := mcp.CallToolRequest{}
	req.Params.Name = "test_simple_text"
	res, err := c.CallTool(ctx, req)
	if err != nil {
		fmt.Printf("FAILED: tools/call: %.160s\n", err.Error())
		return
	}
	text := ""
	if len(res.Content) > 0 {
		if t, ok := res.Content[0].(mcp.TextContent); ok {
			text = t.Text
		}
	}
	if len(text) > 30 {
		text = text[:30]
	}
	fmt.Printf("connected, %d tools, test_simple_text -> %q\n", len(tools.Tools), text)
}
