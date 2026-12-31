go mod init ldplayer-api
set GOOS=windows
set GOARCH=amd64
go build -o ldplayer-api.exe .

# Запуск (в пользовательской сессии, не как Windows Service)
$env:LD_API_KEY = "789fc0207d39230862c07b6e20f71c4d255a2d30fb81736c624635ebe9839edb"
$env:LD_ADDR = "localhost:18080"
.\ldplayer-api.exe
