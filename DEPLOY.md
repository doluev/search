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

## Individual access

Keep MSX_API_TOKEN private (administrator/legacy account). Create or rotate a guest token using `docker compose exec -T msx flask --app server issue-user NAME`; pass the printed token privately to that guest in their MSX API URL. Revoke using `docker compose exec -T msx flask --app server revoke-user NAME`; list names/statuses with `docker compose exec -T msx flask --app server list-users`. Tokens are stored as SHA-256 hashes, never listed. Rotation preserves the user ID but invalidates the old token immediately on new requests. Guests cannot read other users' search/card IDs or administrative diagnostics. Legacy records belong only to the administrator. Without MSX_API_TOKEN, only the previous anonymous single-user mode is enabled; never expose it publicly. Already-issued external URLs cannot be revoked by this API. Default per-guest limit: 60 API requests/minute, 2 outstanding background tasks; global pool: 1 running and 4 waiting. In-memory queue is not durable; a fresh request after restart can resubmit unfinished work. No shared playback cache across accounts. Use only authorized content.

## Cache lifecycle and health

Film details are cached with the individual search entry, for up to the remaining one-hour search TTL. Cached detail metadata does not contain user tokens; each response reconstructs its action for the currently authenticated user. SQLite uses WAL and serialized schema initialization. Expired search records are deleted on searches and health checks (at most once a minute per process). The /health endpoint now checks actual database accessibility and returns 503 if SQLite is unavailable. The Docker healthcheck reports this status; Docker restart policies restart exited processes, not merely unhealthy containers. No automatic external recovery action is configured.

## MSX device diagnostics

After deployment, the authenticated content endpoint `/msx-test.json?token=YOUR_TOKEN` contains an official MSX MP4 sample, Apple's developer HLS sample, and an authenticated nested panel. Open it as a content URL in an existing MSX setup. No automatic playback or changes to the existing start parameter. These external media URLs may depend on network availability and the device player. The structural test follows the documented Content Root Object, Content Item Object and Actions reference, but does not execute the TV client.

## Series navigation (metadata only)

The series parser reads explicitly published Schema.org TVSeries metadata. Where seasons and episodes are provided with numeric identifiers, the series card links to authenticated season/episode lists. Missing entries are never fabricated. Episode lists are informational; playback integration for a licensed episode source is not implemented. Ordinary movie navigation is unchanged, except background preparation starts after successful metadata retrieval for uncached cards. The CI probe reports whether structured series metadata is present in selected catalog results.

## Favorites

Authenticated users can add a catalog card to their personal favorites using MSX server actions (HTTP POST, wrapped response), browse /favorites.json, view stored metadata and remove their own entries. Favorites are not part of the one-hour search cache and survive database/container restart. Duplicate catalog entries are merged by a hash of the source URL. Limit: 500 per account. No playback URLs or API tokens are saved in favorites. The saved card offers a new metadata search by title. No account-wide view is available to other users. Physical MSX client rendering remains to be tested.

## Playback history and device resume

MSX content items include a stable owner-specific resume key (local device storage). The same catalog URL uses the same key across renewed search IDs and guest token rotation. Different cuts of the same catalog item may require a separate key in a future version. The device must support the MSX resume property. Position is not stored on this server or synced between devices. With authentication enabled and a cached metadata card, MSX start/complete triggers send POST events to a short-lived owner-bound ticket. History records the latest session state, not measured watched seconds, and does not record merely opening a card. Up to 200 entries per account, retained for 180 days; the account can clear history and invalidate outstanding tickets. Disclose history recording to users. No tokens or stream URLs are stored in the history. Actual event delivery and device resume still require a physical MSX test. Use authorized media only.

## Main menu and start object

Authenticated content: `/home.json?token=YOUR_TOKEN`. Authenticated start object: `/msx/start.json?token=YOUR_TOKEN`. The latter returns a content parameter pointing at the main menu. Existing / and /input routes retain their previous API responses. The official MSX input plugin provides Russian/English keyboards; it receives the content service URL containing the user's token, so use only a trusted MSX client/plugin and HTTPS. Do not send bearer tokens to public URL shortening services. Standard native hostname-only start setup cannot append an individual query token; deployment-specific private provisioning or login flow remains to be implemented. The continue list shows unfinished player sessions, and initiates a fresh catalog search by title; actual resume position is device-local and not synchronized. Device setup and rendering still need a physical test.

