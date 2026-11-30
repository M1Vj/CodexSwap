package main

import (
	"context"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
)

func TestGivenPinnedBrowserRedirectWhenCheckingLocationThenOnlyExactLoopbackMatches(t *testing.T) {
	for provider, location := range callbackLocations {
		valid := "http://localhost:" + location.port + location.path
		for _, test := range []struct {
			redirect string
			want     bool
		}{
			{valid, true},
			{valid + "?state=untrusted", false},
			{"http://example.test:" + location.port + location.path, false},
			{"http://localhost:9999" + location.path, false},
			{"http://user@localhost:" + location.port + location.path, false},
		} {
			authorization := "https://provider.example.test/?redirect_uri=" + url.QueryEscape(test.redirect)
			if got := location.matches(authorization); got != test.want {
				t.Errorf("%s redirect accepted = %t, want %t", provider, got, test.want)
			}
		}
	}
}

func TestGivenCallbackListenerWhenStateOrHostDiffersThenSDKReceivesOnlyMatchingCallback(t *testing.T) {
	const gatewayPort = 58433
	callbacks := newOAuthCallbacks(context.Background(), gatewayPort, "", nil)
	location := callbackLocations["codex"]
	calls := 0
	router := gin.New()
	router.Use(allowLoopbackHost(gatewayPort), signedManagement("", nil))
	router.GET(oauthReturn, func(c *gin.Context) {
		r := c.Request
		calls++
		if r.Host != "127.0.0.1:58433" || r.URL.Query().Get("state") != "synthetic-state" ||
			r.URL.Query().Get("code") != "synthetic-code" || r.URL.Query().Has("provider") {
			t.Error("callback forwarding changed the expected request")
		}
		c.Status(http.StatusOK)
	})
	callbacks.router = router
	for _, test := range []struct {
		host, state string
		want        int
	}{
		{"localhost:1455", "wrong-state", http.StatusBadRequest},
		{"example.test:1455", "synthetic-state", http.StatusBadRequest},
		{"localhost:1455", "synthetic-state", http.StatusOK},
	} {
		request := httptest.NewRequest(http.MethodGet,
			location.path+"?code=synthetic-code&provider=other&state="+test.state, nil)
		request.Host = test.host
		response := httptest.NewRecorder()
		callbacks.callback(response, request, location, "synthetic-state")
		if response.Code != test.want || strings.Contains(response.Body.String(), "synthetic-code") {
			t.Errorf("callback status = %d, want %d; visible token = %t", response.Code, test.want,
				strings.Contains(response.Body.String(), "synthetic-code"))
		}
	}
	if calls != 1 {
		t.Errorf("forwarded %d calls, want 1", calls)
	}
}

func TestGivenWebUIOverrideWhenStartingBrowserFlowThenWildcardListenerIsRejected(t *testing.T) {
	router := gin.New()
	callbacks := newOAuthCallbacks(context.Background(), 58433, "", nil)
	router.Use(callbacks.middleware())
	router.POST(oauthStart, func(*gin.Context) { t.Error("wildcard option reached SDK handler") })
	for _, test := range []struct{ suffix, body string }{
		{"", `{"provider":"codex","is_webui":true}`},
		{"?is_webui=1", `{"provider":"codex","is_webui":false}`},
	} {
		request := httptest.NewRequest(http.MethodPost, oauthStart+test.suffix, strings.NewReader(test.body))
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != http.StatusBadRequest {
			t.Errorf("status = %d, want 400", response.Code)
		}
	}
}

func TestGivenInvalidBrowserRedirectWhenStartingOAuthThenSessionCleanupIsSigned(t *testing.T) {
	const gatewayPort = 58433
	const state = "synthetic-state"
	const body = `{"provider":"codex","is_webui":false}`
	key := strings.Repeat("ab", 32)
	challenges := newManagementChallenges(time.Now)
	callbacks := newOAuthCallbacks(context.Background(), gatewayPort, key, challenges)
	router := gin.New()
	router.Use(allowLoopbackHost(gatewayPort), signedManagement(key, challenges), callbacks.middleware())
	callbacks.router = router
	router.POST(oauthStart, func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"url": "https://provider.example.test/", "state": state})
	})
	cancelled := false
	router.DELETE(oauthSession, func(c *gin.Context) {
		cancelled = c.Query("state") == state && c.Request.Host == "127.0.0.1:58433"
		c.Status(http.StatusOK)
	})
	request := httptest.NewRequest(http.MethodPost, oauthStart, strings.NewReader(body))
	request.Host = "127.0.0.1:58433"
	challenge := issueTestChallenge(t, challenges)
	request.Header.Set(challengeHeader, challenge)
	request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, request.Method, request.RequestURI, []byte(body))))
	response := httptest.NewRecorder()
	router.ServeHTTP(response, request)
	if response.Code != http.StatusConflict || !cancelled {
		t.Fatalf("start returned %d, session cleanup reached the SDK: %t", response.Code, cancelled)
	}
}
