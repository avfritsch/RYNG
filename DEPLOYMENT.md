# Deployment

RYNG is deployed on Vercel with Supabase as backend.

## Vercel Setup

1. Connect GitHub repo to Vercel
2. Framework preset: **Vite**
3. Build command: `npm run build`
4. Output directory: `dist`

### Environment Variables (Vercel Dashboard)

| Variable | Required | Description |
|---|---|---|
| `VITE_SUPABASE_URL` | Yes | Supabase project URL |
| `VITE_SUPABASE_ANON_KEY` | Yes | Supabase anonymous key |
| `VITE_SENTRY_DSN` | No | Sentry error tracking |
| `VITE_VAPID_PUBLIC_KEY` | No | Web Push VAPID public key |
| `VITE_APP_VERSION` | No | App version for Sentry releases |
| `SENTRY_AUTH_TOKEN` | No | Sentry source map upload |
| `SENTRY_ORG` | No | Sentry organization slug |
| `SENTRY_PROJECT` | No | Sentry project slug |

## Supabase

### Migrations and edge functions

Deployed by GitHub Actions (`.github/workflows/supabase.yml`) on every push to
`main` that touches `supabase/`: pgTAP tests first, then `db push` and the
function deploys. Needs 2 repository secrets (Settings → Secrets and variables
→ Actions):

- `SUPABASE_ACCESS_TOKEN`: personal access token from supabase.com/dashboard/account/tokens
- `SUPABASE_DB_PASSWORD`: database password (Project Settings → Database)

Without them the deploy job is skipped with a notice. To redeploy without a
code change: Actions → Supabase → Run workflow.

Manual fallback (CLI 2.x; 3.x rejects `[inbucket]` in config.toml):
```bash
npx supabase@2 db push --linked
npx supabase@2 functions deploy send-notification
npx supabase@2 functions deploy delete-account
```

All functions authorize the caller themselves:
- `delete-account`: requires a signed-in user's JWT.
- `send-notification`: only accepts the service-role key (sent by pg_cron).

### Secrets
```bash
npx supabase secrets set \
  ALLOWED_ORIGIN=https://ryng.vercel.app \
  VAPID_PUBLIC_KEY=... \
  VAPID_PRIVATE_KEY=... \
  VAPID_EMAIL=noreply@ryng.app
```

### Push Notifications Setup
```bash
npx web-push generate-vapid-keys
# Copy public key → VITE_VAPID_PUBLIC_KEY + VAPID_PUBLIC_KEY
# Copy private key → VAPID_PRIVATE_KEY
```

### Cron Jobs (pg_cron)
Requires `pg_cron` and `pg_net` extensions enabled in Supabase dashboard.

The jobs read the project URL and service-role key from Supabase Vault. Create
both secrets once (SQL editor) **before** running migration 024:

```sql
select vault.create_secret('https://<ref>.supabase.co', 'project_url');
select vault.create_secret('<service-role-key>', 'service_role_key');
```

After 024 ran, remove the old database settings from migration 021 (any
database session could read them):

```sql
ALTER DATABASE postgres RESET app.settings.supabase_url;
ALTER DATABASE postgres RESET app.settings.service_role_key;
```

Schedules (migrations 021 + 024):
- Training reminders: every 30 min
- Weekly recap: hourly; goes out Sunday 20:00 in each user's timezone
- Comeback check: hourly; goes out 10:00 in each user's timezone

Who is due is decided by `notification_targets()` in SQL, using
`notification_preferences.timezone` (set by the app from the device).

### Database tests
```bash
npx supabase start      # local stack (Docker)
npx supabase test db    # runs supabase/tests/database/*.test.sql (pgTAP)
```

## CI/CD Pipeline

GitHub Actions (`.github/workflows/ci.yml`) runs on pull requests and pushes to `main`:
1. Security audit of production dependencies (`npm audit --omit=dev --audit-level=high`)
2. Type check (`tsc -b` — follows project references)
3. Lint (`npm run lint`)
4. Format check (`npm run format:check`)
5. Unit tests (Vitest)
6. Build (Vite)
7. E2E tests (Playwright, Supabase fully mocked)

`.github/workflows/supabase.yml` runs the pgTAP database tests when
`supabase/` changes, and deploys to Supabase from `main` (see above).

## Release Process

Releases are automated via semantic-release based on commit messages:
- `feat:` → minor version bump
- `fix:` → patch version bump
- `feat!:` or `BREAKING CHANGE:` → major version bump
