// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"

	"github.com/koksalmehmet/yank/server/internal/mesh"
	"github.com/koksalmehmet/yank/server/internal/syncapp"
	"github.com/koksalmehmet/yank/server/internal/syncserver"
	"github.com/koksalmehmet/yank/server/networks/cloudflare"
)

// These public application identifiers are deliberately separate. Devices
// discover servers read-only. Only the server can request a connector.
var clientID, operatorID string

type tunnel struct{}

func (tunnel) Provider() string { return "cloudflare" }

func main() {
	if len(os.Args) == 4 && os.Args[1] == "client" {
		mesh.Client(func(ctx context.Context, events *json.Encoder, dir, host string) error {
			return cloudflare.Start(ctx, events, clientID, host)
		})
		return
	}
	if len(os.Args) == 2 && os.Args[1] == "sign-in" {
		cfg, err := syncserver.LoadPrivateConfig()
		if err != nil {
			log.Fatal(err)
		}
		link, err := os.ReadFile(filepath.Join(cfg.DataDir, "cloudflare", "login"))
		if err != nil {
			log.Fatal("no pending sign-in")
		}
		fmt.Println(string(link))
		return
	}
	syncapp.Main(tunnel{})
}
func (tunnel) Address(cfg syncserver.Config) (string, error) {
	host, err := os.ReadFile(filepath.Join(cfg.DataDir, "cloudflare", "hostname"))
	if err != nil {
		return "", errors.New("connect the Cloudflare Tunnel first")
	}
	return "https://" + string(host), nil
}
func (tunnel) Open(ctx context.Context, cfg syncserver.Config) (net.Listener, string, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, "", err
	}
	// Reserve the exact origin before the connector can forward any traffic.
	ln, err := net.Listen("tcp4", "127.0.0.1:8080")
	if err != nil {
		return nil, "", err
	}
	dir := filepath.Join(cfg.DataDir, "cloudflare")
	login := filepath.Join(dir, "login")
	ready := make(chan string, 1)
	failed := make(chan error, 1)
	go func() {
		err := cloudflare.RunTunnel(ctx, cfg.DataDir, operatorID, filepath.Join(filepath.Dir(exe), "cloudflared"), func(link string) error {
			if err := os.WriteFile(login, []byte(link), 0600); err != nil {
				return err
			}
			log.Print("Complete Cloudflare login using the sign-in command.")
			return nil
		}, func(host string) error {
			if err := os.WriteFile(filepath.Join(dir, "hostname"), []byte(host), 0600); err != nil {
				return err
			}
			ready <- host
			return nil
		})
		failed <- err
		ln.Close()
	}()
	defer func() {
		if err := os.Remove(login); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Print("could not clear Cloudflare sign-in")
		}
	}()
	select {
	case host := <-ready:
		return ln, "https://" + host, nil
	case err := <-failed:
		return nil, "", err
	case <-ctx.Done():
		ln.Close()
		return nil, "", ctx.Err()
	}
}
