// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// Run the same handlers and disk format on a single SQLite-backed Durable Object.
package main

import (
	"bytes"

	"encoding/json"
	"net"
	"net/http"
	"syscall/js"
	"time"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

type response struct {
	bytes.Buffer
	header http.Header
	status int
}

func (r *response) Header() http.Header    { return r.header }
func (r *response) WriteHeader(status int) { r.status = status }

const megabyte = 1 << 20

func main() {
	cfg, err := syncserver.LoadPrivateConfig()
	if err != nil {
		panic(err)
	}
	cfg.DataDir = "/yank"
	cfg.MaxWaitSeconds = 25
	cfg.MaxFileBytes = 2 * megabyte
	cfg.AccountQuotaBytes = 8 * megabyte
	cfg.MaxPageSize = 4
	cfg.PairingBytes = megabyte
	server, err := syncserver.New(cfg, nil)
	if err != nil {
		panic(err)
	}
	var nextSweep time.Time
	handle := func(args []js.Value) js.Value {
		if time.Now().After(nextSweep) {
			server.Maintain()
			nextSweep = time.Now().Add(time.Minute)
		}
		payload := make([]byte, args[4].Length())
		js.CopyBytesToGo(payload, args[4])
		request, err := http.NewRequest(args[0].String(), args[1].String(), bytes.NewReader(payload))
		if err != nil {
			return js.Null()
		}
		request.RequestURI = request.URL.RequestURI()
		request.RemoteAddr = net.JoinHostPort(args[2].String(), "0")
		var headers map[string]string
		if json.Unmarshal([]byte(args[3].String()), &headers) != nil {
			return js.Null()
		}
		for key, value := range headers {
			request.Header.Set(key, value)
		}
		res := &response{header: http.Header{}, status: 200}
		server.ServeHTTP(res, request)
		body := js.Global().Get("Uint8Array").New(res.Len())
		js.CopyBytesToJS(body, res.Bytes())
		h := js.Global().Get("Headers").New()
		for name, values := range res.header {
			for _, value := range values {
				h.Call("append", name, value)
			}
		}
		return js.ValueOf([]interface{}{res.status, h, body})
	}
	// A long poll must yield to the next device's write. The Go handler
	// waits on the account change channel or the advertised timeout.
	serve := js.FuncOf(func(_ js.Value, args []js.Value) interface{} {
		go func() { args[5].Invoke(handle(args)) }()
		return nil
	})
	js.Global().Set("yankServe", serve)
	select {}
}
