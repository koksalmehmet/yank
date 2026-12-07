// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package relay

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

const (
	productionAPNs   = "https://api.push.apple.com:443"
	sandboxAPNs      = "https://api.sandbox.push.apple.com:443"
	apnsTimeout      = 10 * time.Second
	apnsPayloadLimit = 4096
	clipLifetime     = 24 * time.Hour
	providerRefresh  = 50 * time.Minute
	clip             = "clip"
	notice           = "notice"
	wake             = "wake"
)

var errInvalidDeviceToken = errors.New("invalid Apple device token")

type providerToken struct {
	mu       sync.Mutex
	key      *ecdsa.PrivateKey
	keyID    string
	teamID   string
	now      func() time.Time
	value    string
	issuedAt time.Time
}

func (p *providerToken) current() (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.now()
	if p.value != "" && now.Sub(p.issuedAt) < providerRefresh {
		return p.value, nil
	}
	header, err := json.Marshal(struct {
		Algorithm string `json:"alg"`
		KeyID     string `json:"kid"`
	}{"ES256", p.keyID})
	if err != nil {
		return "", err
	}
	claims, err := json.Marshal(struct {
		Issuer   string `json:"iss"`
		IssuedAt int64  `json:"iat"`
	}{p.teamID, now.Unix()})
	if err != nil {
		return "", err
	}
	encoding := base64.RawURLEncoding
	unsigned := encoding.EncodeToString(header) + "." + encoding.EncodeToString(claims)
	digest := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, p.key, digest[:])
	if err != nil {
		return "", err
	}
	var signature [2 * sha256.Size]byte
	r.FillBytes(signature[:sha256.Size])
	s.FillBytes(signature[sha256.Size:])
	p.value = unsigned + "." + encoding.EncodeToString(signature[:])
	p.issuedAt = now
	return p.value, nil
}

func parseKey(data []byte) (*ecdsa.PrivateKey, error) {
	block, rest := pem.Decode(data)
	if block == nil || block.Type != "PRIVATE KEY" || len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("expected a PKCS#8 PEM private key")
	}
	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("invalid PKCS#8 private key")
	}
	privateKey, ok := key.(*ecdsa.PrivateKey)
	if !ok || privateKey.Curve != elliptic.P256() {
		return nil, errors.New("expected an ECDSA P-256 private key")
	}
	return privateKey, nil
}

type appleClient struct {
	client        *http.Client
	provider      *providerToken
	topic         string
	productionURL string
	sandboxURL    string
}

func newAppleClient(config Config, now func() time.Time) (*appleClient, error) {
	data, err := os.ReadFile(config.keyPath)
	if err != nil {
		return nil, errors.New("cannot read YANK_RELAY_APNS_KEY_FILE")
	}
	key, err := parseKey(data)
	if err != nil {
		return nil, err
	}
	protocols := new(http.Protocols)
	protocols.SetHTTP2(true)
	return &appleClient{
		client: &http.Client{
			Transport: &http.Transport{
				Protocols: protocols,
				TLSClientConfig: &tls.Config{
					MinVersion: tls.VersionTLS12,
					VerifyConnection: func(state tls.ConnectionState) error {
						if state.NegotiatedProtocol != "h2" {
							return errors.New("Apple connection did not negotiate HTTP/2")
						}
						return nil
					},
				},
				IdleConnTimeout: 90 * time.Second,
			},
			Timeout: apnsTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
		provider:      &providerToken{key: key, keyID: config.keyID, teamID: config.teamID, now: now},
		topic:         config.topic,
		productionURL: productionAPNs,
		sandboxURL:    sandboxAPNs,
	}, nil
}

func applePayload(kind, sealed string) ([]byte, error) {
	if kind == wake {
		return []byte(`{"aps":{"content-available":1}}`), nil
	}
	type alert struct {
		Title string `json:"title"`
		Body  string `json:"body"`
	}
	type aps struct {
		Alert          alert `json:"alert"`
		MutableContent int   `json:"mutable-content"`
	}
	body := "A clip was sent to this device."
	if kind == notice {
		body = "Yank has a notice for this device."
	}
	return json.Marshal(struct {
		APS  aps    `json:"aps"`
		Yank string `json:"yank"`
	}{
		APS: aps{
			Alert:          alert{Title: "Yank", Body: body},
			MutableContent: 1,
		},
		Yank: sealed,
	})
}

func (a *appleClient) send(ctx context.Context, to destination, kind string, payload []byte) error {
	provider, err := a.provider.current()
	if err != nil {
		return err
	}
	endpoint := a.productionURL
	if to.environment == sandbox {
		endpoint = a.sandboxURL
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint+"/3/device/"+to.token, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	pushType, priority := "alert", "10"
	expiration := strconv.FormatInt(a.provider.now().Add(clipLifetime).Unix(), 10)
	if kind == wake {
		pushType, priority, expiration = "background", "5", "0"
	}
	request.Header.Set("Authorization", "bearer "+provider)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("apns-topic", a.topic)
	request.Header.Set("apns-push-type", pushType)
	request.Header.Set("apns-priority", priority)
	request.Header.Set("apns-expiration", expiration)
	response, err := a.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode == http.StatusOK {
		return nil
	}
	var failure struct {
		Reason string `json:"reason"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, apnsPayloadLimit)).Decode(&failure); err != nil {
		return errors.New("invalid Apple rejection response")
	}
	if (response.StatusCode == http.StatusGone && failure.Reason == "Unregistered") ||
		(response.StatusCode == http.StatusBadRequest && failure.Reason == "BadDeviceToken") {
		return errInvalidDeviceToken
	}
	return errors.New("Apple rejected the push")
}
