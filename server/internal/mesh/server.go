// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// Package mesh connects Yank's existing HTTPS service to an embedded private network.
package mesh

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

type Node interface {
	Close() error
	Listen() (net.Listener, error)
	Hostname() string
	Discover(context.Context) ([]string, error)
	Dial(context.Context, string) (net.Conn, error)
}

type Network struct {
	Name    string
	Connect func(ctx context.Context, dir string, server bool, serverName string, signIn func(string) error) (Node, error)
}

const prefix = "yank-sync-"

var peerName = regexp.MustCompile(`^yank-sync-[a-f0-9]{32}(\.[a-z0-9][a-z0-9-]{0,62})+$`)

func (n Network) Provider() string { return n.Name }

func (n Network) dir(cfg syncserver.Config) string {
	return filepath.Join(cfg.DataDir, "network", n.Name)
}

func (n Network) Address(cfg syncserver.Config) (string, error) {
	host, err := os.ReadFile(filepath.Join(n.dir(cfg), "hostname"))
	if err != nil || !peerName.Match(host) {
		return "", errors.New("start the private server and finish signing in first")
	}
	return "https://" + string(host), nil
}

// The fingerprint travels inside the existing invite, pairing link and recovery
// address. A replacement peer cannot silently take over a previously paired name.
func label(publicKey []byte) string {
	digest := sha256.Sum256(publicKey)
	return prefix + hex.EncodeToString(digest[:16])
}

func identity(dir string) (*ecdsa.PrivateKey, error) {
	path := filepath.Join(dir, "identity")
	data, err := os.ReadFile(path)
	if err == nil {
		return x509.ParseECPrivateKey(data)
	}
	if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	data, err = x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return nil, err
	}
	_, err = f.Write(data)
	return key, errors.Join(err, f.Close())
}

func certificate(key *ecdsa.PrivateKey, host string) (tls.Certificate, error) {
	now := time.Now()
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, err
	}
	leaf := &x509.Certificate{
		SerialNumber: serial, NotBefore: now.Add(-time.Hour), NotAfter: now.AddDate(1, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	if ip := net.ParseIP(host); ip != nil {
		leaf.IPAddresses = []net.IP{ip}
	} else {
		leaf.DNSNames = []string{host}
	}
	der, err := x509.CreateCertificate(rand.Reader, leaf, leaf, &key.PublicKey, key)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, err
}

type listener struct {
	net.Listener
	node Node
	once sync.Once
}

func (l *listener) Close() error {
	var err error
	l.once.Do(func() { err = errors.Join(l.Listener.Close(), l.node.Close()) })
	return err
}

func (n Network) Open(ctx context.Context, cfg syncserver.Config) (net.Listener, string, error) {
	dir := n.dir(cfg)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, "", err
	}
	key, err := identity(dir)
	if err != nil {
		return nil, "", errors.New("cannot prepare the server identity")
	}
	pk, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		return nil, "", err
	}
	name := label(pk)
	node, err := n.Connect(ctx, dir, true, name, func(link string) error {
		// Only a person with access to the server's data directory can retrieve the login link.
		if err := os.WriteFile(filepath.Join(dir, "login"), []byte(link), 0600); err != nil {
			return err
		}
		_, err := fmt.Fprintln(os.Stderr, "Sign in with", n.Name, "using the link from the sign-in command.")
		return err
	})
	if removeErr := os.Remove(filepath.Join(dir, "login")); removeErr != nil && !errors.Is(removeErr, os.ErrNotExist) {
		if node != nil {
			node.Close()
		}
		return nil, "", removeErr
	}
	if err != nil {
		return nil, "", errors.New("could not join the private network")
	}
	host := strings.ToLower(strings.TrimSuffix(node.Hostname(), "."))
	if !peerName.MatchString(host) || !strings.HasPrefix(host, name+".") {
		node.Close()
		return nil, "", errors.New("the network did not assign this server its expected DNS name")
	}
	ln, err := node.Listen()
	if err != nil {
		node.Close()
		return nil, "", errors.New("cannot listen on the private network")
	}
	if err = os.WriteFile(filepath.Join(dir, "hostname"), []byte(host), 0600); err != nil {
		ln.Close()
		node.Close()
		return nil, "", err
	}
	config := &tls.Config{MinVersion: tls.VersionTLS13, GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		cert, err := certificate(key, host)
		return &cert, err
	}}
	return &listener{Listener: tls.NewListener(ln, config), node: node}, "https://" + host, nil
}
