# ldplayer-api

[Русская версия](README.ru.md)

Lightweight Go HTTP API bridge for controlling **LDPlayer 14** instances on Windows from **GitHub Actions** or any other automation tool. It wraps `ldconsole.exe` and `adb.exe` behind a single authenticated REST interface, avoiding the need to expose raw ADB (`tcp:5555`) directly.

## Architecture

`Client / CI` → `ldplayer-api.exe (127.0.0.1:18080)` → `ldconsole.exe` / `adb.exe` → `LDPlayer 14`

Why this setup works well for automation:
- **Local-only binding by default** — listens on `127.0.0.1:18080`; remote network access is configured separately.
- **No raw ADB exposure** — only strict API endpoints are exposed on the HTTP interface, protected by an API key.
- **Serialized execution** — a built-in semaphore prevents parallel requests from colliding during `launch`, `quit`, `install`, or `open-url`.
- **Single static binary** — zero external Go dependencies (standard library only).

## Prerequisites

- Windows 10/11 or Windows Server 2016+
- [Go](https://go.dev/dl/) **1.22+** (required for `net/http` method routing patterns)
- **LDPlayer 14** with local ADB debugging enabled:
  **Settings → Other settings → ADB debugging → Open local connection** (restart the emulator instance after changing)

## Quick Start (Automated)

Run the included setup and verification script from the repository root in PowerShell (supports Windows PowerShell 5.1 and PowerShell 7+):

```powershell
# Detect LDPlayer paths, set User env vars, build, verify ADB, and run auth tests (401/200)
.\setup-ldplayer-api.ps1

# Also test /open-url and keep the server running
.\setup-ldplayer-api.ps1 -TestOpenUrl -KeepRunning

# Test APK upload and installation as well
.\setup-ldplayer-api.ps1 -TestApkPath "C:\path\to\app.apk"
```

Useful switches:
- `-LdDir "C:\LDPlayer\LDPlayer14"` — specify LDPlayer directory manually
- `-AdbExe "C:\path\to\adb.exe"` — override `adb.exe` path
- `-ListenAddr "127.0.0.1:28080"` — pick another local port if `18080` is busy or reserved
- `-InstanceIndex 0` — choose emulator instance index for ADB/test checks
- `-Rebuild` — force rebuild of `ldplayer-api.exe`
- `-RegenerateApiKey` — generate and save a new 64-char hex `LD_API_KEY`
- `-ShowKey` — display the existing `LD_API_KEY` instead of masking it
- `-SkipPersistEnv` — apply environment variables to the current terminal session only

## Manual Build & Run

```powershell
cd C:\Tools\ldplayer-api
if (-not (Test-Path .\go.mod)) { go mod init ldplayer-api }
go build -o ldplayer-api.exe .

$env:LD_DIR = "C:\LDPlayer\LDPlayer14"
$env:LD_API_KEY = "your-64-char-hex-secret"
$env:LD_ADDR = "127.0.0.1:18080"
.\ldplayer-api.exe
```

To generate a random 64-char hex key in PowerShell:

```powershell
$bytes = New-Object byte[] 32
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes); $rng.Dispose()
([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
```

Or in Bash: `openssl rand -hex 32`.

## Configuration (Environment Variables)

| Variable | Required | Default | Description |
|---|---|---|---|
| `LD_API_KEY` | Yes | — | Shared secret checked in the `X-Api-Key` HTTP header (constant-time comparison). |
| `LD_DIR` | Recommended | `E:\LDPlayer\LDPlayer14` | Path to the LDPlayer 14 installation folder containing `ldconsole.exe`. |
| `ADB_EXE` | No | `<LD_DIR>\adb.exe` | Optional custom path to `adb.exe`. |
| `LD_ADDR` | No | `127.0.0.1:18080` | Local bind address. Make sure your `main.go` reads `LD_ADDR` (and avoid `localhost` in favor of `127.0.0.1`). |

> Note: Existing PowerShell windows and VS Code terminals do not pick up newly saved User environment variables until restarted (or reloaded into `$env:`).

## API Reference

All endpoints require the header:

```text
X-Api-Key: <LD_API_KEY>
```

Missing or invalid keys return `401 Unauthorized` with `{"error":"Unauthorized"}`.

ADB serials follow LDPlayer's formula: `127.0.0.1:<5555 + index * 2>` (instance `0` → `127.0.0.1:5555`).

| Method | Path | Body | Description |
|---|---|---|---|
| `GET` | `/instances` | — | Lists instances via `ldconsole.exe list2`. |
| `POST` | `/instances/{index}/launch` | — | Launches instance and waits for `sys.boot_completed == 1` (returns `504` on boot timeout). |
| `POST` | `/instances/{index}/quit` | — | Stops the emulator instance via `ldconsole.exe quit`. |
| `POST` | `/instances/{index}/apk` | `multipart/form-data` (`file=@app.apk`) | Uploads an `.apk` (up to ~500 MB) and runs `adb install -r`. |
| `POST` | `/instances/{index}/open-url` | `{"url":"https://example.com"}` | Opens an `http`/`https` URL inside Android via `am start`. |

### Examples

```powershell
# List instances
curl.exe -i -H "X-Api-Key: $env:LD_API_KEY" [http://127.0.0.1:18080/instances](http://127.0.0.1:18080/instances)

# Open URL (Invoke-RestMethod avoids quote-escaping issues in PowerShell 5.1)
Invoke-RestMethod -Method Post `
  -Uri "[http://127.0.0.1:18080/instances/0/open-url](http://127.0.0.1:18080/instances/0/open-url)" `
  -Headers @{ "X-Api-Key" = $env:LD_API_KEY } `
  -ContentType "application/json" `
  -Body '{"url":"[https://example.com](https://example.com)"}'

# Upload & install APK
curl.exe -i -X POST -H "X-Api-Key: $env:LD_API_KEY" `
  -F "file=@C:\path\to\app.apk" `
  [http://127.0.0.1:18080/instances/0/apk](http://127.0.0.1:18080/instances/0/apk)
```

## GitHub Actions Integration

Remote network transport to your Windows host is configured separately. Once the runner can reach the API endpoint securely:

1. Add repository (or organization) secrets in **Settings → Secrets and variables → Actions**:
   - `LD_API_URL` — base URL where the API is reachable from the runner (no trailing slash)
   - `LD_API_KEY` — exact same value configured on Windows
2. Call the endpoints from your workflow:

```yaml
name: LDPlayer API

on:
  workflow_dispatch:

concurrency:
  group: ldplayer-api
  cancel-in-progress: false

jobs:
  deploy-and-open:
    runs-on: ubuntu-latest
    steps:
      - name: Launch, install APK, and open URL
        env:
          BASE_URL: ${{ secrets.LD_API_URL }}
          LD_API_KEY: ${{ secrets.LD_API_KEY }}
        run: |
          curl -fsS -X POST -H "X-Api-Key: $LD_API_KEY" "$BASE_URL/instances/0/launch"
          curl -fsS -X POST -H "X-Api-Key: $LD_API_KEY" -F "file=@app.apk" "$BASE_URL/instances/0/apk"
          curl -fsS -X POST -H "X-Api-Key: $LD_API_KEY" -H "Content-Type: application/json" \
            -d '{"url":"[https://example.com](https://example.com)"}' "$BASE_URL/instances/0/open-url"
```

## Running on Startup (Windows Task Scheduler)

Do **not** install `ldplayer-api.exe` as a Windows Service — services run in Session 0 without an interactive desktop, which can prevent LDPlayer GUI windows launched via `ldconsole.exe` from appearing properly.

Create a task in **Task Scheduler**:
- **General:** run as the **same Windows user** who owns `LD_DIR` and `LD_API_KEY`, and select **Run only when user is logged on**.
- **Triggers:** **At log on**.
- **Actions:** start program `C:\Tools\ldplayer-api\ldplayer-api.exe` with **Start in** set to `C:\Tools\ldplayer-api`.

## Troubleshooting

- **`listen tcp 127.0.0.1:8080: bind: An attempt was made to access a socket in a way forbidden by its access permissions` (WinError `10013`):**
  Windows (Hyper-V / WSL2 / Docker `winnat`) often reserves port `8080`. Check with `netsh interface ipv4 show excludedportrange protocol=tcp` and switch `LD_ADDR` to a free port such as `127.0.0.1:18080` (or `28080`).
- **`fork/exec E:\LDPlayer\LDPlayer14\ldconsole.exe: The system cannot find the path specified`:**
  `LD_DIR` is missing or was not picked up by the running process. Save `LD_DIR` in User environment variables, terminate any stale `ldplayer-api.exe`, and start it in a fresh shell (or via `setup-ldplayer-api.ps1`).
- **`adb.exe: device '127.0.0.1:5555' not found` / error `10061` (connection refused):**
  Enable **Settings → Other settings → ADB debugging → Open local connection** in LDPlayer 14 and restart the instance. Verify with `adb.exe devices` and `adb.exe connect 127.0.0.1:5555`. Also check whether `5555` falls inside Windows `excludedportrange`.
- **`go: go.mod already exists`:**
  Remove unconditional `go mod init` from custom wrapper scripts, or guard it with `if (-not (Test-Path .\go.mod))`.
- **Note on `LD_ADDR`:**
  If your `main.go` still hardcodes the listen address (e.g., `localhost:18080`), update it to read `os.Getenv("LD_ADDR")` with a default of `127.0.0.1:18080`.

## Security Notes

- Avoid exposing port `5555` (ADB) or `18080` directly to the public internet; place any remote access behind an authenticated private tunnel or reverse proxy.
- Keep the server bound to `127.0.0.1`, not `0.0.0.0`.
- Do not commit `LD_API_KEY` or local scripts containing secrets to Git.
- Rotate `LD_API_KEY` on Windows and in all clients/secrets if it is ever exposed.