// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package yanknet

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/koksalmehmet/yank/server/networks/cloudflare"
	"github.com/koksalmehmet/yank/server/networks/netbird"
	"github.com/koksalmehmet/yank/server/networks/tailscale"
	_ "golang.org/x/mobile/bind"
)

type Listener interface{ OnEvent(message string) }
type Connection struct{ cancel context.CancelFunc }

func (c *Connection) Close() { c.cancel() }

type writer struct{ listener Listener }

func (w writer) Write(b []byte) (int, error) { w.listener.OnEvent(string(b)); return len(b), nil }

func Connect(provider, dir, host, clientID string, listener Listener) *Connection {
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		defer cancel()
		events := json.NewEncoder(writer{listener})
		var err error
		switch provider {
		case "netbird":
			err = netbird.Provider.Start(ctx, events, dir, host)
		case "tailscale":
			err = tailscale.Provider.Start(ctx, events, dir, host)
		case "cloudflare":
			err = cloudflare.Start(ctx, events, clientID, host)
		default:
			err = errors.New("unknown network")
		}
		if err != nil && ctx.Err() == nil {
			listener.OnEvent(`{"error":"connection"}`)
		}
	}()
	return &Connection{cancel}
}
