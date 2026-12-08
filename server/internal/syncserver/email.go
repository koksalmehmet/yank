// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"html"
	"io"
	"io/fs"
	"math"
	"mime"
	"mime/multipart"
	"mime/quotedprintable"
	"net/http"
	"net/mail"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	maxSenderBytes      = 256
	maxEmailAttachments = 32
	maxMIMEDepth        = 16
	maxAttachmentName   = 255
	fileChunkSize       = 1 << 20
	fileTagSize         = 16
	fileVersionSize     = 1
	inlineTextLimit     = 50_000
)

func sealedFileBytes(plainLen int64) (int64, bool) {
	if plainLen < 0 {
		return 0, false
	}
	chunks := int64(1)
	if plainLen > 0 {
		chunks = (plainLen-1)/fileChunkSize + 1
	}
	if chunks > (math.MaxInt64-fileVersionSize-plainLen)/fileTagSize {
		return 0, false
	}
	return fileVersionSize + plainLen + chunks*fileTagSize, true
}

func maxPlainFileBytes(maxFileBytes int64) int64 {
	if maxFileBytes <= fileVersionSize+fileTagSize {
		return 0
	}
	avail := maxFileBytes - fileVersionSize
	sealedChunk := int64(fileChunkSize + fileTagSize)
	fullChunks := avail / sealedChunk
	rem := avail % sealedChunk
	plain := fullChunks * fileChunkSize
	if rem > fileTagSize {
		plain += rem - fileTagSize
	}
	return plain
}

var (
	errBadEmail      = errors.New("invalid email")
	errEmailTooLarge = errors.New("email too large")
)

type parsedEmail struct {
	subject     string
	sender      string
	text        string
	attachments []inboxAttachment
}

func emailBodyLimit(maxFile int64) int64 {
	base := shareBodyLimit(maxFile)
	extra := int64(maxInboxBytes * 2)
	if base > math.MaxInt64-extra {
		return math.MaxInt64
	}
	return base + extra
}

