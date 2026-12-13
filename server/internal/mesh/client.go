// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package mesh

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/koksalmehmet/yank/server/internal/syncapp"
	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

func Main(n Network) {
	if len(os.Args) == 2 && os.Args[1] == "sign-in" {
		cfg, err := syncserver.LoadPrivateConfig()
		if err != nil {
			log.Fatal(err)
		}
		link, err := os.ReadFile(filepath.Join(n.dir(cfg), "login"))
		if err != nil {
			log.Fatal("no pending sign-in")
		}
		fmt.Println(string(link))
		return
	}
	if len(os.Args) != 4 || os.Args[1] != "client" {
		syncapp.Main(n)
		return
	}
	Client(n.Start)
}

func (n Network) Start(ctx context.Context, events *json.Encoder, dir, host string) error {
	if !peerName.MatchString(host) {
		return errors.New("not a private peer name")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	node, err := n.Connect(ctx, dir, false, "", func(link string) error {
		return events.Encode(map[string]string{"signIn": link})
	})
	if err != nil {
		return err
	}
	defer node.Close()
	// Roster updates may arrive after the provider declares itself online.
	timeout := time.NewTimer(30 * time.Second)
	defer timeout.Stop()
	for {
		hosts, err := node.Discover(ctx)
		if err != nil {
			return err
		}
		if slices.Contains(hosts, host) && peerName.MatchString(host) {
			return bridge(ctx, events, node, host)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timeout.C:
			return events.Encode(map[string]string{"error": "notFound"})
		case <-time.After(time.Second):
		}
	}
}

// Client speaks only to the owning app over inherited pipes. Closing stdin
// disconnects the peer even when the app quits during browser sign-in.
func Client(run func(context.Context, *json.Encoder, string, string) error) {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() { _, _ = io.Copy(io.Discard, os.Stdin); stop() }()
	events := json.NewEncoder(os.Stdout)
	if err := run(ctx, events, os.Args[2], os.Args[3]); err != nil && ctx.Err() == nil {
		if events.Encode(map[string]string{"error": "connection"}) != nil {
			os.Exit(1)
		}
	}
}

// Private peers use a self-issued certificate. Authenticate the key from the
// invited name, then check expiry, server usage and the full DNS name.
func peerTLS(host string) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS13, ServerName: host,
		InsecureSkipVerify: true, // The key commitment replaces public CA trust, verified below.
		VerifyConnection: func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) != 1 {
				return errors.New("unexpected peer certificate chain")
			}
			leaf := cs.PeerCertificates[0]
			if !strings.HasPrefix(host, label(leaf.RawSubjectPublicKeyInfo)+".") {
				return errors.New("server identity changed")
			}
			roots := x509.NewCertPool()
			roots.AddCert(leaf)
			_, err := leaf.Verify(x509.VerifyOptions{DNSName: host, Roots: roots})
			return err
		}}
}

func CheckServer(ctx context.Context, transport http.RoundTripper, host string) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", "https://"+host+"/v1/info", nil)
	if err != nil {
		return err
	}
	resp, err := transport.RoundTrip(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	var info struct {
		Versions []int
		Features []string
	}
	if resp.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&info) != nil ||
		!slices.Contains(info.Versions, 1) || !slices.Contains(info.Features, "devices") {
		return errors.New("no compatible Yank server at this address")
	}
	return nil
}

// The native transport signs the canonical remote URL. This short-lived local
// endpoint accepts only this app's session and can reach just that one peer.
func bridge(ctx context.Context, events *json.Encoder, node Node, host string) error {
	transport := &http.Transport{
		TLSClientConfig: peerTLS(host), TLSHandshakeTimeout: 15 * time.Second,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if addr != net.JoinHostPort(host, "443") {
				return nil, errors.New("unexpected destination")
			}
			return node.Dial(ctx, host)
		}}
	defer transport.CloseIdleConnections()
	if err := CheckServer(ctx, transport, host); err != nil {
		return err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	cert, err := certificate(key, "127.0.0.1")
	if err != nil {
		return err
	}
	ln, err := tls.Listen("tcp4", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13})
	if err != nil {
		return err
	}
	defer ln.Close()
	token := rand.Text()
	const access = "Yank-Local-Session"
	proxy := httputil.ReverseProxy{
		Transport: transport, ErrorLog: log.New(io.Discard, "", 0),
		Rewrite: func(r *httputil.ProxyRequest) {
			r.Out.URL.Scheme = "https"
			r.Out.URL.Host = host
			r.Out.Host = host
			r.Out.Header.Del(access)
		}}
	server := http.Server{
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: time.Minute, ErrorLog: log.New(io.Discard, "", 0),
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Host != ln.Addr().String() || !strings.HasPrefix(r.URL.Path, "/v1/") || r.URL.IsAbs() ||
				r.Header.Get("Origin") != "" || r.Header.Get("Upgrade") != "" ||
				subtle.ConstantTimeCompare([]byte(r.Header.Get(access)), []byte(token)) != 1 {
				http.NotFound(w, r)
				return
			}
			proxy.ServeHTTP(w, r)
		})}
	stop := context.AfterFunc(ctx, func() { server.Close() })
	defer stop()
	if err := events.Encode(map[string]any{"host": host, "local": ln.Addr().String(), "leaf": cert.Certificate[0], "session": token}); err != nil {
		return err
	}
	return server.Serve(ln)
}
