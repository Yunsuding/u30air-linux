package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

func provisionFixtureFile(t *testing.T, path string, data []byte) {
	t.Helper()
	if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(path, data, 0600); e != nil {
		t.Fatal(e)
	}
}
func provisionTar(t *testing.T, entries ...[2]string) []byte {
	t.Helper()
	var b bytes.Buffer
	gz, e := gzip.NewWriterLevel(&b, gzip.BestSpeed)
	if e != nil {
		t.Fatal(e)
	}
	w := tar.NewWriter(gz)
	for _, item := range entries {
		if e := w.WriteHeader(&tar.Header{Name: item[0], Mode: 0600, Size: int64(len(item[1]))}); e != nil {
			t.Fatal(e)
		}
		if _, e := w.Write([]byte(item[1])); e != nil {
			t.Fatal(e)
		}
	}
	if e := w.Close(); e != nil {
		t.Fatal(e)
	}
	if e := gz.Close(); e != nil {
		t.Fatal(e)
	}
	return b.Bytes()
}
func provisionFixture(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	provisionFixtureFile(t, filepath.Join(root, "standalone/device-runtime/extra-vpn/bin/mu300-vpn"), []byte("#!/bin/sh\r\ncurrent\r\n"))
	return root
}
func TestProvisionBundleVerifiedBeforeOverlay(t *testing.T) {
	root := provisionFixture(t)
	if result, e := provisionExtras(root, false, ""); e != nil || len(result) != 1 {
		t.Fatal(e, len(result))
	}
	if result, e := provisionExtras(root, true, ""); e == nil || result != nil {
		t.Fatal("missing manifest accepted")
	}
	write := func(raw []byte) {
		manifest := fmt.Sprintf("{\"bundles\":[{\"name\":%q,\"sha256\":\"%x\",\"size_bytes\":%d}]}", provisionVPNBundle, sha256.Sum256(raw), len(raw))
		provisionFixtureFile(t, filepath.Join(root, "standalone/bundle-manifest.json"), []byte(manifest))
		provisionFixtureFile(t, filepath.Join(root, "device-backups/offline-bundles", provisionVPNBundle), raw)
	}
	engine := [2]string{"vpn-mihomo/bin/mihomo", "\x7fELF\r\n\x00"}
	raw := provisionTar(t, engine, [2]string{"./vpn/bin/mu300-vpn", "old"}, [2]string{".vpn.sha256", "old digest"})
	write(raw)
	result, e := provisionExtras(root, true, "")
	if e != nil || len(result) != 3 || string(result[provisionExtrasDir+engine[0]]) != engine[1] || string(result[provisionExtrasDir+"vpn/bin/mu300-vpn"]) != "#!/bin/sh\ncurrent\n" {
		t.Fatal(e, result)
	}
	raw[8] ^= 1
	provisionFixtureFile(t, filepath.Join(root, "device-backups/offline-bundles", provisionVPNBundle), raw)
	if data, e := provisionExtras(root, true, ""); e == nil || data != nil {
		t.Fatal("changed package accepted")
	}
	for _, entries := range [][][2]string{{engine, engine}, {engine, {"vpn/../bad", "bad"}}, {engine, {"other/invalid", "bad"}}, {{"vpn/only", "missing engine"}}} {
		write(provisionTar(t, entries...))
		if data, e := provisionExtras(root, true, ""); e == nil || data != nil {
			t.Fatal("invalid bundle accepted")
		}
	}
}
func TestProvisionFiltersDeviceStateAndIndexedSnapshots(t *testing.T) {
	root := provisionFixture(t)
	archive := filepath.Join(root, "backup.tar.gz")
	const dest = "/etc/mu300/vpn/active"
	write := func(entries ...[2]string) { provisionFixtureFile(t, archive, provisionTar(t, entries...)) }
	write([2]string{"." + dest, "demo"}, [2]string{"etc/ssh/ssh_host_key", "ignored"}, [2]string{"var/lib/tailscale/state", "ignored"}, [2]string{"etc/mu300/vpn.conf", "ENABLE=0"}, [2]string{"opt/u30air-webui/.sessions.json", "ignored"})
	result, e := provisionExtras(root, false, archive)
	if e != nil || len(result) != 3 || string(result[dest]) != "demo" || string(result["/etc/mu300/vpn.conf"]) != "ENABLE=0" {
		t.Fatal(e, result)
	}
	meta, _ := json.Marshal(map[string]any{"schema": 1, "files": []any{
		map[string]string{"path": dest, "file": "data/1", "sha256": fmt.Sprintf("%x", sha256.Sum256([]byte("demo")))},
		map[string]string{"path": "/etc/mu300/vowifi-messages.json", "file": "data/2", "sha256": "skipped"},
	}})
	index := [2]string{"backup.json", string(meta)}
	write([2]string{"data/1", "demo"}, [2]string{"data/2", "private"}, [2]string{"etc/mu300/vpn.conf", "unindexed"}, index)
	result, e = provisionExtras(root, false, archive)
	if e != nil || len(result) != 2 || string(result[dest]) != "demo" {
		t.Fatal(e, result)
	}
	for _, bad := range [][][2]string{
		{index, {"data/1", "tampered"}}, {index}, {index, {"data/1", "demo"}, {"data/1", "duplicate"}},
		{{"etc/mu300/vpn/../../ssh/key", "x"}}, {{dest, "a"}, {"." + dest, "b"}}, {{"etc/ssh/config", "unrelated"}},
		{{"backup.json", "{}"}, {dest, "raw"}},
	} {
		write(bad...)
		if result, e := provisionExtras(root, false, archive); e == nil || result != nil {
			t.Fatal("invalid backup accepted")
		}
	}
}
func TestProvisionMigratesLegacyClientPolicies(t *testing.T) {
	root := provisionFixture(t)
	archive := filepath.Join(root, "backup.tar.gz")
	const old = "/opt/u30air-webui/client_policies.json"
	const current = "/etc/mu300/client_policies.json"
	for _, indexed := range []bool{false, true} {
		for _, both := range []bool{false, true} {
			want := "legacy"
			rows := [][2]string{{old, want}}
			if both {
				want = "current"
				rows = append(rows, [2]string{current, want})
			}
			if indexed {
				var files []map[string]string
				for i, row := range rows {
					key := fmt.Sprintf("data/%d", i)
					files = append(files, map[string]string{"path": row[0], "file": key, "sha256": fmt.Sprintf("%x", sha256.Sum256([]byte(row[1])))})
					rows[i][0] = key
				}
				meta, _ := json.Marshal(map[string]any{"schema": 1, "files": files})
				rows = append(rows, [2]string{"backup.json", string(meta)})
			}
			provisionFixtureFile(t, archive, provisionTar(t, rows...))
			result, err := provisionExtras(root, false, archive)
			if err != nil || result[old] != nil || string(result[current]) != want {
				t.Fatalf("indexed=%t both=%t: %v %v", indexed, both, err, result)
			}
		}
	}
}

func TestProvisionLocalReleaseIfPresent(t *testing.T) {
	root := filepath.Join("..", "..")
	if _, err := os.Stat(filepath.Join(root, "device-backups/offline-bundles", provisionVPNBundle)); os.IsNotExist(err) {
		// Exercise the checked-in overlay even on hosts without the optional bundle.
		files, err := provisionExtras(root, false, "")
		if err != nil || len(files[provisionExtrasDir+"vpn/hooks/link"]) == 0 {
			t.Fatal("invalid local VPN overlay", err)
		}
		if _, err := provisionExtras(root, true, ""); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("expected missing local VPN bundle", err)
		}
		return
	}
	files, e := provisionExtras(root, true, "")
	if e != nil {
		t.Fatal(e)
	}
	raw := files[provisionExtrasDir+"vpn-mihomo/bin/mihomo"]
	if !bytes.HasPrefix(raw, []byte("\x7fELF")) || len(files[provisionExtrasDir+"vpn/hooks/link"]) == 0 {
		t.Fatal("unexpected package contents")
	}
}
