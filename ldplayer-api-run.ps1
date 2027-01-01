$env:GOOS = "windows"
$env:GOARCH = "amd64"

# Initialize the module only if it does not already exist
if (-not (Test-Path .\go.mod)) {
    go mod init ldplayer-api
    if ($LASTEXITCODE -ne 0) {
        Write-Error "go mod init failed with exit code $LASTEXITCODE"
        exit $LASTEXITCODE
    }
}

go build -o ldplayer-api.exe .
if ($LASTEXITCODE -ne 0) {
    Write-Error "go build failed with exit code $LASTEXITCODE"
    exit $LASTEXITCODE
}

# Run (in a user session, not as a Windows Service)
# LD_API_KEY must be set in the session beforehand (e.g. in setup-ldplayer-api.ps1)
# LD_ADDR is optional: if unset, ldplayer-api.go defaults to 127.0.0.1:18080
.\ldplayer-api.exe
