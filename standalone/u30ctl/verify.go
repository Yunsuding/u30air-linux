package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/http/cookiejar"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const deviceCheck = `test "$(uname -m)" = aarch64
test -f /etc/os-release
test "$(. /etc/os-release && echo "$ID:$VERSION_ID")" = ubuntu:24.04
test "$(/opt/mu300/bin/mu300-device)" = u30air
test "$(uname -r)" = 5.4.254-gb50db5b6224c
test -x /usr/bin/perl
test -x /usr/local/bin/mu300-api
test -d /opt/mu300/bin
test -d /run/systemd/system
test "$(df -Pk /tmp | awk 'NR==2 {print $4}')" -gt 98304
command -v flock >/dev/null
command -v systemd-run >/dev/null
echo '目标设备和依赖检查通过'
`

func (d *device) verifyWeb(root, port string, live bool) error {
	return d.checkWeb(context.Background(), root, port, live, nil, "")
}

func (d *device) checkWeb(ctx context.Context, root, port string, live bool, restored []byte, identity string) error {
	if port == "18081" && identity == "" {
		return errors.New("缺少影子实例身份，拒绝登录")
	}
	cfg, e := loadEnv(root)
	if e != nil {
		return e
	}
	tr := &http.Transport{DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
		// Check both sides of every new tunnel, including HTTP reconnects.
		// No request bytes are written until the transport receives the connection.
		if identity != "" {
			if _, err := d.output(identity); err != nil {
				return nil, fmt.Errorf("影子实例身份或监听端口未确认，拒绝登录: %w", err)
			}
		}
		conn, err := d.client.DialContext(ctx, network, addr)
		if err == nil && identity != "" {
			if _, err = d.output(identity); err != nil {
				conn.Close()
				return nil, fmt.Errorf("影子实例身份或监听端口发生变化，拒绝登录: %w", err)
			}
		}
		return conn, err
	}}
	defer tr.CloseIdleConnections()
	jar, _ := cookiejar.New(nil)
	c := http.Client{Transport: tr, Jar: jar, Timeout: 55 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	callCtx := func(reqCtx context.Context, route string, payload any) ([]byte, error) {
		method := "GET"
		var body []byte
		if payload != nil {
			method = "POST"
			body, _ = json.Marshal(payload)
		}
		req, e := http.NewRequestWithContext(reqCtx, method, "http://127.0.0.1:"+port+route, bytes.NewReader(body))
		if e != nil {
			return nil, e
		}
		req.Header.Set("Content-Type", "application/json")
		resp, e := c.Do(req)
		if e != nil {
			return nil, e
		}
		defer resp.Body.Close()
		data, e := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		if e != nil {
			return nil, e
		}
		if resp.StatusCode != 200 {
			return nil, fmt.Errorf("HTTP %d %s", resp.StatusCode, route)
		}
		if strings.HasPrefix(route, "/api/") {
			var j map[string]any
			if json.Unmarshal(data, &j) != nil || fmt.Sprint(j["ok"]) != "1" {
				return nil, fmt.Errorf("接口未就绪 %s", route)
			}
		}
		return data, nil
	}
	get := func(route string, payload any) ([]byte, error) {
		return callCtx(ctx, route, payload)
	}
	if _, e = get("/api/login", map[string]any{"username": cfg["SSH_USER"], "password": d.password, "remember": false}); e != nil {
		return e
	}
	defer func() {
		logoutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = callCtx(logoutCtx, "/api/logout", map[string]string{})
	}()
	web := filepath.Join(root, "u30air-webui", "web")
	count := 0
	if restored != nil {
		// The checkout may contain a different release. Verify the running
		// panel's core assets against its own embedded, pre-checked bytes.
		for _, route := range []string{"/index.html", "/app.js", "/app.css"} {
			data, e := get(route, nil)
			if e != nil || len(data) == 0 || !bytes.Contains(restored, data) {
				return fmt.Errorf("回退后的网页资源不匹配 %s", route)
			}
			count++
		}
	} else {
		err := filepath.WalkDir(web, func(name string, f fs.DirEntry, e error) error {
			if e != nil || f.IsDir() {
				return e
			}
			local, e := os.ReadFile(name)
			if e != nil {
				return e
			}
			rel, e := filepath.Rel(web, name)
			if e != nil {
				return e
			}
			data, e := get("/"+filepath.ToSlash(rel), nil)
			if e != nil {
				return e
			}
			if !bytes.Equal(local, data) && !bytes.Equal(bytes.ReplaceAll(local, []byte("\r\n"), []byte("\n")), data) {
				return fmt.Errorf("静态文件不一致 %s 本地 %d 设备 %d", rel, len(local), len(data))
			}
			count++
			return nil
		})
		if err != nil {
			return err
		}
	}
	fmt.Printf("登录和 %d 个静态文件校验通过\n", count)
	for _, name := range strings.Fields("auth/status realtime_net battery cellular/ip cellular_qos overview logs/status bluetooth/status") {
		start := time.Now()
		data, e := get("/api/"+name, nil)
		if e != nil {
			return fmt.Errorf("%s %w", name, e)
		}
		var v map[string]any
		_ = json.Unmarshal(data, &v)
		if name == "cellular_qos" {
			info, _ := v["data"].(map[string]any)
			fmt.Println("射频数据", info["rsrp"] != nil, "运营商", info["operator"] != nil)
		}
		if name == "overview" {
			for _, key := range strings.Fields("cellular_qos battery_details thermal_details realtime tailscale active_sim_slot") {
				if v[key] == nil {
					return fmt.Errorf("首页缺少 %s", key)
				}
			}
		}
		if name == "battery" {
			detail, _ := v["data"].(map[string]any)
			fmt.Println("充电开关与寄存器一致", detail["control_verified"])
		}
		fmt.Println(name, len(data), time.Since(start).Round(time.Millisecond))
	}
	if live {
		for _, method := range strings.Fields("vowifi.status vowifi.messages sim.switch_status comm.push_get vpn.subs perf.get power.get lan.policies") {
			if _, e = get("/api/call", map[string]any{"method": method, "req": map[string]any{}}); e != nil {
				return fmt.Errorf("%s 失败 %w", method, e)
			}
			fmt.Println(method, "通过")
		}
	}
	return nil
}
func shadowIdentity(unit, bin, sum string) string {
	return "unit=" + shellQuote(unit) + "\nbin=" + shellQuote(bin) + "\nexpected=" + shellQuote(sum) + `
