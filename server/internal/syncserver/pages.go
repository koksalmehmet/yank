// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"net/http"
)

const (
	downloadsAddress = "https://github.com/koksalmehmet/yank/releases/latest"
	linkPageHTML     = "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Yank</title>" +
		"<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"></head><body>" +
		"<p>Open this link on a device with Yank installed.</p>" +
		"<p><a href=\"" + downloadsAddress + "\">Get Yank</a></p></body></html>"
)

// linkPage answers a pairing or invite link opened in a browser. The secret is in the link's fragment, which a
// browser keeps across a redirect and never sends to the server. Only a pairing link can be used in the web
// client, so it redirects there when one is configured; an invite link always gets the short page.
func (s *Server) linkPage(w http.ResponseWriter, pairing bool) {
	if pairing && s.webClient != "" {
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Location", s.webClient+"/pair")
		w.WriteHeader(http.StatusFound)
		return
	}
	header := w.Header()
	header.Set("Content-Type", "text/html; charset=utf-8")
	header.Set("Cache-Control", "no-store")
	header.Set("Referrer-Policy", "no-referrer")
	header.Set("Content-Security-Policy", "default-src 'none'; base-uri 'none'; form-action 'none'")
	header.Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write([]byte(linkPageHTML))
}
