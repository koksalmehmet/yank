// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"errors"
	"io"
	"log"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	maintenanceInterval = time.Minute
	corsAllowMethods    = "GET, POST, PUT, PATCH, DELETE, OPTIONS"
	corsAllowHeaders    = "Authorization, Content-Type, DPoP, If-Match, If-None-Match, Range, Yank-Epoch, Yank-OIDC, Yank-Salt, Yank-Upload-Offset"
	corsExposeHeaders   = "DPoP-Nonce, Retry-After, WWW-Authenticate"
	corsMaxAge          = "600"
)

var (
	binaryEncoding = base64.RawURLEncoding.Strict()
	missingHash    = sha256.Sum256(nil)
)

// serverFeatures names the draft 14 additions a client may rely on after reading /v1/info.
var serverFeatures = []string{"pairing-2", "devices", "enrol-invites", "key-rotation", "notice-push"}

type Server struct {
	cfg                Config
	store              *diskStore
	enrolHash          [32]byte
	enrolInvites       *inviteStore
	recoveries         *recoveryIndex
	webClient          string
	logger             *log.Logger
	now                func() time.Time
	mailbox            *mailbox
	limits             *limiters
	relay              *relayForwarder
	uploads            chan struct{}
	webOrigins         []webOriginPolicy
	webOriginSet       map[string]webOriginPolicy
	registerCeremonies *ceremonyStore
	loginCeremonies    *ceremonyStore
	oidc               *oidcGate
	started            time.Time
	publicAddress      string
	proofs             *proofReplay
	nonces             *nonceStore
	challenges         *authorityStore
	dummyKey           []byte
}

func New(cfg Config, logger *log.Logger) (*Server, error) {
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	webOrigins := make([]webOriginPolicy, 0, len(cfg.WebOrigins))
	webOriginSet := make(map[string]webOriginPolicy, len(cfg.WebOrigins))
	for _, rawOrigin := range cfg.WebOrigins {
		policy, err := parseWebOrigin(rawOrigin)
		if err != nil {
			return nil, err
		}
		webOrigins = append(webOrigins, policy)
		webOriginSet[policy.origin] = policy
	}
	if logger == nil {
		logger = log.New(io.Discard, "", 0)
	}
	store, err := openStore(cfg.DataDir, logger)
	if err != nil {
		return nil, errors.Join(errDisk, err)
	}
	relay, err := newRelay(cfg, store.root)
	if err != nil {
		return nil, errors.Join(errDisk, err)
	}
	enrolInvites, err := openInviteStore(store.root)
	if err != nil {
		return nil, errors.Join(errDisk, err)
	}
	recoveries, err := openRecoveryIndex(store.root)
	if err != nil {
		return nil, errors.Join(errDisk, err)
	}
	nowFn := time.Now
	started := nowFn().Truncate(time.Second)
	publicAddress, err := configuredPublicAddress(cfg)
	if err != nil {
		return nil, err
	}
	dummyKey, err := dummyAuthorityKey()
	if err != nil {
		return nil, err
	}
	oidc, err := newOIDCGate(cfg, nowFn)
	if err != nil {
		return nil, err
	}
	webClient, err := cfg.webClientOrigin()
	if err != nil {
		return nil, err
	}
	enrolHash := sha256.Sum256([]byte(cfg.EnrolToken))
	cfg.EnrolToken = ""
	return &Server{
		cfg: cfg, store: store, enrolHash: enrolHash, enrolInvites: enrolInvites, recoveries: recoveries, webClient: webClient,
		logger: logger, now: nowFn, mailbox: newMailbox(cfg), limits: newLimiters(cfg),
		relay: relay, uploads: make(chan struct{}, maxConcurrentUploads),
		webOrigins: webOrigins, webOriginSet: webOriginSet,
		registerCeremonies: newCeremonyStore(maxPasskeyRegisterCeremonies, maxPasskeyRegisterPerAccount),
		loginCeremonies:    newCeremonyStore(maxPasskeyLoginCeremonies, maxPasskeyLoginPerSource),
		oidc:               oidc,
		started:            started,
		publicAddress:      publicAddress,
		proofs:             newProofReplay(),
		nonces:             newNonceStore(),
		challenges:         newAuthorityStore(),
		dummyKey:           dummyKey,
	}, nil
}

