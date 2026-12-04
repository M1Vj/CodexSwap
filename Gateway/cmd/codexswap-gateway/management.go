package main

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	managementKeyEnv     = "CODEXSWAP_GATEWAY_MANAGEMENT_KEY"
	challengeHeader      = "X-CodexSwap-Challenge"
	signatureHeader      = "X-CodexSwap-Signature"
	challengeTTL         = 60 * time.Second
	challengePayloadSize = 16
	spentChallengeLimit  = 4096
	managementBodyLimit  = 4 << 20
)

type managementChallenges struct {
	mu        sync.Mutex
	now       func() time.Time
	start     time.Time
	issuerKey [sha256.Size]byte
	hasKey    bool
	spent     map[[sha256.Size]byte]int64
	minExpiry int64
}

func newManagementChallenges(now func() time.Time) *managementChallenges {
	return &managementChallenges{
		now:   now,
		start: now(),
		spent: make(map[[sha256.Size]byte]int64),
	}
}

// issue returns a stateless 32-byte (64-hex) HMAC-authenticated challenge so
// unauthenticated /healthz?nonce= probes never retain state or evict active challenges.
func (s *managementChallenges) issue() (string, error) {
	var raw [sha256.Size]byte
	if _, err := rand.Read(raw[8:challengePayloadSize]); err != nil {
		return "", err
	}
	s.mu.Lock()
	if !s.hasKey {
		if _, err := rand.Read(s.issuerKey[:]); err != nil {
			s.mu.Unlock()
			return "", err
		}
		s.hasKey = true
	}
	key := s.issuerKey
	expiresAt := int64(s.now().Sub(s.start) + challengeTTL)
	s.mu.Unlock()

	binary.BigEndian.PutUint64(raw[0:8], uint64(expiresAt))
	mac := hmac.New(sha256.New, key[:])
	_, _ = mac.Write(raw[:challengePayloadSize])
	copy(raw[challengePayloadSize:], mac.Sum(nil)[:sha256.Size-challengePayloadSize])
	return hex.EncodeToString(raw[:]), nil
}

func (s *managementChallenges) isValid(value string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	token, _, ok := s.verifyLocked(value)
	if !ok {
		return false
	}
	_, used := s.spent[token]
	return !used
}

func (s *managementChallenges) consume(value string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	token, expiresAt, ok := s.verifyLocked(value)
	if !ok {
		return false
	}
	current := int64(s.now().Sub(s.start))
	s.pruneSpentLocked(current)
	if _, used := s.spent[token]; used {
		return false
	}
	if len(s.spent) >= spentChallengeLimit {
		return false
	}
	s.spent[token] = expiresAt
	if len(s.spent) == 1 || expiresAt < s.minExpiry {
		s.minExpiry = expiresAt
	}
	return true
}

func (s *managementChallenges) verifyLocked(value string) ([sha256.Size]byte, int64, bool) {
	var token [sha256.Size]byte
	if !s.hasKey {
		return token, 0, false
	}
	raw := decodeSecret(value)
	if raw == nil {
		return token, 0, false
	}
	mac := hmac.New(sha256.New, s.issuerKey[:])
	_, _ = mac.Write(raw[:challengePayloadSize])
	expected := mac.Sum(nil)[:sha256.Size-challengePayloadSize]
	if !hmac.Equal(raw[challengePayloadSize:], expected) {
		return token, 0, false
	}
	expiresAt := int64(binary.BigEndian.Uint64(raw[0:8]))
	current := int64(s.now().Sub(s.start))
	if current >= expiresAt {
		return token, 0, false
	}
	copy(token[:], raw)
	return token, expiresAt, true
}

func (s *managementChallenges) pruneSpentLocked(current int64) {
	if len(s.spent) == 0 || current < s.minExpiry {
		return
	}
	var nextMin int64
	first := true
	for token, exp := range s.spent {
		if current >= exp {
			delete(s.spent, token)
			continue
		}
		if first || exp < nextMin {
			nextMin = exp
			first = false
		}
	}
	s.minExpiry = nextMin
}

func managementMAC(key, challenge, method, target string, body []byte) []byte {
	digest := sha256.Sum256(body)
	mac := hmac.New(sha256.New, []byte(key))
	_, _ = io.WriteString(mac, challenge+"\n"+method+"\n"+target+"\n"+hex.EncodeToString(digest[:]))
	return mac.Sum(nil)
}

func signedManagement(key string, challenges *managementChallenges) gin.HandlerFunc {
	return func(c *gin.Context) {
		req := c.Request
		path := req.URL.Path
		if path != "/v0/management" && !strings.HasPrefix(path, "/v0/management/") &&
			path != "/v8/management" && !strings.HasPrefix(path, "/v8/management/") {
			return
		}
		// The SDK registers these exact browser callbacks outside its authenticated groups.
		if (req.Method == http.MethodGet || req.Method == http.MethodPost) &&
			(c.FullPath() == "/v0/management/oauth-callback" || c.FullPath() == "/v8/management/oauth/callback") {
			return
		}

		req.Header.Del("Authorization")
		req.Header.Del("X-Management-Key")
		challenge := req.Header.Get(challengeHeader)
		signature := decodeSecret(req.Header.Get(signatureHeader))
		if signature == nil || !strings.HasPrefix(req.RequestURI, "/") || challenges == nil || !challenges.isValid(challenge) {
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "invalid management signature or challenge"})
			return
		}

		var body []byte
		if req.Body != nil && req.Body != http.NoBody {
			reader := http.MaxBytesReader(c.Writer, req.Body, managementBodyLimit)
			var err error
			body, err = io.ReadAll(reader)
			_ = reader.Close()
			if err != nil {
				var tooLarge *http.MaxBytesError
				if errors.As(err, &tooLarge) {
					c.AbortWithStatusJSON(http.StatusRequestEntityTooLarge, gin.H{"error": "management body too large"})
				} else {
					c.AbortWithStatusJSON(http.StatusBadRequest, gin.H{"error": "invalid management body"})
				}
				return
			}
			req.Body = io.NopCloser(bytes.NewReader(body))
		}
		if !hmac.Equal(signature, managementMAC(key, challenge, req.Method, req.RequestURI, body)) ||
			!challenges.consume(challenge) {
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "invalid management signature or challenge"})
			return
		}
		req.Header.Del(challengeHeader)
		req.Header.Del(signatureHeader)
		// The SDK's v0 NoRoute dispatcher authenticates and then passes the
		// same headers to the plugin. Only named SDK routes may receive our
		// internal credential. The v8 OAuth entrypoints still support plugins.
		if c.FullPath() == "" {
			c.AbortWithStatus(http.StatusNotFound)
			return
		}
		req.Header.Set("Authorization", "Bearer "+key)
	}
}
