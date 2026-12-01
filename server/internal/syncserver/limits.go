// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"math"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
)

const (
	maxRateBuckets    = 16_384
	inboxTokenRate    = 1
	inboxTokenBurst   = 10
	publicShareRate   = 5
	publicShareBurst  = 20
	signInRate        = 0.2
	signInBurst       = 10
	passkeyStartRate  = 0.2
	passkeyStartBurst = 6
	metadataFileLimit = 4 << 10
)

type tokenBucket struct {
	tokens  float64
	updated time.Time
}

type bucketSet struct {
	mu      sync.Mutex
	buckets map[string]tokenBucket
	rate    float64
	burst   float64
}

type limiters struct {
	clients       bucketSet
	accounts      bucketSet
	signIns       bucketSet
	passkeyStarts bucketSet
	inbox         bucketSet
	shares        bucketSet
	nonces        bucketSet
	trusted       []netip.Prefix
}

func newLimiters(cfg Config) *limiters {
	l := &limiters{
		clients:       bucketSet{buckets: make(map[string]tokenBucket), rate: cfg.IPRate, burst: float64(cfg.IPBurst)},
		accounts:      bucketSet{buckets: make(map[string]tokenBucket), rate: cfg.AccountRate, burst: float64(cfg.AccountBurst)},
		signIns:       bucketSet{buckets: make(map[string]tokenBucket), rate: signInRate, burst: float64(signInBurst)},
		passkeyStarts: bucketSet{buckets: make(map[string]tokenBucket), rate: passkeyStartRate, burst: float64(passkeyStartBurst)},
		inbox:         bucketSet{buckets: make(map[string]tokenBucket), rate: inboxTokenRate, burst: float64(inboxTokenBurst)},
		shares:        bucketSet{buckets: make(map[string]tokenBucket), rate: publicShareRate, burst: float64(publicShareBurst)},
		nonces:        bucketSet{buckets: make(map[string]tokenBucket), rate: signInRate, burst: float64(signInBurst)},
	}
	for _, proxy := range cfg.TrustedProxies {
		if prefix, err := netip.ParsePrefix(proxy); err == nil {
			if prefix.Addr().Is4In6() && prefix.Bits() >= 96 {
				prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96)
			}
			l.trusted = append(l.trusted, prefix.Masked())
		} else if addr := parseClientAddress(proxy); addr.IsValid() {
			l.trusted = append(l.trusted, netip.PrefixFrom(addr, addr.BitLen()))
		}
	}
	return l
}

func parseClientAddress(s string) netip.Addr {
	addr, err := netip.ParseAddr(s)
	if err != nil {
		return netip.Addr{}
	}
	return addr.WithZone("").Unmap()
}

func (l *limiters) trustedProxy(addr netip.Addr) bool {
	for _, prefix := range l.trusted {
		if prefix.Contains(addr) {
			return true
		}
	}
	return false
}

func (l *limiters) address(r *http.Request) string {
	peer := parseClientAddress(r.RemoteAddr)
	if remote, err := netip.ParseAddrPort(r.RemoteAddr); err == nil {
		peer = remote.Addr().WithZone("").Unmap()
	}
	if !l.trustedProxy(peer) {
		return peer.String()
	}

	forwarded := r.Header.Values("X-Forwarded-For")
	for i := len(forwarded) - 1; i >= 0; i-- {
		remaining := forwarded[i]
		for {
			separator := strings.LastIndexByte(remaining, ',')
			addr := parseClientAddress(strings.TrimSpace(remaining[separator+1:]))
			if !addr.IsValid() {
				return peer.String()
			}
			if !l.trustedProxy(addr) || (i == 0 && separator < 0) {
				return addr.String()
			}
			if separator < 0 {
				break
			}
			remaining = remaining[:separator]
		}
	}
	return peer.String()
}

func (l *limiters) client(key string, now time.Time) time.Duration {
	return l.clients.take(key, now)
}

func (l *limiters) account(key string, now time.Time) time.Duration {
	return l.accounts.take(key, now)
}

func (l *limiters) sweep(now time.Time) {
	l.clients.sweep(now)
	l.accounts.sweep(now)
	l.signIns.sweep(now)
	l.passkeyStarts.sweep(now)
	l.inbox.sweep(now)
	l.shares.sweep(now)
	l.nonces.sweep(now)
}

func (s *bucketSet) blocked(key string, now time.Time) time.Duration {
	s.mu.Lock()
	defer s.mu.Unlock()
	bucket, exists := s.buckets[key]
	if !exists {
		return 0
	}
	bucket.tokens = s.tokensAt(bucket, now)
	if now.After(bucket.updated) {
		bucket.updated = now
	}
	s.buckets[key] = bucket
	if bucket.tokens < 1 {
		return tokenDelay(1-bucket.tokens, s.rate)
	}
	return 0
}

func (s *bucketSet) tokensAt(bucket tokenBucket, now time.Time) float64 {
	elapsed := max(0, now.Sub(bucket.updated).Seconds())
	return min(s.burst, bucket.tokens+elapsed*s.rate)
}

func (s *bucketSet) take(key string, now time.Time) time.Duration {
	s.mu.Lock()
	defer s.mu.Unlock()

	bucket, exists := s.buckets[key]
	if !exists {
		if len(s.buckets) >= maxRateBuckets {
			return time.Second
		}
		bucket = tokenBucket{tokens: s.burst, updated: now}
	}
	bucket.tokens = s.tokensAt(bucket, now)
	if now.After(bucket.updated) {
		bucket.updated = now
	}
	if bucket.tokens < 1 {
		return tokenDelay(1-bucket.tokens, s.rate)
	}
	bucket.tokens--
	s.buckets[key] = bucket
	return 0
}

func (s *bucketSet) sweep(now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for key, bucket := range s.buckets {
		if s.tokensAt(bucket, now) >= s.burst {
			delete(s.buckets, key)
		}
	}
}

func tokenDelay(tokens, rate float64) time.Duration {
	delay := math.Ceil(tokens / rate * float64(time.Second))
	if delay >= math.MaxInt64 {
		return time.Duration(math.MaxInt64)
	}
	return max(time.Nanosecond, time.Duration(delay))
}
