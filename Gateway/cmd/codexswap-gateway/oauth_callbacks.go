package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gin-gonic/gin"
)

const (
	oauthStart                = "/v8/management/oauth/auth-url"
	oauthSession              = "/v8/management/oauth/session"
	oauthReturn               = "/v8/management/oauth/callback"
	oauthCallbackTimeout      = 5 * time.Minute
	oauthCallbackWriteTimeout = 30 * time.Second
	oauthClaimedTTL           = 10 * time.Minute
	oauthClaimedLimit         = 256
	oauthResponseBodyLimit    = 4 << 20
)

var errBufferedResponseTooLarge = errors.New("buffered OAuth response exceeded size limit")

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
	listenNet     func(network, address string) (net.Listener, error)
	now           func() time.Time
	responseLimit int
	mu            sync.Mutex
	active        map[string]context.CancelFunc
	claimed       map[string]time.Time
}

func newOAuthCallbacks(ctx context.Context, port int, key string, challenges *managementChallenges) *oauthCallbacks {
	return &oauthCallbacks{
		ctx:           ctx,
		gatewayHost:   net.JoinHostPort("127.0.0.1", strconv.Itoa(port)),
		managementKey: key,
		challenges:    challenges,
		listenNet:     net.Listen,
		now:           time.Now,
		responseLimit: oauthResponseBodyLimit,
		active:        make(map[string]context.CancelFunc),
		claimed:       make(map[string]time.Time),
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
		limit := b.responseLimit
		if limit <= 0 {
			limit = oauthResponseBodyLimit
		}
		original := c.Writer
		buffer := newBufferedOAuthResponse(original, limit)
		defer func() { c.Writer = original }()
		c.Writer = buffer
		r.Header.Set("Accept-Encoding", "identity")
		c.Next()
		c.Writer = original
		if buffer.overflowed {
			c.AbortWithStatus(http.StatusBadGateway)
			return
		}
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
		copyHeaders(original.Header(), buffer.header)
		c.Status(buffer.status)
		if buffer.body.Len() > 0 {
			_, _ = c.Writer.Write(buffer.body.Bytes())
		} else {
			c.Writer.WriteHeaderNow()
		}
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

func copyHeaders(dst, src http.Header) {
	for key, values := range src {
		cloned := make([]string, len(values))
		copy(cloned, values)
		dst[key] = cloned
	}
}

type bufferedOAuthResponse struct {
	gin.ResponseWriter
	header     http.Header
	body       bytes.Buffer
	status     int
	written    bool
	overflowed bool
	limit      int
}

func newBufferedOAuthResponse(original gin.ResponseWriter, limit int) *bufferedOAuthResponse {
	return &bufferedOAuthResponse{
		ResponseWriter: original,
		header:         make(http.Header),
		status:         http.StatusOK,
		limit:          limit,
	}
}

func (w *bufferedOAuthResponse) Header() http.Header { return w.header }
func (w *bufferedOAuthResponse) WriteHeader(status int) {
	if status > 0 && !w.written {
		w.status = status
	}
}
func (w *bufferedOAuthResponse) WriteHeaderNow() { w.written = true }
func (w *bufferedOAuthResponse) Status() int     { return w.status }
func (w *bufferedOAuthResponse) Written() bool   { return w.written }
func (w *bufferedOAuthResponse) Flush()          {}
func (w *bufferedOAuthResponse) Size() int {
	if !w.written {
		return -1
	}
	return w.body.Len()
}
func (w *bufferedOAuthResponse) Write(data []byte) (int, error) {
	w.WriteHeaderNow()
	if w.overflowed {
		return 0, errBufferedResponseTooLarge
	}
	if len(data) > w.limit-w.body.Len() {
		w.overflowed = true
		return 0, errBufferedResponseTooLarge
	}
	return w.body.Write(data)
}
func (w *bufferedOAuthResponse) WriteString(data string) (int, error) {
	w.WriteHeaderNow()
	if w.overflowed {
		return 0, errBufferedResponseTooLarge
	}
	if len(data) > w.limit-w.body.Len() {
		w.overflowed = true
		return 0, errBufferedResponseTooLarge
	}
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

func isIPv6Unavailable(err error) bool {
	return errors.Is(err, syscall.EAFNOSUPPORT) ||
		errors.Is(err, syscall.EADDRNOTAVAIL) ||
		errors.Is(err, syscall.EPROTONOSUPPORT) ||
		errors.Is(err, syscall.EPFNOSUPPORT)
}

func (b *oauthCallbacks) listen(location callbackLocation, state string) bool {
	if b.ctx.Err() != nil || state == "" {
		return false
	}
	listenFn := b.listenNet
	if listenFn == nil {
		listenFn = net.Listen
	}
	ipv4, err := listenFn("tcp4", net.JoinHostPort("127.0.0.1", location.port))
	if err != nil {
		return false
	}
	ipv6, err := listenFn("tcp6", net.JoinHostPort("::1", location.port))
	if err != nil {
		if !isIPv6Unavailable(err) {
			_ = ipv4.Close()
			return false
		}
		ipv6 = nil
	}
	ctx, cancel := context.WithTimeout(b.ctx, oauthCallbackTimeout)
	b.mu.Lock()
	if b.ctx.Err() != nil {
		b.mu.Unlock()
		cancel()
		_ = ipv4.Close()
		if ipv6 != nil {
			_ = ipv6.Close()
		}
		return false
	}
	b.pruneClaimedLocked(b.nowTime())
	_, active := b.active[state]
	_, alreadyClaimed := b.claimed[state]
	if active || alreadyClaimed {
		b.mu.Unlock()
		cancel()
		_ = ipv4.Close()
		if ipv6 != nil {
			_ = ipv6.Close()
		}
		return false
	}
	b.active[state] = cancel
	b.mu.Unlock()
	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			b.callback(w, r, location, state)
		}),
		ReadHeaderTimeout: 3 * time.Second,
		WriteTimeout:      oauthCallbackWriteTimeout,
		IdleTimeout:       3 * time.Second,
	}
	go func() { _ = server.Serve(ipv4) }()
	if ipv6 != nil {
		go func() { _ = server.Serve(ipv6) }()
	}
	go func() {
		<-ctx.Done()
		b.stop(state)
		shutdown, finish := context.WithTimeout(context.Background(), 2*time.Second)
		defer finish()
		_ = server.Shutdown(shutdown)
	}()
	return true
}

