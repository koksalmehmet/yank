// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

const (
	sendKeyPrefixV1     = "yank-send-key-1:"
	sendKeyPrefixV2     = "yank-send-key-2:"
	sendTimeout         = 30 * time.Second
	userAgent           = "yank-send"
	maxErrorBody        = 4096
	tokenSize           = 32
	maxCustomHeaders    = 8
	maxHeaderValueBytes = 4096
)

type customHeader struct {
	name  string
	value string
}

var errRedirect = errors.New("redirect")

var binaryEncoding = base64.RawURLEncoding.Strict()

type sendKeyV1 struct {
	Server   string `json:"server"`
	Account  string `json:"account"`
	Token    string `json:"token"`
	Name     string `json:"name"`
	Kind     string `json:"kind"`
	InboxKey string `json:"inboxKey"`
}

type sendKeyV2 struct {
	Server      string `json:"server"`
	Account     string `json:"account"`
	Token       string `json:"token"`
	Name        string `json:"name"`
	Kind        string `json:"kind"`
	InboxRecord string `json:"inboxRecord"`
}

type parsedKey struct {
	server     string
	account    string
	token      string
	name       string
	kind       string
	inboxKey   []byte
	inboxXWing []byte
}

func (k parsedKey) wipe() {
	clear(k.inboxKey)
	clear(k.inboxXWing)
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "yank-send: %s\n", err.Error())
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) > 0 && args[0] == "mcp" {
		return runMCP(args[1:])
	}
	fs := flag.NewFlagSet("yank-send", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	keyFile := fs.String("key-file", "", "file containing the send key")
	title := fs.String("title", "", "optional title")
	headerFile := fs.String("header-file", "", "file containing custom request headers, one Name: value per line")
	if err := fs.Parse(args); err != nil {
		return errors.New("usage: yank-send [--key-file path] [--header-file path] [--title title] [text]")
	}
	if fs.NArg() > 1 {
		return errors.New("usage: yank-send [--key-file path] [--header-file path] [--title title] [text]")
	}
	headers, err := loadCustomHeaders(*headerFile)
	if err != nil {
		return err
	}
	key, err := loadKey(*keyFile, false)
	if err != nil {
		return err
	}
	defer key.wipe()
	text, err := readText(fs.Args())
	if err != nil {
		return err
	}
	defer clear(text)
	if err := validateText(text, *title); err != nil {
		return err
	}
	if err := postItem(key, headers, string(text), *title); err != nil {
		return err
	}
	fmt.Fprintln(os.Stdout, "accepted")
	return nil
}

func loadKey(path string, requireAgent bool) (parsedKey, error) {
	raw, err := readKeyMaterial(path)
	if err != nil {
		return parsedKey{}, err
	}
	defer clear(raw)
	return parseSendKey(raw, requireAgent)
}

func readKeyMaterial(path string) ([]byte, error) {
	if path != "" {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, errors.New("cannot read the send key file")
		}
		return data, nil
	}
	value, ok := os.LookupEnv("YANK_SEND_KEY")
	if !ok || strings.TrimSpace(value) == "" {
		return nil, errors.New("set YANK_SEND_KEY or pass --key-file")
	}
	return []byte(value), nil
}

func parseSendKey(raw []byte, requireAgent bool) (parsedKey, error) {
	text := strings.TrimSpace(string(raw))
	if rest, ok := strings.CutPrefix(text, sendKeyPrefixV1); ok {
		if rest == "" {
			return parsedKey{}, errors.New("the send key is not valid")
		}
		return parseSendKeyV1(rest, requireAgent)
	}
	if rest, ok := strings.CutPrefix(text, sendKeyPrefixV2); ok {
		if rest == "" {
			return parsedKey{}, errors.New("the send key is not valid")
		}
		return parseSendKeyV2(rest, requireAgent)
	}
	return parsedKey{}, errors.New("the send key is not a yank-send-key-1 or yank-send-key-2 key")
}

func decodeSendKeyJSON(rest string, dest any) error {
	decoded, err := binaryEncoding.DecodeString(rest)
	if err != nil {
		return errors.New("the send key is not valid")
	}
	defer clear(decoded)
	dec := json.NewDecoder(bytes.NewReader(decoded))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dest); err != nil || dec.More() {
		return errors.New("the send key is not valid")
	}
	return nil
}

func parseSendKeyV1(rest string, requireAgent bool) (parsedKey, error) {
	var body sendKeyV1
	if err := decodeSendKeyJSON(rest, &body); err != nil {
		return parsedKey{}, err
	}
	inboxKey, err := binaryEncoding.DecodeString(body.InboxKey)
	if err != nil || len(inboxKey) != tokenSize {
		clear(inboxKey)
		return parsedKey{}, errors.New("the send key is not valid")
	}
	key, err := finishSendKey(body.Server, body.Account, body.Token, body.Name, body.Kind, requireAgent, inboxKey, nil)
	if err != nil {
		clear(inboxKey)
		return parsedKey{}, err
	}
	return key, nil
}

func parseSendKeyV2(rest string, requireAgent bool) (parsedKey, error) {
	var body sendKeyV2
	if err := decodeSendKeyJSON(rest, &body); err != nil {
		return parsedKey{}, err
	}
	record, err := binaryEncoding.DecodeString(body.InboxRecord)
	if err != nil {
		clear(record)
		return parsedKey{}, errors.New("the send key is not valid")
	}
	defer clear(record)
	inboxKey, inboxXWing, ok := syncserver.InboxRecordKeys(record)
	if !ok {
		clear(inboxKey)
		clear(inboxXWing)
		return parsedKey{}, errors.New("the send key is not valid")
	}
	key, err := finishSendKey(body.Server, body.Account, body.Token, body.Name, body.Kind, requireAgent, inboxKey, inboxXWing)
	if err != nil {
		clear(inboxKey)
		clear(inboxXWing)
		return parsedKey{}, err
	}
	return key, nil
}

func finishSendKey(server, account, token, name, kind string, requireAgent bool, inboxKey, inboxXWing []byte) (parsedKey, error) {
	invalid := errors.New("the send key is not valid")
	tokenRaw, err := binaryEncoding.DecodeString(token)
	if err != nil || len(tokenRaw) != tokenSize {
		clear(tokenRaw)
		return parsedKey{}, invalid
	}
	clear(tokenRaw)
	if !validServer(server) || !validAccount(account) || !validName(name) || (kind != "webhook" && kind != "agent") {
		return parsedKey{}, invalid
	}
	if requireAgent && kind != "agent" {
		return parsedKey{}, errors.New("yank-send mcp needs an agent send key")
	}
	return parsedKey{
		server:     strings.TrimRight(server, "/"),
		account:    account,
		token:      token,
		name:       name,
		kind:       kind,
		inboxKey:   inboxKey,
		inboxXWing: inboxXWing,
	}, nil
}

func validServer(raw string) bool {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Host == "" {
		return false
	}
	if parsed.Scheme != "https" && parsed.Scheme != "http" {
		return false
	}
	if parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return false
	}
	return parsed.Path == "" || parsed.Path == "/"
}

func validAccount(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

func validName(name string) bool {
	if len(name) < 1 || len(name) > 64 || !utf8.ValidString(name) {
		return false
	}
	for _, r := range name {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

func readText(args []string) ([]byte, error) {
	if len(args) == 1 {
		return []byte(args[0]), nil
	}
	info, err := os.Stdin.Stat()
	if err != nil {
		return nil, errors.New("cannot read standard input")
	}
	if info.Mode()&os.ModeCharDevice != 0 {
		return nil, errors.New("pass the text as an argument or pipe it on standard input")
	}
	data, err := io.ReadAll(io.LimitReader(os.Stdin, syncserver.InboxPlaintextMax+1))
	if err != nil {
		return nil, errors.New("cannot read standard input")
	}
	return data, nil
}

func validateText(text []byte, title string) error {
	if len(text) == 0 || len(text) > syncserver.InboxPlaintextMax || !utf8.Valid(text) {
		return errors.New("the text must be non-empty UTF-8 within the inbox limit")
	}
	if len(title) > syncserver.InboxTitleMax || !utf8.ValidString(title) {
		return errors.New("the title must be UTF-8 within the title limit")
	}
	return nil
}

func postItem(key parsedKey, headers []customHeader, text, title string) error {
	id, err := newItemID()
	if err != nil {
		return err
	}
	var enc, ciphertext []byte
	if len(key.inboxXWing) > 0 {
		enc, ciphertext, err = syncserver.SealInboxHybrid(key.inboxXWing, key.account, id, text, title, key.name, key.kind, time.Now().Unix())
	} else {
		enc, ciphertext, err = syncserver.SealInboxItem(key.inboxKey, key.account, id, text, title, key.name, key.kind, time.Now().Unix())
	}
	if err != nil {
		return errors.New("could not seal the item")
	}
	defer clear(enc)
	defer clear(ciphertext)
	if len(ciphertext) > syncserver.InboxCiphertextMax {
		return errors.New("the item is too large")
	}
	post := struct {
		ID         string `json:"id"`
		InboxKey   string `json:"inboxKey"`
		InboxXWing string `json:"inboxXWing,omitempty"`
		Enc        string `json:"enc"`
		Ciphertext string `json:"ciphertext"`
	}{
		ID:         id,
		InboxKey:   binaryEncoding.EncodeToString(key.inboxKey),
		Enc:        binaryEncoding.EncodeToString(enc),
		Ciphertext: binaryEncoding.EncodeToString(ciphertext),
	}
	if len(key.inboxXWing) > 0 {
		post.InboxXWing = binaryEncoding.EncodeToString(key.inboxXWing)
	}
	body, err := json.Marshal(post)
	if err != nil {
		return errors.New("could not seal the item")
	}
	defer clear(body)
	req, err := http.NewRequest(http.MethodPost, key.server+"/v1/inbox", bytes.NewReader(body))
	if err != nil {
		return errors.New("the send key server address is not valid")
	}
	if sameOrigin(key.server, req.URL) {
		for _, h := range headers {
			req.Header.Add(h.name, h.value)
		}
	}
	req.Header.Set("Authorization", "Bearer "+key.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", userAgent)
	client := &http.Client{
		Timeout: sendTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return errRedirect
		},
	}
	res, err := client.Do(req)
	if err != nil {
		return errors.New("could not reach the sync server")
	}
	defer res.Body.Close()
	payload, err := io.ReadAll(io.LimitReader(res.Body, maxErrorBody))
	if err != nil {
		return errors.New("could not read the server response")
	}
	defer clear(payload)
	contentType := res.Header.Get("Content-Type")
	if isHTMLResponse(contentType, payload) || (res.StatusCode >= 300 && res.StatusCode < 400) {
		return errors.New("could not reach the sync server")
	}
	if res.StatusCode == http.StatusCreated {
		return nil
	}
	code, yankAuth := yankAuthErrorCode(res.StatusCode, contentType, payload)
	if (res.StatusCode == http.StatusUnauthorized || res.StatusCode == http.StatusForbidden) && !yankAuth {
		return errors.New("could not reach the sync server")
	}
	return errors.New(statusMessage(res.StatusCode, code))
}

func loadCustomHeaders(path string) ([]customHeader, error) {
	var raw string
	if path != "" {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, errors.New("cannot read the header file")
		}
		raw = string(data)
	} else {
		raw = os.Getenv("YANK_SEND_HEADERS")
	}
	return parseCustomHeaders(raw)
}

func parseCustomHeaders(raw string) ([]customHeader, error) {
	var headers []customHeader
	seen := make(map[string]bool)
	for line := range strings.Lines(raw) {
		entry := strings.TrimRight(line, "\r\n")
		if strings.TrimSpace(entry) == "" {
			continue
		}
		name, rawValue, ok := strings.Cut(entry, ":")
		if !ok {
			return nil, errors.New("each header line must be in Name: value format")
		}
		value := strings.Trim(rawValue, " ")
		if err := validateCustomHeader(name, value); err != nil {
			return nil, err
		}
		if seen[strings.ToLower(name)] {
			return nil, errors.New("each header name can be used only once")
		}
		seen[strings.ToLower(name)] = true
		headers = append(headers, customHeader{name: name, value: value})
		if len(headers) > maxCustomHeaders {
			return nil, errors.New("at most 8 custom headers are allowed")
		}
	}
	return headers, nil
}

func validateCustomHeader(name, value string) error {
	if !isHTTPToken(name) {
		return errors.New("invalid header name")
	}
	if isReservedHeaderName(name) {
		return errors.New("header name is not allowed")
	}
	if len(value) == 0 {
		return errors.New("header value cannot be empty")
	}
	if len(value) > maxHeaderValueBytes {
		return errors.New("header value must be at most 4096 bytes")
	}
	for i := 0; i < len(value); i++ {
		if value[i] < 0x20 || value[i] > 0x7e {
			return errors.New("header value must contain only visible ASCII characters and spaces")
		}
	}
	return nil
}

func isHTTPToken(name string) bool {
	if len(name) == 0 {
		return false
	}
	for i := 0; i < len(name); i++ {
		b := name[i]
		isAlphaNum := (b >= '0' && b <= '9') || (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z')
		if !isAlphaNum && strings.IndexByte("!#$%&'*+-.^_`|~", b) < 0 {
			return false
		}
	}
	return true
}

func isReservedHeaderName(name string) bool {
	lower := strings.ToLower(name)
	switch lower {
	case "authorization", "dpop", "host", "content-type", "content-length", "content-encoding",
		"transfer-encoding", "connection", "cookie", "keep-alive", "te", "trailer", "upgrade", "expect",
		"origin", "if-match", "if-none-match", "if-modified-since", "if-unmodified-since", "if-range",
		"range", "yank-enrol", "yank-oidc", "yank-salt", "yank-epoch":
		return true
	}
	return strings.HasPrefix(lower, "sec-") || strings.HasPrefix(lower, "proxy-")
}

func sameOrigin(server string, target *url.URL) bool {
	if target == nil {
		return false
	}
	base, err := url.Parse(server)
	if err != nil {
		return false
	}
	return strings.EqualFold(base.Scheme, target.Scheme) &&
		strings.EqualFold(base.Hostname(), target.Hostname()) &&
		effectivePort(base) == effectivePort(target)
}

func effectivePort(u *url.URL) string {
	if port := u.Port(); port != "" {
		return port
	}
	if strings.EqualFold(u.Scheme, "https") {
		return "443"
	}
	if strings.EqualFold(u.Scheme, "http") {
		return "80"
	}
	return ""
}

func isJSONContentType(contentType string) bool {
	media, _, err := mime.ParseMediaType(contentType)
	return err == nil && strings.EqualFold(media, "application/json")
}

func isHTMLResponse(contentType string, payload []byte) bool {
	media, _, err := mime.ParseMediaType(contentType)
	if err == nil && (strings.EqualFold(media, "text/html") || strings.EqualFold(media, "application/xhtml+xml")) {
		return true
	}
	trimmed := bytes.TrimSpace(bytes.TrimPrefix(payload, []byte{0xef, 0xbb, 0xbf}))
	if len(trimmed) == 0 {
		return false
	}
	prefix := bytes.ToLower(trimmed[:min(len(trimmed), 16)])
	return bytes.HasPrefix(prefix, []byte("<!doctype html")) ||
		bytes.HasPrefix(prefix, []byte("<html")) ||
		bytes.HasPrefix(prefix, []byte("<head")) ||
		bytes.HasPrefix(prefix, []byte("<body")) ||
		bytes.HasPrefix(prefix, []byte("<title"))
}

func yankAuthErrorCode(status int, contentType string, payload []byte) (string, bool) {
	code := errorCode(payload)
	if !isJSONContentType(contentType) {
		return code, false
	}
	switch status {
	case http.StatusUnauthorized:
		return code, code == "unauthorized" || code == "invalid_dpop_proof" || code == "oidc-required"
	case http.StatusForbidden:
		return code, code == "forbidden"
	default:
		return code, code != ""
	}
}

func statusMessage(status int, code string) string {
	switch {
	case status == http.StatusConflict && code == "inbox-key-changed":
		return "the inbox key changed; create a new send key"
	case status == http.StatusConflict && code == "exists":
		return "that inbox item already exists"
	case status == http.StatusNotFound:
		return "the server has no inbox key for this account"
	case status == http.StatusTooManyRequests:
		return "the inbox is busy; try again later"
	case status == http.StatusLocked:
		return "the account is frozen"
	case status == http.StatusRequestEntityTooLarge && code == "quota-exceeded":
		return "the account is out of space"
	case status == http.StatusRequestEntityTooLarge:
		return "the item is too large"
	case status == http.StatusUnauthorized:
		return "the inbox token was refused"
	default:
		return "the server refused the item"
	}
}

func errorCode(payload []byte) string {
	var body struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(payload, &body); err != nil {
		return ""
	}
	return body.Error
}

func newItemID() (string, error) {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", errors.New("could not choose an item id")
	}
	defer clear(raw)
	return hex.EncodeToString(raw), nil
}