func (s *Server) RunMaintenance(ctx context.Context) {
	ticker := time.NewTicker(maintenanceInterval)
	defer ticker.Stop()
	s.Maintain()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.Maintain()
		}
	}
}

// Maintain runs one cleanup pass. Request-driven hosts cannot run a background ticker.
func (s *Server) Maintain() {
	now := s.now()
	if err := s.store.purge(now); err != nil {
		s.logger.Print("account or library cleanup failed")
	}
	if err := s.enrolInvites.sweep(now); err != nil {
		s.logger.Print("invite cleanup failed")
	}
	s.mailbox.sweep(now)
	s.limits.sweep(now)
	s.registerCeremonies.sweep(now)
	s.loginCeremonies.sweep(now)
	s.proofs.sweep(now)
	s.nonces.sweep(now)
	s.challenges.sweep(now)
	if s.oidc != nil {
		s.oidc.sweep(now)
	}
	if err := s.relay.sweep(now); err != nil {
		s.logger.Print("wake limit cleanup failed")
	}
}

type route struct {
	name string
	key  recordKey
}

func matchRoute(r *http.Request) route {
	if _, ok := requestRawPath(r); !ok {
		return route{name: "bad-path"}
	}
	switch r.Method + " " + r.URL.Path {
	case "GET /v1/info":
		return route{name: "info"}
	case "POST /v1/oauth/challenge":
		return route{name: "oauth-challenge"}
	case "POST /v1/oauth/token":
		return route{name: "oauth-token"}
	case "POST /v1/accounts":
		return route{name: "create-account"}
	case "GET /v1/grants":
		return route{name: "list-grants"}
	case "GET /v1/devices":
		return route{name: "list-devices"}
	case "POST /v1/devices/approve":
		return route{name: "approve-device"}
	case "POST /v1/devices/wrap-key":
		return route{name: "set-wrap-key"}
	case "GET /v1/devices/self/wrap":
		return route{name: "get-self-wrap"}
	case "DELETE /v1/devices/self/wrap":
		return route{name: "ack-self-wrap"}
	case "POST /v1/account/rotate":
		return route{name: "rotate-account"}
	case "POST /v1/recovery":
		return route{name: "set-recovery"}
	case "POST /v1/recovery/fetch":
		return route{name: "recovery-fetch"}
	case "POST /v1/recovery/replace":
		return route{name: "replace-recovery"}
	case "GET /v1/changes":
		return route{name: "changes"}
	case "GET /v1/records":
		return route{name: "list-records"}
	case "POST /v1/pairing/request":
		return route{name: "pairing-request"}
	case "POST /v1/pairing/response":
		return route{name: "pairing-response"}
	case "POST /v1/pairing/fetch":
		return route{name: "pairing-fetch"}
	case "POST /v1/push":
		return route{name: "push"}
	case "GET /v1/inbox/key":
		return route{name: "get-inbox-key"}
	case "PUT /v1/inbox/key":
		return route{name: "put-inbox-key"}
	case "POST /v1/inbox/tokens":
		return route{name: "create-inbox-token"}
	case "GET /v1/inbox/tokens":
		return route{name: "list-inbox-tokens"}
	case "POST /v1/inbox":
		return route{name: "post-inbox"}
	case "POST /v1/inbox/email":
		return route{name: "post-inbox-email"}
	case "GET /v1/inbox":
		return route{name: "list-inbox"}
	case "POST /v1/shares":
		return route{name: "create-share"}
	case "GET /v1/shares":
		return route{name: "list-shares"}
	case "POST /v1/web/oidc/challenge":
		return route{name: "oidc-challenge"}
	case "POST /v1/web/oidc/exchange":
		return route{name: "oidc-exchange"}
	case "GET /v1/web/passkeys":
		return route{name: "list-passkeys"}
	case "POST /v1/web/passkeys/register/begin":
		return route{name: "passkey-register-begin"}
	case "POST /v1/web/passkeys/register/finish":
		return route{name: "passkey-register-finish"}
	case "POST /v1/web/passkeys/login/begin":
		return route{name: "passkey-login-begin"}
	case "POST /v1/web/passkeys/login/finish":
		return route{name: "passkey-login-finish"}
	}
	if id, found := strings.CutPrefix(r.URL.Path, "/v1/inbox/tokens/"); found &&
		r.Method == http.MethodDelete && id != "" && !strings.Contains(id, "/") {
		return route{name: "delete-inbox-token", key: recordKey{ID: id}}
	}
	if id, found := strings.CutPrefix(r.URL.Path, "/v1/inbox/"); found &&
		r.Method == http.MethodDelete && id != "" && !strings.Contains(id, "/") {
		return route{name: "delete-inbox", key: recordKey{ID: id}}
	}
	if rest, found := strings.CutPrefix(r.URL.Path, "/v1/shares/"); found {
		if id, ok := strings.CutSuffix(rest, "/open"); ok && id != "" && !strings.Contains(id, "/") {
			if r.Method == http.MethodPost {
				return route{name: "open-share", key: recordKey{ID: id}}
			}
			return route{name: "unknown"}
		}
		if rest != "" && !strings.Contains(rest, "/") {
			switch r.Method {
			case http.MethodGet:
				return route{name: "get-share", key: recordKey{ID: rest}}
			case http.MethodDelete:
				return route{name: "delete-share", key: recordKey{ID: rest}}
			}
		}
	}
	if id, found := strings.CutPrefix(r.URL.Path, "/v1/grants/"); found &&
		r.Method == http.MethodDelete && id != "" && !strings.Contains(id, "/") {
		return route{name: "delete-grant", key: recordKey{ID: id}}
	}
	if rest, found := strings.CutPrefix(r.URL.Path, "/v1/web/passkeys/"); found {
		if id, ok := strings.CutSuffix(rest, "/seed"); ok && id != "" && !strings.Contains(id, "/") {
			if r.Method == http.MethodPut {
				return route{name: "update-passkey-seed", key: recordKey{ID: id}}
			}
			return route{name: "unknown"}
		}
		if rest != "" && !strings.Contains(rest, "/") && r.Method == http.MethodDelete {
			return route{name: "delete-passkey", key: recordKey{ID: rest}}
		}
	}
	if rest, found := strings.CutPrefix(r.URL.Path, "/v1/records/"); found {
		collection, id, _ := strings.Cut(rest, "/")
		switch r.Method {
		case http.MethodGet:
			return route{"get-record", recordKey{collection, id}}
		case http.MethodPut:
			return route{"put-record", recordKey{collection, id}}
		}
	}
	if id, found := strings.CutPrefix(r.URL.Path, "/v1/files/"); found {
		if fileID, upload := strings.CutSuffix(id, "/upload"); upload && fileID != "" && !strings.Contains(fileID, "/") {
			switch r.Method {
			case http.MethodPost:
				return route{name: "start-file-upload", key: recordKey{ID: fileID}}
			case http.MethodPatch:
				return route{name: "append-file-upload", key: recordKey{ID: fileID}}
			case http.MethodDelete:
				return route{name: "cancel-file-upload", key: recordKey{ID: fileID}}
			}
			return route{name: "unknown"}
		}
		switch r.Method {
		case http.MethodGet:
			return route{name: "get-file", key: recordKey{ID: id}}
		case http.MethodPut:
			return route{name: "put-file", key: recordKey{ID: id}}
		case http.MethodDelete:
			return route{name: "delete-file", key: recordKey{ID: id}}
		}
	}
	if libRoute, matched := matchLibraryRoute(r.Method, r.URL.Path); matched {
		return libRoute
	}
	return route{name: "unknown"}
}

