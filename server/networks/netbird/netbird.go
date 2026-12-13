// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// Package netbird connects Yank to a NetBird account using a userspace tunnel.
package netbird

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/koksalmehmet/yank/server/internal/mesh"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/netbirdio/netbird/client/android"
	"github.com/netbirdio/netbird/client/embed"
	"github.com/netbirdio/netbird/client/system"
)

const (
	deviceName = "yank-device"
	peerPort   = "443"
)

var serverLabel = regexp.MustCompile(`^yank-sync-[a-f0-9]{32}$`)

// Node owns one embedded NetBird peer.
type Node struct {
	client   *embed.Client
	hostname string
	server   bool
	close    sync.Once
	closeErr error
}

// Connect signs in if required and starts a userspace NetBird peer. The caller
// should dedicate dir to this peer and close any earlier peer using that dir.
// signIn opens a verification URL for a user or presents it on a headless host.
func Connect(ctx context.Context, dir string, server bool, serverName string, signIn func(string) error) (*Node, error) {
	name := deviceName
	if server {
		if !serverLabel.MatchString(serverName) {
			return nil, errors.New("invalid Yank NetBird server name")
		}
		name = serverName
	}
	if dir == "" {
		return nil, errors.New("NetBird state directory is required")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, fmt.Errorf("create NetBird state directory: %w", err)
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return nil, fmt.Errorf("inspect NetBird state directory: %w", err)
	}
	// Windows reports synthetic Unix bits. Use the current user's application
	// data directory and its inherited Windows ACL there.
	if !info.IsDir() || (runtime.GOOS != "windows" && info.Mode().Perm()&0077 != 0) {
		return nil, errors.New("NetBird state directory must be private")
	}

	configPath := filepath.Join(dir, "config.json")
	// This public SDK facade provisions the standard NetBird identity on disk.
	// The same identity is passed to the browser login and to the tunnel.
	if _, err := android.NewAuth(configPath, "", nil); err != nil {
		return nil, fmt.Errorf("prepare NetBird identity: %w", err)
	}
	key, err := readIdentity(configPath)
	if err != nil {
		return nil, err
	}

	client, err := embed.New(embed.Options{
		DeviceName:            name,
		ConfigPath:            configPath,
		PrivateKey:            key,
		BlockInbound:          !server,
		BlockLANAccess:        true,
		DisableClientRoutes:   true,
		LazyConnectionEnabled: new(false),
		WireguardPort:         new(0),
	})
	if err != nil {
		return nil, fmt.Errorf("prepare NetBird tunnel: %w", err)
	}
	cfg, err := client.GetConfig()
	if err != nil {
		return nil, fmt.Errorf("get NetBird login configuration: %w", err)
	}
	loginCtx, cancel := context.WithCancel(context.WithValue(ctx, system.DeviceNameCtxKey, name))
	defer cancel()
	login := &browserLogin{signIn: signIn, cancel: cancel, result: make(chan error, 1)}
	// Force the device grant so the verification URL works in a browser on a
	// different device, including when a Yank server runs without a desktop.
	android.NewAuthWithConfig(loginCtx, &cfg, configPath).Login(login, login, true)
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case err := <-login.result:
		if err != nil {
			return nil, fmt.Errorf("sign in to NetBird: %w", err)
		}
	}

	if err := client.Start(ctx); err != nil {
		return nil, fmt.Errorf("connect to NetBird: %w", err)
	}
	node := &Node{client: client, server: server}
	status, err := client.Status()
	if err != nil {
		return nil, errors.Join(fmt.Errorf("get NetBird status: %w", err), node.Close())
	}
	node.hostname = canonicalHost(status.LocalPeerState.FQDN)
	if node.hostname == "" || (server && !strings.HasPrefix(node.hostname, name+".")) {
		return nil, errors.Join(errors.New("NetBird did not assign the required peer name"), node.Close())
	}
	return node, nil
}

