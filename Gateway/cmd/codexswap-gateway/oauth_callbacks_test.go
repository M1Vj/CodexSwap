package main

import (
	"context"
	"encoding/hex"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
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

func TestGivenConcurrentDuplicateCallbacksWhenHandledThenSDKReceivesExactlyOne(t *testing.T) {
	gin.SetMode(gin.TestMode)
	const gatewayPort = 58433
	const state = "concurrent-state"
	callbacks := newOAuthCallbacks(context.Background(), gatewayPort, "", nil)
	location := callbackLocations["codex"]

	var calls atomic.Int32
	entered := make(chan struct{})
	release := make(chan struct{})
	router := gin.New()
	router.Use(allowLoopbackHost(gatewayPort), signedManagement("", nil))
	router.GET(oauthReturn, func(c *gin.Context) {
		if calls.Add(1) == 1 {
			close(entered)
			<-release
		}
		c.Status(http.StatusOK)
	})
	callbacks.router = router

	const workers = 16
	var okCount, conflictCount atomic.Int32
	var wg sync.WaitGroup
	start := make(chan struct{})
	for range workers {
		wg.Go(func() {
			<-start
			request := httptest.NewRequest(http.MethodGet,
				location.path+"?code=synthetic-code&state="+state, nil)
			request.Host = "localhost:" + location.port
			response := httptest.NewRecorder()
			callbacks.callback(response, request, location, state)
			switch response.Code {
			case http.StatusOK:
				okCount.Add(1)
			case http.StatusConflict:
				conflictCount.Add(1)
			default:
				t.Errorf("unexpected status %d", response.Code)
			}
		})
	}
	close(start)
	<-entered
	// Give sibling goroutines a moment to hit claim() while the first ServeHTTP is still in flight.
	time.Sleep(20 * time.Millisecond)
	close(release)
	wg.Wait()

	if calls.Load() != 1 || okCount.Load() != 1 || conflictCount.Load() != workers-1 {
		t.Fatalf("calls=%d ok=%d conflict=%d, want 1/1/%d", calls.Load(), okCount.Load(), conflictCount.Load(), workers-1)
	}

	// Subsequent replay after completion is also rejected before reaching the router.
	replayReq := httptest.NewRequest(http.MethodGet, location.path+"?code=synthetic-code&state="+state, nil)
	replayReq.Host = "localhost:" + location.port
	replayRes := httptest.NewRecorder()
	callbacks.callback(replayRes, replayReq, location, state)
	if replayRes.Code != http.StatusConflict || calls.Load() != 1 {
		t.Fatalf("replay got status %d, calls=%d, want 409/1", replayRes.Code, calls.Load())
	}

	// Stopped/cancelled state cannot be processed either.
	const cancelledState = "stopped-state"
	callbacks.stop(cancelledState)
	stoppedReq := httptest.NewRequest(http.MethodGet, location.path+"?code=synthetic-code&state="+cancelledState, nil)
	stoppedReq.Host = "localhost:" + location.port
	stoppedRes := httptest.NewRecorder()
	callbacks.callback(stoppedRes, stoppedReq, location, cancelledState)
	if stoppedRes.Code != http.StatusConflict || calls.Load() != 1 {
		t.Fatalf("stopped state got status %d, calls=%d, want 409/1", stoppedRes.Code, calls.Load())
	}
}

func TestGiven409AbortOrOverflowWhenBufferingOAuthStartThenUpstreamHeadersDoNotLeak(t *testing.T) {
	gin.SetMode(gin.TestMode)
	const gatewayPort = 58433
	const body = `{"provider":"codex","is_webui":false}`
	key := strings.Repeat("ab", 32)

	t.Run("409 abort isolates upstream headers", func(t *testing.T) {
		challenges := newManagementChallenges(time.Now)
		callbacks := newOAuthCallbacks(context.Background(), gatewayPort, key, challenges)
		router := gin.New()
		router.Use(allowLoopbackHost(gatewayPort), signedManagement(key, challenges), callbacks.middleware())
		callbacks.router = router
		router.POST(oauthStart, func(c *gin.Context) {
			c.Header("X-Upstream-Leak", "do-not-expose")
			c.Header("X-CPA-VERSION", "v8.1.14")
			c.Header("Set-Cookie", "upstream=secret")
			c.JSON(http.StatusOK, gin.H{"url": "https://provider.example.test/invalid-redirect", "state": "leak-state"})
		})
		router.DELETE(oauthSession, func(c *gin.Context) {
			c.Status(http.StatusOK)
		})
		request := httptest.NewRequest(http.MethodPost, oauthStart, strings.NewReader(body))
		request.Host = "127.0.0.1:58433"
		challenge := issueTestChallenge(t, challenges)
		request.Header.Set(challengeHeader, challenge)
		request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, request.Method, request.RequestURI, []byte(body))))
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != http.StatusConflict {
			t.Fatalf("got status %d, want 409", response.Code)
		}
		for _, leaked := range []string{"X-Upstream-Leak", "X-CPA-VERSION", "Set-Cookie", "Content-Type"} {
			if got := response.Header().Get(leaked); got != "" {
				t.Errorf("409 response leaked upstream header %s=%q", leaked, got)
			}
		}
		if response.Body.Len() != 0 {
			t.Errorf("409 response leaked body %q", response.Body.String())
		}
	})

	t.Run("buffered response overflow aborts 502 without leaking headers", func(t *testing.T) {
		challenges := newManagementChallenges(time.Now)
		callbacks := newOAuthCallbacks(context.Background(), gatewayPort, key, challenges)
		callbacks.responseLimit = 64
		router := gin.New()
		router.Use(allowLoopbackHost(gatewayPort), signedManagement(key, challenges), callbacks.middleware())
		callbacks.router = router
		router.POST(oauthStart, func(c *gin.Context) {
			c.Header("X-Upstream-Leak", "do-not-expose")
			c.Data(http.StatusOK, "application/json", []byte(strings.Repeat("a", 128)))
		})
		request := httptest.NewRequest(http.MethodPost, oauthStart, strings.NewReader(body))
		request.Host = "127.0.0.1:58433"
		challenge := issueTestChallenge(t, challenges)
		request.Header.Set(challengeHeader, challenge)
		request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, request.Method, request.RequestURI, []byte(body))))
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != http.StatusBadGateway {
			t.Fatalf("got status %d, want 502", response.Code)
		}
		if got := response.Header().Get("X-Upstream-Leak"); got != "" {
			t.Errorf("502 overflow response leaked upstream header %q", got)
		}
	})

	t.Run("committed response preserves upstream headers", func(t *testing.T) {
		challenges := newManagementChallenges(time.Now)
		callbacks := newOAuthCallbacks(context.Background(), gatewayPort, key, challenges)
		router := gin.New()
		router.Use(allowLoopbackHost(gatewayPort), signedManagement(key, challenges), callbacks.middleware())
		callbacks.router = router
		router.POST(oauthStart, func(c *gin.Context) {
			c.Header("X-CPA-VERSION", "v8.1.14")
			c.JSON(http.StatusBadRequest, gin.H{"error": "upstream bad request"})
		})
		request := httptest.NewRequest(http.MethodPost, oauthStart, strings.NewReader(body))
		request.Host = "127.0.0.1:58433"
		challenge := issueTestChallenge(t, challenges)
		request.Header.Set(challengeHeader, challenge)
		request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(key, challenge, request.Method, request.RequestURI, []byte(body))))
		response := httptest.NewRecorder()
		router.ServeHTTP(response, request)
		if response.Code != http.StatusBadRequest || response.Header().Get("X-CPA-VERSION") != "v8.1.14" ||
			!strings.HasPrefix(response.Header().Get("Content-Type"), "application/json") {
			t.Fatalf("committed response lost headers or status: code=%d headers=%v", response.Code, response.Header())
		}
	})
}

