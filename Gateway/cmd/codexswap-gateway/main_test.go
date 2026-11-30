package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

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
	var hash bytes.Buffer
	if err := run(t.Context(), []string{"hash-management-key"}, strings.NewReader(key), &hash); err != nil {
		t.Fatal(err)
	}
	authPath := filepath.Join(dir, "auth")
	configPath := filepath.Join(dir, "config.yaml")
	catalogPath := filepath.Join(dir, "models.json")
	config := fmt.Sprintf("config-version: 8\nserver:\n  host: 127.0.0.1\n  port: %d\nmanagement:\n  allow-remote: false\n  secret-key: %q\n  disable-control-panel: true\noauth:\n  auth-dir: %q\n",
		port, strings.TrimSpace(hash.String()), authPath)
	if err := os.WriteFile(configPath, []byte(config), 0600); err != nil {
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
	client := &http.Client{Timeout: 500 * time.Millisecond, Transport: &http.Transport{Proxy: nil}}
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

	for _, tc := range []struct {
		name, path, key string
		want            int
	}{
		{"SDK credentials without a key", "/v8/management/credentials", "", http.StatusUnauthorized},
		{"SDK credentials with the correct key", "/v8/management/credentials", key, http.StatusOK},
		{"custom route on SDK listener", modelsRoute, "", http.StatusNotFound},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req, err := http.NewRequest(http.MethodGet, base+tc.path, nil)
			if err != nil {
				t.Fatal(err)
			}
			if tc.key != "" {
				req.Header.Set("Authorization", "Bearer "+tc.key)
			}
			res, err := client.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			if res.StatusCode != tc.want {
				t.Fatalf("got status %d, want %d", res.StatusCode, tc.want)
			}
			if tc.key != "" {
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
}
