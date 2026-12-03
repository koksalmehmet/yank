// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/koksalmehmet/yank/server/internal/relay"
)

const (
	headerTimeout   = 5 * time.Second
	readTimeout     = 10 * time.Second
	writeTimeout    = 25 * time.Second
	idleTimeout     = 60 * time.Second
	shutdownTimeout = 30 * time.Second
	maxHeaderBytes  = 16 * 1024
)

func main() {
	if err := run(); err != nil {
		log.Print(err)
		os.Exit(1)
	}
}

func run() error {
	config, err := relay.LoadConfig()
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	handler, err := relay.New(ctx, config, log.New(os.Stderr, "", 0))
	if ctx.Err() != nil {
		return nil
	}
	if err != nil {
		return err
	}
	defer handler.CloseIdleConnections()
	listener, err := net.Listen("tcp", config.ListenAddr)
	if err != nil {
		return errors.New("cannot listen on YANK_RELAY_LISTEN_ADDR")
	}
	server := &http.Server{
		Handler:           handler,
		ErrorLog:          log.New(io.Discard, "", 0),
		ReadHeaderTimeout: headerTimeout,
		ReadTimeout:       readTimeout,
		WriteTimeout:      writeTimeout,
		IdleTimeout:       idleTimeout,
		MaxHeaderBytes:    maxHeaderBytes,
	}
	served := make(chan error, 1)
	go func() { served <- server.Serve(listener) }()
	maintained := make(chan error, 1)
	go func() { maintained <- handler.Maintain(ctx) }()
	var failure error
	select {
	case <-ctx.Done():
	case err := <-served:
		if !errors.Is(err, http.ErrServerClosed) {
			failure = errors.New("relay listener failed")
		}
	case failure = <-maintained:
	}
	stop()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := server.Shutdown(shutdownCtx); err != nil {
		failure = errors.Join(failure, errors.New("relay shutdown deadline exceeded"), server.Close())
	}
	return failure
}
