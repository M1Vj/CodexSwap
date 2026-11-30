package main

import (
	"context"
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
	"strings"
	"syscall"

	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/config"
	log "github.com/sirupsen/logrus"
	"golang.org/x/crypto/bcrypt"
)

const (
	modelsRoute  = "/backend-api/codex/models"
	catalogLimit = 32 << 20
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
	// The upstream environment password overrides the configured local-only policy.
	if err := os.Unsetenv("MANAGEMENT_PASSWORD"); err != nil {
		return errors.New("could not clear the inherited management password")
	}
	log.SetLevel(log.WarnLevel)
	// Provider errors can contain raw response bodies. The supervisor discards stdout.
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
	instance := os.Getenv("CODEXSWAP_GATEWAY_INSTANCE")
	callbacks := newOAuthCallbacks(ctx)
	service, err := cliproxy.NewBuilder().
		WithConfig(cfg).
		WithConfigPath(configPath).
		WithServerOptions(
			api.WithMiddleware(func(c *gin.Context) {
				const instanceHeader = "X-CodexSwap-Gateway-Instance"
				if strings.HasPrefix(c.Request.URL.Path, "/v8/management/") {
					if expected := c.GetHeader(instanceHeader); expected != "" && expected != instance {
						c.AbortWithStatus(http.StatusConflict)
						return
					}
				}
				if instance != "" && c.Request.Method == http.MethodGet && c.Request.URL.Path == "/healthz" {
					c.Header(instanceHeader, instance)
				}
			}),
			api.WithMiddleware(callbacks.middleware(instance)),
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

func modelsHandler(path string) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		// Refuse directories and special files, including pipes that could block a request.
		info, err := os.Lstat(path)
		if errors.Is(err, os.ErrNotExist) {
			c.JSON(http.StatusNotFound, gin.H{"error": "model catalog unavailable"})
			return
		}
		if err != nil || !info.Mode().IsRegular() || info.Size() > catalogLimit {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "model catalog unavailable"})
			return
		}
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
		data, err := io.ReadAll(io.LimitReader(file, catalogLimit+1))
		if err != nil || len(data) > catalogLimit || !json.Valid(data) {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "invalid model catalog"})
			return
		}
		c.Data(http.StatusOK, "application/json", data)
	}
}