test "$(systemctl show -p Transient --value "$unit")" = yes
test "$(systemctl show -p ActiveState --value "$unit")" = active
pid=$(systemctl show -p MainPID --value "$unit")
case "$pid" in ''|0|*[!0-9]*) exit 1;; esac
test "/proc/$pid/exe" -ef "$bin"
sum=$(sha256sum "/proc/$pid/exe")
test "${sum%% *}" = "$expected"
listeners=$(ss -H -ltnp 'sport = :18081')
printf '%s\n' "$listeners" | awk -v pid="$pid" '
 NR == 1 && $1 == "LISTEN" && $4 == "127.0.0.1:18081" && NF == 6 &&
 $6 ~ /^users:[(][(]"[^"]+",pid=[0-9]+,fd=[0-9]+[)][)]$/ && index($6, ",pid=" pid ",") { ok=1 }
 END { exit !(NR == 1 && ok) }'
test "$(systemctl show -p MainPID --value "$unit")" = "$pid"
`
}

func (d *device) shadow(root string, files release) error {
	dir, e := d.stage()
	if e != nil {
		return e
	}
	unit := "u30air-shadow-" + filepath.Base(dir) + ".service"
	defer d.output("systemctl stop " + unit + " 2>/dev/null || :; rm -rf -- " + dir)
	payload, e := release{panelBin: files[panelBin]}.archive()
	if e != nil {
		return e
	}
	if e = d.upload(dir+"/archive", payload); e != nil {
		return fmt.Errorf("对照包传输失败 %w", e)
	}
	pid := "systemctl show -p MainPID --value mu300-vowifi.service"
	old, e := d.output(pid)
	if e != nil {
		return e
	}
	bin := dir + "/new" + panelBin
	_, e = d.output("cd " + dir + "; tar -xzf archive; " + bin + " install-check guard; systemd-run --unit=" + unit + " --collect --quiet -p RuntimeMaxSec=360 -p MemoryMax=128M " + bin + " -shadow -listen 127.0.0.1:18081")
	if e != nil {
		return fmt.Errorf("启动对照服务失败 %w", e)
	}
	if e = waitHTTPReady(d.client.DialContext, "18081", 6*time.Second); e != nil {
		return e
	}
	identity := shadowIdentity(unit, bin, digest(files[panelBin]))
	if e = d.checkWeb(context.Background(), root, "18081", false, nil, identity); e != nil {
		return e
	}
	current, e := d.output(pid)
	if e != nil || current != old {
		return errors.New("IMS 进程已改变")
	}
	mem, e := d.output("systemctl show " + unit + " -p MemoryCurrent -p MemoryPeak -p CPUUsageNSec")
	fmt.Println("IMS 进程未变化", mem)
	return e
}

func waitHTTPReady(dial func(context.Context, string, string) (net.Conn, error), port string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	tr := &http.Transport{DialContext: dial}
	defer tr.CloseIdleConnections()
	c := http.Client{
		Transport: tr,
		Timeout:   1500 * time.Millisecond,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	var lastErr error
	for {
		if ctx.Err() != nil {
			if lastErr == nil {
				lastErr = ctx.Err()
			}
			return fmt.Errorf("对照服务未在 %s 内就绪: %w", timeout, lastErr)
		}
		req, e := http.NewRequestWithContext(ctx, http.MethodGet, "http://127.0.0.1:"+port+"/api/ping", nil)
		if e != nil {
			return e
		}
		resp, e := c.Do(req)
		if e == nil {
			n, copyErr := io.Copy(io.Discard, io.LimitReader(resp.Body, 4097))
			closeErr := resp.Body.Close()
			switch {
			case resp.StatusCode != 200:
				lastErr = fmt.Errorf("HTTP %d /api/ping", resp.StatusCode)
			case copyErr != nil:
				lastErr = copyErr
			case n > 4096:
				lastErr = errors.New("HTTP /api/ping 响应过大")
			case closeErr != nil:
				lastErr = closeErr
			case ctx.Err() != nil:
				lastErr = ctx.Err()
			default:
				return nil
			}
		} else {
			lastErr = e
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("对照服务未在 %s 内就绪: %w", timeout, lastErr)
		case <-time.After(150 * time.Millisecond):
		}
	}
}
