package main

import (
	"encoding/hex"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

const vectorTarget = "/v8/management/credentials/status?name=a%2Fb&flag=1"
const vectorBody = `{"disabled":true}`

func TestManagementSignatureVector(t *testing.T) {
	const want = "9ca6f33616556f3f786e85f1d206e994f52127b1f2766eb33aede2ed0fe01105"
	got := managementMAC(strings.Repeat("ab", 32), strings.Repeat("cd", 32), http.MethodPatch, vectorTarget, []byte(vectorBody))
	if hex.EncodeToString(got) != want {
		t.Fatal("management signature differs from the shared vector")
	}
}

func TestSignedManagement(t *testing.T) {
	gin.SetMode(gin.TestMode)
	key := strings.Repeat("ab", 32)
	for _, tc := range []struct {
		name   string
		modify func(*http.Request)
		want   int
	}{
		{"valid and restores body", nil, http.StatusOK},
		{"missing challenge", func(r *http.Request) { r.Header.Del(challengeHeader) }, http.StatusUnauthorized},
		{"missing signature", func(r *http.Request) { r.Header.Del(signatureHeader) }, http.StatusUnauthorized},
		{"unknown challenge", func(r *http.Request) { r.Header.Set(challengeHeader, strings.Repeat("ef", 32)) }, http.StatusUnauthorized},
		{"forged signature", func(r *http.Request) { r.Header.Set(signatureHeader, strings.Repeat("0", 64)) }, http.StatusUnauthorized},
		{"changed method", func(r *http.Request) { r.Method = http.MethodPost }, http.StatusUnauthorized},
		{"changed path", func(r *http.Request) {
			r.URL.Path = strings.Replace(r.URL.Path, "/v8/", "/v0/", 1)
			r.RequestURI = r.URL.RequestURI()
		}, http.StatusUnauthorized},
		{"changed raw query", func(r *http.Request) {
			r.URL.RawQuery = strings.Replace(r.URL.RawQuery, "%2F", "%2f", 1)
			r.RequestURI = r.URL.RequestURI()
		}, http.StatusUnauthorized},
		{"changed body", func(r *http.Request) { r.Body = io.NopCloser(strings.NewReader(`{"disabled":false}`)) }, http.StatusUnauthorized},
		{"oversized body", func(r *http.Request) {
			r.Body = io.NopCloser(strings.NewReader(strings.Repeat("x", managementBodyLimit+1)))
		}, http.StatusRequestEntityTooLarge},
		{"raw Authorization only", func(r *http.Request) {
			r.Header = http.Header{"Authorization": {"Bearer " + key}}
		}, http.StatusUnauthorized},
		{"raw X-Management-Key only", func(r *http.Request) {
			r.Header = http.Header{"X-Management-Key": {key}}
		}, http.StatusUnauthorized},
		{"strip and replace inbound credentials", func(r *http.Request) {
			r.Header.Add("Authorization", "Bearer unwanted")
			r.Header.Add("X-Management-Key", "unwanted")
		}, http.StatusOK},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store := newManagementChallenges(time.Now)
			router := gin.New()
			router.Use(signedManagement(key, store))
			router.Any("/v8/management/credentials/status", func(c *gin.Context) {
				if c.GetHeader("Authorization") != "Bearer "+key || c.GetHeader("X-Management-Key") != "" ||
					c.GetHeader(challengeHeader) != "" || c.GetHeader(signatureHeader) != "" {
					t.Error("unexpected headers reached the upstream handler")
				}
				body, err := io.ReadAll(c.Request.Body)
				if err != nil || string(body) != vectorBody {
					t.Error("signed body was not restored")
				}
				c.Status(http.StatusOK)
			})
			challenge := issueTestChallenge(t, store)
			req := signedTestRequest(key, challenge)
			if tc.modify != nil {
				tc.modify(req)
			}
			response := httptest.NewRecorder()
			router.ServeHTTP(response, req)
			if response.Code != tc.want || (tc.want != http.StatusOK &&
				!strings.HasPrefix(response.Header().Get("Content-Type"), "application/json")) {
				t.Errorf("status %d, expected %d", response.Code, tc.want)
			}
			if tc.want != http.StatusOK && (req.Header.Get("Authorization") != "" || req.Header.Get("X-Management-Key") != "") {
				t.Error("inbound management credentials were not stripped")
			}
		})
	}
}

func TestExpiredAndConcurrentManagementChallenges(t *testing.T) {
	gin.SetMode(gin.TestMode)
	now := time.Now()
	store := newManagementChallenges(func() time.Time { return now })
	key := strings.Repeat("ab", 32)
	router := gin.New()
	router.Use(signedManagement(key, store))
	router.PATCH("/v8/management/credentials/status", func(c *gin.Context) { c.Status(http.StatusOK) })
	requestStatus := func(challenge string) int {
		response := httptest.NewRecorder()
		router.ServeHTTP(response, signedTestRequest(key, challenge))
		return response.Code
	}
	expired := issueTestChallenge(t, store)
	now = now.Add(challengeTTL)
	if got := requestStatus(expired); got != http.StatusUnauthorized {
		t.Fatalf("expired challenge returned %d", got)
	}
	live := issueTestChallenge(t, store)
	var accepted atomic.Int32
	var requests sync.WaitGroup
	for range 16 {
		requests.Go(func() {
			switch got := requestStatus(live); got {
			case http.StatusOK:
				accepted.Add(1)
			case http.StatusUnauthorized:
			default:
				t.Errorf("unexpected status %d", got)
			}
		})
	}
	requests.Wait()
	if got := accepted.Load(); got != 1 {
		t.Errorf("single challenge authorized %d concurrent requests", got)
	}
}

