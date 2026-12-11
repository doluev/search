 # VPS deployment

Use a dedicated non-root Linux account, a Python virtual environment, and install `requirements.txt` followed by `python -m playwright install --with-deps chromium` (system dependencies require administrator privileges). Chromium sandbox must be supported by the host; do not disable it.

Set `BASE_URL` to the externally reachable HTTPS URL, `CACHE_DB` to a writable persistent SQLite path, `MAX_BROWSER_JOBS=1`, and `MSX_API_TOKEN` to a long randomly generated secret. The initial MSX API URL must include `?token=...` (or `&token=...` if a query already exists). Token access is optional in code, so configure it before deployment. Query tokens can leak in logs; disable or redact query strings in reverse proxy logs, and prefer a private VPN/firewall as an additional boundary. Do not expose port 5000 publicly.

Run under systemd or equivalent as the dedicated user:

```sh
gunicorn server:app --workers 1 --threads 4 --worker-class gthread --timeout 90 --bind 127.0.0.1:5000
```

Use a TLS reverse proxy to reach the loopback listener. One worker is required for the in-process job semaphore. `/health` is intentionally unauthenticated. The database expires search entries after one hour and parsed results after five minutes. Use only sources and content you are authorized to access.

Existing dependency versions are legacy and must be reviewed and updated after compatibility testing. Live playback and MSX compatibility have not been verified.
