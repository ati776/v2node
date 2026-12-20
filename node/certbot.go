package node

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	panel "github.com/wyx2685/v2node/api/v2board"
)

const (
	certbotLiveDir = "/etc/letsencrypt/live"
	certbotTimeout = 2 * time.Minute
)

func expandCertPath(p, domain, email string) string {
	return strings.NewReplacer("{domain}", domain, "{email}", email).Replace(p)
}

// runCertbot 使用 certbot standalone (HTTP-01) 申请或续期证书。
// 若已有有效证书，certbot 会保持原证书不重复签发（--keep-until-expiring）。
func runCertbot(cert *panel.CertInfo) error {
	if cert.CertMode != "http" {
		return fmt.Errorf("certbot only supports cert_mode=http, got %q", cert.CertMode)
	}
	if cert.CertDomain == "" {
		return fmt.Errorf("cert domain is empty")
	}
	certPath := expandCertPath(cert.CertFile, cert.CertDomain, cert.Email)
	keyPath := expandCertPath(cert.KeyFile, cert.CertDomain, cert.Email)
	if certPath == "" || keyPath == "" {
		return fmt.Errorf("cert file path or key file path not exist")
	}
	certbot, err := exec.LookPath("certbot")
	if err != nil {
		return fmt.Errorf("certbot not found: %w", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), certbotTimeout)
	defer cancel()
	args := []string{
		"certonly",
		"--standalone",
		"--non-interactive",
		"--agree-tos",
		"--register-unsafely-without-email",
		"--cert-name", cert.CertDomain,
		"-d", cert.CertDomain,
		"--expand",
		"--keep-until-expiring",
	}
	out, err := exec.CommandContext(ctx, certbot, args...).CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if len(msg) > 600 {
			msg = msg[len(msg)-600:]
		}
		return fmt.Errorf("certbot certonly failed: %w: %s", err, msg)
	}
	liveDir := filepath.Join(certbotLiveDir, cert.CertDomain)
	fullchain, err := os.ReadFile(filepath.Join(liveDir, "fullchain.pem"))
	if err != nil {
		return fmt.Errorf("read certbot fullchain error: %w", err)
	}
	privkey, err := os.ReadFile(filepath.Join(liveDir, "privkey.pem"))
	if err != nil {
		return fmt.Errorf("read certbot privkey error: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(certPath), 0755); err != nil {
		return fmt.Errorf("create cert dir error: %w", err)
	}
	if err := os.MkdirAll(filepath.Dir(keyPath), 0700); err != nil {
		return fmt.Errorf("create key dir error: %w", err)
	}
	if err := os.WriteFile(certPath, fullchain, 0644); err != nil {
		return fmt.Errorf("write cert error: %w", err)
	}
	if err := os.WriteFile(keyPath, privkey, 0600); err != nil {
		return fmt.Errorf("write key error: %w", err)
	}
	return nil
}

func (c *Controller) reloadAfterCertRenew() {
	if c.server == nil || c.server.ReloadCh == nil {
		return
	}
	select {
	case c.server.ReloadCh <- struct{}{}:
	default:
	}
}