func TestSignedDeleteBindsExactBodyBytes(t *testing.T) {
	const target = "/v8/management/credentials?name=synthetic%2Baccount.json"
	const body = "{ \"synthetic\": true }\n"
	key := strings.Repeat("ab", 32)
	challenges := newManagementChallenges(time.Now)
	router := gin.New()
	router.Use(signedManagement(key, challenges))
	router.DELETE("/v8/management/credentials", func(c *gin.Context) {
		data, err := io.ReadAll(c.Request.Body)
		if err != nil || string(data) != body {
			t.Error("upstream did not receive the exact signed bytes")
		}
		c.Status(http.StatusOK)
	})
	for _, tc := range []struct {
		body string
		want int
	}{
		{body, http.StatusOK},
		{strings.TrimSpace(body), http.StatusUnauthorized},
	} {
		challenge := issueTestChallenge(t, challenges)
		request := httptest.NewRequest(http.MethodDelete, target, strings.NewReader(tc.body))
		request.Header.Set(challengeHeader, challenge)
		request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, request.Method, target, []byte(body))))
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != tc.want {
			t.Errorf("status %d, expected %d", response.Code, tc.want)
		}
	}
}

func TestManagementChallengesResistProbeEvictionAndPruneSpent(t *testing.T) {
	now := time.Now()
	store := newManagementChallenges(func() time.Time { return now })
	oldest := issueTestChallenge(t, store)
	nextOldest := issueTestChallenge(t, store)
	for range 512 {
		issueTestChallenge(t, store)
	}
	if len(store.spent) != 0 {
		t.Fatalf("issuance retained %d spent entries, want 0", len(store.spent))
	}
	if !store.consume(oldest) {
		t.Fatal("oldest active challenge was evicted by probe issuance")
	}
	if store.consume(oldest) || store.consume(strings.ToUpper(oldest)) {
		t.Fatal("consumed challenge was accepted on replay")
	}
	if !store.consume(nextOldest) {
		t.Fatal("nextOldest active challenge was evicted by probe issuance")
	}
	otherStore := newManagementChallenges(func() time.Time { return now })
	foreign := issueTestChallenge(t, otherStore)
	if store.consume(foreign) || store.consume(strings.Repeat("ef", 32)) {
		t.Fatal("forged or cross-instance challenge was accepted")
	}

	now = now.Add(challengeTTL)
	newest := issueTestChallenge(t, store)
	if !store.consume(newest) || len(store.spent) != 1 {
		t.Fatalf("expired spent challenges were not pruned (spent=%d)", len(store.spent))
	}
}

func TestHealthProofFloodDoesNotEvictActiveManagementChallenge(t *testing.T) {
	gin.SetMode(gin.TestMode)
	secret := decodeSecret(strings.Repeat("ab", 32))
	key := strings.Repeat("cd", 32)
	store := newManagementChallenges(time.Now)
	router := gin.New()
	router.Use(healthProof(secret, store), signedManagement(key, store))
	router.GET("/healthz", func(c *gin.Context) { c.Status(http.StatusOK) })
	router.PATCH("/v8/management/credentials/status", func(c *gin.Context) { c.Status(http.StatusOK) })

	issueViaHealthz := func() string {
		t.Helper()
		res := httptest.NewRecorder()
		router.ServeHTTP(res, httptest.NewRequest(http.MethodGet, "/healthz?nonce="+strings.Repeat("12", 32), nil))
		if res.Code != http.StatusOK {
			t.Fatalf("/healthz returned %d", res.Code)
		}
		challenge := res.Header().Get(challengeHeader)
		if decodeSecret(challenge) == nil {
			t.Fatalf("invalid challenge %q", challenge)
		}
		return challenge
	}

	active := issueViaHealthz()
	for range 512 {
		_ = issueViaHealthz()
	}

	// Forged signature probes with issued challenges must not populate spent or block active ones.
	forgedReq := signedTestRequest(key, active)
	forgedReq.Header.Set(signatureHeader, strings.Repeat("0", 64))
	forgedRes := httptest.NewRecorder()
	router.ServeHTTP(forgedRes, forgedReq)
	if forgedRes.Code != http.StatusUnauthorized {
		t.Fatalf("forged request returned %d, want 401", forgedRes.Code)
	}
	if len(store.spent) != 0 {
		t.Fatalf("forged request polluted spent map (%d entries)", len(store.spent))
	}

	validRes := httptest.NewRecorder()
	router.ServeHTTP(validRes, signedTestRequest(key, active))
	if validRes.Code != http.StatusOK {
		t.Fatalf("active challenge failed after /healthz flood: got %d, want 200", validRes.Code)
	}
	replayRes := httptest.NewRecorder()
	router.ServeHTTP(replayRes, signedTestRequest(key, active))
	if replayRes.Code != http.StatusUnauthorized {
		t.Fatalf("replayed challenge got %d, want 401", replayRes.Code)
	}
}

func issueTestChallenge(t *testing.T, store *managementChallenges) string {
	t.Helper()
	challenge, err := store.issue()
	if err != nil {
		t.Fatal(err)
	}
	return challenge
}

func signedTestRequest(key, challenge string) *http.Request {
	req := httptest.NewRequest(http.MethodPatch, vectorTarget, strings.NewReader(vectorBody))
	req.Header.Set(challengeHeader, challenge)
	req.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, req.Method, req.RequestURI, []byte(vectorBody))))
	return req
}
