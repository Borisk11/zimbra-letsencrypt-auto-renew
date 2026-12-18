# Zimbra Let's Encrypt Auto-Renewal Script

**EN:** Automatic Let's Encrypt certificate issuance, renewal and deployment for Zimbra. One SAN certificate can cover several mail hostnames (for example `mail.example.com` and `mail.example.org`). Includes certificate validation before deploy, service reloads and Telegram notifications.

**RU:** Автоматический выпуск, обновление и установка сертификата Let's Encrypt для Zimbra. Один SAN-сертификат может покрывать несколько почтовых имён (например `mail.example.com` и `mail.example.org`). Перед установкой проверяется состав SAN, сервисы перезагружаются мягко, есть уведомления в Telegram.

- [English](#english)
- [Русский](#русский)

---

## English

### Features

- Automatic SSL certificate renewal with Let's Encrypt (certbot).
- Multiple domains on one certificate (SAN): `DOMAINS="mail.example.com mail.example.org"`.
- Automatic deployment to Zimbra services (MTA, Proxy, LDAP, mailboxd) with reload instead of restart where possible.
- SAN verification before deployment: refuses to install a certificate that does not cover every configured domain.
- Telegram notifications on success and failure.
- Handles a missing root CA in the chain automatically.
- Safe dry runs for both `issue` and `renew`.
- Log rotation, lock file, and error handling at every step.

### Requirements

- Zimbra Mail Server (tested on 8.8.x, 9.x, 10.x).
- certbot (snap or apt installation).
- Root access; Ubuntu/Debian or similar.
- HTTP-01 (default): every domain in `DOMAINS` must have an A/AAAA record pointing to this server, and ports 80/443 must be free briefly (the script stops `zmproxy` for validation).
- DNS-01: API credentials for your DNS provider, passed through `CERTBOT_EXTRA_ARGS`.

### Installation

Clone the repository after publishing it, then install the files:

```bash
git clone https://github.com/<YOUR_USER>/zimbra-letsencrypt-auto-renew.git /root/zimbra-letsencrypt-auto-renew

install -m 755 /root/zimbra-letsencrypt-auto-renew/zimbra_le_autorenew.sh \
  /usr/local/sbin/zimbra_le_autorenew.sh

mkdir -p /etc/zimbra_ssl
install -m 600 /root/zimbra-letsencrypt-auto-renew/config.env.example \
  /etc/zimbra_ssl/config.env

nano /etc/zimbra_ssl/config.env    # set DOMAINS and LE_EMAIL
```

Replace `<YOUR_USER>` with your GitHub username (or copy the files from a local checkout).

Add to cron:

```bash
crontab -e
# 0 3 * * * /usr/local/sbin/zimbra_le_autorenew.sh renew >> /var/log/zimbra_ssl_cron.log 2>&1
```

### Configuration

```bash
# One SAN certificate for all domains
DOMAINS="mail.example.com mail.example.org"

# Optional lineage name. Defaults to the first domain (mail.example.com).
# CERT_NAME="mail.example.com"

LE_EMAIL="admin@example.com"
LE_STAGING=false

# Telegram (optional). Leave both empty to disable notifications.
TG_TOKEN=""
TG_CHAT=""
```

Every domain is passed to certbot as a separate `-d` flag, and a stable
`--cert-name` is used, so all names stay in one certificate and one renewal
lineage. The first domain is the primary/common name.

Important defaults:

- `LE_STAGING=false` — production. Staging replaces the live lineage with an untrusted certificate, so the script refuses to use it when a live lineage exists. Use `DRY_RUN=true` for a safe rehearsal.
- `ALLOW_PARTIAL_CERT=false` — never deploy a certificate that is missing one of the configured domains.
- `USE_RESTART=false` — reload services instead of restarting them.
- `MIN_FREE_SPACE_GB=1` — minimum free space before issuance.
- `CERTBOT_EXTRA_ARGS` — extra certbot flags, e.g. DNS-01 or webroot.

Paths (usually unchanged): config `/etc/zimbra_ssl/config.env`, log `/var/log/zimbra_ssl_renew.log`, lock `/var/lock/zimbra_le_autorenew.lock`, Let's Encrypt live dir `/etc/letsencrypt/live`, Zimbra commercial dir `/opt/zimbra/ssl/zimbra/commercial`.

### Usage

```bash
# Obtain/reissue one SAN certificate for all domains, then deploy it
/usr/local/sbin/zimbra_le_autorenew.sh issue

# Test issuance without changing the live certificate (staging, no deploy)
DRY_RUN=true /usr/local/sbin/zimbra_le_autorenew.sh issue

# Deploy an existing certificate (no certbot)
/usr/local/sbin/zimbra_le_autorenew.sh deploy

# Renewal check — default mode used by cron
/usr/local/sbin/zimbra_le_autorenew.sh renew

# Renewal dry run: nothing is saved and no deploy hook runs. With HTTP-01 the
# proxy is still stopped briefly because certbot runs pre/post hooks.
/usr/local/sbin/zimbra_le_autorenew.sh renew --dry-run
```

### Migrating an existing single-domain install

1. Set `DOMAINS="mail.example.com mail.example.org"` in `/etc/zimbra_ssl/config.env`.
2. Run `zimbra_le_autorenew.sh issue`. The existing lineage `mail.example.com` is reused (`--cert-name mail.example.com`) and the new certificate contains both names. Use `DRY_RUN=true` first for a rehearsal.
3. Verify:
   ```bash
   openssl x509 -in /etc/letsencrypt/live/mail.example.com/cert.pem -noout -ext subjectAltName
   ```
   Expected: `DNS:mail.example.com, DNS:mail.example.org`.
4. `renew` keeps using the same lineage; no further changes are needed.

If the old certificate was issued outside this script and its lineage has a different name, set `CERT_NAME` to that name, or let `issue` create a new lineage named after the first domain.

### Operational notes

- Every additional mail domain must also exist in Zimbra (`zmprov cd example.org`) if it should serve mailboxes or the Web UI. The certificate alone only covers TLS names.
- Zimbra serves one certificate for all virtual hosts, so every configured name must resolve to this server.
- The deploy hook ignores a temporarily stopped proxy (`SKIP_PROXY_CHECK=true`), which fixes deployment failures after renewal.
- If a configured lineage name is occupied by a stale/broken lineage, certbot creates `name-0001`. The script resolves the real lineage automatically (deploy hooks use certbot's `RENEWED_LINEAGE`), so `CERT_NAME` does not need manual editing after such a collision.
- If `certbot.timer` renews certificates directly, the `standalone` authenticator needs ports 80/443 free. Persist the proxy hooks in the renewal config once:
  ```
  pre_hook = su - zimbra -c 'zmproxyctl stop' || true
  post_hook = su - zimbra -c 'zmproxyctl start' || true
  ```
- **Webmin:** if it reuses the Zimbra certificate (`keyfile`/`certfile` in `/etc/webmin/miniserv.conf` point to `/opt/zimbra/ssl/zimbra/commercial/`), `zmcertmgr deploycrt` overwrites the files and only a reload is needed. `deploy` restarts Webmin automatically when the service is active. Set the full chain with:
  ```
  extracas=/opt/zimbra/ssl/zimbra/commercial/commercial_ca.crt
  ```
  No separate Webmin deploy hook is needed with these paths.
- **LDAP:** slapd uses the same commercial certificate but reads it only at startup. `deploy` restarts LDAP after deployment; otherwise mailboxd and logins fail with `SSLHandshakeException ... CertificateException ... mismatch`. When installing a certificate manually with `zmcertmgr deploycrt`, run `su - zimbra -c 'ldap restart'` before starting mailboxd.

### Repository files

| File | Purpose |
|---|---|
| `zimbra_le_autorenew.sh` | Main script (`issue`, `deploy`, `renew`, internal `deploy-hook`) |
| `config.env.example` | Configuration template; copy to `/etc/zimbra_ssl/config.env` |
| `CHANGELOG.md` | Version history |
| `LICENSE` | MIT License |
| `.gitignore` | Excludes the real config, logs and backups |

### License

MIT License — see `LICENSE`.

## Русский

### Возможности

- Автоматическое обновление сертификата через Let's Encrypt (certbot).
- Несколько доменов в одном сертификате (SAN): `DOMAINS="mail.example.com mail.example.org"`.
- Автоматическая установка в сервисы Zimbra (MTA, Proxy, LDAP, mailboxd) с мягкой перезагрузкой там, где это возможно.
- Проверка SAN перед установкой: скрипт не поставит сертификат, в котором нет какого-то из настроенных доменов.
- Уведомления в Telegram об успехе и ошибках.
- Исправление цепочки сертификатов, если в ней отсутствует корневой CA.
- Безопасные проверочные запуски `issue` и `renew`.
- Ротация лога, блокировка от параллельных запусков и обработка ошибок на каждом шаге.

### Требования

- Zimbra (проверено на 8.8.x, 9.x, 10.x).
- certbot (snap или apt).
- Root-доступ; Ubuntu/Debian или похожий дистрибутив.
- HTTP-01 (по умолчанию): для каждого домена из `DOMAINS` должна быть A/AAAA-запись на этот сервер, порты 80/443 кратковременно свободны (скрипт останавливает `zmproxy` на время проверки).
- DNS-01: ключи API провайдера DNS через `CERTBOT_EXTRA_ARGS`.

### Установка

После публикации репозитория клонируйте его и установите файлы:

```bash
git clone https://github.com/<YOUR_USER>/zimbra-letsencrypt-auto-renew.git /root/zimbra-letsencrypt-auto-renew

install -m 755 /root/zimbra-letsencrypt-auto-renew/zimbra_le_autorenew.sh \
  /usr/local/sbin/zimbra_le_autorenew.sh

mkdir -p /etc/zimbra_ssl
install -m 600 /root/zimbra-letsencrypt-auto-renew/config.env.example \
  /etc/zimbra_ssl/config.env

nano /etc/zimbra_ssl/config.env    # задайте DOMAINS и LE_EMAIL
```

`<YOUR_USER>` замените на своё имя пользователя GitHub (или скопируйте файлы из локального каталога).

Добавьте в cron:

```bash
crontab -e
# 0 3 * * * /usr/local/sbin/zimbra_le_autorenew.sh renew >> /var/log/zimbra_ssl_cron.log 2>&1
```

### Конфигурация

```bash
# Один SAN-сертификат на все домены
DOMAINS="mail.example.com mail.example.org"

# Необязательно: имя lineage, по умолчанию — первый домен (mail.example.com)
# CERT_NAME="mail.example.com"

LE_EMAIL="admin@example.com"
LE_STAGING=false

# Telegram (необязательно). Пустые значения отключают уведомления.
TG_TOKEN=""
TG_CHAT=""
```

Каждый домен передаётся в certbot отдельным флагом `-d`, а `--cert-name`
фиксирует имя lineage — поэтому все имена находятся в одном сертификате и
обновляются вместе. Первый домен — основной (common name).

Важные значения по умолчанию:

- `LE_STAGING=false` — production. Staging заменяет рабочую lineage недоверенным сертификатом, поэтому скрипт отказывается использовать его, если уже есть рабочая lineage. Для тренировки используйте `DRY_RUN=true`.
- `ALLOW_PARTIAL_CERT=false` — никогда не ставить сертификат, в котором отсутствует один из настроенных доменов.
- `USE_RESTART=false` — перезагружать сервисы мягко, без полного restart.
- `MIN_FREE_SPACE_GB=1` — минимальный объём свободного места перед выпуском.
- `CERTBOT_EXTRA_ARGS` — дополнительные параметры certbot, например DNS-01 или webroot.

Пути (обычно менять не нужно): конфиг `/etc/zimbra_ssl/config.env`, лог `/var/log/zimbra_ssl_renew.log`,файл блокировки `/var/lock/zimbra_le_autorenew.lock`, каталог Let's Encrypt `/etc/letsencrypt/live`, каталог Zimbra `/opt/zimbra/ssl/zimbra/commercial`.

### Команды

```bash
# Выпустить/перевыпустить один SAN-сертификат на все домены и установить его
/usr/local/sbin/zimbra_le_autorenew.sh issue

# Проверка выпуска без изменения рабочего сертификата (staging, без установки)
DRY_RUN=true /usr/local/sbin/zimbra_le_autorenew.sh issue

# Установить уже имеющийся сертификат (без certbot)
/usr/local/sbin/zimbra_le_autorenew.sh deploy

# Проверка обновления — режим по умолчанию, используется в cron
/usr/local/sbin/zimbra_le_autorenew.sh renew

# Проверка renew: ничего не сохраняется и deploy-hook не запускается.
# При HTTP-01 proxy всё равно кратно останавливается: certbot выполняет хуки.
/usr/local/sbin/zimbra_le_autorenew.sh renew --dry-run
```

### Переход с одного домена на два

1. В `/etc/zimbra_ssl/config.env` задайте `DOMAINS="mail.example.com mail.example.org"`.
2. Выполните `zimbra_le_autorenew.sh issue`. Существующая lineage `mail.example.com` будет переиспользована (`--cert-name mail.example.com`), и в сертификат попадут оба имени. Для тренировки сначала `DRY_RUN=true`.
3. Проверьте:
   ```bash
   openssl x509 -in /etc/letsencrypt/live/mail.example.com/cert.pem -noout -ext subjectAltName
   ```
   Ожидается `DNS:mail.example.com, DNS:mail.example.org`.
4. Дальше `renew` обновляет ту же lineage, больше ничего менять не нужно.

Если старый сертификат выпущен вне этого скрипта и его lineage называется иначе, задайте `CERT_NAME` этим именем или позвольте `issue` создать новую lineage по первому домену.

### Важно

- Каждый дополнительный почтовый домен должен существовать и в Zimbra (`zmprov cd example.org`), если он будет обслуживать ящики и веб-интерфейс. Сертификат сам по себе — только TLS-имена.
- Zimbra отдаёт один сертификат на все виртуальные хосты, поэтому все настроенные имена должны указывать на этот сервер.
- Deploy-hook не требует запущенного proxy (`SKIP_PROXY_CHECK=true`) — это исправляет ошибку установки сертификата после renew.
- Если имя lineage занято устаревшей/битой lineage, certbot создаёт `имя-0001`. Скрипт сам находит настоящую lineage (deploy-hook использует `RENEWED_LINEAGE`), поэтому вручную править `CERT_NAME` после такого конфликта не нужно.
- Если `certbot.timer` обновляет сертификаты напрямую, `standalone`-аутентификатору нужны свободные порты 80/443. Один раз пропишите хуки в renewal-конфиг:
  ```
  pre_hook = su - zimbra -c 'zmproxyctl stop' || true
  post_hook = su - zimbra -c 'zmproxyctl start' || true
  ```
- **Webmin:** если он использует сертификат Zimbra (`keyfile`/`certfile` в `/etc/webmin/miniserv.conf` указывают в `/opt/zimbra/ssl/zimbra/commercial/`), `zmcertmgr deploycrt` перезаписывает файлы, нужен только перезапуск. `deploy` сам перезапускает Webmin, если сервис активен. Для полной цепочки:
  ```
  extracas=/opt/zimbra/ssl/zimbra/commercial/commercial_ca.crt
  ```
  Отдельный deploy-hook для Webmin при таких путях не нужен.
- **LDAP:** slapd использует тот же commercial-сертификат, но читает его только при старте. `deploy` перезапускает LDAP после установки; иначе mailboxd и вход падают с `SSLHandshakeException ... CertificateException ... mismatch`. При ручной установке через `zmcertmgr deploycrt` выполните `su - zimbra -c 'ldap restart'` до запуска mailboxd.

### Файлы репозитория

| Файл | Назначение |
|---|---|
| `zimbra_le_autorenew.sh` | Основной скрипт (`issue`, `deploy`, `renew`, внутренний `deploy-hook`) |
| `config.env.example` | Шаблон конфига; скопировать в `/etc/zimbra_ssl/config.env` |
| `CHANGELOG.md` | История версий |
| `LICENSE` | MIT License |
| `.gitignore` | Исключает реальный конфиг, логи и бэкапы |

### Лицензия

MIT License — см. `LICENSE`.
