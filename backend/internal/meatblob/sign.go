package meatblob

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	OpGet = "get"
	OpPut = "put"

	AdminSecretHeader = "X-Meatblob-Secret"
)

var (
	ErrInvalidSHA   = errors.New("invalid sha256")
	ErrUnauthorized = errors.New("invalid or expired signature")
	ErrExpired      = errors.New("signature expired")
)

// CleanSHA256 validates and normalizes a 64-char lowercase hex SHA-256 string.
func CleanSHA256(s string) (string, bool) {
	s = strings.ToLower(strings.TrimSpace(s))
	if len(s) != 64 {
		return "", false
	}
	for i := 0; i < 64; i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return "", false
		}
	}
	return s, true
}

// ComputeMAC computes URL-safe base64 HMAC-SHA256 using a stack buffer to avoid hot-path allocations.
// sizeBytes < 0 denotes an unsigned size (e.g., GET requests).
func ComputeMAC(secret, op, sha256Hex string, sizeBytes int64, expUnix int64) string {
	var payload [128]byte
	b := payload[:0]
	b = append(b, op...)
	b = append(b, '\n')
	b = append(b, sha256Hex...)
	b = append(b, '\n')
	b = strconv.AppendInt(b, sizeBytes, 10)
	b = append(b, '\n')
	b = strconv.AppendInt(b, expUnix, 10)

	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write(b)
	var sum [sha256.Size]byte
	return base64.RawURLEncoding.EncodeToString(mac.Sum(sum[:0]))
}

// SignBlobURL mints a short-lived signed URL for direct iOS PUT/GET to meatblobd with zero RPCs.
// Pass sizeBytes < 0 when size is omitted (e.g. OpGet); pass sizeBytes >= 0 (including 0) for exact size enforcement.
func SignBlobURL(baseURL, secret, op, sha256Hex string, sizeBytes int64, exp time.Time) string {
	if clean, ok := CleanSHA256(sha256Hex); ok {
		sha256Hex = clean
	}
	if op == OpGet {
		sizeBytes = -1
	} else if sizeBytes < 0 {
		sizeBytes = -1
	}
	base := strings.TrimRight(baseURL, "/")
	expUnix := exp.Unix()
	sig := ComputeMAC(secret, op, sha256Hex, sizeBytes, expUnix)

	var sb strings.Builder
	sb.Grow(len(base) + 140)
	sb.WriteString(base)
	sb.WriteString("/blobs/")
	sb.WriteString(sha256Hex)
	sb.WriteString("?exp=")
	sb.WriteString(strconv.FormatInt(expUnix, 10))
	sb.WriteString("&op=")
	sb.WriteString(op)
	if sizeBytes >= 0 {
		sb.WriteString("&size=")
		sb.WriteString(strconv.FormatInt(sizeBytes, 10))
	}
	sb.WriteString("&sig=")
	sb.WriteString(sig)
	return sb.String()
}

// VerifySignedRequest validates HMAC signature FIRST (constant-time), then expiry.
// Returns signedSize >= 0 if an exact size was signed, or -1 if size was unsigned.
func VerifySignedRequest(r *http.Request, secret, expectedOp, sha256Hex string, now time.Time) (int64, error) {
	if secret == "" {
		return -1, ErrUnauthorized
	}
	q := r.URL.Query()
	op := q.Get("op")
	if op != expectedOp {
		return -1, ErrUnauthorized
	}
	expUnix, err := strconv.ParseInt(q.Get("exp"), 10, 64)
	if err != nil {
		return -1, ErrUnauthorized
	}
	sizeBytes := int64(-1)
	if rawSize := q.Get("size"); rawSize != "" {
		sizeBytes, err = strconv.ParseInt(rawSize, 10, 64)
		if err != nil || sizeBytes < 0 {
			return -1, ErrUnauthorized
		}
	}
	gotSig := q.Get("sig")
	if gotSig == "" {
		return -1, ErrUnauthorized
	}
	wantSig := ComputeMAC(secret, op, sha256Hex, sizeBytes, expUnix)
	if subtle.ConstantTimeCompare([]byte(gotSig), []byte(wantSig)) != 1 {
		return -1, ErrUnauthorized
	}
	// Check expiry strictly AFTER HMAC passes so forged URLs never elicit 410 Gone.
	if now.Unix() > expUnix {
		return -1, ErrExpired
	}
	return sizeBytes, nil
}

// VerifyAdminHeader checks the loopback internal API secret using constant-time comparison.
func VerifyAdminHeader(r *http.Request, secret string) bool {
	if secret == "" {
		return false
	}
	got := r.Header.Get(AdminSecretHeader)
	return subtle.ConstantTimeCompare([]byte(got), []byte(secret)) == 1
}
