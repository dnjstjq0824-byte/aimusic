# One-shot PO helper (WI-D1): write R2 credentials into prod /opt/avibe/.env
# (GCP VM since 2026-12-02; target identity mirrors deploy/common.sh).
# Run once from the repo root after: git pull
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\r2-env-append.ps1
# Values are read hidden, never printed, and scrubbed after use. Re-runnable.
$ErrorActionPreference = 'Stop'
# Canonical prod target lives in deploy/common.sh; keep these defaults in sync.
$Project = 'project-807cb089-58d7-4357-87e'
$Zone = 'asia-northeast3-a'
$Instance = 'avibe-prod'

if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) { Write-Host 'NO-GCLOUD (install Cloud SDK, then gcloud auth login)'; exit 1 }

$endpoint = 'https://f5c363135efe9b22ca66eb39f2f8e1da.r2.cloudflarestorage.com'
$kid = Read-Host 'R2_ACCESS_KEY_ID 붙여넣기'
$sec = Read-Host 'R2_SECRET_ACCESS_KEY 붙여넣기(입력 안 보임)' -AsSecureString
if (-not $kid) { Write-Host 'EMPTY-KEY-ID-ABORT'; exit 1 }
$pwlen = $sec.Length
if ($pwlen -eq 0) { Write-Host 'EMPTY-SECRET-ABORT'; exit 1 }

$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
try {
  $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
  $snippet = "R2_ENDPOINT=$endpoint`nR2_ACCESS_KEY_ID=$kid`nR2_SECRET_ACCESS_KEY=$plain`nR2_STAGING_BUCKET=staging-private`nR2_PUBLIC_HLS_BUCKET=public-hls`n"
  $tmp = Join-Path $env:TEMP 'avibe-r2env'
  [IO.File]::WriteAllText($tmp, $snippet)
} finally {
  [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
  $plain = $null
  $sec.Dispose()
}
gcloud compute scp $tmp "${Instance}:/tmp/avibe-r2env" --zone $Zone --project $Project
if (-not $?) { Remove-Item $tmp -Force; Write-Host 'SCP-FAILED'; exit 1 }
Remove-Item $tmp -Force
# Replace only the five keys written here. R2_DB_BACKUP_BUCKET (read by the
# backup cron through deploy/backup-cron.sh) must survive a key rotation.
$remote = 'chmod 600 /tmp/avibe-r2env && cp -p /opt/avibe/.env /opt/avibe/.env.bak-r2-pre && grep -vE "^R2_(ENDPOINT|ACCESS_KEY_ID|SECRET_ACCESS_KEY|STAGING_BUCKET|PUBLIC_HLS_BUCKET)=" /opt/avibe/.env.bak-r2-pre > /opt/avibe/.env && cat /tmp/avibe-r2env >> /opt/avibe/.env && chmod 600 /opt/avibe/.env && rm -f /tmp/avibe-r2env && grep ^R2_ /opt/avibe/.env | cut -d= -f1'
gcloud compute ssh $Instance --zone $Zone --project $Project --command $remote
if ($?) { Write-Host 'ENV-OK (R2 key names above; recreate api+worker to apply)' } else { Write-Host 'SSH-FAILED'; exit 1 }
