// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	pairingLifetime           = 10 * time.Minute
	maxPairingRequests        = 4
	maxPairingResponses       = 2
	maxPairingIDsPerAddress   = 8
	maxPairingBytesPerAddress = 256 << 10
)

type pairingPost struct {
	ID      string `json:"id"`
	Message string `json:"message"`
}

type pairingFetch struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
}

type pairingMessages struct {
	Messages []string `json:"messages"`
}

type pairingExchange struct {
	expires   time.Time
	requests  []string
	responses []string
	bytes     int64
	creator   string
	posted    map[string]int64
}

type addressUse struct {
	ids   int
	bytes int64
}

type mailbox struct {
	mu         sync.Mutex
	exchanges  map[string]*pairingExchange
	byAddress  map[string]*addressUse
	capacity   int
	maxBytes   int64
	bytes      int64
	nextExpiry time.Time
}

func newMailbox(cfg Config) *mailbox {
	return &mailbox{
		exchanges: make(map[string]*pairingExchange),
		byAddress: make(map[string]*addressUse),
		capacity:  cfg.PairingIDs,
		maxBytes:  cfg.PairingBytes,
	}
}

func (m *mailbox) sweep(now time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expire(now)
}

func (m *mailbox) expire(now time.Time) {
	if m.nextExpiry.IsZero() || now.Before(m.nextExpiry) {
		return
	}
	m.nextExpiry = time.Time{}
	for id, exchange := range m.exchanges {
		if !now.Before(exchange.expires) {
			m.release(exchange)
			delete(m.exchanges, id)
			continue
		}
		if m.nextExpiry.IsZero() || exchange.expires.Before(m.nextExpiry) {
			m.nextExpiry = exchange.expires
		}
	}
}

func (m *mailbox) release(exchange *pairingExchange) {
	m.bytes -= exchange.bytes
	if use := m.byAddress[exchange.creator]; use != nil {
		use.ids--
		if use.ids <= 0 && use.bytes <= 0 {
			delete(m.byAddress, exchange.creator)
		}
	}
	for address, n := range exchange.posted {
		use := m.byAddress[address]
		if use == nil {
			continue
		}
		use.bytes -= n
		if use.ids <= 0 && use.bytes <= 0 {
			delete(m.byAddress, address)
		}
	}
}

func (m *mailbox) useOf(address string) addressUse {
	if use := m.byAddress[address]; use != nil {
		return *use
	}
	return addressUse{}
}

func (m *mailbox) charge(address string, ids int, n int64) {
	use := m.byAddress[address]
	if use == nil {
		use = &addressUse{}
		m.byAddress[address] = use
	}
	use.ids += ids
	use.bytes += n
}

func (m *mailbox) addressDelay(address string, now time.Time) time.Duration {
	var earliest time.Time
	for _, exchange := range m.exchanges {
		if exchange.creator != address && exchange.posted[address] == 0 {
			continue
		}
		if earliest.IsZero() || exchange.expires.Before(earliest) {
			earliest = exchange.expires
		}
	}
	if earliest.IsZero() {
		return pairingLifetime
	}
	return max(time.Second, earliest.Sub(now))
}

func (m *mailbox) post(address, id, kind, message string, size int64, now time.Time) time.Duration {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expire(now)

	exchange := m.exchanges[id]
	if exchange != nil {
		if kind == "response" {
			if slices.Contains(exchange.responses, message) {
				return 0
			}
			if len(exchange.responses) >= maxPairingResponses {
				return exchange.expires.Sub(now)
			}
		} else {
			if slices.Contains(exchange.requests, message) {
				return 0
			}
			if len(exchange.requests) >= maxPairingRequests {
				return exchange.expires.Sub(now)
			}
		}
	}
	use := m.useOf(address)
	if exchange == nil && use.ids >= maxPairingIDsPerAddress {
		return m.addressDelay(address, now)
	}
	if size > maxPairingBytesPerAddress-use.bytes {
		return m.addressDelay(address, now)
	}
	if size > m.maxBytes-m.bytes || (exchange == nil && len(m.exchanges) >= m.capacity) {
		return max(time.Second, m.nextExpiry.Sub(now))
	}
	if exchange == nil {
		exchange = &pairingExchange{
			expires: now.Add(pairingLifetime),
			creator: address,
			posted:  map[string]int64{},
		}
		m.exchanges[id] = exchange
		m.charge(address, 1, 0)
		if m.nextExpiry.IsZero() || exchange.expires.Before(m.nextExpiry) {
			m.nextExpiry = exchange.expires
		}
	}
	if kind == "response" {
		exchange.responses = append(exchange.responses, message)
	} else {
		exchange.requests = append(exchange.requests, message)
	}
	exchange.bytes += size
	exchange.posted[address] += size
	m.bytes += size
	m.charge(address, 0, size)
	return 0
}

func (m *mailbox) fetch(id, kind string, now time.Time) []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.expire(now)

	messages := []string{}
	if exchange := m.exchanges[id]; exchange != nil {
		if kind == "request" {
			messages = append(messages, exchange.requests...)
		} else {
			messages = append(messages, exchange.responses...)
		}
	}
	return messages
}

func (s *Server) pairing(w http.ResponseWriter, r *http.Request, kind string) {
	if kind == "fetch" {
		input, ok := decodeJSON[pairingFetch](w, r, s.cfg.MaxJSONBytes)
		if !ok {
			return
		}
		input.ID = strings.ToLower(input.ID)
		if !validID(input.ID) || (input.Kind != "request" && input.Kind != "response") {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
		respond(w, http.StatusOK, pairingMessages{Messages: s.mailbox.fetch(input.ID, input.Kind, s.now())})
		return
	}

	input, ok := decodeJSON[pairingPost](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	input.ID = strings.ToLower(input.ID)
	message, valid := decodeBinary(input.Message)
	if !validID(input.ID) || !valid || len(message) == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if retry := s.mailbox.post(s.limits.address(r), input.ID, kind, input.Message, int64(len(message)), s.now()); retry > 0 {
		slowDown(w, retry)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