// readIdentity reads only the key field required by embed.New from the
// standard NetBird profile just created by the SDK.
func readIdentity(path string) (string, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("open NetBird identity: %w", err)
	}
	defer file.Close()
	var fields struct{ PrivateKey string }
	if json.NewDecoder(file).Decode(&fields) != nil || fields.PrivateKey == "" {
		return "", errors.New("read NetBird identity: invalid configuration")
	}
	return fields.PrivateKey, nil
}

type browserLogin struct {
	signIn  func(string) error
	cancel  context.CancelFunc
	result  chan error
	openErr error
}

func (b *browserLogin) OnSuccess() { b.result <- b.openErr }

func (b *browserLogin) OnError(err error) {
	if b.openErr != nil {
		err = b.openErr
	}
	b.result <- err
}
func (b *browserLogin) OnLoginSuccess() {}

func (b *browserLogin) Open(verificationURL, _ string) {
	err := errors.New("a browser sign-in handler is required")
	if b.signIn != nil {
		destination, parseErr := url.Parse(verificationURL)
		if parseErr != nil || destination.Scheme != "https" || destination.Hostname() == "" || destination.User != nil {
			err = errors.New("NetBird returned an invalid browser sign-in URL")
		} else {
			err = b.signIn(verificationURL)
		}
	}
	if err != nil {
		// The SDK reports completion on the same login goroutine.
		b.openErr = err
		b.cancel()
	}
}

// Close disconnects the peer. It may be called multiple times.
func (n *Node) Close() error {
	n.close.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		n.closeErr = n.client.Stop(ctx)
	})
	return n.closeErr
}

// Hostname reports this peer's fully qualified NetBird name.
func (n *Node) Hostname() string { return n.hostname }

// Listen starts a TCP listener accessible only from the overlay. Yank applies
// TLS to accepted connections.
func (n *Node) Listen() (net.Listener, error) {
	if !n.server {
		return nil, errors.New("a Yank NetBird client cannot listen")
	}
	return n.client.ListenTCP(net.JoinHostPort(n.hostname, peerPort))
}

// Discover returns the names of connected Yank servers on this peer's network map.
func (n *Node) Discover(ctx context.Context) ([]string, error) {
	servers, err := n.servers(ctx)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(servers))
	for name := range servers {
		names = append(names, name)
	}
	slices.Sort(names)
	return names, nil
}

// Dial connects only to a Yank server identified by the NetBird network map.
// Dialing its overlay IP avoids a system DNS lookup or an arbitrary TCP target.
func (n *Node) Dial(ctx context.Context, host string) (net.Conn, error) {
	servers, err := n.servers(ctx)
	if err != nil {
		return nil, err
	}
	addr, ok := servers[canonicalHost(host)]
	if !ok {
		return nil, errors.New("Yank server is unavailable on NetBird")
	}
	return n.client.Dial(ctx, "tcp", net.JoinHostPort(addr.String(), peerPort))
}

func (n *Node) servers(ctx context.Context) (map[string]netip.Addr, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	status, err := n.client.Status()
	if err != nil {
		return nil, fmt.Errorf("get NetBird peers: %w", err)
	}
	servers := make(map[string]netip.Addr)
	for _, peer := range status.Peers {
		host := canonicalHost(peer.FQDN)
		label, _, _ := strings.Cut(host, ".")
		if peer.ConnStatus != embed.PeerStatusConnected || !serverLabel.MatchString(label) {
			continue
		}
		addr, err := netip.ParseAddr(peer.IP)
		if err != nil {
			continue
		}
		peerKey, peerName, ok := n.client.IdentityForIP(addr)
		if ok && peer.PubKey == peerKey && canonicalHost(peerName) == host {
			servers[host] = addr
		}
	}
	return servers, nil
}

func canonicalHost(host string) string {
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	label, suffix, found := strings.Cut(host, ".")
	if !found || label == "" || suffix == "" {
		return ""
	}
	return host
}

var Provider = mesh.Network{Name: "netbird", Connect: func(ctx context.Context, dir string, server bool, name string, signIn func(string) error) (mesh.Node, error) {
	node, err := Connect(ctx, dir, server, name, signIn)
	if err != nil {
		return nil, err
	}
	return node, nil
}}
