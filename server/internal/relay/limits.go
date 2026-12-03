// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package relay

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

const limitWindow = time.Hour

type limits struct {
	clip    int
	wake    int
	address int
	global  int
}

type counter struct {
	Window time.Time `json:"window"`
	Count  int       `json:"count"`
}

func (c *counter) advance(now time.Time) {
	if window := now.UTC().Truncate(limitWindow); window.After(c.Window) {
		*c = counter{Window: window}
	}
}

type requestLimits struct {
	mu        sync.Mutex
	global    counter
	addresses map[netip.Addr]int
}

func (l *requestLimits) reserve(now time.Time, address netip.Addr, caps limits) time.Time {
	l.mu.Lock()
	defer l.mu.Unlock()

	previous := l.global.Window
	l.global.advance(now)
	if l.global.Window != previous {
		l.addresses = make(map[netip.Addr]int)
	}
	if l.global.Count >= caps.global || l.addresses[address] >= caps.address {
		return l.global.Window.Add(limitWindow)
	}
	l.global.Count++
	l.addresses[address]++
	return time.Time{}
}

func callerAddress(r *http.Request, proxies []netip.Prefix) netip.Addr {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return netip.Addr{}
	}
	peer, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Addr{}
	}
	peer = peer.WithZone("").Unmap()
	address := peer
	values := r.Header.Values("X-Forwarded-For")
	for i := len(values) - 1; i >= 0; i-- {
		for hops := values[i]; ; {
			if !isTrusted(address, proxies) {
				return address
			}
			separator := strings.LastIndexByte(hops, ',')
			address, err = netip.ParseAddr(strings.TrimSpace(hops[separator+1:]))
			if err != nil || address.Zone() != "" {
				return peer
			}
			address = address.Unmap()
			if separator < 0 {
				break
			}
			hops = hops[:separator]
		}
	}
	return address
}

func isTrusted(address netip.Addr, proxies []netip.Prefix) bool {
	for _, proxy := range proxies {
		if proxy.Contains(address) {
			return true
		}
	}
	return false
}
