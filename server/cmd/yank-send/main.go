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
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/koksalmehmet/yank/server/internal/syncserver"
)

const (
	sendKeyPrefixV1 = "yank-send-key-1:"
	sendKeyPrefixV2 = "yank-send-key-2:"
	sendTimeout     = 30 * time.Second
	userAgent       = "yank-send"
	maxErrorBody    = 4096
	tokenSize       = 32
)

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
	if err := fs.Parse(args); err != nil {
		return errors.New("usage: yank-send [--key-file path] [--title title] [text]")
	}
	if fs.NArg() > 1 {
		return errors.New("usage: yank-send [--key-file path] [--title title] [text]")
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
	if err := postItem(key, string(text), *title); err != nil {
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

func postItem(key parsedKey, text, title string) error {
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
		if errors.Is(err, errRedirect) {
			return errors.New("the server redirected the request")
		}
		return errors.New("could not reach the sync server")
	}
	defer res.Body.Close()
	payload, err := io.ReadAll(io.LimitReader(res.Body, maxErrorBody))
	if err != nil {
		return errors.New("could not read the server response")
	}
	defer clear(payload)
	if res.StatusCode == http.StatusCreated {
		return nil
	}
	return errors.New(statusMessage(res.StatusCode, errorCode(payload)))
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
