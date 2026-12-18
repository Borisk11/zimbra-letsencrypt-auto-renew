#!/bin/bash
set -euo pipefail

CONFIG_FILE="${CONFIG_FILE:-/etc/zimbra_ssl/config.env}"
LOCK_FILE="${LOCK_FILE:-/var/lock/zimbra_le_autorenew.lock}"
LOG_FILE="${LOG_FILE:-/var/log/zimbra_ssl_renew.log}"
LOG_MAX_SIZE=$((10 * 1024 * 1024))

# ---------------------------------------------------------------------------
# Domains covered by ONE certificate (SAN).
# Space or comma separated. The first domain becomes the certificate lineage
# name unless CERT_NAME is set explicitly.
#   DOMAINS="mail.example.com mail.example.org"
# Legacy single-domain config is still supported:
#   DOMAIN="mail.example.com"
# ---------------------------------------------------------------------------
DOMAINS="${DOMAINS:-}"
DOMAIN="${DOMAIN:-}"
CERT_NAME="${CERT_NAME:-}"

LE_EMAIL="${LE_EMAIL:-}"
LE_STAGING="${LE_STAGING:-false}"
# Extra certbot arguments, e.g. DNS-01:
#   --dns-cloudflare --dns-cloudflare-credentials /root/.secrets/cloudflare.ini
CERTBOT_EXTRA_ARGS="${CERTBOT_EXTRA_ARGS:-}"

LIVE_DIR="${LIVE_DIR:-/etc/letsencrypt/live}"
RENEWAL_DIR="${RENEWAL_DIR:-}"
ZLE_DIR="${ZLE_DIR:-/opt/zimbra/ssl/letsencrypt}"
COMM_DIR="${COMM_DIR:-/opt/zimbra/ssl/zimbra/commercial}"
MIN_FREE_SPACE_GB="${MIN_FREE_SPACE_GB:-1}"
USE_RESTART="${USE_RESTART:-false}"
# Deploy a certificate even if it does not cover every configured domain.
ALLOW_PARTIAL_CERT="${ALLOW_PARTIAL_CERT:-false}"
DRY_RUN="${DRY_RUN:-false}"
TG_TOKEN="${TG_TOKEN:-}"
TG_CHAT="${TG_CHAT:-}"

SELF="${SELF:-$(readlink -f "$0" 2>/dev/null || echo "$0")}"

CERTBOT=""
DOMAIN_ARR=()
DOMAIN_ARGS=()
PRIMARY_DOMAIN=""

ts() {
    date +"%Y-%m-%d %H:%M:%S"
}

log() {
    local msg
    msg="$(ts) $1"
    echo "$msg" | tee -a "$LOG_FILE"
}

is_true() {
    local v
    v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
    [[ "$v" =~ ^(true|yes|1|on)$ ]]
}

rotate_log() {
    if [[ -f "$LOG_FILE" ]]; then
        local size
        size=$(stat -c %s "$LOG_FILE" 2>/dev/null || stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)
        if [[ $size -gt $LOG_MAX_SIZE ]]; then
            mv "$LOG_FILE" "${LOG_FILE}.$(date +%Y%m%d-%H%M%S)"
            log "Log rotated"
            find "$(dirname "$LOG_FILE")" -name "$(basename "$LOG_FILE").*" -mtime +30 -delete 2>/dev/null || true
        fi
    fi
}

notify() {
    local msg="$1"
    [[ -z "$TG_TOKEN" || -z "$TG_CHAT" ]] && return 0
    [[ "$TG_TOKEN" == "YOUR_BOT_TOKEN_HERE" ]] && return 0
    command -v curl >/dev/null 2>&1 || return 0
    curl -s -X POST "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" -d chat_id="${TG_CHAT}" -d parse_mode="HTML" --data-urlencode "text=${msg}" >/dev/null 2>&1 || true
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log "Root required"
        exit 1
    fi
}

load_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        source "$CONFIG_FILE"
        log "Config loaded from $CONFIG_FILE"
    else
        log "Config not found, using defaults"
    fi
}

