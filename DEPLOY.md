# VPS deployment

## Docker Compose (preferred)

Use a Linux VPS with Docker Engine and the Compose v2 plugin. Start with 2 vCPU and 2–4 GB RAM; actual requirements depend on usage.

```sh
git clone --branch vps-v2 https://github.com/doluev/search.git
cd search
cp .env.example .env
chmod 600 .env
openssl rand -hex 32
# Edit .env: set BASE_URL and replace MSX_API_TOKEN with generated secret.
docker compose up -d --build --wait
curl --fail http://127.0.0.1:5000/health
```

The service binds only to VPS loopback. Configure your own HTTPS reverse proxy or private VPN access before connecting MSX. Do not expose port 5000 directly. Query-string tokens can leak into logs and browser history: disable or redact query strings in reverse proxy access logs and use a private network where possible. Initial API URLs must include the token. Never commit .env. The /health endpoint is intentionally unauthenticated.

The container runs as pwuser, not root, and uses the official Playwright seccomp profile from https://github.com/microsoft/playwright/blob/v1.64.1/utils/docker/seccomp_profile.json. Chromium sandbox must remain enabled. Some VPS kernels restrict user namespaces; if the sandbox cannot start, use a compatible host rather than disabling isolation. One Gunicorn worker is required for the in-process job semaphore. The named volume msx-data preserves SQLite across container recreation. Do not run docker compose down -v unless deleting the database is intentional.

Updates:
```sh
git pull --ff-only
docker compose up -d --build --wait
docker compose logs --tail=80
```

## Native deployment (alternative)

Use a dedicated non-root Linux account, a Python virtual environment, and install requirements.txt followed by python -m playwright install --with-deps chromium (system dependencies require administrator privileges). Set BASE_URL, CACHE_DB, MAX_BROWSER_JOBS=1, and MSX_API_TOKEN before running:

```sh
gunicorn server:app --workers 1 --threads 4 --worker-class gthread --timeout 90 --bind 127.0.0.1:5000
```

Use systemd or equivalent and a TLS reverse proxy. Use only sources and content you are authorized to access. Actual video playback and compatibility with the physical MSX client are not verified. Container and updated dependency verification are tracked in GitHub Actions.
