// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"unicode/utf8"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

const (
	mcpProtocolVersion   = "2025-06-18"
	maxMCPLine           = syncserver.InboxPlaintextMax*6 + 64<<10
	putOnClipboardSchema = `{"type":"object","properties":{"text":{"type":"string"},"title":{"type":"string"}},"required":["text"]}`
)

func runMCP(args []string) error {
	fs := flag.NewFlagSet("yank-send mcp", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	keyFile := fs.String("key-file", "", "file containing the send key")
	headerFile := fs.String("header-file", "", "file containing custom request headers, one Name: value per line")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 {
		return errors.New("usage: yank-send mcp [--key-file path] [--header-file path]")
	}
	headers, err := loadCustomHeaders(*headerFile)
	if err != nil {
		return err
	}
	key, err := loadKey(*keyFile, true)
	if err != nil {
		return err
	}
	defer key.wipe()
	in := bufio.NewReaderSize(os.Stdin, 64<<10)
	for {
		line, err := readMCPLine(in)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		if err := handleMCPLine(key, headers, line); err != nil {
			fmt.Fprintf(os.Stderr, "yank-send: %s\n", err.Error())
		}
	}
}

func readMCPLine(in *bufio.Reader) ([]byte, error) {
	var buf []byte
	for {
		part, err := in.ReadSlice('\n')
		buf = append(buf, part...)
		if len(buf) > maxMCPLine {
			return nil, errors.New("an MCP message is too large")
		}
		if err == nil {
			return buf, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(buf) > 0 {
			return buf, nil
		}
		return nil, err
	}
}

type rpcErrorBody struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func handleMCPLine(key parsedKey, headers []customHeader, line []byte) error {
	trimmed := bytes.TrimSpace(line)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		if len(trimmed) > 0 && trimmed[0] == '[' {
			return writeRPC(nil, nil, &rpcErrorBody{-32600, "invalid request"})
		}
		return writeRPC(nil, nil, &rpcErrorBody{-32700, "parse error"})
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &fields); err != nil {
		return writeRPC(nil, nil, &rpcErrorBody{-32700, "parse error"})
	}
	for name := range fields {
		switch name {
		case "jsonrpc", "method", "params", "id", "result", "error", "_meta":
		default:
			return writeRPC(validOrNull(fields["id"]), nil, &rpcErrorBody{-32600, "invalid request"})
		}
	}
	version, versionOK := rawString(fields["jsonrpc"])
	if !versionOK || version != "2.0" {
		return writeRPC(validOrNull(fields["id"]), nil, &rpcErrorBody{-32600, "invalid request"})
	}
	_, hasMethod := fields["method"]
	_, hasID := fields["id"]
	_, hasResult := fields["result"]
	_, hasError := fields["error"]
	if hasMethod && (hasResult || hasError) {
		return writeRPC(validOrNull(fields["id"]), nil, &rpcErrorBody{-32600, "invalid request"})
	}
	if !hasMethod {
		return nil
	}
	method, methodOK := rawString(fields["method"])
	if !methodOK || method == "" {
		return writeRPC(validOrNull(fields["id"]), nil, &rpcErrorBody{-32600, "invalid request"})
	}
	if !hasID {
		return nil
	}
	if !validRPCID(fields["id"]) {
		return writeRPC(nil, nil, &rpcErrorBody{-32600, "invalid request"})
	}
	return mcpRequest(key, headers, fields["id"], method, fields["params"])
}

func mcpRequest(key parsedKey, headers []customHeader, id json.RawMessage, method string, params json.RawMessage) error {
	switch method {
	case "initialize":
		if !paramsObjectOrEmpty(params) {
			return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
		}
		return writeRPC(id, map[string]any{
			"protocolVersion": mcpProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "yank-send", "version": "1"},
		}, nil)
	case "ping":
		if !paramsObjectOrEmpty(params) {
			return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
		}
		return writeRPC(id, map[string]any{}, nil)
	case "tools/list":
		return mcpToolsList(id, params)
	case "tools/call":
		return mcpToolsCall(key, headers, id, params)
	default:
		return writeRPC(id, nil, &rpcErrorBody{-32601, "method not found"})
	}
}

