// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/jsontext"
	json "encoding/json/v2"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	pushHandleBytes = 32
	wakeLimit       = 3
	wakeWindow      = time.Hour
	maxWakeHandles  = 16_384
)

type pushInput struct {
	Handle  string         `json:"handle"`
	Kind    string         `json:"kind"`
	Payload jsontext.Value `json:"payload"`
}

type wakeAttempts struct {
	times [wakeLimit]time.Time
	count int
}

type savedWakes struct {
	Version int         `json:"version"`
	Times   []time.Time `json:"times"`
}

type relayForwarder struct {
	url    string
	client *http.Client
	dir    string

	mu    sync.Mutex
	wakes map[string]wakeAttempts
}

func newRelay(cfg Config, root string) (*relayForwarder, error) {
	relay := &relayForwarder{dir: filepath.Join(root, ".wake"), wakes: make(map[string]wakeAttempts)}
	if cfg.RelayURL != "" {
		if err := makeDataDir(relay.dir); err != nil {
			return nil, err
		}
		relay.url = strings.TrimRight(cfg.RelayURL, "/") + "/v1/push"
		relay.client = &http.Client{
			Timeout: cfg.RelayTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}
	if err := relay.load(); err != nil {
		return nil, err
	}
	return relay, nil
}

func (p *relayForwarder) load() error {
	if err := cleanTemps(p.dir); errors.Is(err, os.ErrNotExist) && p.client == nil {
		return nil
	} else if err != nil {
		return err
	}
	entries, err := os.ReadDir(p.dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		digest, err := hex.DecodeString(name)
		if err != nil || len(digest) != sha256.Size || !entry.Type().IsRegular() || len(p.wakes) >= maxWakeHandles {
			return errors.New("invalid stored wake limit")
		}
		data, err := os.ReadFile(filepath.Join(p.dir, name))
		if err != nil {
			return err
		}
		var saved savedWakes
		if err := json.Unmarshal(data, &saved); err != nil || saved.Version != storageVersion ||
			len(saved.Times) == 0 || len(saved.Times) > wakeLimit {
			return errors.New("invalid stored wake times")
		}
		for i, timestamp := range saved.Times {
			if timestamp.IsZero() || (i > 0 && timestamp.Before(saved.Times[i-1])) {
				return errors.New("invalid stored wake times")
			}
		}
		var attempts wakeAttempts
		attempts.count = copy(attempts.times[:], saved.Times)
		p.wakes[name] = attempts
	}
	return nil
}

func (a *wakeAttempts) expire(cutoff time.Time) {
	first := 0
	for first < a.count && !a.times[first].After(cutoff) {
		first++
	}
	a.count = copy(a.times[:], a.times[first:a.count])
	clear(a.times[a.count:])
}

func (p *relayForwarder) takeWake(handle string, now time.Time) (time.Duration, error) {
	digest := sha256.Sum256([]byte(handle))
	key := hex.EncodeToString(digest[:])
	p.mu.Lock()
	defer p.mu.Unlock()

	attempts, exists := p.wakes[key]
	if !exists && len(p.wakes) >= maxWakeHandles {
		return time.Second, nil
	}
	attempts.expire(now.Add(-wakeWindow))
	if attempts.count == wakeLimit {
		return attempts.times[0].Add(wakeWindow).Sub(now), nil
	}
	if attempts.count > 0 && now.Before(attempts.times[attempts.count-1]) {
		now = attempts.times[attempts.count-1]
	}
	attempts.times[attempts.count] = now
	attempts.count++
	data, err := json.Marshal(savedWakes{storageVersion, attempts.times[:attempts.count]})
	if err != nil {
		return 0, err
	}
	if err := writeAtomic(filepath.Join(p.dir, key), func(w io.Writer) error {
		_, err := w.Write(data)
		return err
	}); err != nil {
		return 0, err
	}
	p.wakes[key] = attempts
	return 0, nil
}

func (p *relayForwarder) sweep(now time.Time) error {
	p.mu.Lock()
	defer p.mu.Unlock()

	cutoff := now.Add(-wakeWindow)
	var failures error
	removed := false
	for key, attempts := range p.wakes {
		if !attempts.times[attempts.count-1].After(cutoff) {
			if err := os.Remove(filepath.Join(p.dir, key)); err != nil && !errors.Is(err, os.ErrNotExist) {
				failures = errors.Join(failures, err)
				continue
			}
			delete(p.wakes, key)
			removed = true
		}
	}
	if removed {
		failures = errors.Join(failures, syncDirectory(p.dir))
	}
	return failures
}

func parsePush(body []byte) (pushInput, bool) {
	var input pushInput
	if err := json.Unmarshal(body, &input, json.RejectUnknownMembers(true)); err != nil {
		return pushInput{}, false
	}
	handle, valid := decodeBinary(input.Handle)
	if !valid || len(handle) != pushHandleBytes {
		return pushInput{}, false
	}
	switch input.Kind {
	case "wake":
		return input, len(input.Payload) == 0
	case "clip", "notice":
		var payload string
		if err := json.Unmarshal(input.Payload, &payload); err != nil {
			return pushInput{}, false
		}
		sealed, valid := decodeBinary(payload)
		return input, valid && len(sealed) > 0
	default:
		return pushInput{}, false
	}
}

func (s *Server) push(w http.ResponseWriter, r *http.Request) {
	relay := s.relay
	if relay.client == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	body, ok := readBody(w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	input, ok := parsePush(body)
	if !ok {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if input.Kind == "wake" {
		retry, err := relay.takeWake(input.Handle, s.now())
		if err != nil {
			storeError(w, err)
			return
		}
		if retry > 0 {
			slowDown(w, retry)
			return
		}
	}
	request, err := http.NewRequestWithContext(r.Context(), http.MethodPost, relay.url, bytes.NewReader(body))
	if err != nil {
		fail(w, http.StatusBadGateway, "bad-gateway")
		return
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := relay.client.Do(request)
	if err != nil {
		fail(w, http.StatusBadGateway, "bad-gateway")
		return
	}
	if err := response.Body.Close(); err != nil {
		fail(w, http.StatusBadGateway, "bad-gateway")
		return
	}
	switch response.StatusCode {
	case http.StatusAccepted:
		w.WriteHeader(http.StatusAccepted)
	case http.StatusTooManyRequests:
		slowDown(w, relayRetryDelay(response.Header.Get("Retry-After"), s.now()))
	case http.StatusNotFound:
		fail(w, http.StatusNotFound, "not-found")
	case http.StatusBadRequest:
		fail(w, http.StatusBadRequest, "bad-request")
	case http.StatusRequestEntityTooLarge:
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
	default:
		fail(w, http.StatusBadGateway, "bad-gateway")
	}
}

func relayRetryDelay(value string, now time.Time) time.Duration {
	const maxSeconds = uint64((1<<63 - 1) / time.Second)
	if seconds, err := strconv.ParseUint(value, 10, 64); err == nil {
		return time.Duration(min(seconds, maxSeconds)) * time.Second
	}
	if retry, err := http.ParseTime(value); err == nil && retry.After(now) {
		return retry.Sub(now)
	}
	return time.Second
}
