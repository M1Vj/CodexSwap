package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/config"
	log "github.com/sirupsen/logrus"
	"golang.org/x/crypto/bcrypt"
)

const (
	modelsRoute       = "/backend-api/codex/models"
	catalogLimit      = 32 << 20
	instanceSecretEnv = "CODEXSWAP_GATEWAY_INSTANCE_SECRET"
	proofHeader       = "X-CodexSwap-Gateway-Proof"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdin, os.Stdout); err != nil && !errors.Is(err, context.Canceled) {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, input io.Reader, output io.Writer) error {
	if len(args) == 1 && args[0] == "hash-management-key" {
		key, err := io.ReadAll(io.LimitReader(input, 65))
		if err != nil || len(key) != 64 {
			return errors.New("invalid management key input")
		}
		if _, err := hex.DecodeString(string(key)); err != nil {
			return errors.New("invalid management key input")
		}
		hash, err := bcrypt.GenerateFromPassword(key, bcrypt.DefaultCost)
		if err != nil {
			return errors.New("could not hash the management key")
		}
		_, err = fmt.Fprintln(output, string(hash))
		return err
	}

	flags := flag.NewFlagSet("codexswap-gateway", flag.ContinueOnError)
	flags.SetOutput(output)
	configPath := flags.String("config", "", "absolute gateway config path")
	catalogPath := flags.String("models-catalog", "", "absolute Codex model catalog path")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || !filepath.IsAbs(*configPath) || !filepath.IsAbs(*catalogPath) {
		return errors.New("absolute -config and -models-catalog paths are required")
	}
	return serve(ctx, *configPath, *catalogPath)
}

func serve(ctx context.Context, configPath, catalogPath string) error {
	secret := decodeSecret(os.Getenv(instanceSecretEnv))
	key := os.Getenv(managementKeyEnv)
	secretErr := os.Unsetenv(instanceSecretEnv)
	keyErr := os.Unsetenv(managementKeyEnv)
	if secretErr != nil || secret == nil {
		return errors.New("gateway instance secret is unavailable")
	}
	if keyErr != nil || decodeSecret(key) == nil {
		return errors.New("gateway management key is unavailable")
	}
	// The upstream environment password overrides the configured local-only policy.
	if err := os.Unsetenv("MANAGEMENT_PASSWORD"); err != nil {
		return errors.New("could not clear the inherited management password")
	}
	log.SetLevel(log.WarnLevel)
	// Upstream CLIProxyAPI SDK warn/error logs can include raw provider HTTP error
	// bodies and account emails/auth IDs. Keep logrus on stdout — which
	// GatewaySupervisor discards — so only controlled wrapper errors reach
	// os.Stderr and Gateway/stderr.log.
	log.SetOutput(os.Stdout)
	gin.SetMode(gin.ReleaseMode)

	cfg, err := config.LoadConfig(configPath)
	if err != nil {
		return errors.New("could not read the gateway configuration")
	}
	if cfg.Host != "127.0.0.1" || cfg.Port < 1 || cfg.Port > 65535 || cfg.RemoteManagement.AllowRemote ||
		cfg.Home.Enabled || !filepath.IsAbs(cfg.AuthDir) {
		return errors.New("gateway configuration requires a loopback listener and a local auth directory")
	}
	if len(cfg.APIKeys) != 1 || decodeSecret(cfg.APIKeys[0]) == nil || !cfg.WebsocketAuth {
		return errors.New("gateway configuration requires client API key authentication")
	}
	challenges := newManagementChallenges(time.Now)
	callbacks := newOAuthCallbacks(ctx, cfg.Port, key, challenges)
	service, err := cliproxy.NewBuilder().
		WithConfig(cfg).
		WithConfigPath(configPath).
		WithServerOptions(
			api.WithEngineConfigurator(func(router *gin.Engine) {
				// Gin's automatic redirects bypass middleware.
				router.RedirectTrailingSlash = false
				router.RedirectFixedPath = false
				router.Use(allowLoopbackHost(cfg.Port), healthProof(secret, challenges),
					signedManagement(key, challenges), callbacks.middleware())
			}),
			api.WithRouterConfigurator(func(router *gin.Engine, _ *handlers.BaseAPIHandler, _ *config.Config) {
				callbacks.router = router
				router.GET(modelsRoute, modelsHandler(catalogPath))
			}),
		).
		Build()
	if err != nil {
		return errors.New("could not configure the gateway service")
	}
	return service.Run(ctx)
}

func decodeSecret(value string) []byte {
	if len(value) != sha256.Size*2 {
		return nil
	}
	decoded, err := hex.DecodeString(value)
	if err != nil {
		return nil
	}
	return decoded
}

func allowLoopbackHost(port int) gin.HandlerFunc {
	suffix := ":" + strconv.Itoa(port)
	return func(c *gin.Context) {
		host := strings.ToLower(c.Request.Host)
		if port == 80 {
			switch host {
			case "127.0.0.1", "localhost", "[::1]":
				return
			}
		}
		switch host {
		case "127.0.0.1" + suffix, "localhost" + suffix, "[::1]" + suffix:
			return
		default:
			c.AbortWithStatusJSON(http.StatusMisdirectedRequest, gin.H{"error": "invalid gateway host"})
		}
	}
}

func healthProof(secret []byte, challenges *managementChallenges) gin.HandlerFunc {
	return func(c *gin.Context) {
		if c.Request.Method != http.MethodGet || c.Request.URL.Path != "/healthz" {
			return
		}
		c.Header("Cache-Control", "no-store")
		nonce := c.Query("nonce")
		if len(secret) != sha256.Size || decodeSecret(nonce) == nil {
			return
		}
		challenge, err := challenges.issue()
		if err != nil {
			c.AbortWithStatusJSON(http.StatusServiceUnavailable, gin.H{"error": "gateway challenge unavailable"})
			return
		}
		mac := hmac.New(sha256.New, secret)
		_, _ = io.WriteString(mac, nonce)
		c.Header(proofHeader, hex.EncodeToString(mac.Sum(nil)))
		c.Header(challengeHeader, challenge)
	}
}

func modelsHandler(path string) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		// Open with O_NOFOLLOW|O_NONBLOCK and validate the opened descriptor with fstat to avoid
		// Lstat-to-Open TOCTOU races and reject symlinks, directories, pipes, and oversized files.
		file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
		if errors.Is(err, os.ErrNotExist) {
			c.JSON(http.StatusNotFound, gin.H{"error": "model catalog unavailable"})
			return
		}
		if err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "model catalog unavailable"})
			return
		}
		defer file.Close()
		info, err := file.Stat()
		if err != nil || !info.Mode().IsRegular() || info.Size() > catalogLimit {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "model catalog unavailable"})
			return
		}
		data, err := io.ReadAll(io.LimitReader(file, catalogLimit+1))
		if err != nil || len(data) > catalogLimit || !json.Valid(data) {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "invalid model catalog"})
			return
		}
		c.Data(http.StatusOK, "application/json", data)
	}
}
