// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	uploadsDir         = "uploads"
	uploadOffsetHeader = "Yank-Upload-Offset"
	uploadLifetime     = 24 * time.Hour
	maxUploadPatch     = 4 << 20
	fileVersionBytes   = 1
	sealedChunkBytes   = (1 << 20) + 16
)

type pendingUpload struct {
	length    int64
	offset    int64
	touchedAt time.Time
}

type uploadProgress struct {
	Offset int64 `json:"offset"`
	Done   bool  `json:"done"`
}

type uploadOffset struct {
	Offset int64 `json:"offset"`
}

func (a *account) uploadPath(id string, upload pendingUpload) string {
	name := id + "." + strconv.FormatInt(upload.length, 10) + "." + strconv.FormatInt(upload.offset, 10)
	return filepath.Join(a.dir, uploadsDir, name)
}

func uploadChunkBoundary(offset int64) bool {
	return offset > fileVersionBytes && (offset-fileVersionBytes)%sealedChunkBytes == 0
}

func (a *account) loadUploads() error {
	dir, err := a.childDir(uploadsDir)
	if err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	a.uploads = make(map[string]*pendingUpload, len(entries))
	for _, entry := range entries {
		parts := strings.Split(entry.Name(), ".")
		if len(parts) != 3 || !validID(parts[0]) {
			return errors.New("invalid stored upload name")
		}
		id := parts[0]
		length, lengthErr := strconv.ParseInt(parts[1], 10, 64)
		offset, offsetErr := strconv.ParseInt(parts[2], 10, 64)
		if lengthErr != nil || offsetErr != nil || length <= 0 || offset >= length ||
			(offset != 0 && !uploadChunkBoundary(offset)) {
			return errors.New("invalid stored upload length or offset")
		}
		upload := pendingUpload{length: length, offset: offset}
		path := a.uploadPath(id, upload)
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if filepath.Base(path) != entry.Name() || !info.Mode().IsRegular() || info.Size() < offset || info.Size() > length {
			return errors.New("invalid stored upload file")
		}
		if _, err := os.Stat(a.filePath(id)); err == nil {
			if err := os.Remove(path); err != nil {
				return err
			}
			continue
		} else if !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		if _, duplicate := a.uploads[id]; duplicate {
			return errors.New("repeated stored upload id")
		}
		upload.touchedAt = info.ModTime()
		a.uploads[id] = &upload
		a.used += length
	}
	return syncDirectory(dir)
}

