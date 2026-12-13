// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package tailscale

import (
	"context"
	"errors"
	"net"
	"strings"
	"time"

	"github.com/koksalmehmet/yank/server/internal/mesh"
	"tailscale.com/tsnet"
)

var Provider = mesh.Network{Name: "tailscale", Connect: connect}

type node struct {
	server *tsnet.Server
	host   string
}

func discard(string, ...any) {}
func connect(ctx context.Context, dir string, server bool, serverName string, signIn func(string) error) (mesh.Node, error) {
	name := "yank-device"
	if server {
		name = serverName
	}
	s := &tsnet.Server{Dir: dir, Hostname: name, Logf: discard, UserLogf: discard}
	ready := false
	defer func() {
		if !ready {
			s.Close()
		}
	}()
	lc, err := s.LocalClient()
	if err != nil {
		return nil, err
	}
	// The status API provides a structured login URL. Never scrape or forward provider logs.
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	var previous string
	for {
		status, err := lc.Status(ctx)
		if err != nil {
			return nil, err
		}
		if status.BackendState == "Running" && status.Self != nil && len(status.TailscaleIPs) > 0 {
			ready = true
			return &node{server: s, host: status.Self.DNSName}, nil
		}
		if status.AuthURL != "" && status.AuthURL != previous {
			if err := signIn(status.AuthURL); err != nil {
				return nil, err
			}
			previous = status.AuthURL
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-tick.C:
		}
	}
}

func (n *node) Hostname() string              { return n.host }
func (n *node) Close() error                  { return n.server.Close() }
func (n *node) Listen() (net.Listener, error) { return n.server.Listen("tcp", ":443") }

func (n *node) peers(ctx context.Context) (map[string]string, error) {
	lc, err := n.server.LocalClient()
	if err != nil {
		return nil, err
	}
	st, err := lc.Status(ctx)
	if err != nil {
		return nil, err
	}
	peers := make(map[string]string)
	for _, p := range st.Peer {
		if p == nil || st.Self == nil || p.UserID == 0 || p.UserID != st.Self.UserID || len(p.TailscaleIPs) == 0 {
			continue
		}
		host := strings.ToLower(strings.TrimSuffix(p.DNSName, "."))
		if strings.HasPrefix(host, "yank-sync-") {
			peers[host] = p.TailscaleIPs[0].String()
		}
	}
	return peers, nil
}

func (n *node) Discover(ctx context.Context) ([]string, error) {
	peers, err := n.peers(ctx)
	if err != nil {
		return nil, err
	}
	var hosts []string
	for host := range peers {
		hosts = append(hosts, host)
	}
	return hosts, nil
}
func (n *node) Dial(ctx context.Context, host string) (net.Conn, error) {
	peers, err := n.peers(ctx)
	if err != nil {
		return nil, err
	}
	ip, ok := peers[host]
	if !ok {
		return nil, errors.New("server is not on this Tailscale account")
	}
	return n.server.Dial(ctx, "tcp", net.JoinHostPort(ip, "443"))
}