type responseLog struct {
	http.ResponseWriter
	status int
	size   int64
}

func (w *responseLog) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (w *responseLog) WriteHeader(status int) {
	if w.status == 0 {
		w.status = status
		w.ResponseWriter.WriteHeader(status)
	}
}

func (w *responseLog) Write(data []byte) (int, error) {
	w.WriteHeader(http.StatusOK)
	n, err := w.ResponseWriter.Write(data)
	w.size += int64(n)
	return n, err
}

func logMethod(method string) string {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodPatch,
		http.MethodDelete, http.MethodConnect, http.MethodOptions, http.MethodTrace:
		return method
	default:
		return "OTHER"
	}
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	res := &responseLog{ResponseWriter: w}
	route := matchRoute(r)
	defer func() {
		status := res.status
		if status == 0 {
			status = http.StatusInternalServerError
		}
		s.logger.Printf("method=%s route=%s status=%d size=%d duration=%s",
			logMethod(r.Method), route.name, status, res.size, time.Since(start))
	}()
	s.serve(res, r, route)
}

func (s *Server) serve(w http.ResponseWriter, r *http.Request, route route) {
	if route.name == "bad-path" {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if delay := s.limits.client(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	if hasOrigin(r) {
		if r.Method == http.MethodOptions {
			w.Header().Add("Vary", "Origin")
			w.Header().Add("Vary", "Access-Control-Request-Method")
			w.Header().Add("Vary", "Access-Control-Request-Headers")
			policy, ok := s.allowedOrigin(r)
			if !ok {
				fail(w, http.StatusForbidden, "forbidden")
				return
			}
			w.Header().Set("Access-Control-Allow-Origin", policy.origin)
			w.Header().Set("Access-Control-Allow-Methods", corsAllowMethods)
			w.Header().Set("Access-Control-Allow-Headers", corsAllowHeaders)
			w.Header().Set("Access-Control-Max-Age", corsMaxAge)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.Header().Add("Vary", "Origin")
		policy, allowed := s.allowedOrigin(r)
		// An inbox post carries its own bearer token, never a browser grant, and the browser extension
		// sends its own chrome-extension:// or moz-extension:// origin, which differs per install.
		inboxFromExtension := route.name == "post-inbox" && isExtensionOrigin(r)
		if route.name != "create-account" && !inboxFromExtension && !allowed {
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
		if allowed {
			w.Header().Set("Access-Control-Allow-Origin", policy.origin)
			w.Header().Set("Access-Control-Expose-Headers", corsExposeHeaders)
		}
	}
	switch route.name {
	case "unknown":
		fail(w, http.StatusNotFound, "not-found")
		return
	case "info":
		if !withoutBody(w, r) {
			return
		}
		var oidcInfo *oidcInfoResponse
		if s.oidc != nil {
			oidcInfo = &oidcInfoResponse{Issuer: s.oidc.issuer, ClientID: s.oidc.clientID}
		}
		respond(w, http.StatusOK, infoResponse{
			Versions: []int{1}, MaxRecordBytes: s.cfg.MaxRecordBytes, MaxFileBytes: s.cfg.MaxFileBytes,
			MaxWaitSeconds: s.cfg.MaxWaitSeconds, Push: s.cfg.RelayURL != "", OIDC: oidcInfo,
			Web: s.webClient, Features: serverFeatures, ResumableUpload: true,
		})
		return
	case "oidc-challenge":
		s.oidcChallenge(w, r)
		return
	case "oidc-exchange":
		s.oidcExchange(w, r)
		return
	case "oauth-challenge":
		s.nonceRoute(w, r, s.oauthChallenge)
		return
	case "oauth-token":
		s.nonceRoute(w, r, s.oauthToken)
		return
	case "passkey-login-begin":
		s.nonceRoute(w, r, s.passkeyLoginBegin)
		return
	case "passkey-login-finish":
		s.passkeyLoginFinish(w, r)
		return
	case "recovery-fetch":
		if hasOrigin(r) && !s.allowOIDC(w, r, oidcNeedUnbound, "", [32]byte{}) {
			return
		}
		s.recoveryFetch(w, r)
		return
	case "pairing-request", "pairing-response", "pairing-fetch":
		if hasOrigin(r) && !s.allowOIDC(w, r, oidcNeedUnbound, "", [32]byte{}) {
			return
		}
		s.pairing(w, r, strings.TrimPrefix(route.name, "pairing-"))
		return
	case "create-account":
		s.nonceRoute(w, r, s.createAccount)
		return
	case "get-share", "open-share":
		s.publicShare(w, r, route.key.ID, route.name == "open-share")
		return
	case "post-inbox":
		s.postInbox(w, r)
		return
	case "post-inbox-email":
		s.postInboxEmail(w, r)
		return
	}

	class := accessSession
	switch route.name {
	case "push", "put-inbox-key":
		class = accessAccount
	case "list-inbox-tokens", "create-inbox-token", "delete-inbox-token", "approve-device",
		"set-wrap-key", "ack-self-wrap", "rotate-account", "set-recovery", "replace-recovery",
		"passkey-register-begin", "passkey-register-finish", "update-passkey-seed", "delete-passkey":
		class = accessAccountBrowser
	}
	caller, ok := s.authorize(w, r, class)
	if !ok {
		return
	}
	if (r.Method == http.MethodGet || r.Method == http.MethodDelete) && !withoutBody(w, r) {
		return
	}
	a := caller.account
	switch route.name {
	case "changes":
		s.changes(w, r, caller)
	case "list-records":
		s.listRecords(w, r, a)
	case "get-record":
		s.getRecord(w, r, a, route.key)
	case "put-record":
		s.putRecord(w, r, a, route.key)
	case "get-file":
		s.getFile(w, r, a, route.key.ID)
	case "put-file":
		s.putFile(w, r, a, route.key.ID)
	case "delete-file":
		s.deleteFile(w, r, a, route.key.ID)
	case "start-file-upload":
		s.startFileUpload(w, r, a, route.key.ID)
	case "append-file-upload":
		s.appendFileUpload(w, r, a, route.key.ID)
	case "cancel-file-upload":
		s.cancelFileUpload(w, a, route.key.ID)
	case "push":
		s.push(w, r)
	case "get-inbox-key":
		s.getInboxKey(w, a)
	case "put-inbox-key":
		s.putInboxKey(w, r, a)
	case "create-inbox-token":
		s.createInboxToken(w, r, a)
	case "list-inbox-tokens":
		s.listInboxTokens(w, r, a)
	case "delete-inbox-token":
		s.deleteInboxToken(w, r, a, route.key.ID)
	case "list-inbox":
		s.listInbox(w, r, a)
	case "delete-inbox":
		s.deleteInbox(w, r, a, route.key.ID)
	case "create-share":
		s.createShare(w, r, a)
	case "list-shares":
		s.listShares(w, r, a)
	case "delete-share":
		s.deleteShare(w, r, a, route.key.ID)
	case "list-grants":
		s.listGrants(w, r, a)
	case "delete-grant":
		s.deleteGrant(w, r, caller, route.key.ID)
	case "list-devices":
		s.listDevices(w, caller)
	case "approve-device":
		s.approveDevice(w, r, a)
	case "set-wrap-key":
		s.setWrapKey(w, r, caller)
	case "get-self-wrap":
		s.selfWrap(w, caller)
	case "ack-self-wrap":
		s.ackWrap(w, caller)
	case "rotate-account":
		s.rotate(w, r, caller)
	case "set-recovery":
		s.setRecovery(w, r, a)
	case "replace-recovery":
		s.replaceRecovery(w, r, a)
	case "list-passkeys":
		s.listPasskeys(w, r, a)
	case "passkey-register-begin":
		s.passkeyRegisterBegin(w, r, a)
	case "passkey-register-finish":
		s.passkeyRegisterFinish(w, r, a, caller.grant.thumb)
	case "update-passkey-seed":
		s.updatePasskeySeed(w, r, a, route.key.ID)
	case "delete-passkey":
		s.deletePasskey(w, r, a, route.key.ID)
	case "create-library":
		s.createLibrary(w, r, a)
	case "list-libraries":
		s.listLibraries(w, r, a)
	case "get-library":
		s.getLibrary(w, r, a, route.key.ID)
	case "delete-library":
		s.deleteLibrary(w, r, a, route.key.ID)
	case "create-library-invite":
		s.createLibraryInvite(w, r, a, route.key.ID)
	case "preview-library-invite":
		s.previewLibraryInvite(w, r, a, route.key.ID)
	case "accept-library-invite":
		s.acceptLibraryInvite(w, r, a, route.key.ID)
	case "leave-library":
		s.leaveLibrary(w, r, a, route.key.Collection, route.key.ID)
	case "rotate-library":
		s.rotateLibrary(w, r, a, route.key.ID)
	case "activate-library":
		s.activateLibrary(w, r, a, route.key.ID)
	case "library-history":
		s.libraryHistory(w, a, route.key.ID)
	case "get-library-rotation":
		s.getLibraryRotation(w, a, route.key.Collection, route.key.ID)
	case "library-changes":
		s.libraryChanges(w, r, a, route.key.ID)
	case "get-library-snippet":
		s.getLibrarySnippet(w, r, a, route.key.Collection, route.key.ID)
	case "put-library-snippet":
		s.putLibrarySnippet(w, r, a, route.key.Collection, route.key.ID)
	}
}

// extensionOriginPrefixes are the origin schemes Chrome and Firefox give a browser extension.
var extensionOriginPrefixes = []string{"chrome-extension://", "moz-extension://"}

func isExtensionOrigin(r *http.Request) bool {
	origins := r.Header.Values("Origin")
	if len(origins) != 1 {
		return false
	}
	return slices.ContainsFunc(extensionOriginPrefixes, func(prefix string) bool {
		return strings.HasPrefix(origins[0], prefix)
	})
}

func (s *Server) allowedOrigin(r *http.Request) (webOriginPolicy, bool) {
	origins := r.Header.Values("Origin")
	if len(origins) != 1 {
		return webOriginPolicy{}, false
	}
	policy, ok := s.webOriginSet[origins[0]]
	return policy, ok
}

type infoResponse struct {
	Versions        []int             `json:"versions"`
	MaxRecordBytes  int64             `json:"maxRecordBytes"`
	MaxFileBytes    int64             `json:"maxFileBytes"`
	MaxWaitSeconds  int               `json:"maxWaitSeconds"`
	Push            bool              `json:"push"`
	OIDC            *oidcInfoResponse `json:"oidc,omitempty"`
	Web             string            `json:"web,omitempty"`
	Features        []string          `json:"features"`
	ResumableUpload bool              `json:"resumableUpload"`
}

func respond[T interface{}](w http.ResponseWriter, status int, value T) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	// A failed write means the client is gone; there is nothing left to tell it. Returning instead of
	// panicking keeps callers that answer while holding a lock from leaving it held.
	_ = json.NewEncoder(w).Encode(value)
}

func fail(w http.ResponseWriter, status int, code string) {
	respond(w, status, errorResponse{Error: code})
}

type errorResponse struct {
	Error string `json:"error"`
}

func storeError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, errQuota):
		fail(w, http.StatusRequestEntityTooLarge, "quota-exceeded")
	case errors.Is(err, errItemTooLarge):
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
	case errors.Is(err, errExists):
		fail(w, http.StatusConflict, "exists")
	case errors.Is(err, errFull):
		slowDown(w, time.Minute)
	case errors.Is(err, errForbidden):
		fail(w, http.StatusForbidden, "forbidden")
	case errors.Is(err, errGrantRevoked):
		failAccessToken(w)
	default:
		fail(w, http.StatusInternalServerError, "internal")
	}
}

