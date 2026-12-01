// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package relay

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	handleBytes    = 32
	handleLifetime = 30 * 24 * time.Hour
	production     = "production"
	sandbox        = "sandbox"
	temporaryFile  = ".pending-"
	sweepBatch     = 128
)

var errHandleNotFound = errors.New("handle not found")

type receipt struct {
	Handle  string    `json:"handle"`
	Expires time.Time `json:"expires"`
}

type handleRecord struct {
	Token   string    `json:"token"`
	Expires time.Time `json:"expires"`
	Clip    counter   `json:"clip"`
	Wake    counter   `json:"wake"`
}

type store struct {
	mu  sync.Mutex
	dir string
}

func openStore(dir string) (*store, error) {
	for _, environment := range []string{production, sandbox} {
		if err := os.MkdirAll(filepath.Join(dir, environment), 0o700); err != nil {
			return nil, err
		}
	}
	return &store{dir: dir}, syncDirectory(dir)
}

func handleHash(raw []byte) string {
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

func parseHandle(handle string) (string, bool) {
	if len(handle) != base64.RawURLEncoding.EncodedLen(handleBytes) {
		return "", false
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(handle)
	if err != nil || len(raw) != handleBytes {
		return "", false
	}
	return handleHash(raw), true
}

func (s *store) register(token, environment string, now time.Time) (receipt, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	expires := now.UTC().Truncate(time.Second).Add(handleLifetime)
	for {
		var raw [handleBytes]byte
		rand.Read(raw[:])
		hash := handleHash(raw[:])
		_, _, err := s.find(hash)
		if !errors.Is(err, errHandleNotFound) {
			if err != nil {
				return receipt{}, err
			}
			continue
		}
		path := filepath.Join(s.dir, environment, hash)
		if err := writeRecord(path, handleRecord{Token: token, Expires: expires}); err != nil {
			return receipt{}, err
		}
		return receipt{Handle: base64.RawURLEncoding.EncodeToString(raw[:]), Expires: expires}, nil
	}
}

func (s *store) renew(handle, hash, token, environment string, now time.Time) (receipt, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	path, record, err := s.registration(hash, token, environment, now)
	if err != nil {
		return receipt{}, err
	}
	if expires := now.UTC().Truncate(time.Second).Add(handleLifetime); record.Expires.Before(expires) {
		record.Expires = expires
		if err := writeRecord(path, record); err != nil {
			return receipt{}, err
		}
	}
	return receipt{Handle: handle, Expires: record.Expires}, nil
}

func (s *store) revoke(hash, token, environment string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	path, _, err := s.registration(hash, token, environment, now)
	if err != nil {
		return err
	}
	return removeRecord(path)
}

func (s *store) registration(hash, token, environment string, now time.Time) (string, handleRecord, error) {
	path, record, err := s.active(hash, now)
	if err != nil {
		return "", handleRecord{}, err
	}
	if record.Token != token || filepath.Base(filepath.Dir(path)) != environment {
		return "", handleRecord{}, errHandleNotFound
	}
	return path, record, nil
}

type destination struct {
	path        string
	token       string
	environment string
}

func (s *store) reserve(hash, kind string, now time.Time, caps limits) (destination, time.Time, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	path, record, err := s.active(hash, now)
	if err != nil {
		return destination{}, time.Time{}, err
	}
	usage, maximum := &record.Clip, caps.clip
	if kind == wake {
		usage, maximum = &record.Wake, caps.wake
	}
	usage.advance(now)
	if usage.Count >= maximum {
		return destination{}, usage.Window.Add(limitWindow), nil
	}
	usage.Count++
	if err := writeRecord(path, record); err != nil {
		return destination{}, time.Time{}, err
	}
	environment := filepath.Base(filepath.Dir(path))
	return destination{path: path, token: record.Token, environment: environment}, time.Time{}, nil
}

func (s *store) forget(path string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return removeRecord(path)
}

func (s *store) active(hash string, now time.Time) (string, handleRecord, error) {
	path, record, err := s.find(hash)
	if err != nil {
		return "", handleRecord{}, err
	}
	if !now.Before(record.Expires) {
		if err := removeRecord(path); err != nil {
			return "", handleRecord{}, err
		}
		return "", handleRecord{}, errHandleNotFound
	}
	return path, record, nil
}

func (s *store) find(hash string) (string, handleRecord, error) {
	for _, environment := range []string{production, sandbox} {
		path := filepath.Join(s.dir, environment, hash)
		record, err := readRecord(path)
		if !errors.Is(err, os.ErrNotExist) {
			return path, record, err
		}
	}
	return "", handleRecord{}, errHandleNotFound
}

func readRecord(path string) (handleRecord, error) {
	var record handleRecord
	data, err := os.ReadFile(path)
	if err != nil {
		return record, err
	}
	err = json.Unmarshal(data, &record)
	return record, err
}

func writeRecord(path string, record handleRecord) error {
	dir := filepath.Dir(path)
	file, err := os.CreateTemp(dir, temporaryFile)
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	writeErr := json.NewEncoder(file).Encode(record)
	if writeErr == nil {
		writeErr = file.Sync()
	}
	if err := errors.Join(writeErr, file.Close()); err != nil {
		return err
	}
	if err := os.Rename(file.Name(), path); err != nil {
		return err
	}
	return syncDirectory(dir)
}

func removeRecord(path string) error {
	if err := os.Remove(path); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	return syncDirectory(filepath.Dir(path))
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	return errors.Join(dir.Sync(), dir.Close())
}

func (s *store) sweep(ctx context.Context, now time.Time) error {
	for _, environment := range []string{production, sandbox} {
		if err := s.sweepDirectory(ctx, filepath.Join(s.dir, environment), now); err != nil {
			return err
		}
	}
	return nil
}

func (s *store) sweepDirectory(ctx context.Context, path string, now time.Time) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	for ctx.Err() == nil {
		entries, err := dir.ReadDir(sweepBatch)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if entry.Type().IsRegular() {
				if err := s.sweepFile(filepath.Join(path, entry.Name()), now); err != nil {
					return err
				}
			}
		}
	}
	return ctx.Err()
}

func (s *store) sweepFile(path string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	name := filepath.Base(path)
	if strings.HasPrefix(name, temporaryFile) {
		return removeRecord(path)
	}
	if len(name) != sha256.Size*2 {
		return nil
	}
	if _, err := hex.DecodeString(name); err != nil {
		return nil
	}
	record, err := readRecord(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !now.Before(record.Expires) {
		return removeRecord(path)
	}
	return nil
}