func (s *Server) startFileUpload(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[struct {
		Length int64 `json:"length"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	switch {
	case body.Length <= 0:
		fail(w, http.StatusBadRequest, "bad-request")
		return
	case body.Length > s.cfg.MaxFileBytes:
		fail(w, http.StatusRequestEntityTooLarge, "file-too-large")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if info, err := os.Stat(a.filePath(id)); err == nil {
		if info.Size() != body.Length {
			fail(w, http.StatusConflict, "conflict")
			return
		}
		respond(w, http.StatusOK, uploadProgress{Offset: body.Length, Done: true})
		return
	} else if !errors.Is(err, fs.ErrNotExist) {
		storeError(w, err)
		return
	}
	upload, err := a.activeUpload(id, now)
	if err != nil {
		storeError(w, err)
		return
	}
	if upload == nil {
		if body.Length > s.cfg.AccountQuotaBytes-a.used {
			storeError(w, errQuota)
			return
		}
		upload = &pendingUpload{length: body.Length}
		if err := a.createPendingUpload(a.uploadPath(id, *upload), now); err != nil {
			storeError(w, err)
			return
		}
		a.used += upload.length
	} else {
		if upload.length != body.Length {
			fail(w, http.StatusConflict, "conflict")
			return
		}
		if err := writePendingUpload(a.uploadPath(id, *upload), 0, nil, now); err != nil {
			storeError(w, err)
			return
		}
	}
	upload.touchedAt = now
	a.uploads[id] = upload
	respond(w, http.StatusOK, uploadProgress{Offset: upload.offset})
}

func (s *Server) appendFileUpload(w http.ResponseWriter, r *http.Request, a *account, id string) {
	offsetHeader := r.Header.Values(uploadOffsetHeader)
	if !validID(id) || len(offsetHeader) != 1 || r.ContentLength <= 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	offset, err := strconv.ParseInt(offsetHeader[0], 10, 64)
	if err != nil || offset < 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if r.ContentLength > maxUploadPatch {
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return
	}
	a.mu.Lock()
	upload := a.fileUploadAt(w, id, offset, s.now())
	if upload == nil {
		a.mu.Unlock()
		return
	}
	if r.ContentLength > upload.length-upload.offset {
		a.mu.Unlock()
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	nextOffset := upload.offset + r.ContentLength
	done := nextOffset == upload.length
	a.mu.Unlock()
	if !done && !uploadChunkBoundary(nextOffset) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	select {
	case s.uploads <- struct{}{}:
		defer func() { <-s.uploads }()
	default:
		slowDown(w, time.Second)
		return
	}
	data, ok := readBody(w, r, maxUploadPatch)
	if !ok {
		return
	}
	if int64(len(data)) != r.ContentLength {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	current := a.fileUploadAt(w, id, offset, now)
	if current == nil {
		return
	}
	if current != upload {
		respond(w, http.StatusConflict, uploadOffset{Offset: current.offset})
		return
	}
	path := a.uploadPath(id, *upload)
	if err := writePendingUpload(path, upload.offset, data, now); err != nil {
		storeError(w, err)
		return
	}
	if done {
		if err := a.publishPendingUpload(id, path); err != nil {
			storeError(w, err)
			return
		}
		respond(w, http.StatusCreated, uploadProgress{Offset: nextOffset, Done: true})
		return
	}
	next := pendingUpload{length: upload.length, offset: nextOffset, touchedAt: now}
	if err := os.Rename(path, a.uploadPath(id, next)); err != nil {
		storeError(w, err)
		return
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		storeError(w, a.uploadStorageFailed(err))
		return
	}
	*upload = next
	respond(w, http.StatusOK, uploadProgress{Offset: nextOffset})
}

func (a *account) fileUploadAt(w http.ResponseWriter, id string, offset int64, now time.Time) *pendingUpload {
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return nil
	}
	upload, err := a.activeUpload(id, now)
	if err != nil {
		storeError(w, err)
		return nil
	}
	if upload == nil {
		info, err := os.Stat(a.filePath(id))
		if err != nil {
			fileError(w, err)
			return nil
		}
		respond(w, http.StatusConflict, uploadOffset{Offset: info.Size()})
		return nil
	}
	if upload.offset != offset {
		respond(w, http.StatusConflict, uploadOffset{Offset: upload.offset})
		return nil
	}
	return upload
}

func (a *account) createPendingUpload(path string, now time.Time) (err error) {
	f, err := os.CreateTemp(filepath.Dir(path), tempPrefix)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, discardTemp(f.Name())) }()
	if err := os.Chtimes(f.Name(), now, now); err != nil {
		return errors.Join(err, f.Close())
	}
	if err := publishTemp(f, path); err != nil {
		return a.uploadStorageFailed(err)
	}
	return nil
}

func writePendingUpload(path string, offset int64, data []byte, now time.Time) (err error) {
	f, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, f.Close()) }()
	if len(data) != 0 {
		if _, err := f.WriteAt(data, offset); err != nil {
			return err
		}
	}
	if err := os.Chtimes(path, now, now); err != nil {
		return err
	}
	return f.Sync()
}

func (a *account) publishPendingUpload(id, path string) error {
	final := a.filePath(id)
	if err := os.Rename(path, final); err != nil {
		return err
	}
	if err := syncDirectory(filepath.Dir(final)); err != nil {
		return a.uploadStorageFailed(err)
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		return a.uploadStorageFailed(err)
	}
	delete(a.uploads, id)
	return nil
}

func (s *Server) cancelFileUpload(w http.ResponseWriter, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	if err := a.removeUpload(id); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *account) removeUpload(id string) error {
	upload, ok := a.uploads[id]
	if !ok {
		return nil
	}
	path := a.uploadPath(id, *upload)
	if err := os.Remove(path); err != nil {
		return err
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		return a.uploadStorageFailed(err)
	}
	delete(a.uploads, id)
	a.used -= upload.length
	return nil
}

func (a *account) activeUpload(id string, now time.Time) (*pendingUpload, error) {
	upload := a.uploads[id]
	if upload != nil && now.Sub(upload.touchedAt) >= uploadLifetime {
		return nil, a.removeUpload(id)
	}
	return upload, nil
}

func (a *account) expireUploads(now time.Time) error {
	if a.failed || a.purging {
		return nil
	}
	var failures error
	for id, upload := range a.uploads {
		if now.Sub(upload.touchedAt) >= uploadLifetime {
			failures = errors.Join(failures, a.removeUpload(id))
		}
	}
	return failures
}

func (a *account) uploadStorageFailed(err error) error {
	if !a.failed {
		a.failed = true
		a.notify()
	}
	return err
}
