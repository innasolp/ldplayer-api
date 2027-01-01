package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type server struct {
	ldConsole string
	adbExe    string
	apiKey    []byte
	gate      chan struct{}
}

type cmdResult struct {
	ExitCode int
	Output   string
}

func main() {
	ldDir := os.Getenv("LD_DIR")
	if ldDir == "" {
		ldDir = `E:\LDPlayer\LDPlayer14`
	}
	adbExe := os.Getenv("ADB_EXE")
	if adbExe == "" {
		adbExe = filepath.Join(ldDir, "adb.exe")
	}
	apiKey := os.Getenv("LD_API_KEY")
	if apiKey == "" {
		log.Fatal("set LD_API_KEY environment variable")
	}

	s := &server{
		ldConsole: filepath.Join(ldDir, "ldconsole.exe"),
		adbExe:    adbExe,
		apiKey:    []byte(apiKey),
		gate:      make(chan struct{}, 1),
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /instances", s.handleInstances)
	mux.HandleFunc("POST /instances/{index}/launch", s.handleLaunch)
	mux.HandleFunc("POST /instances/{index}/quit", s.handleQuit)
	mux.HandleFunc("POST /instances/{index}/apk", s.handleApk)
	mux.HandleFunc("POST /instances/{index}/open-url", s.handleOpenURL)

	addr := os.Getenv("LD_ADDR")
	if addr == "" {
		addr = "127.0.0.1:18080"
	}

	srv := &http.Server{
		Addr:              addr,
		Handler:           s.auth(mux),
		ReadHeaderTimeout: 10 * time.Second,
	}

	log.Printf("listening on http://%s", srv.Addr)
	log.Fatal(srv.ListenAndServe())
}

func (s *server) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		provided := []byte(r.Header.Get("X-Api-Key"))
		if len(provided) == 0 || subtle.ConstantTimeCompare(provided, s.apiKey) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Unauthorized"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *server) acquire(ctx context.Context) bool {
	select {
	case s.gate <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	}
}

func (s *server) release() { <-s.gate }

func (s *server) handleInstances(w http.ResponseWriter, r *http.Request) {
	res, err := runCmd(r.Context(), 15*time.Second, s.ldConsole, "list2")
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"exitCode": res.ExitCode, "raw": res.Output})
}

func (s *server) handleLaunch(w http.ResponseWriter, r *http.Request) {
	idx, ok := parseIndex(r)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid index"})
		return
	}
	if !s.acquire(r.Context()) {
		return
	}
	defer s.release()

	res, err := runCmd(r.Context(), 30*time.Second, s.ldConsole, "launch", "--index", strconv.Itoa(idx))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if res.ExitCode != 0 {
		writeJSON(w, http.StatusInternalServerError, map[string]any{
			"status":   "failed",
			"exitCode": res.ExitCode,
			"output":   res.Output,
		})
		return
	}
	if !waitForBoot(r.Context(), s.adbExe, serial(idx), 120*time.Second) {
		writeJSON(w, http.StatusGatewayTimeout, map[string]any{"error": "Boot timeout"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "booted", "index": idx})
}

func (s *server) handleQuit(w http.ResponseWriter, r *http.Request) {
	idx, ok := parseIndex(r)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid index"})
		return
	}
	if !s.acquire(r.Context()) {
		return
	}
	defer s.release()

	res, err := runCmd(r.Context(), 30*time.Second, s.ldConsole, "quit", "--index", strconv.Itoa(idx))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if res.ExitCode != 0 {
		writeJSON(w, http.StatusInternalServerError, map[string]any{
			"status":   "failed",
			"exitCode": res.ExitCode,
			"output":   res.Output,
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"exitCode": res.ExitCode, "output": res.Output})
}

