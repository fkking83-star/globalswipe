# =============================================================================
# GLOBALSWIPE PRODUCTION DEPLOY (Windows PowerShell)
# =============================================================================
# Kør ONLY 003 on databases where 001+002 are already applied.
# Creates pg_dump backup before migration.
#
# Kør: .\deploy-prod.ps1 -Database globalswipe -User postgres -DbHost localhost
# =============================================================================

param(
    [string]$Database = "globalswipe",
    [string]$User = "postgres",
    [string]$DbHost = "localhost",
    [string]$Port = "5432"
)

$secure = Read-Host -Prompt "Enter password for $User" -AsSecureString
$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
$env:PGPASSWORD = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
[System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)

$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$backupFile = "backup_${Database}_${timestamp}.sql"

Write-Host "========================================" -ForegroundColor Yellow
Write-Host "GLOBALSWIPE PRODUCTION DEPLOY" -ForegroundColor Yellow
Write-Host "========================================" -ForegroundColor Yellow

Write-Host "Creating backup: $backupFile" -ForegroundColor Cyan
pg_dump -h $DbHost -p $Port -U $User -d $Database -F p -f $backupFile
if ($LASTEXITCODE -ne 0) {
    Write-Host "Backup failed – aborting deploy" -ForegroundColor Red
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "Backup completed: $backupFile" -ForegroundColor Green

Write-Host "Running migration 003 only..." -ForegroundColor Cyan
psql -h $DbHost -p $Port -U $User -d $Database -f "db/migrations/003_globalswipe_complete_v3.1.sql"
if ($LASTEXITCODE -ne 0) {
    Write-Host "Migration failed – restore from $backupFile if needed" -ForegroundColor Red
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
    exit 1
}

Write-Host "Running smoke checks..." -ForegroundColor Cyan
$corridorCount = psql -h $DbHost -p $Port -U $User -d $Database -t -A -c "SELECT COUNT(*) FROM corridors;"
if ($LASTEXITCODE -ne 0 -or [int]$corridorCount -lt 1) {
    Write-Host "Smoke check failed: expected corridors >= 1, got '$corridorCount'" -ForegroundColor Red
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
    exit 1
}

$pricingRows = psql -h $DbHost -p $Port -U $User -d $Database -t -A -c "SELECT COUNT(*) FROM v_calculate_transfers;"
if ($LASTEXITCODE -ne 0 -or [int]$pricingRows -lt 1) {
    Write-Host "Smoke check failed: v_calculate_transfers returned '$pricingRows' rows" -ForegroundColor Red
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
    exit 1
}

Write-Host "Smoke checks passed:" -ForegroundColor Green
Write-Host "  corridors: $corridorCount"
Write-Host "  pricing rows: $pricingRows"

Write-Host "========================================" -ForegroundColor Green
Write-Host "PRODUCTION DEPLOY COMPLETE" -ForegroundColor Green
Write-Host "Backup: $backupFile" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green

Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
