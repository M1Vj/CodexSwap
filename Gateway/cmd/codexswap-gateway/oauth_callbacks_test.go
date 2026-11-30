package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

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
	callbacks := newOAuthCallbacks(context.Background())
	location := callbackLocations["codex"]
	calls := 0
	callbacks.router = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if r.URL.Path != oauthReturn || r.URL.Query().Get("state") != "synthetic-state" ||
			r.URL.Query().Get("code") != "synthetic-code" || r.URL.Query().Has("provider") {
			t.Error("callback forwarding changed the expected request")
		}
		w.WriteHeader(http.StatusOK)
	})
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
	callbacks := newOAuthCallbacks(context.Background())
	router.Use(callbacks.middleware("test-instance"))
	router.POST(oauthStart, func(*gin.Context) { t.Error("wildcard option reached SDK handler") })
	for _, test := range []struct{ suffix, body string }{
		{"", `{"provider":"codex","is_webui":true}`},
		{"?is_webui=1", `{"provider":"codex","is_webui":false}`},
	} {
		request := httptest.NewRequest(http.MethodPost, oauthStart+test.suffix, strings.NewReader(test.body))
		request.Header.Set("X-CodexSwap-Gateway-Instance", "test-instance")
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != http.StatusBadRequest {
			t.Errorf("status = %d, want 400", response.Code)
		}
	}
}
