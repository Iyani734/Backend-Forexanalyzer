param(
  [string]$OldDbUrl = $env:OLD_DB_URL,
  [string]$NewDbUrl = $env:NEW_DB_URL,
  [string]$BackupDir = "supabase-backups"
)

$ErrorActionPreference = "Stop"

function Resolve-PgTool {
  param([string]$Name)

  $command = Get-Command $Name -ErrorAction SilentlyContinue
  if ($command) {
    return $command.Source
  }

  $matches = Get-ChildItem "C:\Program Files\PostgreSQL" -Recurse -Filter "$Name.exe" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match "\\bin\\$Name\.exe$" } |
    Sort-Object FullName -Descending

  if ($matches.Count -gt 0) {
    return $matches[0].FullName
  }

  throw "Required PostgreSQL command '$Name' was not found. Install PostgreSQL command line tools or add PostgreSQL bin to PATH."
}

function Invoke-Checked {
  param(
    [string]$FilePath,
    [string[]]$Arguments,
    [string]$FailureMessage
  )

  & $FilePath @Arguments
  if ($LASTEXITCODE -ne 0) {
    throw $FailureMessage
  }
}

if ([string]::IsNullOrWhiteSpace($OldDbUrl)) {
  throw "OLD_DB_URL is missing. Set `$env:OLD_DB_URL to the current Supabase database connection string."
}

if ([string]::IsNullOrWhiteSpace($NewDbUrl)) {
  throw "NEW_DB_URL is missing. Set `$env:NEW_DB_URL to the backup Supabase database connection string."
}

$psql = Resolve-PgTool "psql"
$pgDump = Resolve-PgTool "pg_dump"
$pgRestore = Resolve-PgTool "pg_restore"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$target = Join-Path $BackupDir $stamp
New-Item -ItemType Directory -Force -Path $target | Out-Null

$dumpFile = Join-Path $target "supabase-selected-schemas.dump"
$preRestoreCheckFile = Join-Path $target "backup-project-before-restore.txt"
$postRestoreCheckFile = Join-Path $target "backup-project-after-restore.txt"

Write-Host "Creating Supabase backup in $target"
Write-Host "Using PostgreSQL tools:"
Write-Host "  psql:       $psql"
Write-Host "  pg_dump:    $pgDump"
Write-Host "  pg_restore: $pgRestore"
Write-Host ""
Write-Host "Dumping old Supabase project schemas: public, auth, storage, supabase_migrations"

$dumpArgs = @(
  "--dbname=$OldDbUrl",
  "--file=$dumpFile",
  "--format=custom",
  "--verbose",
  "--no-owner",
  "--no-privileges",
  "--schema=public",
  "--schema=auth",
  "--schema=storage",
  "--schema=supabase_migrations",
  "--exclude-table=storage.buckets_vectors",
  "--exclude-table=storage.vector_indexes"
)

Invoke-Checked `
  -FilePath $pgDump `
  -Arguments $dumpArgs `
  -FailureMessage "pg_dump failed. Confirm OLD_DB_URL is a valid PostgreSQL URI and the database password is correct."

Write-Host ""
Write-Host "Checking backup database before restore"
& $psql --dbname=$NewDbUrl --tuples-only --no-align --command="select current_database() as database_name, now() as checked_at;" |
  Tee-Object -FilePath $preRestoreCheckFile

Write-Host ""
Write-Host "Restoring into backup Supabase project"
Write-Host "This will clean and replace matching objects in the NEW backup database only."
Write-Host "Some cleanup warnings are expected when the backup project is fresh."

$restoreArgs = @(
  "--dbname=$NewDbUrl",
  "--clean",
  "--if-exists",
  "--no-owner",
  "--no-privileges",
  "--verbose",
  $dumpFile
)

& $pgRestore @restoreArgs
$restoreExitCode = $LASTEXITCODE
if ($restoreExitCode -ne 0) {
  Write-Warning "pg_restore finished with exit code $restoreExitCode. This can happen on a fresh Supabase backup project because cleanup statements run before some copied tables exist. The script will now validate the copied data."
}

Write-Host ""
Write-Host "Checking backup database after restore"
$postCheckSql = @"
select 'auth.users' as table_name, count(*)::text as rows from auth.users
union all select 'public.tradevault_user_profiles', count(*)::text from public.tradevault_user_profiles
union all select 'public.tradevault_user_ea_keys', count(*)::text from public.tradevault_user_ea_keys
union all select 'public.tradevault_account_owners', count(*)::text from public.tradevault_account_owners
union all select 'public.tradevault_account_snapshots', count(*)::text from public.tradevault_account_snapshots;
"@

& $psql --dbname=$NewDbUrl --tuples-only --no-align --command=$postCheckSql | Tee-Object -FilePath $postRestoreCheckFile
if ($LASTEXITCODE -ne 0) {
  throw "Post-restore validation failed. The backup database could not read the expected tables."
}

Write-Host ""
Write-Host "Backup restore complete."
Write-Host "Backup files are in: $target"
Write-Host "Next checks:"
Write-Host "1. Open the new Supabase Table Editor and confirm auth.users has your users."
Write-Host "2. Confirm public.tradevault_user_profiles, tradevault_user_ea_keys, tradevault_account_owners, and tradevault_account_snapshots have rows."
Write-Host "3. Do not commit $BackupDir to GitHub."
Write-Host "4. Because a DB password was exposed in terminal output, reset that old database password after this migration."
