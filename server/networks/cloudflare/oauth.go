package cloudflare

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	issuer          = "https://dash.cloudflare.com"
	callbackAddress = "127.0.0.1:45793"
	callbackPath    = "/cloudflare/callback"
	// RedirectURI is the exact redirect URL to register with Cloudflare.
	RedirectURI = "http://" + callbackAddress + callbackPath
	// Public PKCE identifiers, shared by all builds. Operators can override
	// these independently when using their own Cloudflare registrations.
	deviceClientID = "ab81c5a54b7bc005b200cbec6178b1d3"
	serverClientID = "8b71981c472de37fcb26cd67902debe2"

	workerScopes = "account-settings.read workers-scripts.metadata_read"
	// Custom domains can belong to a Tunnel or a Worker.
	Scopes = workerScopes + " argotunnel.read"

	signInTimeout   = 3 * time.Minute
	callbackTimeout = 5 * time.Second
	requestTimeout  = 12 * time.Second
)

func authorize(ctx context.Context, clientID, scopes string, signIn func(string) error) (string, error) {
	if strings.TrimSpace(clientID) == "" {
		return "", errors.New("Cloudflare sign-in needs an OAuth client ID")
	}
	if signIn == nil {
		return "", errors.New("Cloudflare sign-in needs a browser")
	}
	ctx, cancel := context.WithTimeout(ctx, signInTimeout)
	defer cancel()

	state := oauthNonce()
	verifier := oauthNonce()
	challenge := sha256.Sum256([]byte(verifier))
	query := url.Values{
		"client_id":             {clientID},
		"response_type":         {"code"},
		"redirect_uri":          {RedirectURI},
		"scope":                 {scopes},
		"state":                 {state},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(challenge[:])},
		"code_challenge_method": {"S256"},
	}
	code, err := receiveCode(ctx, state, issuer+"/oauth2/auth?"+query.Encode(), scopes, signIn)
	if err != nil {
		return "", err
	}
	return exchangeCode(ctx, clientID, code, verifier)
}

func oauthNonce() string {
	var random [32]byte
	rand.Read(random[:])
	return base64.RawURLEncoding.EncodeToString(random[:])
}

func receiveCode(ctx context.Context, state, authorizationURL, scopes string, signIn func(string) error) (string, error) {
	address := callbackAddress
	// Only the operator image sets this flag. Docker publishes this single
	// callback on the host's loopback. The registered redirect remains fixed.
	if (scopes == TunnelScopes || scopes == ProvisionScopes) && os.Getenv("YANK_CONTAINER_CALLBACK") == "1" {
		address = "0.0.0.0:45793"
	}
	listener, err := (&net.ListenConfig{}).Listen(ctx, "tcp4", address)
	if err != nil {
		return "", fmt.Errorf("open Cloudflare sign-in callback: %w", err)
	}
	defer listener.Close()

	code := make(chan string, 1)
	var received sync.Once
	callback := &http.Server{
		ReadHeaderTimeout: callbackTimeout,
		ReadTimeout:       callbackTimeout,
		WriteTimeout:      callbackTimeout,
		ErrorLog:          log.New(io.Discard, "", 0),
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Referrer-Policy", "no-referrer")
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			if r.Method != http.MethodGet || r.Host != callbackAddress || r.URL.Path != callbackPath {
				http.NotFound(w, r)
				return
			}
			parameters, err := url.ParseQuery(r.URL.RawQuery)
			responseIssuer := parameters["iss"]
			if err != nil || len(parameters["state"]) != 1 ||
				subtle.ConstantTimeCompare([]byte(state), []byte(parameters.Get("state"))) != 1 ||
				(len(responseIssuer) > 0 && (len(responseIssuer) != 1 || responseIssuer[0] != issuer)) {
				http.Error(w, "This Cloudflare sign-in link has expired or is invalid.", http.StatusBadRequest)
				return
			}
			var result string
			if len(parameters["code"]) == 1 && len(parameters["error"]) == 0 {
				result = parameters.Get("code")
			}
			if result == "" {
				w.WriteHeader(http.StatusBadRequest)
				io.WriteString(w, "Cloudflare sign-in was declined or could not be completed. Return to Yank to try again.")
			} else {
				io.WriteString(w, "Cloudflare authorized Yank. You can close this tab and return to Yank.")
			}
			received.Do(func() {
				code <- result
			})
		}),
	}
	defer func() {
		shutdown, cancel := context.WithTimeout(context.WithoutCancel(ctx), callbackTimeout)
		defer cancel()
		if callback.Shutdown(shutdown) != nil {
			callback.Close()
		}
	}()
	serverDone := make(chan error, 1)
	go func() {
		serverDone <- callback.Serve(listener)
	}()
	if err := signIn(authorizationURL); err != nil {
		return "", errors.New("could not open Cloudflare sign-in in your browser")
	}
	select {
	case result := <-code:
		if result == "" {
			return "", errors.New("Cloudflare sign-in was declined or could not be completed")
		}
		return result, nil
	case <-serverDone:
		return "", errors.New("Cloudflare sign-in callback closed unexpectedly")
	case <-ctx.Done():
		return "", fmt.Errorf("wait for Cloudflare sign-in: %w", ctx.Err())
	}
}

var httpClient = &http.Client{
	Timeout: requestTimeout,
	CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
		return http.ErrUseLastResponse
	},
}

func exchangeCode(ctx context.Context, clientID, code, verifier string) (string, error) {
	form := url.Values{
		"client_id":     {clientID},
		"grant_type":    {"authorization_code"},
		"redirect_uri":  {RedirectURI},
		"code":          {code},
		"code_verifier": {verifier},
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, issuer+"/oauth2/token", strings.NewReader(form.Encode()))
	if err != nil {
		return "", errors.New("could not prepare the Cloudflare authorization request")
	}
	request.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	request.Header.Set("Accept", "application/json")
	var token struct {
		AccessToken string `json:"access_token"`
		TokenType   string `json:"token_type"`
	}
	if err := readJSON(request, "exchange the Cloudflare authorization code", &token); err != nil {
		return "", err
	}
	if token.AccessToken == "" || !strings.EqualFold(token.TokenType, "bearer") {
		return "", errors.New("Cloudflare did not issue a bearer access token")
	}
	return token.AccessToken, nil
}