func (s *server) handleApk(w http.ResponseWriter, r *http.Request) {
	idx, ok := parseIndex(r)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid index"})
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, 500<<20) // ~500 МБ
	mr, err := r.MultipartReader()
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Expected multipart/form-data"})
		return
	}

	// Сначала потоково пишем файл на диск, чтобы медленная загрузка не держала lock эмулятора
	var tmpPath string
	for {
		part, err := mr.NextPart()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			var maxErr *http.MaxBytesError
			if errors.As(err, &maxErr) {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "File too large"})
				return
			}
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		if part.FormName() != "file" {
			_ = part.Close()
			continue
		}
		if !strings.EqualFold(filepath.Ext(part.FileName()), ".apk") {
			_ = part.Close()
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Only .apk files allowed"})
			return
		}

		f, err := os.CreateTemp("", "ld-*.apk")
		if err != nil {
			_ = part.Close()
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		tmpPath = f.Name()
		defer os.Remove(tmpPath)

		_, copyErr := io.Copy(f, part)
		closeErr := f.Close()
		_ = part.Close()
		if copyErr != nil {
			var maxErr *http.MaxBytesError
			if errors.As(copyErr, &maxErr) {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "File too large"})
				return
			}
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": copyErr.Error()})
			return
		}
		if closeErr != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": closeErr.Error()})
			return
		}
		break
	}

	if tmpPath == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Missing 'file' field"})
		return
	}

	if !s.acquire(r.Context()) {
		return
	}
	defer s.release()

	ser := serial(idx)
	_, _ = runCmd(r.Context(), 15*time.Second, s.adbExe, "connect", ser)
	res, err := runCmd(r.Context(), 3*time.Minute, s.adbExe, "-s", ser, "install", "-r", tmpPath)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if res.ExitCode == 0 && strings.Contains(strings.ToLower(res.Output), "success") {
		writeJSON(w, http.StatusOK, map[string]any{"status": "installed", "output": res.Output})
		return
	}
	writeJSON(w, http.StatusInternalServerError, map[string]any{
		"status":   "failed",
		"exitCode": res.ExitCode,
		"output":   res.Output,
	})
}

func (s *server) handleOpenURL(w http.ResponseWriter, r *http.Request) {
	idx, ok := parseIndex(r)
	if !ok {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid index"})
		return
	}

	var req struct {
		URL string `json:"url"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	u, err := url.Parse(req.URL)
	if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Only http/https URLs allowed"})
		return
	}

	if !s.acquire(r.Context()) {
		return
	}
	defer s.release()

	ser := serial(idx)
	_, _ = runCmd(r.Context(), 15*time.Second, s.adbExe, "connect", ser)
	res, err := runCmd(
		r.Context(),
		30*time.Second,
		s.adbExe,
		"-s", ser, "shell", "am", "start",
		"-a", "android.intent.action.VIEW",
		"-c", "android.intent.category.BROWSABLE",
		"-d", shQuote(u.String()),
	)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if res.ExitCode == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"status": "opened", "output": res.Output})
		return
	}
	writeJSON(w, http.StatusInternalServerError, map[string]any{
		"status":   "failed",
		"exitCode": res.ExitCode,
		"output":   res.Output,
	})
}

func waitForBoot(parent context.Context, adb, ser string, timeout time.Duration) bool {
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()

	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	for {
		_, _ = runCmd(ctx, 10*time.Second, adb, "connect", ser)
		res, err := runCmd(ctx, 10*time.Second, adb, "-s", ser, "shell", "getprop", "sys.boot_completed")
		if err == nil && res.ExitCode == 0 && strings.TrimSpace(res.Output) == "1" {
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-ticker.C:
		}
	}
}

func runCmd(parent context.Context, timeout time.Duration, exe string, args ...string) (cmdResult, error) {
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()

	cmd := exec.CommandContext(ctx, exe, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	cmd.WaitDelay = 2 * time.Second

	out, err := cmd.CombinedOutput()
	res := cmdResult{Output: strings.TrimSpace(string(out))}
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			res.ExitCode = exitErr.ExitCode()
			return res, nil
		}
		if errors.Is(err, exec.ErrWaitDelay) && ctx.Err() == nil {
			if cmd.ProcessState != nil {
				res.ExitCode = cmd.ProcessState.ExitCode()
			}
			return res, nil
		}
		return res, err
	}
	return res, nil
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func parseIndex(r *http.Request) (int, bool) {
	idx, err := strconv.Atoi(r.PathValue("index"))
	if err != nil || idx < 0 || idx > 50 {
		return 0, false
	}
	return idx, true
}

func serial(index int) string { return fmt.Sprintf("127.0.0.1:%d", 5555+index*2) }
func shQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }
