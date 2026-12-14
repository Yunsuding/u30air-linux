package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func euStdioChild(t *testing.T, mode string, exchange euExchange) *euNative {
	t.Helper()
	return &euNative{lpac: os.Args[0], slave: "fake-euicc-" + mode, bridge: &euBridge{}, exchange: exchange, prepare: func(cmd *exec.Cmd) {
		if strings.Contains(strings.Join(cmd.Args, " "), "fixture") {
			t.Fatal("proxy credential in command arguments")
		}
		cmd.Args = []string{os.Args[0], "-test.run=^TestEUStdioHelper$"}
	}}
}

// Exercise a real child pipe, with no modem or network access.
func TestEUStdioHelper(t *testing.T) {
	mode, child := strings.CutPrefix(os.Getenv("LPAC_APDU_AT_DEVICE"), "fake-euicc-")
	if !child {
		return
	}
	if os.Getenv("LPAC_APDU") != "at" || os.Getenv("LPAC_HTTP") != "stdio" || strings.Contains(strings.Join(os.Environ(), " "), "fixture") {
		os.Exit(2)
	}
	send := func(stage string) {
		fmt.Print(`{"type":"http","payload":`)
		fmt.Printf(`{"url":"https://server.invalid%s%s","tx":"7b7d","headers":["Content-Type: application/json"]}}`+"\n", euES9Path, stage)
	}
	success := func() {
		fmt.Println(`{"type":"lpa","payload":{"code":0,"data":{"seqNumber":4}}}`)
		os.Exit(0)
	}
	switch mode {
	case "reject":
		send("handleNotification")
		// Any reply on failure (including a synthetic 2xx) is unsafe.
		if b, err := io.ReadAll(os.Stdin); err != nil || len(b) != 0 {
			os.Exit(3)
		}
		send("handleNotification")
		success() // Cannot override a previous failure.
	case "wait":
		send("handleNotification")
		time.Sleep(15 * time.Second)
		os.Exit(4)
	case "local":
		success()
	}
	steps := []string{"handleNotification"}
	if mode == "download" {
		steps = []string{"initiateAuthentication", "authenticateClient", "getBoundProfilePackage"}
	}
	in := bufio.NewReader(os.Stdin)
	for _, step := range steps {
		fmt.Println(`{"type":"progress","payload":{"message":"es10x_init","data":"private"}}`)
		send(step)
		line, err := in.ReadBytes('\n')
		var ack M
		if err != nil || json.Unmarshal(line, &ack) != nil || ack["type"] != "http" ||
			obj(ack["payload"])["rcode"] != float64(200) || obj(ack["payload"])["rx"] != "7b7d" {
			os.Exit(5)
		}
	}
	success()
}

func TestEUStdioAbort(t *testing.T) {
	for _, mode := range []string{"reject", "wait"} {
		calls := 0
		child := euStdioChild(t, mode, func(ctx context.Context, proxy string, args []string, payload M) (M, error) {
			calls++
			if mode == "wait" {
				<-ctx.Done()
			}
			return nil, errors.New("private operator error")
		})
		timeout := 6
		if mode == "wait" {
			timeout = 1
		}
		start := time.Now()
		r := child.run(timeout, "notification", "process", "-r", "4")
		if calls != 1 || truth(r["ok"]) || !truth(r["needs_confirmation"]) || strings.Contains(string(commJSON(r)), "private") || time.Since(start) > 5*time.Second {
			t.Fatal("failed exchange leaked details, stalled or retried", mode, calls)
		}
	}
}

type euStdioWriter struct {
	bytes.Buffer
	closed bool
	broken bool
}

func (w *euStdioWriter) Close() error { w.closed = true; return nil }
func (w *euStdioWriter) Write(p []byte) (int, error) {
	if w.closed || w.broken {
		return 0, io.ErrClosedPipe
	}
	return w.Buffer.Write(p)
}

func TestEUStdioFraming(t *testing.T) {
	req := func(stage, tx string) string {
		return fmt.Sprintf(`{"type":"http","payload":{"url":"https://server.invalid%s%s","tx":"%s"}}`+"\n", euES9Path, stage, tx)
	}
	start := req("initiateAuthentication", "7b7d")
	receipt := req("handleNotification", "7b7d")
	other := req("handleNotification", "00")
	for _, tc := range []struct {
		name, raw            string
		download, all, valid bool
		calls                int
	}{
		{"malformed", "invalid\n" + start, true, false, false, 0},
		{"oversized", strings.Repeat("x", (1<<20)+1) + "\n" + start, true, false, false, 0},
		{"early-success", `{"type":"lpa","payload":{"code":0}}` + "\n" + start, true, false, false, 0},
		{"wrong-stage", req("authenticateClient", "00"), true, false, false, 0},
		{"truncated", start, true, false, false, 1},
		{"replay", start + start, true, false, false, 1},
		{"cancel", start + req("cancelSession", "00") + start, true, false, false, 2},
		{"broken-pipe", start + start, true, false, false, 1},
		{"wrong-command", receipt, true, false, false, 0},
		{"extra-notification", receipt + other, false, false, false, 1},
		{"duplicate-notification", receipt + req("handleNotification", "7B7D"), false, true, false, 1},
		{"all", receipt + other, false, true, true, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			in := &euStdioWriter{broken: tc.name == "broken-pipe"}
			calls := 0
			s := &euStdio{ctx: context.Background(), in: in, download: tc.download,
				exchange: func(context.Context, string, []string, M) (M, error) {
					calls++
					return M{"rcode": 204, "rx": ""}, nil
				}}
			if tc.all {
				s.args = []string{"notification", "process", "-a"}
			}
			out := euLPAOutput{network: s}
			for p := []byte(tc.raw); len(p) > 0; {
				n := min(37, len(p))
				out.Write(p[:n])
				p = p[n:]
			}
			if s.complete() != tc.valid || calls != tc.calls || s.failed != in.closed {
				t.Fatal("incorrect protocol outcome", s.complete(), calls, in.closed)
			}
		})
	}
}

func TestEUStdioDownloadCleanFailureClassification(t *testing.T) {
	t.Run("zero HTTP exchanges fails cleanly", func(t *testing.T) {
		child := euStdioChild(t, "reject", func(context.Context, string, []string, M) (M, error) {
			return nil, errors.New("proxy connect refused")
		})
		r := child.run(6, "profile", "download", "-s", "server.invalid")
		if truth(r["ok"]) || truth(r["needs_confirmation"]) || strings.Contains(str(r["error"]), "超时") || strings.Contains(str(r["error"]), "proxy connect") {
			t.Fatalf("expected clean pre-ES9 download failure, got %#v", r)
		}
	})

	t.Run("clean pre-BPP cancelSession fails cleanly", func(t *testing.T) {
		in := &euStdioWriter{}
		s := &euStdio{
			ctx:      context.Background(),
			in:       in,
			args:     []string{"profile", "download", "-s", "server.invalid"},
			download: true,
			exchange: func(context.Context, string, []string, M) (M, error) {
				return M{"rcode": 200, "rx": "7b7d"}, nil
			},
		}
		out := euLPAOutput{network: s}
		for _, step := range []string{"initiateAuthentication", "cancelSession"} {
			line := fmt.Sprintf(`{"type":"http","payload":{"url":"https://server.invalid%s%s","tx":"7b7d"}}`+"\n", euES9Path, step)
			out.Write([]byte(line))
		}
		out.Write([]byte(`{"type":"lpa","payload":{"code":-1,"message":"SM-DP+ refused"}}` + "\n"))
		cleanAbort := s.download && !out.oversized && len(out.tail) == 0 && !s.packageStage &&
			(s.count == 0 || (s.canceled && !s.failed))
		if !cleanAbort || s.packageStage || !s.canceled || s.failed {
			t.Fatalf("expected clean pre-BPP cancelSession state, got s=%+v", s)
		}
	})

	t.Run("getBoundProfilePackage stage marks packageStage", func(t *testing.T) {
		in := &euStdioWriter{}
		s := &euStdio{
			ctx:      context.Background(),
			in:       in,
			args:     []string{"profile", "download", "-s", "server.invalid"},
			download: true,
			exchange: func(context.Context, string, []string, M) (M, error) {
				return M{"rcode": 200, "rx": "7b7d"}, nil
			},
		}
		out := euLPAOutput{network: s}
		for _, step := range euDownloadSteps {
			line := fmt.Sprintf(`{"type":"http","payload":{"url":"https://server.invalid%s%s","tx":"7b7d"}}`+"\n", euES9Path, step)
			out.Write([]byte(line))
		}
		if !s.packageStage || !s.complete() {
			t.Fatalf("expected packageStage=true and complete=true, got s=%+v", s)
		}
	})
}
