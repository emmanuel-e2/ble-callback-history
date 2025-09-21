
param(
  [switch]$DryRun
)

$ErrorActionPreference = "Stop"

# ------------ Editable defaults ------------
$ServiceName        = "ble-callback-history"
$ImageTag           = "latest"
$RegionDefault      = "europe-west1"
# Your Artifact Registry repo path (adjust if different):
#   <region>-docker.pkg.dev/<project>/e2blebackend/<image>:<tag>
$RepoName           = "e2blebackend"
$ImageName          = "ble-callback-history"

# Cloud SQL instance connection name passed to Cloud Run (not a secret)
# e.g. "ble-backend-prod:europe-west1:blebackend"
$CloudSqlInstance   = "ble-backend-prod:europe-west1:blebackend"

# REQUIRED secrets that must already exist in Secret Manager
$SecretsRequired = @(
  "DB_USER",
  "DB_PASSWORD",
  "DB_NAME",
  "INSTANCE_CONNECTION_NAME"
)

# ------------ Helpers ------------
function Run([string]$cmd) {
  Write-Host ">>> $cmd" -ForegroundColor Cyan
  if ($DryRun) { return }

  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'

  # capture both stdout and stderr, but don't pipe (avoids NativeCommandError)
  $out = & cmd /c $cmd 2>&1
  $code = $LASTEXITCODE

  $ErrorActionPreference = $old

  if ($code -ne 0) {
    $out | Write-Host -ForegroundColor Red
    throw "Command failed (exit $code): $cmd"
  } else {
    if ($out) { $out | Write-Host -ForegroundColor DarkGray }
  }
}


function GcloudValue([string]$argums) {
  $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  $raw = & cmd /c "gcloud.cmd $argums" 2>&1
  $ErrorActionPreference = $old
  $lines = ($raw | Out-String) -split "(`r`n|`n|`r)" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
  # filter out the config banner line if present
  $clean = $lines | Where-Object { $_ -notlike "Your active configuration is:*" }
  if ($clean.Count -gt 0) { return $clean[-1] }
  if ($lines.Count -gt 0) { return $lines[-1] }
  return ""
}

function EnsureServiceAccount([string]$email, [string]$project, [string]$id, [string]$displayName) {
  Write-Host "Ensuring service account $email exists..." -ForegroundColor Yellow
  $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  & gcloud iam service-accounts describe $email --project $project --format="value(email)" 2>$null
  $code = $LASTEXITCODE
  $ErrorActionPreference = $old
  if ($code -ne 0) {
    Run "gcloud iam service-accounts create $id --project $project --display-name ""$displayName"""
  } else {
    Write-Host "Service account exists." -ForegroundColor DarkGray
  }
}

function EnsureSecretExists([string]$name, [string]$project) {
  Write-Host "Checking secret $name ..." -ForegroundColor Yellow
  $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  & gcloud secrets describe $name --project $project --format="value(name)" 2>$null
  $code = $LASTEXITCODE
  $ErrorActionPreference = $old
  return ($code -eq 0)
}

# ------------ Resolve project/region/image ------------
$ProjectId = GcloudValue "config get-value project"
if (-not $ProjectId -or $ProjectId -eq "(unset)") {
  throw "Set default project first: gcloud config set project YOUR_PROJECT_ID"
}
$Region    = GcloudValue "config get-value run/region"
if (-not $Region -or $Region -eq "(unset)") { $Region = $RegionDefault }

$SaId      = "$ServiceName-cloudrun"
$SaEmail   = "$SaId@$ProjectId.iam.gserviceaccount.com"
$ImagePath = "{0}-docker.pkg.dev/{1}/{2}/{3}:{4}" -f $Region, $ProjectId, $RepoName, $ImageName, $ImageTag

Write-Host "Project: $ProjectId" -ForegroundColor Gray
Write-Host "Region:  $Region" -ForegroundColor Gray
Write-Host "Image:   $ImagePath" -ForegroundColor Gray
Write-Host "SA:      $SaEmail" -ForegroundColor Gray

# ------------ Ensure service account ------------
EnsureServiceAccount -email $SaEmail -project $ProjectId -id $SaId -displayName "$ServiceName (Cloud Run)"

# Allow the current caller to actAs the SA
$Caller = GcloudValue "config get-value account"
if (-not $Caller) { throw "Cannot resolve current gcloud account. Run: gcloud auth login" }
if ($Caller.ToLower().Contains("gserviceaccount.com")) {
  $CallerMember = "serviceAccount:$Caller"
} else {
  $CallerMember = "user:$Caller"
}
Run "gcloud iam service-accounts add-iam-policy-binding $SaEmail --project $ProjectId --member ""$CallerMember"" --role roles/iam.serviceAccountUser"

# Runtime perms for the service account
Run "gcloud projects add-iam-policy-binding $ProjectId --member ""serviceAccount:$SaEmail"" --role roles/cloudsql.client"

# Secret accessor on each required secret (and collect update-secrets list)
$UpdatePairs = @()
foreach ($s in $SecretsRequired) {
  if (-not (EnsureSecretExists -name $s -project $ProjectId)) {
    throw "Required secret '$s' does not exist in project '$ProjectId'. Create it first."
  }
  Run "gcloud secrets add-iam-policy-binding $s --project $ProjectId --member ""serviceAccount:$SaEmail"" --role roles/secretmanager.secretAccessor --quiet"
  $UpdatePairs += "{0}={1}:latest" -f $s, $s
}
$UpdateSecretsArg = ($UpdatePairs -join ",")

# ------------ Deploy Cloud Run ------------
$cmd = @(
  "gcloud run deploy $ServiceName",
  "--project ""$ProjectId""",
  "--image=""$ImagePath""",
  "--platform managed",
  "--region $Region",
  "--service-account=""$SaEmail""",
  "--allow-unauthenticated",
  "--update-secrets=""$UpdateSecretsArg""",
  "--memory=512Mi",
  "--cpu=1",
  "--min-instances=0",
  "--max-instances=3",
  "--concurrency=80"
)

# Attach Cloud SQL instance if you have one
if ($CloudSqlInstance -and $CloudSqlInstance.Trim() -ne "") {
  $cmd += "--add-cloudsql-instances=""$CloudSqlInstance"""
}

$deploy = ($cmd -join " ")
Write-Host "`nDeploy command:" -ForegroundColor Yellow
Write-Host $deploy -ForegroundColor Cyan
if ($DryRun) { Write-Host "`n(Dry run) Not executing." -ForegroundColor Yellow; exit 0 }

Run $deploy

# Print URL
$svcUrl = GcloudValue "run services describe $ServiceName --project $ProjectId --region $Region --format=""value(status.url)"""
if ($svcUrl) { Write-Host "Service URL: $svcUrl" -ForegroundColor Green }