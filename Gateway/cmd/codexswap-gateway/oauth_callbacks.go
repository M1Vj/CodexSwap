package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	oauthStart   = "/v8/management/oauth/auth-url"
	oauthSession = "/v8/management/oauth/session"
	oauthReturn  = "/v8/management/oauth/callback"
)

type callbackLocation struct{ port, path string }

// The upstream WebUI forwarders bind wildcard addresses. These three pinned
// browser flows use their registered localhost redirect URIs with a loopback listener.
var callbackLocations = map[string]callbackLocation{
	"codex":       {"1455", "/auth/callback"},
	"claude":      {"54545", "/callback"},
	"antigravity": {"51121", "/oauth-callback"},
}

type oauthCallbacks struct {
	ctx           context.Context
	gatewayHost   string
	managementKey string
	challenges    *managementChallenges
	router        http.Handler
	mu            sync.Mutex
	active        map[string]context.CancelFunc
}

func newOAuthCallbacks(ctx context.Context, port int, key string, challenges *managementChallenges) *oauthCallbacks {
	return &oauthCallbacks{
		ctx: ctx, gatewayHost: net.JoinHostPort("127.0.0.1", strconv.Itoa(port)),
		managementKey: key, challenges: challenges, active: make(map[string]context.CancelFunc),
	}
}

// Management routes reach this middleware after their signature is verified.
func (b *oauthCallbacks) middleware() gin.HandlerFunc {
	return func(c *gin.Context) {
		r := c.Request
		if r.Method == http.MethodDelete && r.URL.Path == oauthSession {
			c.Next()
			if c.Writer.Status() == http.StatusOK {
				b.stop(r.URL.Query().Get("state"))
			}
			return
		}
		if r.Method != http.MethodPost || r.URL.Path != oauthStart || r.Body == nil {
			return
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, 4097))
		_ = r.Body.Close()
		if err != nil || len(body) > 4096 {
			c.AbortWithStatus(http.StatusBadRequest)
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
		var start struct {
			Provider string `json:"provider"`
			IsWebUI  *bool  `json:"is_webui"`
		}
		if json.Unmarshal(body, &start) != nil || start.IsWebUI == nil || *start.IsWebUI {
			c.AbortWithStatus(http.StatusBadRequest)
			return
		}
		if r.URL.Query().Has("is_webui") {
			c.AbortWithStatus(http.StatusBadRequest)
			return
		}
		location, needsListener := callbackLocations[start.Provider]
		if !needsListener {
			return
		}
		original := c.Writer
		buffer := &bufferedOAuthResponse{ResponseWriter: original, status: http.StatusOK}
		defer func() { c.Writer = original }()
		c.Writer = buffer
		r.Header.Set("Accept-Encoding", "identity")
		c.Next()
		c.Writer = original
		if buffer.status == http.StatusOK {
			var response struct {
				URL   string `json:"url"`
				State string `json:"state"`
			}
			if json.Unmarshal(buffer.body.Bytes(), &response) != nil || response.State == "" {
				c.AbortWithStatus(http.StatusBadGateway)
				return
			}
			if !location.matches(response.URL) || !b.listen(location, response.State) {
				b.cancelUpstream(response.State)
				c.AbortWithStatus(http.StatusConflict)
				return
			}
		}
		c.Status(buffer.status)
		_, _ = c.Writer.Write(buffer.body.Bytes())
	}
}

func (b *oauthCallbacks) cancelUpstream(state string) {
	challenge, err := b.challenges.issue()
	if err != nil {
		return
	}
	target := oauthSession + "?" + url.Values{"state": {state}}.Encode()
	request := b.gatewayRequest(http.MethodDelete, target)
	request.Header.Set(challengeHeader, challenge)
	request.Header.Set(signatureHeader, hex.EncodeToString(managementMAC(b.managementKey, challenge, request.Method, target, nil)))
	b.router.ServeHTTP(httptest.NewRecorder(), request)
}

func (b *oauthCallbacks) gatewayRequest(method, target string) *http.Request {
	request := httptest.NewRequest(method, target, nil)
	request.Host = b.gatewayHost
	request.RemoteAddr = "127.0.0.1:0"
	return request
}

type bufferedOAuthResponse struct {
	gin.ResponseWriter
	body   bytes.Buffer
	status int
}

func (w *bufferedOAuthResponse) WriteHeader(status int) { w.status = status }
func (w *bufferedOAuthResponse) WriteHeaderNow()        {}
func (w *bufferedOAuthResponse) Status() int            { return w.status }
func (w *bufferedOAuthResponse) Written() bool          { return w.body.Len() > 0 }
func (w *bufferedOAuthResponse) Write(data []byte) (int, error) {
	return w.body.Write(data)
}
func (w *bufferedOAuthResponse) WriteString(data string) (int, error) {
	return w.body.WriteString(data)
}

func (l callbackLocation) matches(authURL string) bool {
	authorization, err := url.Parse(authURL)
	if err != nil || authorization.Scheme != "https" {
		return false
	}
	callback, err := url.Parse(authorization.Query().Get("redirect_uri"))
	return err == nil && callback.Scheme == "http" && callback.Hostname() == "localhost" &&
		callback.Port() == l.port && callback.Path == l.path && callback.User == nil &&
		callback.RawQuery == "" && callback.Fragment == ""
}

func (b *oauthCallbacks) listen(location callbackLocation, state string) bool {
	if b.ctx.Err() != nil {
		return false
	}
	ipv4, err := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", location.port))
	if err != nil {
		return false
	}
	ipv6, err := net.Listen("tcp6", net.JoinHostPort("::1", location.port))
	if err != nil {
		_ = ipv4.Close()
		return false
	}
	ctx, cancel := context.WithTimeout(b.ctx, 5*time.Minute)
	b.mu.Lock()
	b.active[state] = cancel
	b.mu.Unlock()
	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			b.callback(w, r, location, state)
		}),
		ReadHeaderTimeout: 3 * time.Second,
		WriteTimeout:      3 * time.Second,
		IdleTimeout:       3 * time.Second,
	}
	go func() { _ = server.Serve(ipv4) }()
	go func() { _ = server.Serve(ipv6) }()
	go func() {
		<-ctx.Done()
		b.stop(state)
		shutdown, finish := context.WithTimeout(context.Background(), 2*time.Second)
		defer finish()
		_ = server.Shutdown(shutdown)
	}()
	return true
}

func (b *oauthCallbacks) stop(state string) {
	b.mu.Lock()
	cancel := b.active[state]
	delete(b.active, state)
	b.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (b *oauthCallbacks) callback(w http.ResponseWriter, r *http.Request, location callbackLocation, state string) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Connection", "close")
	query := r.URL.Query()
	if r.Method != http.MethodGet || r.URL.Path != location.path || len(r.URL.RawQuery) > 16384 ||
		query.Get("state") != state || !strings.EqualFold(r.Host, net.JoinHostPort("localhost", location.port)) {
		http.Error(w, "Invalid OAuth callback.", http.StatusBadRequest)
		return
	}
	payload := url.Values{"state": {state}, "code": {query.Get("code")}, "error": {query.Get("error")}}
	response := httptest.NewRecorder()
	callback := b.gatewayRequest(http.MethodGet, oauthReturn+"?"+payload.Encode())
	b.router.ServeHTTP(response, callback)
	if response.Code != http.StatusOK {
		http.Error(w, "The gateway could not accept this callback.", http.StatusBadRequest)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = io.WriteString(w, "The gateway received the callback. Return to CodexSwap to check sign-in.")
	b.stop(state)
}
