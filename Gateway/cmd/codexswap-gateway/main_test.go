package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestSignedManagementDoesNotGiveInternalKeyToUnregisteredPluginRoutes(t *testing.T) {
	gin.SetMode(gin.TestMode)
	const key = "synthetic-management-key"
	const path = "/v0/management/plugins/synthetic/dynamic"
	challenges := newManagementChallenges(time.Now)
	router := gin.New()
	router.Use(signedManagement(key, challenges))
	router.NoRoute(func(c *gin.Context) {
		t.Error("the SDK fallback must not receive management credentials")
	})
	challenge, err := challenges.issue()
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer incoming-test-value")
	req.Header.Set("X-Management-Key", "incoming-test-value")
	req.Header.Set(challengeHeader, challenge)
	req.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, req.Method, path, nil)))
	response := httptest.NewRecorder()
	router.ServeHTTP(response, req)
	if response.Code != http.StatusNotFound {
		t.Fatalf("got status %d, want %d", response.Code, http.StatusNotFound)
	}
	for _, name := range []string{"Authorization", "X-Management-Key", challengeHeader, signatureHeader} {
		if req.Header.Get(name) != "" {
			t.Errorf("%s remained on the request", name)
		}
	}
}

func TestModelsRouteServesCatalogAndReturnsJSONWhenMissing(t *testing.T) {
	gin.SetMode(gin.TestMode)
	path := filepath.Join(t.TempDir(), "models.json")
	router := gin.New()
	router.GET(modelsRoute, modelsHandler(path))
	assertResponse := func(code int, body string) {
		t.Helper()
		response := httptest.NewRecorder()
		router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, modelsRoute, nil))
		if response.Code != code || response.Body.String() != body ||
			!strings.HasPrefix(response.Header().Get("Content-Type"), "application/json") {
			t.Fatalf("models route returned %d, %q", response.Code, response.Body.String())
		}
	}
	assertResponse(http.StatusNotFound, `{"error":"model catalog unavailable"}`)
	const catalog = `{"models":[{"slug":"synthetic"}]}`
	if err := os.WriteFile(path, []byte(catalog), 0600); err != nil {
		t.Fatal(err)
	}
	assertResponse(http.StatusOK, catalog)
}