func slowDown(w http.ResponseWriter, delay time.Duration) {
	seconds := max(1, int64(delay/time.Second))
	if delay > time.Second && delay%time.Second != 0 {
		seconds++
	}
	w.Header().Set("Retry-After", strconv.FormatInt(seconds, 10))
	fail(w, http.StatusTooManyRequests, "slow-down")
}

func readBody(w http.ResponseWriter, r *http.Request, limit int64) ([]byte, bool) {
	if r.ContentLength > limit {
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return nil, false
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, limit))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			fail(w, http.StatusRequestEntityTooLarge, "too-large")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return nil, false
	}
	return data, true
}

func withoutBody(w http.ResponseWriter, r *http.Request) bool {
	if r.Body == nil || r.Body == http.NoBody {
		return true
	}
	if r.ContentLength <= 0 {
		var byteRead [1]byte
		if n, err := io.ReadFull(r.Body, byteRead[:]); n == 0 && err == io.EOF {
			return true
		}
	}
	fail(w, http.StatusBadRequest, "bad-request")
	return false
}

func decodeJSON[T interface{}](w http.ResponseWriter, r *http.Request, limit int64) (T, bool) {
	var value T
	data, ok := readBody(w, r, limit)
	if !ok {
		return value, false
	}
	if err := jsonv2.Unmarshal(data, &value, jsonv2.RejectUnknownMembers(true)); err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return value, false
	}
	return value, true
}

func decodeBinary(text string) ([]byte, bool) {
	if strings.ContainsAny(text, "\r\n") {
		return nil, false
	}
	data, err := binaryEncoding.DecodeString(text)
	return data, err == nil
}

func validID(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

func validCollection(collection string) bool {
	if len(collection) < 1 || len(collection) > 32 {
		return false
	}
	for _, c := range collection {
		if !(c >= 'a' && c <= 'z' || c == '-') {
			return false
		}
	}
	return true
}
