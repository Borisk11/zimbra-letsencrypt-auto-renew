# Changelog

## [2.1.1] - 2026-12-13

### Added
- `deploy` restarts Webmin (if `/etc/webmin/miniserv.conf` exists and the
  service is active) so it reloads the Zimbra certificate it points at. Webmin
  commonly uses `keyfile`/`certfile` under `/opt/zimbra/ssl/zimbra/commercial`,
  which are rewritten by `zmcertmgr deploycrt`; only a restart was missing.
- `deploy` restarts LDAP (slapd) right after `zmcertmgr deploycrt`, before
  proxy/mailboxd. slapd serves the same commercial certificate but loads it only
  at startup; without the restart mailboxd fails with
  `LDAP error ... javax.net.ssl.SSLHandshakeException ... CertificateException
  ... mismatch` because LDAP still presents the old certificate.

### Fixed
- Lock file was inherited by Zimbra daemons (nginx/mailboxd) started during
  deployment. They kept it open forever, so every later run silently exited
  with "Script already running". The script now runs under
  `flock -n -o` (`--close`): the lock is held by the `flock` parent process
  and is never passed to child processes.
- Deploy hook now honours `RENEWED_LINEAGE` from certbot, so it installs the
  lineage certbot actually renewed even when it differs from `CERT_NAME`
  (for example `name-0001` created when a stale lineage occupied the name).
- `cert_live_path` skips incomplete lineages (missing `cert.pem`/`privkey.pem`)
  and, if the requested name has no usable certificate, picks the newest valid
  lineage that covers every configured domain.
- `issue` no longer reports a false "deployed" success when certbot exits 0 but
  its deploy hook failed: the hook output is checked, deployment is retried
  explicitly, and a missing certificate is now a hard error.
- `renew` resolves the actual lineage name from disk instead of assuming
  `CERT_NAME`, so `certbot renew --cert-name` matches the real lineage.

## [2.1.0] - 2026-12-12

### Added
- Multi-domain (SAN) support: `DOMAINS="mail.agv.ru mail.agv.ag"` (space or comma separated)
- New `issue` command: obtains/reissues one certificate for all configured domains
  with a stable `--cert-name` and `--expand`, then deploys it
- `CERT_NAME` option to pin the certificate lineage name
- `LE_EMAIL`, `LE_STAGING`, `CERTBOT_EXTRA_ARGS` (DNS-01, webroot, manual, etc.)
- `renew --dry-run` and `DRY_RUN=true`
- SAN verification before deployment; `ALLOW_PARTIAL_CERT=true` to override
- `RENEWAL_DIR` option, legacy `DOMAIN=` still supported

### Fixed
- Renewal deploy hook never installed the certificate: it was started while the
  parent process still held the main `flock`, so `deploy` exited with "Script
  already running". Hooks now use the internal `deploy-hook` entry point with a
  separate lock file.
- Renewal deploy hook failed because the proxy was stopped by the pre-hook and
  `check_zimbra_status` demanded it be running. The deploy hook now sets
  `SKIP_PROXY_CHECK=true`.
- `certbot renew` no longer forces `--standalone`, so DNS-01 lineages renew
  correctly. Proxy stop/start hooks are added only when the renewal config
  actually uses the standalone authenticator.
- Staging certificates are never deployed to Zimbra.

## [2.0.0] - 2025-10-15

### Added
- Smart certificate chain handling
- Auto-fix for missing root CA
- Telegram notifications
- Graceful service reload
- Comprehensive logging
- Production-ready with 10/10 rating

### Fixed
- Certificate chain validation with R12
- Service reload issues
- Zimbra status detection

## [1.0.0] - 2024

### Added
- Initial release