func TestModelsHandlerRejectsSpecialFilesOversizedAndInvalidJSON(t *testing.T) {
	gin.SetMode(gin.TestMode)
	dir := t.TempDir()

	validTarget := filepath.Join(dir, "real-models.json")
	if err := os.WriteFile(validTarget, []byte(`{"models":[]}`), 0600); err != nil {
		t.Fatal(err)
	}
	symlinkPath := filepath.Join(dir, "symlink-models.json")
	if err := os.Symlink(validTarget, symlinkPath); err != nil {
		t.Fatal(err)
	}
	dirPath := filepath.Join(dir, "models-dir")
	if err := os.Mkdir(dirPath, 0700); err != nil {
		t.Fatal(err)
	}
	fifoPath := filepath.Join(dir, "models.fifo")
	if err := syscall.Mkfifo(fifoPath, 0600); err != nil {
		t.Fatal(err)
	}
	oversizedPath := filepath.Join(dir, "oversized.json")
	if err := os.WriteFile(oversizedPath, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(oversizedPath, catalogLimit+1); err != nil {
		t.Fatal(err)
	}
	invalidJSONPath := filepath.Join(dir, "invalid.json")
	if err := os.WriteFile(invalidJSONPath, []byte(`{"models":[`), 0600); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		name string
		path string
		code int
		body string
	}{
		{"missing", filepath.Join(dir, "missing.json"), http.StatusNotFound, `{"error":"model catalog unavailable"}`},
		{"symlink rejected via O_NOFOLLOW", symlinkPath, http.StatusInternalServerError, `{"error":"model catalog unavailable"}`},
		{"directory rejected via fstat", dirPath, http.StatusInternalServerError, `{"error":"model catalog unavailable"}`},
		{"fifo rejected without blocking", fifoPath, http.StatusInternalServerError, `{"error":"model catalog unavailable"}`},
		{"oversized file rejected via fstat", oversizedPath, http.StatusInternalServerError, `{"error":"model catalog unavailable"}`},
		{"invalid JSON rejected", invalidJSONPath, http.StatusInternalServerError, `{"error":"invalid model catalog"}`},
		{"valid regular file served", validTarget, http.StatusOK, `{"models":[]}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router := gin.New()
			router.GET(modelsRoute, modelsHandler(tc.path))
			response := httptest.NewRecorder()
			router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, modelsRoute, nil))
			if response.Code != tc.code || response.Body.String() != tc.body {
				t.Fatalf("got %d %q, want %d %q", response.Code, response.Body.String(), tc.code, tc.body)
			}
			if response.Header().Get("Cache-Control") != "no-store" {
				t.Errorf("Cache-Control = %q, want no-store", response.Header().Get("Cache-Control"))
			}
		})
	}
}

func TestLoopbackHostAllowlist(t *testing.T) {
	gin.SetMode(gin.TestMode)
	router := gin.New()
	router.Use(allowLoopbackHost(58433))
	router.GET("/healthz", func(c *gin.Context) { c.Status(http.StatusOK) })
	for _, tc := range []struct {
		host string
		want int
	}{
		{"127.0.0.1:58433", http.StatusOK},
		{"localhost:58433", http.StatusOK},
		{"[::1]:58433", http.StatusOK},
		{"foreign.invalid:58433", http.StatusMisdirectedRequest},
		{"localhost:80", http.StatusMisdirectedRequest},
		{"127.0.0.1", http.StatusMisdirectedRequest},
		{"", http.StatusMisdirectedRequest},
	} {
		req := httptest.NewRequest(http.MethodGet, "/healthz", nil)
		req.Host = tc.host
		response := httptest.NewRecorder()
		router.ServeHTTP(response, req)
		if response.Code != tc.want {
			t.Errorf("host %q returned %d, want %d", tc.host, response.Code, tc.want)
		}
	}
}

func TestHealthProof(t *testing.T) {
	gin.SetMode(gin.TestMode)
	secret := decodeSecret(strings.Repeat("ab", 32))
	nonce := strings.Repeat("cd", 32)
	const expected = "311ba868cc66bc17cad6d4065ccc1067a4b7c5270bffc73aacd5ce619dcf0820"
	for _, tc := range []struct {
		name, method, query, want string
		secret                    []byte
	}{
		{"known HMAC", http.MethodGet, "?nonce=" + nonce, expected, secret},
		{"no nonce", http.MethodGet, "", "", secret},
		{"invalid nonce", http.MethodGet, "?nonce=bad", "", secret},
		{"no secret", http.MethodGet, "?nonce=" + nonce, "", nil},
		{"HEAD", http.MethodHead, "?nonce=" + nonce, "", secret},
	} {
		t.Run(tc.name, func(t *testing.T) {
			router := gin.New()
			router.Use(healthProof(tc.secret, newManagementChallenges(time.Now)))
			router.GET("/healthz", func(c *gin.Context) { c.Status(http.StatusOK) })
			router.HEAD("/healthz", func(c *gin.Context) { c.Status(http.StatusOK) })
			response := httptest.NewRecorder()
			router.ServeHTTP(response, httptest.NewRequest(tc.method, "/healthz"+tc.query, nil))
			if response.Header().Get(proofHeader) != tc.want {
				t.Fatal("unexpected proof result")
			}
			challenge := response.Header().Get(challengeHeader)
			if (tc.want == "" && challenge != "") || (tc.want != "" && decodeSecret(challenge) == nil) {
				t.Fatal("unexpected challenge result")
			}
		})
	}
}

func TestWrapperRunsSDKAndKeepsManagementAuthentication(t *testing.T) {
	dir := t.TempDir()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := listener.Addr().String()
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		t.Fatal(err)
	}
	const key = "abababababababababababababababababababababababababababababababab"
	clientKey := strings.Repeat("cd", 32)
	t.Setenv(instanceSecretEnv, strings.Repeat("ef", 32))
	t.Setenv(managementKeyEnv, key)
	var hash bytes.Buffer
	if err := run(t.Context(), []string{"hash-management-key"}, strings.NewReader(key), &hash); err != nil {
		t.Fatal(err)
	}
	authPath := filepath.Join(dir, "auth")
	configPath := filepath.Join(dir, "config.yaml")
	catalogPath := filepath.Join(dir, "models.json")
	config := fmt.Sprintf("config-version: 8\nserver:\n  host: 127.0.0.1\n  port: %d\nmanagement:\n  allow-remote: false\n  secret-key: %q\n  disable-control-panel: true\noauth:\n  auth-dir: %q\n  providers: {aistudio: {ws-auth: true}}\naccess: {api-keys: [%q]}\n",
		port, strings.TrimSpace(hash.String()), authPath, clientKey)
	if err := os.WriteFile(configPath, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(catalogPath, []byte(`{"models":[]}`), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		done <- run(ctx, []string{"-config", configPath, "-models-catalog", catalogPath}, strings.NewReader(""), io.Discard)
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-done:
			if err != nil && err != context.Canceled {
				t.Errorf("SDK shutdown: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Error("SDK did not stop on context cancellation")
		}
	})
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{Proxy: nil}}
	defer client.CloseIdleConnections()
	base := "http://" + address
	deadline := time.Now().Add(8 * time.Second)
	for {
		res, err := client.Get(base + "/healthz")
		if err == nil {
			res.Body.Close()
			if res.StatusCode != http.StatusOK {
				t.Fatalf("upstream health route returned %d", res.StatusCode)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("SDK listener did not become ready: %v", err)
		}
		time.Sleep(25 * time.Millisecond)
	}

	for _, name := range []string{instanceSecretEnv, managementKeyEnv} {
		if _, ok := os.LookupEnv(name); ok {
			t.Errorf("%s remained in the environment", name)
		}
	}
	const credentialsRoute = "/v8/management/credentials"
	const legacyCredentialsRoute = "/v0/management/auth-files"
	const dynamicPluginRoute = "/v0/management/plugins/synthetic/dynamic"
	for _, tc := range []struct {
		name, path, key, host string
		want                  int
	}{
		{"management without key", credentialsRoute, "", "", http.StatusUnauthorized},
		{"management rejects the raw key", credentialsRoute, key, "", http.StatusUnauthorized},
		{"client key rejected by management", credentialsRoute, clientKey, "", http.StatusUnauthorized},
		{"management accepts a signed request", credentialsRoute, "", "", http.StatusOK},
		{"legacy management rejects the raw key", legacyCredentialsRoute, key, "", http.StatusUnauthorized},
		{"legacy management accepts a signed request", legacyCredentialsRoute, "", "", http.StatusOK},
		{"signed dynamic plugin route is unavailable", dynamicPluginRoute, "", "", http.StatusNotFound},
		{"callback exception is exact", "/v8/management/oauth/callback/extra", "", "", http.StatusUnauthorized},
		{"inference without key", "/v1/models", "", "", http.StatusUnauthorized},
		{"inference with key", "/v1/models", clientKey, "", http.StatusOK},
		{"inference POST without key", "/v1/responses/compact", "", "", http.StatusUnauthorized},
		{"inference POST reaches input validation with key", "/v1/responses/compact", clientKey, "", http.StatusBadRequest},
		{"Gemini without key", "/v1beta/models", "", "", http.StatusUnauthorized},
		{"Gemini with key", "/v1beta/models", clientKey, "", http.StatusOK},
		{"Responses WebSocket without key", "/backend-api/codex/responses", "", "", http.StatusUnauthorized},
		{"Responses passes auth and requires upgrade", "/backend-api/codex/responses", clientKey, "", http.StatusBadRequest},
		{"custom catalog without key", modelsRoute, "", "", http.StatusOK},
		{"custom catalog rejects foreign host", modelsRoute, "", "foreign.invalid", http.StatusMisdirectedRequest},
		{"callback accepts canonical loopback host", "/codex/callback", "", address, http.StatusOK},
		{"callback rejects foreign host", "/codex/callback", "", "foreign.invalid", http.StatusMisdirectedRequest},
		{"unknown path rejects foreign host", "/unknown", "", "foreign.invalid", http.StatusMisdirectedRequest},
		{"trailing slash rejects foreign host", "/healthz/", "", "foreign.invalid", http.StatusMisdirectedRequest},
	} {
		t.Run(tc.name, func(t *testing.T) {
			method := http.MethodGet
			var body io.Reader
			if tc.path == "/v1/responses/compact" {
				method = http.MethodPost
				body = strings.NewReader(`{"stream":true}`)
			}
			req, err := http.NewRequest(method, base+tc.path, body)
			if err != nil {
				t.Fatal(err)
			}
			if tc.host != "" {
				req.Host = tc.host
			}
			if tc.key != "" {
				req.Header.Set("Authorization", "Bearer "+tc.key)
			}
			signed := tc.path == dynamicPluginRoute ||
				((tc.path == credentialsRoute || tc.path == legacyCredentialsRoute) && tc.want == http.StatusOK)
			if signed {
				res, err := client.Get(base + "/healthz?nonce=" + strings.Repeat("34", 32))
				if err != nil {
					t.Fatal(err)
				}
				res.Body.Close()
				challenge := res.Header.Get(challengeHeader)
				if res.StatusCode != http.StatusOK || decodeSecret(challenge) == nil {
					t.Fatal("expected a fresh gateway challenge")
				}
				req.Header.Set(challengeHeader, challenge)
				req.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, method, tc.path, nil)))
			}
			res, err := client.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			if res.StatusCode != tc.want {
				t.Fatalf("got status %d, want %d", res.StatusCode, tc.want)
			}
			if signed && tc.want == http.StatusOK {
				var credentials struct {
					Files []json.RawMessage `json:"files"`
				}
				if err := json.NewDecoder(res.Body).Decode(&credentials); err != nil ||
					credentials.Files == nil || len(credentials.Files) != 0 || res.Header.Get("X-CPA-VERSION") == "" {
					t.Fatal("expected an empty credential list and version header")
				}
			}
		})
	}
	for _, path := range []string{"/v0/management/oauth-callback", "/v8/management/oauth/callback"} {
		for _, method := range []string{http.MethodGet, http.MethodPost} {
			t.Run(method+" "+path, func(t *testing.T) {
				req, err := http.NewRequest(method, base+path, strings.NewReader(`{}`))
				if err != nil {
					t.Fatal(err)
				}
				res, err := client.Do(req)
				if err != nil {
					t.Fatal(err)
				}
				defer res.Body.Close()
				var body map[string]string
				if err := json.NewDecoder(res.Body).Decode(&body); err != nil ||
					res.StatusCode != http.StatusBadRequest || body["error"] != "state is required" {
					t.Fatalf("expected upstream callback validation, got %d (%v)", res.StatusCode, body)
				}
			})
		}
	}
}