## TV pairing (experimental until tested on a physical MSX device)

Set an HTTPS hostname as BASE_URL and enter that hostname with the security lock in MSX. Unauthenticated /msx/start.json now loads a first-party interaction plugin. The TV displays a six-digit code valid for 10 minutes. Confirm it for an existing active user with `docker compose exec -T msx flask --app server approve-device NAME CODE`. If needed, create the user first using issue-user (keep its separately issued token private). On the TV choose Check connection. Each device has a distinct randomly generated secret, stored hashed on the server and in the plugin's localStorage on the device. It is valid for 90 days; persistence is subject to the TV browser's storage policy. A user can have up to 10 active devices. List devices via `docker compose exec -T msx flask --app server list-devices NAME`, revoke one via `docker compose exec -T msx flask --app server revoke-device DEVICE_ID`. Revoking a user deletes all their device authorizations. Pairing is rate-limited globally (30 creations/minute, 100 pending); configure additional reverse proxy request limits before public exposure. The approval command is administrator-only through server shell; no public endpoint accepts a code for approval. The existing query-token start remains available. The interaction SDK is loaded from the official MSX server; physical-device rendering, storage persistence and SDK behavior have not been verified. Do not expose HTTP or log query tokens. Telegram administration is not included yet.

## Telegram admin bot (same Compose deployment)

Create a dedicated bot with @BotFather, obtain its token and your numeric Telegram user ID, then set TELEGRAM_BOT_TOKEN and TELEGRAM_ADMIN_IDS (comma-separated numeric IDs) in the private .env. Run the same `docker compose up -d --build --wait`. The bot service uses long polling, not webhooks, and publishes no ports; the VPS must be able to reach api.telegram.org. Do not configure a webhook or another polling instance for this bot. If either variable is missing or the allowlist is malformed the container stays idle, without processing commands. Only allowlisted accounts in their private chat can run /help, /add, /pair, /users, /devices, /unpair, /block, /unblock and /status. The bot never sends API or device tokens via chat. /add does not rotate existing credentials; /unblock requires a new pairing and rotates the old direct API credential. /block invalidates all devices. The bot and MSX share the persistent SQLite volume; only one instance of each service is supported. Inspect logs with `docker compose logs --tail=80 bot`. Telegram requests are mocked in CI; live Bot API authorization requires your own credentials. Bot logs omit request URLs and response bodies. Treat Telegram admin account security as critical; enable two-step verification and do not share the bot token.

## Catalog address configuration

The administrator can use /source to see the configured catalog address, /setsource DOMAIN to save a new public HTTPS origin, and /sourceback to swap with the previous origin. A DNS/public IP check runs before saving; it is not a content or playback check and does not provide complete network isolation against future DNS changes. Only trusted administrators may set an authorized catalog. Existing search cards can retain their old URLs until expiry; new searches read the current setting from SQLite without restarting either container. Favorites and history use the catalog URL as part of their identity, so entries from different origins are not automatically merged. The setting persists on the shared named volume. The bot healthcheck verifies the local polling loop heartbeat (including intentional idle mode), not Telegram connectivity.

## Watchlist and new releases

The private watchlist is stored in SQLite separately from favorites. For new releases, configure `TMDB_READ_TOKEN` in `.env` using a TMDB API Read Access Token and recreate the MSX container. The feed displays popular films and series first released in the last 90 days, with a six-hour shared cache and up to 24-hour stale fallback. Results are metadata, not evidence of playback availability. TMDB entries and catalog entries use different identifiers, so the same title can be saved twice via different sources. The service does not automatically remove watched items. Review TMDB attribution and API licensing requirements before public or commercial distribution: https://developer.themoviedb.org/docs/faq .

### Appearance
Cinema (default), Signature, and Minimal themes are stored per account. TMDB_READ_TOKEN enables on-focus artwork lookup by exact title/year; no match or API error uses the local background. New release images use TMDB backdrop_path directly. MSX's native dimming is retained. The explicit rounded style switch changes the MSX client's global setting (rounded style since 0.1.156; direct settings action since 0.1.167). On older clients use Settings > Rounded Style if present. No TMDB credential is included in client JSON.
