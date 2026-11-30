package main

import (
	"bytes"
	"container/list"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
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
	managementKeyEnv    = "CODEXSWAP_GATEWAY_MANAGEMENT_KEY"
	challengeHeader     = "X-CodexSwap-Challenge"
	signatureHeader     = "X-CodexSwap-Signature"
	challengeTTL        = 60 * time.Second
	challengeLimit      = 256
	managementBodyLimit = 4 << 20
)

type managementChallenge struct {
	value   string
	expires time.Time
}

type managementChallenges struct {
	mu     sync.Mutex
	now    func() time.Time
	byID   map[string]*list.Element
	oldest list.List
}

func newManagementChallenges(now func() time.Time) *managementChallenges {
	return &managementChallenges{now: now, byID: make(map[string]*list.Element)}
}

func (s *managementChallenges) issue() (string, error) {
	var entropy [sha256.Size]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		return "", err
	}
	value := hex.EncodeToString(entropy[:])
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	for entry := s.oldest.Front(); entry != nil; entry = s.oldest.Front() {
		if now.Before(entry.Value.(managementChallenge).expires) && len(s.byID) < challengeLimit {
			break
		}
		s.remove(entry)
	}
	if _, exists := s.byID[value]; exists {
		return "", errors.New("duplicate management challenge")
	}
	s.byID[value] = s.oldest.PushBack(managementChallenge{value: value, expires: now.Add(challengeTTL)})
	return value, nil
}

func (s *managementChallenges) consume(value string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry, present := s.byID[value]
	if !present {
		return false
	}
	s.remove(entry)
	return s.now().Before(entry.Value.(managementChallenge).expires)
}

func (s *managementChallenges) remove(entry *list.Element) {
	delete(s.byID, entry.Value.(managementChallenge).value)
	s.oldest.Remove(entry)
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
		if signature == nil || !strings.HasPrefix(req.RequestURI, "/") || !challenges.consume(challenge) {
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
		if !hmac.Equal(signature, managementMAC(key, challenge, req.Method, req.RequestURI, body)) {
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