func TestGivenIPv6UnavailableWhenListeningForCallbackThenIPv4FallbackSucceedsAndConflictFails(t *testing.T) {
	if oauthCallbackWriteTimeout != 30*time.Second {
		t.Fatalf("oauthCallbackWriteTimeout = %v, want 30s", oauthCallbackWriteTimeout)
	}

	for _, ipv6Err := range []error{syscall.EADDRNOTAVAIL, syscall.EAFNOSUPPORT, syscall.EPROTONOSUPPORT} {
		t.Run("fallback_"+ipv6Err.Error(), func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			callbacks := newOAuthCallbacks(ctx, 58433, "", nil)
			var boundAddr string
			callbacks.listenNet = func(network, _ string) (net.Listener, error) {
				if network == "tcp4" {
					ln, err := net.Listen("tcp4", "127.0.0.1:0")
					if err == nil {
						boundAddr = ln.Addr().String()
					}
					return ln, err
				}
				return nil, &net.OpError{Op: "listen", Net: network, Err: ipv6Err}
			}
			router := gin.New()
			router.GET(oauthReturn, func(c *gin.Context) { c.Status(http.StatusOK) })
			callbacks.router = router

			if !callbacks.listen(callbackLocation{port: "1455", path: "/auth/callback"}, "ipv4-only-state") {
				t.Fatalf("listen() failed when tcp6 returned %v", ipv6Err)
			}
			defer callbacks.stop("ipv4-only-state")

			req, err := http.NewRequest(http.MethodGet, "http://"+boundAddr+"/auth/callback?state=ipv4-only-state&code=ok", nil)
			if err != nil {
				t.Fatal(err)
			}
			req.Host = "localhost:1455"
			client := &http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{Proxy: nil}}
			defer client.CloseIdleConnections()
			res, err := client.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			if res.StatusCode != http.StatusOK {
				t.Fatalf("IPv4-only callback returned %d, want 200", res.StatusCode)
			}
		})
	}

	t.Run("ipv6 EADDRINUSE still aborts and closes ipv4", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		callbacks := newOAuthCallbacks(ctx, 58433, "", nil)
		var ipv4Listener net.Listener
		callbacks.listenNet = func(network, _ string) (net.Listener, error) {
			if network == "tcp4" {
				ln, err := net.Listen("tcp4", "127.0.0.1:0")
				ipv4Listener = ln
				return ln, err
			}
			return nil, &net.OpError{Op: "listen", Net: network, Err: syscall.EADDRINUSE}
		}
		if callbacks.listen(callbackLocation{port: "1455", path: "/auth/callback"}, "conflict-state") {
			t.Fatal("listen() succeeded despite tcp6 EADDRINUSE")
		}
		if ipv4Listener == nil {
			t.Fatal("expected tcp4 listener to have been created")
		}
		if _, err := ipv4Listener.Accept(); err == nil {
			t.Fatal("tcp4 listener was not closed after tcp6 EADDRINUSE")
		}
	})
}
