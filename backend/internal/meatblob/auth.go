package meatblob

import (
	"crypto/subtle"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	authFailWindow     = 5 * time.Minute
	AuthFailMaxCount   = 20
	authFailBlockFor   = 15 * time.Minute
	authFailMaxEntries = 4096
)

type authFailEntry struct {
	count        int
	windowStart  time.Time
	blockedUntil time.Time
}

// AuthFailLimiter throttles brute-force Bearer token scanners per client IP.
// When zero IPs are tracked, Check takes a lock-free atomic fast path with zero allocations.
type AuthFailLimiter struct {
	active  atomic.Int32
	mu      sync.Mutex
	entries map[string]*authFailEntry
}

func NewAuthFailLimiter() *AuthFailLimiter {
	return &AuthFailLimiter{entries: make(map[string]*authFailEntry)}
}

func clientIP(remoteAddr string) string {
	if host, _, err := net.SplitHostPort(remoteAddr); err == nil && host != "" {
		return host
	}
	return remoteAddr
}

func (l *AuthFailLimiter) Check(remoteAddr string, now time.Time) (retryAfterSec int, blocked bool) {
	if l == nil || l.active.Load() == 0 {
		return 0, false
	}
	ip := clientIP(remoteAddr)
	l.mu.Lock()
	defer l.mu.Unlock()
	e, ok := l.entries[ip]
	if !ok {
		return 0, false
	}
	if now.Before(e.blockedUntil) {
		sec := int(e.blockedUntil.Sub(now).Seconds()) + 1
		if sec < 1 {
			sec = 1
		}
		return sec, true
	}
	if !e.blockedUntil.IsZero() || now.Sub(e.windowStart) > authFailWindow {
		delete(l.entries, ip)
		l.active.Store(int32(len(l.entries)))
	}
	return 0, false
}

func (l *AuthFailLimiter) RecordFailure(remoteAddr string, now time.Time) {
	if l == nil {
		return
	}
	ip := clientIP(remoteAddr)
	l.mu.Lock()
	defer l.mu.Unlock()

	if e, ok := l.entries[ip]; ok {
		if now.Sub(e.windowStart) > authFailWindow {
			e.count = 1
			e.windowStart = now
			e.blockedUntil = time.Time{}
		} else {
			e.count++
			if e.count >= AuthFailMaxCount {
				e.blockedUntil = now.Add(authFailBlockFor)
			}
		}
		return
	}

	if len(l.entries) >= authFailMaxEntries {
		var oldestIP string
		var oldestTime time.Time
		for k, v := range l.entries {
			if (v.blockedUntil.IsZero() || !now.Before(v.blockedUntil)) && now.Sub(v.windowStart) > authFailWindow {
				delete(l.entries, k)
				continue
			}
			if oldestIP == "" || v.windowStart.Before(oldestTime) {
				oldestIP = k
				oldestTime = v.windowStart
			}
		}
		if len(l.entries) >= authFailMaxEntries && oldestIP != "" {
			delete(l.entries, oldestIP)
		}
	}

	l.entries[ip] = &authFailEntry{count: 1, windowStart: now}
	l.active.Store(int32(len(l.entries)))
}

// AuthorizeBearer checks an `Authorization: Bearer <token>` header against expectedToken
// in constant time, enforcing shared per-IP rate limiting on failures.
func AuthorizeBearer(w http.ResponseWriter, r *http.Request, expectedToken string, limiter *AuthFailLimiter) bool {
	now := time.Now()
	if retryAfter, blocked := limiter.Check(r.RemoteAddr, now); blocked {
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		writeJSONErr(w, http.StatusTooManyRequests, "too many failed auth attempts")
		return false
	}
	got, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || expectedToken == "" || subtle.ConstantTimeCompare([]byte(got), []byte(expectedToken)) != 1 {
		limiter.RecordFailure(r.RemoteAddr, now)
		writeJSONErr(w, http.StatusUnauthorized, "unauthorized")
		return false
	}
	return true
}
