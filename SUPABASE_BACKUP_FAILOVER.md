# Supabase Backup and Failover Runbook

This project can keep one Supabase project as the live primary database and one separate Supabase project as a warm standby backup.

Important: a warm standby keeps the site alive if the primary project becomes restricted, but it does not reduce primary egress while the app keeps reading from the primary project. Mirroring writes also sends small write requests to the backup project. To reduce egress, keep live account updates in WebSocket/server memory and avoid repeated Supabase reads.

## What Must Be Copied

For ForexAnalyzer Pro, copying only `public` tables is not enough. Many tables reference `auth.users`, so the backup must include:

- `auth` schema, including users and identities
- `public` schema, including account owners, EA keys, trials, referrals, support, snapshots, settings, alerts, activity, streaks, and share links
- `storage` schema metadata if storage is used later
- storage bucket objects if any files are uploaded later

## One-Time Backup Project Setup

1. Create a new Supabase project.
2. Choose the same or closest region to your users.
3. Save the new database password securely.
4. In the new project, enable the same auth providers:
   - Google
   - Email magic link
5. Add the new Supabase callback URL in Google Cloud OAuth if this backup ever becomes live:
   - `https://NEW_PROJECT_REF.supabase.co/auth/v1/callback`
6. Keep the backup project private. In normal operation the backend mirrors writes to it, but the frontend should still use the primary Supabase project.

## Transfer Current Data

Use `scripts/supabase-backup-transfer.ps1` from this backend folder.

You need two database connection strings from Supabase:

- Old/current project database URL
- New/backup project database URL

Get them from Supabase Dashboard > Project > Connect. Use the Session Pooler connection string unless you know your network supports direct IPv6.

In PowerShell:

```powershell
$env:OLD_DB_URL = "postgresql://postgres.OLD_REF:PASSWORD@aws-0-REGION.pooler.supabase.com:5432/postgres"
$env:NEW_DB_URL = "postgresql://postgres.NEW_REF:PASSWORD@aws-0-REGION.pooler.supabase.com:5432/postgres"

.\scripts\supabase-backup-transfer.ps1
```

The script creates a local `supabase-backups` folder. Do not commit that folder to GitHub because it contains user data and auth data.

## Enable Warm Standby In Railway

After the first transfer succeeds, add these backend variables in Railway:

```env
SUPABASE_URL=https://PRIMARY_PROJECT_REF.supabase.co
SUPABASE_SERVICE_ROLE_KEY=PRIMARY_PROJECT_SERVICE_ROLE_KEY
SUPABASE_BACKUP_URL=https://BACKUP_PROJECT_REF.supabase.co
SUPABASE_BACKUP_SERVICE_ROLE_KEY=BACKUP_PROJECT_SERVICE_ROLE_KEY
SUPABASE_SCHEMA=public
SUPABASE_ACTIVE_DATABASE=primary
SUPABASE_FAILOVER_ENABLED=true
SUPABASE_MIRROR_WRITES=true
```

Optional but recommended:

```env
SUPABASE_JWT_SECRET=PRIMARY_PROJECT_JWT_SECRET
SUPABASE_BACKUP_JWT_SECRET=BACKUP_PROJECT_JWT_SECRET
```

The JWT secrets are in Supabase Project Settings. They allow the backend to keep recognizing existing logged-in users during a primary Supabase Auth outage. Keep these secrets backend-only. Never put service-role keys or JWT secrets in the frontend.

After saving the variables, redeploy Railway.

Check:

```text
https://api.forexanalyzerpro.com/health
```

The response should include:

```json
"database": {
  "active": "primary",
  "backup_configured": true,
  "mirror_writes": true,
  "failover_enabled": true
}
```

## Verify The Backup

After restore:

1. Open the new Supabase Table Editor.
2. Confirm `auth.users` has users.
3. Confirm these tables have rows:
   - `tradevault_user_profiles`
   - `tradevault_user_ea_keys`
   - `tradevault_account_owners`
   - `tradevault_account_snapshots`
   - `tradevault_user_trials`
4. Confirm views exist:
   - `forexanalyzer_client_overview`
   - `forexanalyzer_deleted_accounts`

## Automatic Backend Failover

The backend normally reads and writes through the primary database. Successful writes are mirrored to the backup database in the background.

If the primary database returns a quota/restriction/server/network error such as:

```text
402 Payment Required
429 Too Many Requests
5xx server errors
network errors
```

the backend automatically switches its active database to the backup for the running server process.

In `/health`, you should then see:

```json
"database": {
  "active": "backup",
  "failover_at": "..."
}
```

## Full Auth Failover

The backend data layer can fail over automatically. Browser login is different because the frontend Supabase client signs users in through the project configured by `VITE_SUPABASE_URL`.

For a complete failover where new users can still log in with Google or magic link:

1. Make sure the backup Supabase project has Google and email magic link enabled.
2. Register the backup callback URL in Google Cloud:
   - `https://BACKUP_PROJECT_REF.supabase.co/auth/v1/callback`
3. If the primary auth project is fully down, change frontend variables:

```env
VITE_SUPABASE_URL=https://BACKUP_PROJECT_REF.supabase.co
VITE_SUPABASE_ANON_KEY=BACKUP_PROJECT_ANON_KEY
```

4. Redeploy the frontend.

Users may need to log in again if the backup project has a different JWT secret. Their account ownership should remain intact if the `auth.users` IDs were copied correctly.

## Important Warnings

- Do not put backup service-role keys, primary service-role keys, or JWT secrets in frontend variables.
- This warm standby mirrors backend writes. It does not mirror direct writes made from the Supabase dashboard.
- If the backend fails over to the backup and stays there for a long time, treat the backup as the new source of truth. Before switching back to primary later, copy backup data back to primary to avoid stale data.
- Do not wait until the primary project is fully restricted before making the first backup. If egress is exhausted, exporting data can become harder.
- If you use storage files later, database restore only restores storage metadata. Storage objects must be copied separately.