func (b *oauthCallbacks) nowTime() time.Time {
	if b.now != nil {
		return b.now()
	}
	return time.Now()
}

func (b *oauthCallbacks) claim(state string) bool {
	if state == "" {
		return false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	now := b.nowTime()
	b.pruneClaimedLocked(now)
	if _, already := b.claimed[state]; already {
		return false
	}
	b.markClaimedLocked(state, now)
	return true
}

func (b *oauthCallbacks) stop(state string) {
	if state == "" {
		return
	}
	b.mu.Lock()
	cancel := b.active[state]
	delete(b.active, state)
	now := b.nowTime()
	b.pruneClaimedLocked(now)
	b.markClaimedLocked(state, now)
	b.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (b *oauthCallbacks) markClaimedLocked(state string, now time.Time) {
	if b.claimed == nil {
		b.claimed = make(map[string]time.Time)
	}
	if _, exists := b.claimed[state]; !exists && len(b.claimed) >= oauthClaimedLimit {
		var oldestKey string
		var oldestTime time.Time
		first := true
		for k, exp := range b.claimed {
			if first || exp.Before(oldestTime) {
				oldestKey = k
				oldestTime = exp
				first = false
			}
		}
		if !first {
			delete(b.claimed, oldestKey)
		}
	}
	b.claimed[state] = now.Add(oauthClaimedTTL)
}

func (b *oauthCallbacks) pruneClaimedLocked(now time.Time) {
	for k, exp := range b.claimed {
		if !now.Before(exp) {
			delete(b.claimed, k)
		}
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
	if !b.claim(state) {
		http.Error(w, "OAuth callback already processed.", http.StatusConflict)
		return
	}
	defer b.stop(state)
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
}