# Build DOMAIN_ARR / DOMAIN_ARGS / PRIMARY_DOMAIN / CERT_NAME from config.
normalize_domains() {
    local raw="${DOMAINS}"
    if [[ -z "$raw" ]]; then
        raw="${DOMAIN}"
    fi
    raw="${raw//,/ }"
    # Word splitting is intentional: DOMAINS is a whitespace separated list.
    # shellcheck disable=SC2206
    DOMAIN_ARR=($raw)

    if [[ ${#DOMAIN_ARR[@]} -eq 0 ]]; then
        log "ERROR: no domains configured (set DOMAINS in $CONFIG_FILE)"
        exit 1
    fi

    # Drop duplicates, keeping the order (first domain wins as cert name).
    local uniq=()
    local seen=" "
    local d lower
    for d in "${DOMAIN_ARR[@]}"; do
        lower=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')
        if [[ "$seen" != *" ${lower} "* ]]; then
            uniq+=("$d")
            seen+="${lower} "
        fi
    done
    DOMAIN_ARR=("${uniq[@]}")

    for d in "${DOMAIN_ARR[@]}"; do
        if [[ ! "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
            log "ERROR: invalid domain name: $d"
            exit 1
        fi
    done

    PRIMARY_DOMAIN="${DOMAIN_ARR[0]}"
    if [[ -z "$CERT_NAME" ]]; then
        CERT_NAME="$PRIMARY_DOMAIN"
    fi

    DOMAIN_ARGS=()
    for d in "${DOMAIN_ARR[@]}"; do
        DOMAIN_ARGS+=(-d "$d")
    done

    if [[ -z "$RENEWAL_DIR" ]]; then
        RENEWAL_DIR="$(dirname "$LIVE_DIR")/renewal"
    fi

    log "Domains: ${DOMAIN_ARR[*]}"
    log "Certificate name: $CERT_NAME"
}

require_deps() {
    local missing=()
    for cmd in openssl curl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if ! CERTBOT=$(command -v certbot 2>/dev/null); then
        if [[ -x /snap/bin/certbot ]]; then
            CERTBOT="/snap/bin/certbot"
        else
            missing+=("certbot")
        fi
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        log "Missing dependencies: ${missing[*]}"
        notify "Zimbra SSL: missing dependencies: ${missing[*]}"
        exit 1
    fi
    log "All dependencies found (certbot: $CERTBOT)"
}

# check_zimbra_status [skip_proxy_check]
# During certbot renewal the proxy is stopped by the pre-hook, so the deploy
# hook must not insist that it is running.
check_zimbra_status() {
    local skip_proxy="${1:-false}"
    log "Checking Zimbra status..."
    local status_output
    status_output=$(su - zimbra -c "zmcontrol status" 2>&1) || true
    local critical_services=("mailbox" "mta")
    if ! is_true "$skip_proxy"; then
        critical_services+=("proxy")
    fi
    local all_running=true
    for service in "${critical_services[@]}"; do
        if echo "$status_output" | grep -q "${service}.*Running"; then
            log "Service $service: OK"
        else
            log "ERROR: Service $service not running"
            all_running=false
        fi
    done
    if [[ "$all_running" == "false" ]]; then
        notify "Zimbra SSL: critical services not running"
        exit 1
    fi
    log "All critical services running"
}

check_free_space() {
    local path="$1"
    local min_gb="$2"
    local min_kb=$((min_gb * 1048576))
    if [[ ! -d "$path" ]]; then
        log "Path $path does not exist, skipping space check"
        return 0
    fi
    local free_kb
    free_kb=$(df --output=avail "$path" 2>/dev/null | tail -1)
    if [[ ${free_kb:-0} -lt $min_kb ]]; then
        log "Low space on $path (free: $((free_kb / 1024)) MB, required: $((min_gb * 1024)) MB)"
        notify "Zimbra SSL: low disk space on $path"
        exit 1
    fi
    log "Space check OK: $path (free: $((free_kb / 1024)) MB)"
}

# Directory that holds the live certificate. Falls back to a lineage named
# after one of the configured domains for installs created before migration
# to a shared certificate.
cert_live_path() {
    local name dir end best="" best_end=0
    local -a candidates=("$CERT_NAME" "${DOMAIN_ARR[@]}")

    # Prefer the configured name / domains, but only if the lineage is usable.
    for name in "${candidates[@]}"; do
        [[ -n "$name" ]] || continue
        dir="${LIVE_DIR}/${name}"
        if [[ -s "${dir}/cert.pem" && -s "${dir}/privkey.pem" ]]; then
            printf '%s' "$dir"
            return 0
        fi
    done

    # Certbot appends "-0001" when the requested lineage name is already taken
    # by a broken/stale lineage. Pick the newest valid lineage that covers all
    # configured domains instead of failing on the stale path.
    for dir in "${LIVE_DIR}"/*; do
        [[ -d "$dir" && -s "${dir}/cert.pem" && -s "${dir}/privkey.pem" ]] || continue
        [[ -z "$(cert_missing_domains "${dir}/cert.pem")" ]] || continue
        end=$(openssl x509 -in "${dir}/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2 || true)
        end=$(date -d "$end" +%s 2>/dev/null || echo 0)
        if (( end > best_end )); then
            best="$dir"
            best_end=$end
        fi
    done

    if [[ -n "$best" ]]; then
        printf '%s' "$best"
        return 0
    fi

    printf '%s' "${LIVE_DIR}/${CERT_NAME}"
}

# Print configured domains that are NOT present in the certificate SAN list.
cert_missing_domains() {
    local cert="$1"
    local san_list
    san_list=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null \
        | tr ',' '\n' \
        | sed -n 's/.*DNS:[[:space:]]*\([^ ,]*\).*/\1/p' \
        | tr '[:upper:]' '[:lower:]' || true)

    if [[ -z "$san_list" ]]; then
        # Older OpenSSL without -ext support.
        san_list=$(openssl x509 -in "$cert" -noout -text 2>/dev/null \
            | sed -n '/Subject Alternative Name/{n;p;}' \
            | tr ',' '\n' \
            | sed -n 's/.*DNS:[[:space:]]*\([^ ,]*\).*/\1/p' \
            | tr '[:upper:]' '[:lower:]' || true)
    fi

    local d lower
    for d in "${DOMAIN_ARR[@]}"; do
        lower=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')
        if ! printf '%s\n' "$san_list" | grep -qx "$lower"; then
            printf '%s\n' "$d"
        fi
    done
}

deploy() {
    log "=========================================="
    log "=== Certificate Deployment Started ==="
    log "=========================================="
    require_deps
    check_zimbra_status "${SKIP_PROXY_CHECK:-false}"
    check_free_space "/" "$MIN_FREE_SPACE_GB"
    check_free_space "/opt/zimbra" "$MIN_FREE_SPACE_GB"

    local live_path
    # When started by certbot (deploy hook), RENEWED_LINEAGE points at the
    # lineage certbot just wrote; it can differ from CERT_NAME (for example
    # when certbot had to create "name-0001").
    live_path="${RENEWED_LINEAGE:-}"
    if [[ -z "$live_path" || ! -s "${live_path}/cert.pem" ]]; then
        live_path=$(cert_live_path)
    fi
    log "Certificate path: $live_path"
    log "Domains: ${DOMAIN_ARR[*]}"

    local required_files=("privkey.pem" "cert.pem")
    for file in "${required_files[@]}"; do
        if [[ ! -s "${live_path}/${file}" ]]; then
            log "ERROR: Missing or empty file ${live_path}/${file}"
            notify "Zimbra SSL: missing certificate file ${file}"
            exit 1
        fi
        log "Found: ${file}"
    done

    # Make sure the certificate really covers every configured domain.
    local missing
    missing=$(cert_missing_domains "${live_path}/cert.pem" || true)
    if [[ -n "$missing" ]]; then
        log "ERROR: certificate does not cover: $(printf '%s' "$missing" | tr '\n' ' ')"
        if is_true "$ALLOW_PARTIAL_CERT"; then
            log "WARNING: ALLOW_PARTIAL_CERT is enabled, continuing anyway"
        else
            log "Reissue a SAN certificate for all domains first: $SELF issue"
            notify "Zimbra SSL: certificate does not cover ${missing//$'\n'/, }"
            exit 1
        fi
    else
        log "SAN check: all configured domains are present"
    fi

    log "Creating directories..."
    mkdir -p "${ZLE_DIR}" "${COMM_DIR}"
    log "Copying certificates to ${ZLE_DIR}..."
    cp -f "${live_path}/privkey.pem" "${ZLE_DIR}/privkey.pem"
    cp -f "${live_path}/cert.pem" "${ZLE_DIR}/cert.pem"
    log "Building certificate chain for Zimbra..."
    if [[ -f "${live_path}/fullchain.pem" ]]; then
        awk 'BEGIN {cert_count=0} /-----BEGIN CERTIFICATE-----/ {cert_count++} cert_count > 1 {print}' "${live_path}/fullchain.pem" > "${ZLE_DIR}/chain.pem"
        if [[ -s "${ZLE_DIR}/chain.pem" ]]; then
            log "Certificate chain extracted from fullchain.pem"
            cp -f "${live_path}/fullchain.pem" "${ZLE_DIR}/fullchain.pem"
        else
            log "WARNING: Failed to extract chain, using chain.pem as-is"
            if [[ -f "${live_path}/chain.pem" ]]; then
                cp -f "${live_path}/chain.pem" "${ZLE_DIR}/chain.pem"
            else
                log "ERROR: No chain file available"
                exit 1
            fi
        fi
    elif [[ -f "${live_path}/chain.pem" ]]; then
        cp -f "${live_path}/chain.pem" "${ZLE_DIR}/chain.pem"
        log "Using chain.pem (fullchain.pem not found)"
    else
        log "ERROR: No chain or fullchain file found"
        notify "Zimbra SSL: certificate chain file missing"
        exit 1
    fi
    if [[ ! -s "${ZLE_DIR}/chain.pem" ]]; then
        log "ERROR: chain.pem is empty"
        notify "Zimbra SSL: chain.pem is empty"
        exit 1
    fi
    log "Setting ownership to zimbra:zimbra..."
    chown zimbra:zimbra "${ZLE_DIR}"/*.pem 2>/dev/null || true
    chown zimbra:zimbra "${COMM_DIR}" 2>/dev/null || true
    log "Verifying certificate with zmcertmgr..."
    if ! su - zimbra -c "/opt/zimbra/bin/zmcertmgr verifycrt comm ${ZLE_DIR}/privkey.pem ${ZLE_DIR}/cert.pem ${ZLE_DIR}/chain.pem" 2>&1 | tee -a "$LOG_FILE"; then
        log "ERROR: Certificate verification failed"
        log "Attempting to download Let's Encrypt root certificate..."
        if curl -s https://letsencrypt.org/certs/isrgrootx1.pem -o /tmp/isrgrootx1.pem 2>/dev/null; then
            cat "${ZLE_DIR}/chain.pem" /tmp/isrgrootx1.pem > "${ZLE_DIR}/chain_with_root.pem"
            mv "${ZLE_DIR}/chain_with_root.pem" "${ZLE_DIR}/chain.pem"
            log "Added ISRG Root X1 to chain, retrying verification..."
            if ! su - zimbra -c "/opt/zimbra/bin/zmcertmgr verifycrt comm ${ZLE_DIR}/privkey.pem ${ZLE_DIR}/cert.pem ${ZLE_DIR}/chain.pem" 2>&1 | tee -a "$LOG_FILE"; then
                log "ERROR: Certificate verification still failed after adding root CA"
                notify "Zimbra SSL: certificate verification failed"
                exit 1
            fi
            log "Certificate verification: PASSED (after adding root CA)"
        else
            log "ERROR: Could not download root certificate"
            notify "Zimbra SSL: certificate verification failed"
            exit 1
        fi
    else
        log "Certificate verification: PASSED"
    fi
    log "Deploying certificate with zmcertmgr..."
    su - zimbra -c "cp -f ${ZLE_DIR}/privkey.pem ${COMM_DIR}/commercial.key"
    if ! su - zimbra -c "/opt/zimbra/bin/zmcertmgr deploycrt comm ${ZLE_DIR}/cert.pem ${ZLE_DIR}/chain.pem" 2>&1 | tee -a "$LOG_FILE"; then
        log "ERROR: Certificate deployment failed"
        notify "Zimbra SSL: certificate deployment failed"
        exit 1
    fi
    log "Certificate deployed successfully"

    # LDAP (slapd) also serves the commercial certificate and reloads it only on
    # restart. If mailboxd is restarted before LDAP, its StartTLS connection to
    # LDAP fails with "CertificateException ... mismatch" because the server
    # still presents the old certificate while the trust chain is already new.
    if su - zimbra -c "ldap status" >/dev/null 2>&1; then
        log "Restarting LDAP to load the new certificate..."
        if su - zimbra -c "ldap restart" 2>&1 | tee -a "$LOG_FILE"; then
            log "LDAP restarted"
        else
            log "WARNING: LDAP restart failed"
        fi
    fi

    if is_true "$USE_RESTART"; then
        log "Restarting Zimbra services (full restart)..."
        su - zimbra -c "zmproxyctl restart" 2>&1 | tee -a "$LOG_FILE" || log "WARNING: zmproxy restart had issues"
        su - zimbra -c "zmmailboxdctl restart" 2>&1 | tee -a "$LOG_FILE" || log "WARNING: mailbox restart had issues"
    else
        log "Reloading Zimbra services (graceful reload)..."
        if su - zimbra -c "zmproxyctl reload" 2>&1 | tee -a "$LOG_FILE"; then
            log "zmproxy reloaded successfully"
        else
            log "Reload not supported or proxy stopped, restarting zmproxy..."
            su - zimbra -c "zmproxyctl restart" 2>&1 | tee -a "$LOG_FILE"
        fi
        if su - zimbra -c "zmmailboxdctl reload" 2>&1 | tee -a "$LOG_FILE"; then
            log "mailbox reloaded successfully"
        else
            log "Reload not supported, restarting mailbox..."
            su - zimbra -c "zmmailboxdctl restart" 2>&1 | tee -a "$LOG_FILE"
        fi
    fi

    # Webmin is commonly configured to reuse Zimbra's commercial certificate
    # (keyfile/certfile under /opt/zimbra/ssl/zimbra/commercial), so it only
    # needs a restart to load the freshly deployed files.
    if [[ -f /etc/webmin/miniserv.conf ]] && systemctl is-active --quiet webmin 2>/dev/null; then
        log "Restarting Webmin to reload the certificate..."
        if systemctl restart webmin 2>/dev/null || /etc/webmin/restart >/dev/null 2>&1; then
            log "Webmin restarted"
        else
            log "WARNING: Webmin restart failed"
        fi
    fi

    local exp nb
    exp=$(openssl x509 -in "${live_path}/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2 || echo "unknown")
    nb=$(openssl x509 -in "${live_path}/cert.pem" -noout -startdate 2>/dev/null | cut -d= -f2 || echo "unknown")
    log "=========================================="
    log "=== DEPLOYMENT SUCCESSFUL ==="
    log "Domains: ${DOMAIN_ARR[*]}"
    log "Valid from: ${nb}"
    log "Expires: ${exp}"
    log "=========================================="
    notify "<b>Zimbra SSL Certificate Updated</b>

Domains: <code>${DOMAIN_ARR[*]}</code>
Valid from: <code>${nb}</code>
Expires: <code>${exp}</code>"
    rotate_log
}

# Obtain (or reissue) one SAN certificate for every configured domain.
issue_certificate() {
    log "=========================================="
    log "=== Certificate Issuance Started ==="
    log "=========================================="
    require_deps
    check_zimbra_status
    check_free_space "/" "$MIN_FREE_SPACE_GB"

    # --staging with an existing --cert-name overwrites the live lineage with an
    # untrusted certificate. Refuse that; --dry-run is the safe rehearsal.
    if is_true "$LE_STAGING" && [[ -s "${LIVE_DIR}/${CERT_NAME}/cert.pem" ]]; then
        log "ERROR: LE_STAGING=true would overwrite the existing certificate lineage ${LIVE_DIR}/${CERT_NAME}"
        log "Use DRY_RUN=true for a safe test, or set CERT_NAME to a separate staging name"
        exit 1
    fi

    local email_args=()
    if [[ -n "$LE_EMAIL" ]]; then
        email_args=(-m "$LE_EMAIL" --no-eff-email)
    else
        email_args=(--register-unsafely-without-email)
    fi

    local staging_args=()
    if is_true "$LE_STAGING"; then
        staging_args=(--staging)
        log "Using Let's Encrypt staging environment"
    fi

    local extra=()
    if [[ -n "$CERTBOT_EXTRA_ARGS" ]]; then
        read -r -a extra <<< "$CERTBOT_EXTRA_ARGS"
    fi

    # Pick the authenticator: standalone unless a DNS/manual/webroot flag is given.
    local need_standalone=true
    local a
    for a in "${extra[@]}"; do
        case "$a" in
            --dns-*|--manual*|--webroot*) need_standalone=false ;;
        esac
    done

    local auth_args=()
    if is_true "$need_standalone"; then
        auth_args=(--standalone)
    fi

    local dry=false
    if is_true "$DRY_RUN"; then
        dry=true
        extra+=(--dry-run)
        log "Dry run: testing issuance without saving a certificate"
    fi

    local stop_proxy=false
    if is_true "$need_standalone"; then
        stop_proxy=true
        log "Stopping Zimbra proxy (ports 80/443 must be free for standalone)..."
        su - zimbra -c "zmproxyctl stop" 2>&1 | tee -a "$LOG_FILE" || log "WARNING: zmproxyctl stop returned an error"
    fi

    local rc=0
    local certbot_out
    certbot_out=$(mktemp)
    if ! $CERTBOT certonly --non-interactive --agree-tos \
        --cert-name "$CERT_NAME" \
        --expand \
        "${auth_args[@]}" \
        "${DOMAIN_ARGS[@]}" \
        "${email_args[@]}" "${staging_args[@]}" "${extra[@]}" \
        --deploy-hook "env SKIP_PROXY_CHECK=true $SELF deploy-hook" 2>&1 | tee -a "$LOG_FILE" | tee "$certbot_out"; then
        rc=1
    fi

    if is_true "$stop_proxy"; then
        log "Starting Zimbra proxy..."
        su - zimbra -c "zmproxyctl start" 2>&1 | tee -a "$LOG_FILE" || log "WARNING: zmproxyctl start failed"
    fi

    if [[ $rc -ne 0 ]]; then
        rm -f "$certbot_out"
        log "ERROR: certificate issuance failed (see $LOG_FILE)"
        notify "Zimbra SSL: certificate issuance failed"
        exit 1
    fi

    if is_true "$dry"; then
        log "Dry run finished, nothing to deploy"
        rotate_log
        return 0
    fi

    if is_true "$LE_STAGING"; then
        log "Staging certificate issued; refusing to deploy it to Zimbra"
        log "Set LE_STAGING=false and run '$SELF issue' again for a trusted certificate"
        rotate_log
        return 0
    fi

    # Certbot can exit 0 even when the deploy hook failed (for example when it
    # saved the certificate under a different lineage). In that case the old
    # certificate is still installed, so deploy explicitly.
    if grep -q "Hook 'deploy-hook' reported error" "$certbot_out" 2>/dev/null; then
        log "WARNING: deploy hook failed during issuance; deploying explicitly"
        rm -f "$certbot_out"
        deploy
    else
        rm -f "$certbot_out"
    fi

    # Report only what is actually on disk; never claim a deployment that did
    # not happen.
    local live_path exp
    live_path=$(cert_live_path)
    if [[ ! -s "${live_path}/cert.pem" ]]; then
        log "ERROR: issuance finished but no certificate is available at ${live_path}"
        notify "Zimbra SSL: no certificate found after issuance"
        exit 1
    fi
    exp=$(openssl x509 -in "${live_path}/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2 || echo "unknown")
    log "Certificate is deployed to Zimbra (expires: $exp)"
    log "If you ever need to redeploy manually: $SELF deploy"
    rotate_log
}

renew_certificates() {
    local mode="${1:-}"
    log "=========================================="
    log "=== Certificate Renewal Started ==="
    log "=========================================="
    require_deps

    local live_path lineage
    live_path=$(cert_live_path)
    lineage=$(basename "$live_path")

    local cert_args=()
    if [[ -d "$live_path" ]]; then
        cert_args=(--cert-name "$lineage")
    else
        log "WARNING: no certificate lineage found, renewing all lineages"
    fi

    # Only stop the proxy when the lineage is actually validated over HTTP.
    local hooks=()
    local renewal_conf="${RENEWAL_DIR}/${lineage}.conf"
    if [[ -f "$renewal_conf" ]] && grep -qE '^[[:space:]]*authenticator[[:space:]]*=[[:space:]]*standalone' "$renewal_conf"; then
        hooks=(
            --pre-hook "su - zimbra -c 'zmproxyctl stop' || true"
            --post-hook "su - zimbra -c 'zmproxyctl start' || true"
        )
        log "HTTP-01 standalone renewal: proxy will be stopped during validation"
    else
        log "No standalone authenticator detected: renewing with saved settings"
    fi

    local dry=()
    if [[ "$mode" == "--dry-run" ]] || is_true "$DRY_RUN"; then
        dry=(--dry-run)
        log "Dry run: no certificate will be renewed and no deploy hook will run"
    fi

    log "Running certbot renew for ${DOMAIN_ARR[*]}..."
    if $CERTBOT renew "${cert_args[@]}" --quiet \
        "${hooks[@]}" \
        --deploy-hook "env SKIP_PROXY_CHECK=true $SELF deploy-hook" \
        "${dry[@]}" 2>&1 | tee -a "$LOG_FILE"; then
        log "Certbot renew completed successfully"
    else
        log "ERROR: Certbot renew failed"
        notify "Zimbra SSL: certbot renew failed"
        exit 1
    fi
    log "Renewal check completed"
    rotate_log
}

main() {
    local cmd="${1:-renew}"
    mkdir -p "$(dirname "$LOCK_FILE")" "$(dirname "$LOG_FILE")"

    # Run under flock with --close (-o): the lock fd must not be inherited by
    # Zimbra daemons (nginx, mailboxd). They would keep it open forever and
    # every later run would silently exit as "already running".
    if [[ -z "${ZIMBRA_LE_LOCKED:-}" ]]; then
        local lock_file="$LOCK_FILE"
        [[ "$cmd" == "deploy-hook" ]] && lock_file="${LOCK_FILE}.deploy"
        export ZIMBRA_LE_LOCKED=1
        local rc=0
        flock -n -o -E 75 "$lock_file" "$SELF" "$@" || rc=$?
        if [[ $rc -eq 75 ]]; then
            echo "$(date '+%F %T') $cmd already running, exiting" >> "$LOG_FILE"
            exit 0
        fi
        exit "$rc"
    fi

    # Internal entry point for the certbot deploy hook. It gets its own lock
    # file above because it is started while the parent still holds the main
    # lock (the hook would otherwise silently exit and never deploy).
    if [[ "$cmd" == "deploy-hook" ]]; then
        check_root
        load_config
        normalize_domains
        deploy
        return 0
    fi

    check_root
    load_config
    normalize_domains
    if [[ "${2:-}" == "--dry-run" ]]; then
        DRY_RUN=true
    fi
    case "$cmd" in
        deploy)
            deploy
            ;;
        issue)
            issue_certificate
            ;;
        renew|"")
            renew_certificates "${2:-}"
            ;;
        *)
            echo "Usage: $0 [issue [--dry-run]|deploy|renew [--dry-run]]"
            echo "  issue  - Obtain/reissue one SAN certificate for all configured domains"
            echo "  deploy - Deploy the existing certificate to Zimbra"
            echo "  renew  - Run certbot renewal check (default)"
            exit 1
            ;;
    esac
}

main "$@"