func mcpToolsList(id, params json.RawMessage) error {
	cursor := ""
	if len(params) != 0 {
		var body struct {
			Cursor string          `json:"cursor"`
			Meta   json.RawMessage `json:"_meta"`
		}
		if !unmarshalExact(params, &body) {
			return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
		}
		cursor = body.Cursor
	}
	tools := []any{}
	if cursor == "" {
		tools = []any{map[string]any{
			"name":        "put_on_clipboard",
			"description": "Put text on this account's clipboard. Nothing is read back.",
			"inputSchema": json.RawMessage(putOnClipboardSchema),
		}}
	}
	return writeRPC(id, map[string]any{"tools": tools}, nil)
}

func mcpToolsCall(key parsedKey, headers []customHeader, id, params json.RawMessage) error {
	var call struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments"`
		Meta      json.RawMessage `json:"_meta"`
	}
	if len(params) == 0 || !unmarshalExact(params, &call) || call.Name == "" {
		return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
	}
	if call.Name != "put_on_clipboard" {
		return writeRPC(id, nil, &rpcErrorBody{-32602, "unknown tool"})
	}
	var args struct {
		Text  string          `json:"text"`
		Title string          `json:"title"`
		Meta  json.RawMessage `json:"_meta"`
	}
	if len(call.Arguments) == 0 || call.Arguments[0] != '{' || !unmarshalExact(call.Arguments, &args) {
		return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
	}
	text := []byte(args.Text)
	defer clear(text)
	if len(text) == 0 || len(text) > syncserver.InboxPlaintextMax || !utf8.Valid(text) ||
		len(args.Title) > syncserver.InboxTitleMax || !utf8.ValidString(args.Title) {
		return writeRPC(id, nil, &rpcErrorBody{-32602, "invalid params"})
	}
	if err := postItem(key, headers, args.Text, args.Title); err != nil {
		return writeRPC(id, toolResult(publicToolError(err), true), nil)
	}
	return writeRPC(id, toolResult("accepted", false), nil)
}

func publicToolError(err error) string {
	switch err.Error() {
	case "the inbox key changed; create a new send key":
		return "inbox-key-changed"
	case "that inbox item already exists":
		return "exists"
	case "the server has no inbox key for this account":
		return "not-found"
	case "the inbox is busy; try again later":
		return "slow-down"
	case "the account is frozen":
		return "frozen"
	case "the item is too large":
		return "too-large"
	case "the account is out of space":
		return "quota-exceeded"
	case "the inbox token was refused":
		return "unauthorized"
	default:
		return "unavailable"
	}
}

func toolResult(text string, failed bool) map[string]any {
	return map[string]any{
		"content": []any{map[string]any{"type": "text", "text": text}},
		"isError": failed,
	}
}

func writeRPC(id json.RawMessage, result any, rpcErr *rpcErrorBody) error {
	if len(id) == 0 {
		id = json.RawMessage("null")
	}
	payload, err := json.Marshal(struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Result  any             `json:"result,omitempty"`
		Error   *rpcErrorBody   `json:"error,omitempty"`
	}{JSONRPC: "2.0", ID: id, Result: result, Error: rpcErr})
	if err != nil {
		return errors.New("could not write an MCP response")
	}
	if _, err := os.Stdout.Write(append(payload, '\n')); err != nil {
		return errors.New("could not write an MCP response")
	}
	return nil
}

func validOrNull(id json.RawMessage) json.RawMessage {
	if validRPCID(id) {
		return id
	}
	return nil
}

func rawString(raw json.RawMessage) (string, bool) {
	if len(raw) == 0 || raw[0] != '"' {
		return "", false
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		return "", false
	}
	return value, true
}

func validRPCID(raw json.RawMessage) bool {
	if len(raw) == 0 {
		return false
	}
	if bytes.Equal(raw, []byte("null")) {
		return true
	}
	switch raw[0] {
	case '"':
		var value string
		return json.Unmarshal(raw, &value) == nil
	case '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9':
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.UseNumber()
		var number json.Number
		if err := dec.Decode(&number); err != nil {
			return false
		}
		return errors.Is(dec.Decode(new(struct{})), io.EOF)
	default:
		return false
	}
}

func paramsObjectOrEmpty(params json.RawMessage) bool {
	if len(params) == 0 {
		return true
	}
	return params[0] == '{' && json.Valid(params)
}

func unmarshalExact(raw json.RawMessage, dest any) bool {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dest); err != nil {
		return false
	}
	return !dec.More()
}
