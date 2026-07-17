# =============================================================================
# GLOBALSWIPE DEPLOY SCRIPT (Windows PowerShell)
# =============================================================================
# Kør: .\deploy.ps1 -Database globalswipe -User postgres -DbHost localhost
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

function Invoke-Psql {
    param([string]$File)

    Write-Host "==> Running $File" -ForegroundColor Cyan
    psql -h $DbHost -p $Port -U $User -d $Database -f $File
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Failed: $File" -ForegroundColor Red
        Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
        exit 1
    }
    Write-Host "Completed: $File" -ForegroundColor Green
}

Write-Host "========================================" -ForegroundColor Yellow
Write-Host "GLOBALSWIPE DEPLOY" -ForegroundColor Yellow
Write-Host "========================================" -ForegroundColor Yellow

Invoke-Psql "db/migrations/001_ledger.sql"
Invoke-Psql "db/migrations/002_ledger_enterprise.sql"
Invoke-Psql "db/migrations/003_globalswipe_complete_v3.1.sql"

Write-Host "========================================" -ForegroundColor Yellow
Write-Host "RUNNING INTEGRATION TEST" -ForegroundColor Yellow
Write-Host "========================================" -ForegroundColor Yellow
Invoke-Psql "db/tests/integration_test_v31.sql"

Write-Host "========================================" -ForegroundColor Green
Write-Host "DEPLOY COMPLETE" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green

Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
