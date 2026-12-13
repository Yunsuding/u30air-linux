package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestVerifyWindow(t *testing.T) {
	start := time.Now().Add(-5 * time.Second)
	outer := start.Add(9 * time.Minute)
	for _, tc := range []struct {
		remaining string
		outer     time.Time
		budget    time.Duration
	}{
		{"210", outer, 179 * time.Second},
		{"150", outer, 119 * time.Second},
		{"150", start.Add(time.Minute), 29 * time.Second},
	} {
		got := make(chan time.Time, 1)
		err := verifyBefore(start, tc.outer, tc.remaining, func(ctx context.Context) error {
			deadline, _ := ctx.Deadline()
			got <- deadline
			return nil
		})
		if err != nil || !(<-got).Equal(start.Add(tc.budget)) {
			t.Fatal("verification exceeded available budget", err)
		}
	}
	for _, value := range []string{"", "-5", "0", "35", "211", "wrong"} {
		if err := verifyBefore(start, outer, value, func(context.Context) error { return nil }); err == nil {
			t.Error("verification started with an invalid budget", value)
		}
	}
	// Multiple individually fast checks may collectively exceed the budget.
	err := verifyBefore(time.Now(), time.Now().Add(31*time.Second+50*time.Millisecond), "210", func(ctx context.Context) error {
		<-ctx.Done()
		return nil
	})
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal("late success was accepted", err)
	}
}

func TestDeployReadAfterDisconnect(t *testing.T) {
	if deployID.MatchString("abcdefgh;") || deployID.MatchString("../abcde") || !deployID.MatchString("A123456b") {
		t.Fatal("invalid job id validation")
	}
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	const id = "A123456b"
	launch := launchTransaction("stage", id, "update", "")
	// Discard the real cleanup command. Mimic a lost SSH response by moving
	// away the entire staging area before querying the result again.
	launch, _, _ = strings.Cut(launch, "sleep 90")
	script := `set -eu
mkdir stage job
echo 'echo checked > running; echo deferred > deferred' > stage/apply.sh
root="$PWD"
(
` + launch + `
)
mv stage gone
(` + readDeployState(id) + `)
mkdir stage
echo "ready 100" > job/state
echo "95.4 42" > clock
(` + readDeployState(id) + `)
` + writeDecision("stage", id, "reject") + `
test -f stage/reject
echo "101.0 0" > clock
` + writeDecision("stage", id, "confirmed") + `
test ! -f stage/confirmed`
	script = strings.NewReplacer("/run/u30ctl-"+id, `"$root"/job`, "/proc/uptime", "clock", "/bin/bash", "bash").Replace(script)
	if strings.Contains(script, "/run/") || strings.Contains(script, "rm -") {
		t.Fatal("unexpected host operation")
	}
	cmd := exec.Command(bash, "-c", script)
	cmd.Dir = t.TempDir()
	out, err := cmd.CombinedOutput()
	if err != nil || strings.Join(strings.Fields(string(out)), " ") != "success checked deferred ready 5" {
		t.Fatalf("bad state %q %v", out, err)
	}
}

type stalledConn struct {
	ssh.Conn
	stage  string
	closed chan struct{}
}

func (c *stalledConn) Close() error { close(c.closed); return nil }
func (c *stalledConn) OpenChannel(string, []byte) (ssh.Channel, <-chan *ssh.Request, error) {
	if c.stage == "open" {
		<-c.closed
		return nil, nil, io.EOF
	}
	reqs := make(chan *ssh.Request)
	close(reqs)
	return &stalledChannel{conn: c}, reqs, nil
}

type stalledChannel struct {
	ssh.Channel
	conn *stalledConn
}

func (s *stalledChannel) Close() error {
	if s.conn.stage == "close" {
		<-s.conn.closed
	}
	return nil
}
func (s *stalledChannel) SendRequest(string, bool, []byte) (bool, error) { return true, nil }
func (s *stalledChannel) CloseWrite() error                              { return nil }
func (s *stalledChannel) Stderr() io.ReadWriter                          { return new(bytes.Buffer) }
func (s *stalledChannel) Write(b []byte) (int, error)                    { return len(b), nil }
func (s *stalledChannel) Read(b []byte) (int, error) {
	if s.conn.stage == "output" {
		<-s.conn.closed
		return copy(b, "last bytes"), io.EOF
	}
	return 0, io.EOF
}

func TestSSHTimeoutCoversWholeSession(t *testing.T) {
	for _, stage := range []string{"open", "output", "close"} {
		t.Run(stage, func(t *testing.T) {
			c := &stalledConn{stage: stage, closed: make(chan struct{})}
			d := device{client: &ssh.Client{Conn: c}}
			var buf bytes.Buffer
			done := make(chan error, 1)
			go func() { done <- d.run("true", nil, &buf, 25*time.Millisecond) }()
			select {
			case err := <-done:
				if err == nil || !strings.Contains(err.Error(), "超时") || stage == "output" && buf.String() != "last bytes" {
					t.Fatal(err, buf.String())
				}
			case <-time.After(3 * time.Second):
				t.Fatal("stalled session did not close")
			}
		})
	}
}