func (s *Server) postInboxEmail(w http.ResponseWriter, r *http.Request) {
	a, token, ok := s.authorizeInbox(w, r, "email")
	if !ok {
		return
	}
	if delay := s.limits.inbox.take(token.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	media, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || !strings.EqualFold(media, "message/rfc822") {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	limit := emailBodyLimit(s.cfg.MaxFileBytes)
	if r.ContentLength > limit {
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
	raw, ok := readBody(w, r, limit)
	if !ok {
		return
	}
	defer clear(raw)
	if len(raw) == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	parsed, err := parseEmailMessage(raw, s.cfg.MaxFileBytes)
	if err != nil {
		switch {
		case errors.Is(err, errEmailTooLarge):
			fail(w, http.StatusRequestEntityTooLarge, "too-large")
		default:
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	id, err := s.acceptInboxEmail(a, token, parsed)
	if err != nil {
		s.inboxError(w, r, err)
		return
	}
	respond(w, http.StatusCreated, struct {
		ID string `json:"id"`
	}{id})
}

func (s *Server) acceptInboxEmail(a *account, token tokenEntry, email parsedEmail) (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now().UTC()
	if err := a.check(now, true); err != nil {
		return "", err
	}
	current, found := a.tokenByID(token.id)
	if !found || subtle.ConstantTimeCompare(current.hash[:], token.hash[:]) != 1 || current.kind != "email" {
		return "", fs.ErrNotExist
	}
	rec, ok := storedInboxRecord(a.state.InboxKey)
	if !ok {
		return "", errNoInbox
	}
	defer rec.clear()
	if err := a.expireInbox(now); err != nil {
		return "", err
	}
	if len(a.inbox) >= maxWaitingInbox {
		return "", errFull
	}
	id, err := freshID(func(id string) bool {
		_, taken := a.inboxByID(id)
		return taken
	})
	if err != nil {
		return "", err
	}
	doc := inboxDocument{
		V:           1,
		Text:        email.text,
		Title:       email.subject,
		Sender:      email.sender,
		Source:      current.name,
		Kind:        current.kind,
		ReceivedAt:  now.Unix(),
		Attachments: email.attachments,
	}
	enc, ciphertext, err := sealInboxDocument(rec, a.id, id, doc, int(emailBodyLimit(s.cfg.MaxFileBytes)))
	if err != nil {
		return "", err
	}
	defer clear(enc)
	defer clear(ciphertext)
	if err := a.writeInbox(id, enc, ciphertext, now, current.name, current.kind, s.cfg.AccountQuotaBytes); err != nil {
		return "", err
	}
	if err := a.touchToken(current.id, now); err != nil {
		return "", err
	}
	return id, nil
}

type emailCollector struct {
	plainParts      []string
	htmlParts       []string
	attachments     []inboxAttachment
	attachmentBytes int64
	maxFileBytes    int64
}

func parseEmailMessage(raw []byte, maxFileBytes int64) (parsedEmail, error) {
	msg, err := mail.ReadMessage(bytes.NewReader(raw))
	if err != nil {
		return parsedEmail{}, errBadEmail
	}
	subject := truncateUTF8(sanitizeHeaderValue(decodeMIMEHeader(msg.Header.Get("Subject"))), maxTitleBytes)
	sender := truncateUTF8(extractEmailSender(msg.Header.Get("From")), maxSenderBytes)
	collector := &emailCollector{maxFileBytes: maxFileBytes}
	if err := collector.walk(msg.Header.Get("Content-Type"), msg.Header.Get("Content-Disposition"),
		msg.Header.Get("Content-Transfer-Encoding"), msg.Body, 0); err != nil {
		return parsedEmail{}, err
	}
	bodyText := strings.TrimSpace(strings.Join(collector.plainParts, "\n\n"))
	if bodyText == "" {
		bodyText = strings.TrimSpace(strings.Join(collector.htmlParts, "\n\n"))
	}
	bodyText = truncateUTF8(bodyText, maxInboxBytes)
	if bodyText == "" && subject == "" && len(collector.attachments) == 0 {
		return parsedEmail{}, errBadEmail
	}
	var notesBytes int64
	for _, att := range collector.attachments {
		lower := strings.ToLower(att.Mime)
		if !strings.HasPrefix(lower, "image/") && !strings.HasPrefix(lower, "text/") && lower != "application/json" {
			// Matches client note format "[Attachment: <name> (<mime>)]\n".
			notesBytes += int64(len(att.Name)+len(att.Mime)) + 20
		}
	}
	combinedTextLen := int64(len(subject)) + int64(len(bodyText)) + notesBytes + 8
	if combinedTextLen > inlineTextLimit {
		if sealed, ok := sealedFileBytes(combinedTextLen); !ok || sealed > maxFileBytes {
			return parsedEmail{}, errEmailTooLarge
		}
	}
	return parsedEmail{
		subject:     subject,
		sender:      sender,
		text:        bodyText,
		attachments: collector.attachments,
	}, nil
}

func (c *emailCollector) walk(contentTypeHeader, dispositionHeader, encodingHeader string, body io.Reader, depth int) error {
	if depth > maxMIMEDepth {
		return errBadEmail
	}
	media := "text/plain"
	params := map[string]string{}
	if strings.TrimSpace(contentTypeHeader) != "" {
		parsedMedia, parsedParams, err := mime.ParseMediaType(contentTypeHeader)
		if err == nil {
			media = strings.ToLower(parsedMedia)
			params = parsedParams
		}
	}
	if strings.HasPrefix(media, "multipart/") {
		boundary := params["boundary"]
		if boundary == "" {
			return errBadEmail
		}
		mr := multipart.NewReader(body, boundary)
		for {
			part, err := mr.NextPart()
			if errors.Is(err, io.EOF) {
				return nil
			}
			if err != nil {
				return errBadEmail
			}
			err = c.walk(
				part.Header.Get("Content-Type"),
				part.Header.Get("Content-Disposition"),
				part.Header.Get("Content-Transfer-Encoding"),
				part,
				depth+1,
			)
			_ = part.Close()
			if err != nil {
				return err
			}
		}
	}

	decoded := decodeTransferReader(body, encodingHeader)
	dispType := ""
	dispParams := map[string]string{}
	if strings.TrimSpace(dispositionHeader) != "" {
		if dt, dp, err := mime.ParseMediaType(dispositionHeader); err == nil {
			dispType = strings.ToLower(dt)
			dispParams = dp
		}
	}
	filename := strings.TrimSpace(dispParams["filename"])
	if filename == "" {
		filename = strings.TrimSpace(params["name"])
	}
	filename = truncateUTF8(sanitizeHeaderValue(decodeMIMEHeader(filename)), maxAttachmentName)

	isTextBody := (media == "text/plain" || media == "text/html") && dispType != "attachment" && filename == ""
	if isTextBody {
		data, err := io.ReadAll(io.LimitReader(decoded, maxInboxBytes+1))
		if err != nil {
			return errBadEmail
		}
		defer clear(data)
		text := bytesToUTF8(data, params["charset"])
		if media == "text/html" {
			text = htmlToPlainText(text)
		} else {
			text = normalizeNewlines(text)
		}
		if trimmed := strings.TrimSpace(text); trimmed != "" {
			if media == "text/html" {
				c.htmlParts = append(c.htmlParts, trimmed)
			} else {
				c.plainParts = append(c.plainParts, trimmed)
			}
		}
		return nil
	}

	maxPlain := maxPlainFileBytes(c.maxFileBytes)
	remaining := maxPlain - c.attachmentBytes
	if remaining < 0 {
		remaining = 0
	}
	data, err := io.ReadAll(io.LimitReader(decoded, remaining+1))
	if err != nil {
		return errBadEmail
	}
	defer clear(data)
	if len(data) == 0 {
		return nil
	}
	if int64(len(data)) > remaining {
		return errEmailTooLarge
	}
	if sealed, ok := sealedFileBytes(int64(len(data))); !ok || sealed > c.maxFileBytes {
		return errEmailTooLarge
	}
	if len(c.attachments) >= maxEmailAttachments {
		return errEmailTooLarge
	}
	if filename == "" {
		filename = defaultAttachmentName(media)
	}
	c.attachmentBytes += int64(len(data))
	c.attachments = append(c.attachments, inboxAttachment{
		Name: filename,
		Mime: media,
		Data: binaryEncoding.EncodeToString(data),
	})
	return nil
}

func decodeTransferReader(r io.Reader, encoding string) io.Reader {
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "base64":
		return base64.NewDecoder(base64.StdEncoding, &stripWhitespaceReader{r: r})
	case "quoted-printable":
		return quotedprintable.NewReader(r)
	default:
		return r
	}
}

type stripWhitespaceReader struct {
	r io.Reader
}

func (s *stripWhitespaceReader) Read(p []byte) (int, error) {
	n, err := s.r.Read(p)
	w := 0
	for i := 0; i < n; i++ {
		switch p[i] {
		case ' ', '\t', '\r', '\n':
			continue
		default:
			p[w] = p[i]
			w++
		}
	}
	return w, err
}

func decodeMIMEHeader(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	decoder := mime.WordDecoder{
		CharsetReader: func(charset string, input io.Reader) (io.Reader, error) {
			data, err := io.ReadAll(io.LimitReader(input, 4<<10))
			if err != nil {
				return nil, err
			}
			return strings.NewReader(bytesToUTF8(data, charset)), nil
		},
	}
	decoded, err := decoder.DecodeHeader(raw)
	if err != nil {
		return raw
	}
	return decoded
}

func extractEmailSender(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if addrs, err := mail.ParseAddressList(raw); err == nil && len(addrs) > 0 {
		if name := sanitizeHeaderValue(addrs[0].Name); name != "" {
			return name
		}
		if addr := sanitizeHeaderValue(addrs[0].Address); addr != "" {
			return addr
		}
	}
	if addr, err := mail.ParseAddress(raw); err == nil {
		if name := sanitizeHeaderValue(addr.Name); name != "" {
			return name
		}
		if a := sanitizeHeaderValue(addr.Address); a != "" {
			return a
		}
	}
	return sanitizeHeaderValue(decodeMIMEHeader(raw))
}

func sanitizeHeaderValue(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	lastSpace := false
	for _, r := range s {
		if r == '\r' || r == '\n' || r == '\t' || r == ' ' {
			if !lastSpace && b.Len() > 0 {
				b.WriteByte(' ')
				lastSpace = true
			}
			continue
		}
		if r < 0x20 || r == 0x7f {
			continue
		}
		b.WriteRune(r)
		lastSpace = false
	}
	return strings.TrimSpace(b.String())
}

func bytesToUTF8(data []byte, charset string) string {
	lower := strings.ToLower(strings.TrimSpace(charset))
	if lower == "" || lower == "utf-8" || lower == "utf8" || lower == "us-ascii" || lower == "ascii" {
		if utf8.Valid(data) {
			return string(data)
		}
	}
	var b strings.Builder
	b.Grow(len(data))
	for _, ch := range data {
		b.WriteRune(rune(ch))
	}
	return b.String()
}

func normalizeNewlines(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	return strings.ReplaceAll(s, "\r", "\n")
}

func htmlToPlainText(input string) string {
	var out strings.Builder
	out.Grow(len(input))
	inTag := false
	skipTag := ""
	tagStart := 0
	for i := 0; i < len(input); i++ {
		if !inTag {
			if input[i] == '<' {
				if strings.HasPrefix(input[i:], "<!--") {
					if end := strings.Index(input[i+4:], "-->"); end >= 0 {
						i += 4 + end + 2
						continue
					}
					break
				}
				inTag = true
				tagStart = i + 1
				continue
			}
			if skipTag == "" {
				out.WriteByte(input[i])
			}
		} else if input[i] == '>' {
			tag := strings.TrimSpace(input[tagStart:i])
			inTag = false
			name := htmlTagName(tag)
			closing := strings.HasPrefix(tag, "/")
			if skipTag != "" {
				if closing && name == skipTag {
					skipTag = ""
				}
				continue
			}
			if !closing && (name == "script" || name == "style" || name == "head") {
				skipTag = name
				continue
			}
			switch name {
			case "br", "p", "div", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "hr", "section", "article":
				out.WriteByte('\n')
			}
		}
	}
	decoded := html.UnescapeString(normalizeNewlines(out.String()))
	lines := strings.Split(decoded, "\n")
	var cleaned []string
	blankRun := 0
	for _, line := range lines {
		trimmed := collapseInlineSpaces(line)
		if trimmed == "" {
			if len(cleaned) > 0 && blankRun == 0 {
				cleaned = append(cleaned, "")
			}
			blankRun++
			continue
		}
		blankRun = 0
		cleaned = append(cleaned, trimmed)
	}
	return strings.TrimSpace(strings.Join(cleaned, "\n"))
}

func htmlTagName(tag string) string {
	tag = strings.TrimLeft(tag, "/ \t\r\n")
	end := strings.IndexAny(tag, " \t\r\n/")
	if end >= 0 {
		tag = tag[:end]
	}
	return strings.ToLower(tag)
}

func collapseInlineSpaces(line string) string {
	var b strings.Builder
	inSpace := false
	for _, r := range line {
		if unicode.IsSpace(r) {
			if b.Len() > 0 && !inSpace {
				b.WriteByte(' ')
				inSpace = true
			}
			continue
		}
		b.WriteRune(r)
		inSpace = false
	}
	return strings.TrimSpace(b.String())
}

func truncateUTF8(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	for maxBytes > 0 && !utf8.RuneStart(s[maxBytes]) {
		maxBytes--
	}
	return s[:maxBytes]
}

func defaultAttachmentName(media string) string {
	switch media {
	case "image/png":
		return "image.png"
	case "image/jpeg":
		return "image.jpg"
	case "image/gif":
		return "image.gif"
	case "image/webp":
		return "image.webp"
	case "application/pdf":
		return "attachment.pdf"
	default:
		return "attachment"
	}
}
