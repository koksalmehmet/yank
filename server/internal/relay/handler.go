// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package relay

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"
)

const maxRequestBody = 8 * 1024

type Handler struct {
	store    *store
	apple    *appleClient
	logger   *log.Logger
	clock    func() time.Time
	proxies  []netip.Prefix
	caps     limits
	requests requestLimits
}

func New(ctx context.Context, config Config, logger *log.Logger) (*Handler, error) {
	apple, err := newAppleClient(config, time.Now)
	if err != nil {
		return nil, err
	}
	store, err := openStore(config.dataDir)
	if err != nil {
		return nil, errors.New("cannot open YANK_RELAY_DATA_DIR")
	}
	if err := store.sweep(ctx, time.Now()); err != nil {
		return nil, errors.New("cannot clean YANK_RELAY_DATA_DIR")
	}
	return &Handler{store: store, apple: apple, clock: time.Now, logger: logger, proxies: config.proxies, caps: config.limits}, nil
}

func (h *Handler) Maintain(ctx context.Context) error {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			if err := h.store.sweep(ctx, h.clock()); err != nil && ctx.Err() == nil {
				return errors.New("cannot clean YANK_RELAY_DATA_DIR")
			}
		}
	}
}

func (h *Handler) CloseIdleConnections() {
	h.apple.client.CloseIdleConnections()
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	started := time.Now()
	route := "unknown"
	status := http.StatusInternalServerError
	defer func() {
		h.logger.Printf("method=%s route=%s status=%d duration=%s", loggedMethod(r.Method), route, status, time.Since(started))
	}()
	w.Header().Set("Cache-Control", "no-store")
	switch r.URL.Path {
	case "/v1/register":
		route = "register"
	case "/v1/push":
		route = "push"
	default:
		status = http.StatusNotFound
		http.Error(w, http.StatusText(status), status)
		return
	}
	if r.Method != http.MethodPost && (route != "register" || r.Method != http.MethodDelete) {
		allow := http.MethodPost
		if route == "register" {
			allow += ", " + http.MethodDelete
		}
		w.Header().Set("Allow", allow)
		status = http.StatusMethodNotAllowed
		http.Error(w, http.StatusText(status), status)
		return
	}
	now := h.clock()
	if retry := h.requests.reserve(now, callerAddress(r, h.proxies), h.caps); !retry.IsZero() {
		status = rateLimited(w, now, retry)
	} else if route == "register" {
		var result receipt
		result, status = h.register(w, r)
		if status == http.StatusOK {
			if body, err := json.Marshal(result); err == nil {
				w.Header().Set("Content-Type", "application/json")
				w.Write(body)
				return
			}
			status = http.StatusInternalServerError
		}
	} else {
		status = h.push(w, r)
	}
	if status == http.StatusAccepted || status == http.StatusNoContent {
		w.WriteHeader(status)
		return
	}
	http.Error(w, http.StatusText(status), status)
}

func (h *Handler) register(w http.ResponseWriter, r *http.Request) (receipt, int) {
	var token, environment string
	if status := readFields(w, r, map[string]*string{"token": &token, "environment": &environment}); status != 0 {
		return receipt{}, status
	}
	if token == "" || (environment != production && environment != sandbox) {
		return receipt{}, http.StatusBadRequest
	}
	if _, err := hex.DecodeString(token); err != nil {
		return receipt{}, http.StatusBadRequest
	}
	token = strings.ToLower(token)
	now := h.clock()
	var result receipt
	var err error
	switch headers := r.Header.Values("Yank-Handle"); len(headers) {
	case 0:
		if r.Method == http.MethodDelete {
			return receipt{}, http.StatusBadRequest
		}
		result, err = h.store.register(token, environment, now)
	case 1:
		hash, ok := parseHandle(headers[0])
		if !ok {
			return receipt{}, http.StatusBadRequest
		}
		if r.Method == http.MethodDelete {
			if err := h.store.revoke(hash, token, environment, now); err != nil {
				return receipt{}, storeStatus(err)
			}
			return receipt{}, http.StatusNoContent
		}
		result, err = h.store.renew(headers[0], hash, token, environment, now)
	default:
		return receipt{}, http.StatusBadRequest
	}
	if err != nil {
		return receipt{}, storeStatus(err)
	}
	return result, http.StatusOK
}

func (h *Handler) push(w http.ResponseWriter, r *http.Request) int {
	var handle, kind, sealed string
	if status := readFields(w, r, map[string]*string{"handle": &handle, "kind": &kind, "payload": &sealed}); status != 0 {
		return status
	}
	hash, ok := parseHandle(handle)
	if !ok || !validPush(kind, sealed) {
		return http.StatusBadRequest
	}
	payload, err := applePayload(kind, sealed)
	if err != nil {
		return http.StatusInternalServerError
	}
	if len(payload) > apnsPayloadLimit {
		return http.StatusRequestEntityTooLarge
	}
	now := h.clock()
	to, retry, err := h.store.reserve(hash, kind, now, h.caps)
	if err != nil {
		return storeStatus(err)
	}
	if !retry.IsZero() {
		return rateLimited(w, now, retry)
	}
	err = h.apple.send(r.Context(), to, kind, payload)
	if errors.Is(err, errInvalidDeviceToken) {
		if err := h.store.forget(to.path); err != nil {
			return http.StatusInternalServerError
		}
		return http.StatusNotFound
	}
	if err != nil {
		return http.StatusBadGateway
	}
	return http.StatusAccepted
}

func validPush(kind, sealed string) bool {
	switch kind {
	case wake:
		return sealed == ""
	case clip, notice:
		if sealed == "" || strings.ContainsAny(sealed, "\r\n") {
			return false
		}
		_, err := base64.RawURLEncoding.Strict().DecodeString(sealed)
		return err == nil
	default:
		return false
	}
}

func readFields(w http.ResponseWriter, r *http.Request, fields map[string]*string) int {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxRequestBody))
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		return http.StatusRequestEntityTooLarge
	}
	if err != nil {
		return http.StatusBadRequest
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	first, err := decoder.Token()
	if err != nil || first != json.Delim('{') {
		return http.StatusBadRequest
	}
	for decoder.More() {
		key, err := decoder.Token()
		name, ok := key.(string)
		field, known := fields[name]
		if err != nil || !ok || !known || decoder.Decode(field) != nil {
			return http.StatusBadRequest
		}
		delete(fields, name)
	}
	if _, err := decoder.Token(); err != nil {
		return http.StatusBadRequest
	}
	if _, err := decoder.Token(); err != io.EOF {
		return http.StatusBadRequest
	}
	return 0
}

func storeStatus(err error) int {
	if errors.Is(err, errHandleNotFound) {
		return http.StatusNotFound
	}
	return http.StatusInternalServerError
}

func rateLimited(w http.ResponseWriter, now, retry time.Time) int {
	seconds := (retry.Sub(now) + time.Second - 1) / time.Second
	w.Header().Set("Retry-After", strconv.FormatInt(int64(seconds), 10))
	return http.StatusTooManyRequests
}

func loggedMethod(method string) string {
	switch method {
	case http.MethodPost, http.MethodGet, http.MethodHead, http.MethodPut, http.MethodPatch,
		http.MethodDelete, http.MethodConnect, http.MethodOptions, http.MethodTrace:
		return method
	default:
		return "OTHER"
	}
}
