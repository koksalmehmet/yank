// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

const (
	headerTimeout   = 10 * time.Second
	transferTimeout = 15 * time.Minute
	idleTimeout     = time.Minute
	shutdownGrace   = 20 * time.Second
	maxHeaderBytes  = 16 << 10
)

func main() {
	logger := log.New(os.Stderr, "yank-sync: ", log.LstdFlags|log.LUTC)
	if len(os.Args) > 1 {
		if err := runCommand(os.Args[1:]); err != nil {
			logger.Fatal(err)
		}
		return
	}
	if err := run(logger); err != nil {
		logger.Fatal(err)
	}
}

const defaultInviteLifetime = 24 * time.Hour

// runCommand runs `yank-sync invite`, which prints a single-use invite link for a first device.
func runCommand(args []string) error {
	if args[0] != "invite" {
		return errors.New("the only command is invite")
	}
	flags := flag.NewFlagSet("invite", flag.ContinueOnError)
	lifetime := flags.Duration("expires", defaultInviteLifetime, "how long the link works, up to 720h")
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	cfg, err := syncserver.LoadConfig()
	if err != nil {
		return err
	}
	link, err := syncserver.CreateInvite(cfg, *lifetime, time.Now())
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(os.Stdout, link)
	return err
}

func run(logger *log.Logger) error {
	cfg, err := syncserver.LoadConfig()
	if err != nil {
		return err
	}

	var tlsConfig *tls.Config
	if cfg.TLSCertFile != "" {
		certificate, err := tls.LoadX509KeyPair(cfg.TLSCertFile, cfg.TLSKeyFile)
		if err != nil {
			return errors.New("cannot load the TLS certificate and private key pair")
		}
		tlsConfig = &tls.Config{
			Certificates: []tls.Certificate{certificate},
			MinVersion:   tls.VersionTLS12,
		}
	}

	handler, err := syncserver.New(cfg, logger)
	if err != nil {
		return err
	}
	listener, err := net.Listen("tcp", cfg.Addr)
	if err != nil {
		return errors.New("cannot listen on the configured address")
	}
	defer listener.Close()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	maintenanceDone := make(chan struct{})
	go func() {
		defer close(maintenanceDone)
		handler.RunMaintenance(ctx)
	}()

	server := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: headerTimeout,
		ReadTimeout:       transferTimeout,
		WriteTimeout:      2*transferTimeout + time.Duration(cfg.MaxWaitSeconds)*time.Second,
		IdleTimeout:       idleTimeout,
		MaxHeaderBytes:    maxHeaderBytes,
		TLSConfig:         tlsConfig,
		ErrorLog:          log.New(io.Discard, "", 0),
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}
	serveDone := make(chan error, 1)
	go func() {
		if tlsConfig != nil {
			logger.Printf("serving HTTPS on %s", listener.Addr())
			serveDone <- server.ServeTLS(listener, "", "")
			return
		}
		logger.Printf("serving plain HTTP on %s", listener.Addr())
		serveDone <- server.Serve(listener)
	}()

	select {
	case <-ctx.Done():
	case err := <-serveDone:
		if !errors.Is(err, http.ErrServerClosed) {
			return errors.New("HTTP listener stopped unexpectedly")
		}
	}
	stop()

	shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownGrace)
	defer cancel()
	if err := server.Shutdown(shutdownCtx); err != nil {
		if err := server.Close(); err != nil {
			return errors.New("cannot close HTTP connections during shutdown")
		}
		return errors.New("HTTP shutdown exceeded its grace period")
	}
	select {
	case <-maintenanceDone:
		return nil
	case <-shutdownCtx.Done():
		return errors.New("storage maintenance exceeded the shutdown grace period")
	}
}
