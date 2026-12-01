// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

const (
	maxConcurrentUploads = 16
	fileCompareBuffer    = 32 << 10
)

func (a *account) filePath(id string) string {
	return filepath.Join(a.dir, "files", id)
}

func (s *Server) getFile(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	err := a.check(s.now(), false)
	var f *os.File
	if err == nil {
		f, err = os.Open(a.filePath(id))
	}
	a.mu.Unlock()
	if err != nil {
		fileError(w, err)
		return
	}
	defer closeFile(f)
	w.Header().Set("Content-Type", "application/octet-stream")
	download := *r
	download.Header = http.Header{"Range": r.Header.Values("Range")}
	http.ServeContent(&fileResponse{ResponseWriter: w}, &download, "", time.Time{}, f)
}

type fileResponse struct {
	http.ResponseWriter
	failed bool
}

func (w *fileResponse) WriteHeader(status int) {
	if status < http.StatusBadRequest {
		w.ResponseWriter.WriteHeader(status)
		return
	}
	w.failed = true
	code := "bad-request"
	if status >= http.StatusInternalServerError {
		code = "internal"
	}
	w.Header().Del("Content-Length")
	fail(w.ResponseWriter, status, code)
}

func (w *fileResponse) Write(data []byte) (int, error) {
	if w.failed {
		return len(data), nil
	}
	return w.ResponseWriter.Write(data)
}

func closeFile(f *os.File) {
	if err := f.Close(); err != nil && !errors.Is(err, os.ErrClosed) {
		panic(http.ErrAbortHandler)
	}
}

func (s *Server) putFile(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	err := a.check(s.now(), true)
	a.mu.Unlock()
	if err != nil {
		storeError(w, err)
		return
	}
	if r.ContentLength > s.cfg.MaxFileBytes {
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return
	}
	select {
	case s.uploads <- struct{}{}:
		defer func() { <-s.uploads }()
	default:
		slowDown(w, time.Second)
		return
	}
	f, err := os.CreateTemp(filepath.Dir(a.filePath(id)), tempPrefix)
	if err != nil {
		storeError(w, err)
		return
	}
	defer func() {
		closeErr := f.Close()
		cleanupErr := discardTemp(f.Name())
		if cleanupErr != nil || (closeErr != nil && !errors.Is(closeErr, os.ErrClosed)) {
			panic(http.ErrAbortHandler)
		}
	}()
	body := http.MaxBytesReader(w, r.Body, s.cfg.MaxFileBytes)
	size, err := io.Copy(f, checkedBody{body})
	if err != nil {
		var tooLarge *http.MaxBytesError
		var badBody bodyReadError
		switch {
		case errors.As(err, &tooLarge):
			fail(w, http.StatusRequestEntityTooLarge, "too-large")
		case errors.As(err, &badBody):
			fail(w, http.StatusBadRequest, "bad-request")
		default:
			storeError(w, err)
		}
		return
	}
	if size == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	status, err := s.publishUpload(a, f, id, size)
	if err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(status)
}

type checkedBody struct{ io.Reader }

type bodyReadError struct{ error }

func (e bodyReadError) Unwrap() error { return e.error }

func (b checkedBody) Read(data []byte) (int, error) {
	n, err := b.Reader.Read(data)
	if err != nil && err != io.EOF {
		return n, bodyReadError{err}
	}
	return n, err
}

func (s *Server) publishUpload(a *account, f *os.File, id string, size int64) (int, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		return 0, err
	}
	path := a.filePath(id)
	found, err := matchingFile(path, f.Name(), size)
	if err != nil {
		return 0, err
	}
	if found {
		return http.StatusOK, nil
	}
	if size > s.cfg.AccountQuotaBytes-a.used {
		return 0, errQuota
	}
	if err := publishTemp(f, path); err != nil {
		a.failed = true
		a.notify()
		return 0, err
	}
	a.used += size
	return http.StatusCreated, nil
}

func matchingFile(path, source string, size int64) (bool, error) {
	current, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if current.Size() != size {
		return false, errExists
	}
	return true, compareFiles(path, source, size)
}

func compareFiles(first, second string, size int64) (err error) {
	a, err := os.Open(first)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, a.Close()) }()
	b, err := os.Open(second)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, b.Close()) }()
	var left, right [fileCompareBuffer]byte
	for size > 0 {
		length := min(size, fileCompareBuffer)
		_, errA := io.ReadFull(a, left[:length])
		_, errB := io.ReadFull(b, right[:length])
		if err := errors.Join(errA, errB); err != nil {
			return err
		}
		if !bytes.Equal(left[:length], right[:length]) {
			return errExists
		}
		size -= length
	}
	return nil
}

func (s *Server) deleteFile(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	err := a.check(s.now(), true)
	if err == nil {
		err = a.deleteFile(id)
	}
	a.mu.Unlock()
	if err != nil {
		fileError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *account) deleteFile(id string) error {
	path := a.filePath(id)
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if err := os.Remove(path); err != nil {
		return err
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		a.failed = true
		a.notify()
		return err
	}
	a.used -= info.Size()
	return nil
}

type fileIDs struct {
	IDs []string `json:"ids"`
}

func (s *Server) copyFiles(w http.ResponseWriter, r *http.Request, source *account, thumb [32]byte) {
	body, ok := decodeJSON[struct {
		Successor string   `json:"successor"`
		IDs       []string `json:"ids"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validID(body.Successor) || body.Successor == source.id || body.IDs == nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	seen := make(map[string]struct{}, len(body.IDs))
	unique := make([]string, 0, len(body.IDs))
	for _, id := range body.IDs {
		if !validID(id) {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
		if _, ok := seen[id]; !ok {
			seen[id] = struct{}{}
			unique = append(unique, id)
		}
	}
	dest := s.store.get(body.Successor)
	if dest == nil {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if delay := s.limits.account(dest.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	unlock := lockBoth(source, dest)
	now := s.now()
	if err := source.check(now, false); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	if source.purging || dest.purging || s.store.get(dest.id) != dest {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if !s.linkedSuccessor(source, dest, thumb, now) {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if err := dest.check(now, true); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	if err := s.copyBetween(source, dest, unique); err != nil {
		unlock()
		fileError(w, err)
		return
	}
	unlock()
	respond(w, http.StatusOK, fileIDs{unique})
}

type fileCopy struct {
	id   string
	size int64
}

func (s *Server) copyBetween(source, dest *account, ids []string) error {
	copies := make([]fileCopy, 0, len(ids))
	available := s.cfg.AccountQuotaBytes - dest.used
	for _, id := range ids {
		path := source.filePath(id)
		info, err := os.Stat(path)
		if err != nil {
			return err
		}
		size := info.Size()
		found, err := matchingFile(dest.filePath(id), path, size)
		if err != nil {
			return err
		}
		if found {
			continue
		}
		if size > available {
			return errQuota
		}
		available -= size
		copies = append(copies, fileCopy{id, size})
	}
	for _, copy := range copies {
		err := writeAtomic(dest.filePath(copy.id), func(w io.Writer) (err error) {
			f, err := os.Open(source.filePath(copy.id))
			if err != nil {
				return err
			}
			n, writeErr := io.Copy(w, f)
			if n != copy.size && writeErr == nil {
				writeErr = io.ErrUnexpectedEOF
			}
			return errors.Join(writeErr, f.Close())
		})
		if err != nil {
			dest.failed = true
			dest.notify()
			return err
		}
		dest.used += copy.size
	}
	return nil
}

func fileError(w http.ResponseWriter, err error) {
	if errors.Is(err, fs.ErrNotExist) {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	storeError(w, err)
}
