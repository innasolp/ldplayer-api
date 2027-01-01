go mod init ldplayer-api
set GOOS=windows
set GOARCH=amd64
go build -o ldplayer-api.exe .
if ($LASTEXITCODE -ne 0) {
    Write-Error "go build failed with exit code $LASTEXITCODE"
    exit $LASTEXITCODE
}

# Run (in a user session, not as a Windows Service)
# LD_API_KEY must be set in the session beforehand (e.g. in setup-ldplayer-api.ps1)
$env:LD_ADDR = "localhost:18080"
.\ldplayer-api.exe
