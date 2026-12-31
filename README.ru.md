# ldplayer-api

[English version](README.md)

Лёгкий HTTP API-мост на Go для управления инстансами **LDPlayer 14** на Windows из **GitHub Actions** или любых других систем автоматизации. Сервер оборачивает `ldconsole.exe` и `adb.exe` в единый защищённый REST-интерфейс — без прямой публикации порта ADB (`tcp:5555`).

## Архитектура

`Клиент / CI` → `ldplayer-api.exe (127.0.0.1:18080)` → `ldconsole.exe` / `adb.exe` → `LDPlayer 14`

Почему такой вариант удобен для автоматизации:
- **Только локальное прослушивание по умолчанию** — сервер слушает `127.0.0.1:18080`; удалённый сетевой доступ настраивается отдельно.
- **Нет открытого ADB-порта** — по HTTP доступны только разрешённые эндпоинты с проверкой API-ключа.
- **Защита от параллельных запусков** — встроенная блокировка (семафор) сериализует `launch`, `quit`, установку APK и `open-url`.
- **Один статический `.exe`** — без внешних зависимостей Go (хватает стандартной библиотеки).

## Требования

- Windows 10/11 или Windows Server 2016+
- [Go](https://go.dev/dl/) **1.22+** (для маршрутов `net/http` вида `GET /instances` и `POST /instances/{index}/...`)
- **LDPlayer 14** с включённой локальной отладкой по ADB:
  **Настройки → Другие настройки → Отладка по ADB → Открыть локальное подключение** (после изменения перезапустите инстанс)

## Быстрый старт (автоматически)

Запустите скрипт настройки и проверок `setup-ldplayer-api.ps1` из корня репозитория в PowerShell (работает в Windows PowerShell 5.1 и PowerShell 7+):

```powershell
# Поиск LDPlayer, настройка User-переменных, сборка, проверка ADB и тесты авторизации (401/200)
.\setup-ldplayer-api.ps1

# То же + проверка /open-url и сохранение запущенного сервера
.\setup-ldplayer-api.ps1 -TestOpenUrl -KeepRunning

# Дополнительно проверить загрузку и установку APK
.\setup-ldplayer-api.ps1 -TestApkPath "C:\path\to\app.apk"
```

Основные флаги:
- `-LdDir "C:\LDPlayer\LDPlayer14"` — указать папку LDPlayer вручную
- `-AdbExe "C:\path\to\adb.exe"` — переопределить путь к `adb.exe`
- `-ListenAddr "127.0.0.1:28080"` — выбрать другой локальный порт, если `18080` занят или зарезервирован
- `-InstanceIndex 0` — индекс инстанса для проверок ADB и тестов
- `-Rebuild` — принудительно пересобрать `ldplayer-api.exe`
- `-RegenerateApiKey` — сгенерировать и сохранить новый 64-символьный hex-ключ `LD_API_KEY`
- `-ShowKey` — вывести текущий `LD_API_KEY` целиком (по умолчанию маскируется)
- `-SkipPersistEnv` — применять переменные окружения только к текущей сессии терминала

## Ручная сборка и запуск

```powershell
cd C:\Tools\ldplayer-api
if (-not (Test-Path .\go.mod)) { go mod init ldplayer-api }
go build -o ldplayer-api.exe .

$env:LD_DIR = "C:\LDPlayer\LDPlayer14"
$env:LD_API_KEY = "ваш-64-символьный-hex-ключ"
$env:LD_ADDR = "127.0.0.1:18080"
.\ldplayer-api.exe
```

Генерация случайного 64-символьного hex-ключа в PowerShell:

```powershell
$bytes = New-Object byte[] 32
$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes); $rng.Dispose()
([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
```

Или в Bash: `openssl rand -hex 32`.

## Конфигурация (переменные окружения)

| Переменная | Обязательна | По умолчанию | Описание |
|---|---|---|---|
| `LD_API_KEY` | Да | — | Секретный токен, проверяемый в заголовке `X-Api-Key` (сравнение за постоянное время). |
| `LD_DIR` | Рекомендуется | `E:\LDPlayer\LDPlayer14` | Папка установки LDPlayer 14, содержащая `ldconsole.exe`. |
| `ADB_EXE` | Нет | `<LD_DIR>\adb.exe` | Пользовательский путь к `adb.exe`. |
| `LD_ADDR` | Нет | `127.0.0.1:18080` | Локальный адрес прослушивания. Убедитесь, что `main.go` читает `LD_ADDR` (лучше использовать `127.0.0.1`, а не `localhost`). |

> Примечание: уже открытые окна PowerShell и терминал VS Code не подхватывают новые переменные среды пользователя автоматически — откройте новое окно или обновите `$env:...` вручную.

## Справочник API

Все запросы требуют заголовок:

```text
X-Api-Key: <LD_API_KEY>
```

При отсутствии или неверном ключе возвращается `401 Unauthorized` с телом `{"error":"Unauthorized"}`.

Порт ADB считается по формуле LDPlayer: `127.0.0.1:<5555 + index × 2>` (инстанс `0` → `127.0.0.1:5555`).

| Метод | Путь | Тело запроса | Описание |
|---|---|---|---|
| `GET` | `/instances` | — | Список инстансов через `ldconsole.exe list2`. |
| `POST` | `/instances/{index}/launch` | — | Запуск инстанса и ожидание `sys.boot_completed == 1` (`504` при таймауте загрузки). |
| `POST` | `/instances/{index}/quit` | — | Остановка инстанса через `ldconsole.exe quit`. |
| `POST` | `/instances/{index}/apk` | `multipart/form-data` (`file=@app.apk`) | Загрузка `.apk` (лимит ~500 МБ) и установка через `adb install -r`. |
| `POST` | `/instances/{index}/open-url` | `{"url":"https://example.com"}` | Открытие `http`/`https`-ссылки внутри Android через `am start`. |

### Примеры запросов

```powershell
# Список инстансов
curl.exe -i -H "X-Api-Key: $env:LD_API_KEY" [http://127.0.0.1:18080/instances](http://127.0.0.1:18080/instances)

# Открытие ссылки (Invoke-RestMethod удобнее в PowerShell 5.1, не ломает кавычки в JSON)
Invoke-RestMethod -Method Post `
  -Uri "[http://127.0.0.1:18080/instances/0/open-url](http://127.0.0.1:18080/instances/0/open-url)" `
  -Headers @{ "X-Api-Key" = $env:LD_API_KEY } `
  -ContentType "application/json" `
  -Body '{"url":"[https://example.com](https://example.com)"}'

# Загрузка и установка APK
curl.exe -i -X POST -H "X-Api-Key: $env:LD_API_KEY" `
  -F "file=@C:\path\to\app.apk" `
  [http://127.0.0.1:18080/instances/0/apk](http://127.0.0.1:18080/instances/0/apk)
```

## Интеграция с GitHub Actions

Сетевой доступ к Windows-хосту настраивается отдельно. Когда раннер сможет безопасно обращаться к эндпоинту API:

1. Добавьте секреты в **Settings → Secrets and variables → Actions** (на уровне репозитория или организации):
   - `LD_API_URL` — базовый URL, по которому API доступен с раннера (без слэша на конце)
   - `LD_API_KEY` — точно такое же значение, как в переменной Windows
2. Вызывайте эндпоинты из воркфлоу:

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

## Автозапуск в Windows (Планировщик заданий)

**Не запускайте** `ldplayer-api.exe` как Windows Service: службы работают в Session 0 без интерактивного рабочего стола, из-за чего окна LDPlayer, запущенные через `ldconsole.exe`, могут не отображаться корректно.

Создайте задачу в **Планировщике заданий**:
- **Общие:** запускать от имени **того же пользователя Windows**, у которого сохранены `LD_DIR` и `LD_API_KEY`, и выбрать **Выполнять только для вошедшего пользователя**.
- **Триггеры:** **При входе в систему**.
- **Действия:** запуск программы `C:\Tools\ldplayer-api\ldplayer-api.exe`, **Рабочая папка:** `C:\Tools\ldplayer-api`.

## Решение частых проблем

- **`listen tcp 127.0.0.1:8080: bind: An attempt was made to access a socket in a way forbidden by its access permissions` (ошибка `10013`):**
  Windows (обычно из-за Hyper-V / WSL2 / Docker `winnat`) может резервировать порт `8080`. Проверьте командой `netsh interface ipv4 show excludedportrange protocol=tcp` и переведите `LD_ADDR` на свободный порт, например `127.0.0.1:18080` (или `28080`).
- **`fork/exec E:\LDPlayer\LDPlayer14\ldconsole.exe: The system cannot find the path specified`:**
  Переменная `LD_DIR` не задана или запущенный процесс её не видит. Сохраните `LD_DIR` в переменные пользователя, завершите старый процесс `ldplayer-api.exe` и запустите сервер в новом окне (или через `setup-ldplayer-api.ps1`).
- **`adb.exe: device '127.0.0.1:5555' not found` / ошибка `10061` (соединение отвергнуто):**
  Включите **Настройки → Другие настройки → Отладка по ADB → Открыть локальное подключение** в LDPlayer 14 и перезапустите инстанс. Проверьте `adb.exe devices`, `adb.exe connect 127.0.0.1:5555`, а также не попал ли порт `5555` в `excludedportrange`.
- **`go: go.mod already exists`:**
  Уберите безусловный вызов `go mod init` из скрипта запуска или оберните его в `if (-not (Test-Path .\go.mod))`.
- **Если в `main.go` зашит порт:**
  Если сервер всё ещё слушает жёстко прописанный адрес (например, `localhost:18080`), добавьте чтение `os.Getenv("LD_ADDR")` с дефолтом `127.0.0.1:18080`.

## Безопасность

- Избегайте прямой публикации портов `5555` (ADB) и `18080` в публичный интернет; удалённый доступ организуйте через защищённый приватный туннель или reverse proxy.
- Привязывайте HTTP-сервер строго к `127.0.0.1`, а не к `0.0.0.0`.
- Не коммитьте `LD_API_KEY` и локальные скрипты с ключами в Git.
- При подозрении на утечку сгенерируйте новый `LD_API_KEY` и обновите его на Windows и во всех клиентах/секретах.