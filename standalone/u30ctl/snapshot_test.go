package main

import (
	"archive/tar"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

var networkTestEntries = [][2]string{
	{"etc/mu300/vpn.conf", "config"},
	{"etc/mu300/vpn/profiles/cache/demo.yaml", "profile"},
	{"etc/mu300/vpn/.panel-refresh.lock", "lock"},
	{"etc/mu300/vpn/profiles/other.lock", "lock"},
	{"etc/mu300/vpn/.sub-remove-73/old.yaml", "removed"},
	{"etc/mu300/vpn/cache/mihomo/cache.db", "cache"},
	{"etc/mu300/vpn/profiles/.panel-61", "partial"},
	{"etc/mu300/vpn/.u30tmp-87", "partial"},
	{"etc/mu300/vpn/.u30.92", "partial"},
	{"etc/mu300/vpn/test.part", "partial"},
	{"etc/mu300/vpn/test.tmp", "partial"},
}

func TestNetworkBackupExport(t *testing.T) {
	bash := os.Getenv("TEST_POSIX_SHELL")
	if bash == "" {
		bash, _ = exec.LookPath("bash")
	}
	if bash == "" {
		t.Skip("no bash")
	}
	dir := t.TempDir()
	for _, entry := range networkTestEntries {
		provisionFixtureFile(t, filepath.Join(dir, entry[0]), []byte(entry[1]))
	}
	cmd := exec.Command(bash, "-c", "set -eu\n"+networkBackupScript())
	cmd.Dir = dir
	cmd.Stderr = os.Stderr
	raw, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	name := filepath.Join(dir, "network.tar.gz")
	provisionFixtureFile(t, name, raw)
	f, err := os.Open(name)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	// Inspect the raw tar so that import filtering cannot mask export errors.
	found := map[string]bool{}
	err = provisionReadTar(f, func(key string, h *tar.Header, _ io.Reader) error {
		if h.Typeflag != tar.TypeDir {
			found[key] = true
		}
		return nil
	})
	if err != nil || len(found) != 2 || !found[networkTestEntries[0][0]] || !found[networkTestEntries[1][0]] {
		t.Fatalf("unexpected archive contents %v, error %v", found, err)
	}
}

func TestNetworkBackupImport(t *testing.T) {
	name := filepath.Join(t.TempDir(), "network.tar.gz")
	for _, indexed := range []bool{false, true} {
		rows := append([][2]string(nil), networkTestEntries...)
		warning := "无法核对原包完整性"
		if indexed {
			warning = "已按归档内索引核对"
			var files []map[string]string
			for i, row := range rows {
				key := fmt.Sprintf("data/%d", i)
				files = append(files, map[string]string{"path": "/" + row[0], "file": key, "sha256": digest([]byte(row[1]))})
				rows[i][0] = key
			}
			meta, _ := json.Marshal(map[string]any{"schema": 1, "files": files})
			rows = append(rows, [2]string{"backup.json", string(meta)})
		}
		provisionFixtureFile(t, name, provisionTar(t, rows...))
		files := release{}
		var log string
		func() {
			r, w, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			defer r.Close()
			prev := os.Stderr
			os.Stderr = w
			defer func() { os.Stderr = prev }()
			err = provisionPersonal(name, files)
			w.Close()
			if err != nil {
				t.Fatal(err)
			}
			b, err := io.ReadAll(r)
			if err != nil {
				t.Fatal(err)
			}
			log = string(b)
		}()
		if !strings.Contains(log, warning) || len(files) != 2 || string(files["/etc/mu300/vpn.conf"]) != "config" || string(files["/etc/mu300/vpn/profiles/cache/demo.yaml"]) != "profile" {
			t.Fatalf("indexed=%t files=%v warning=%s", indexed, files, log)
		}
	}
	for _, row := range [][2]string{networkTestEntries[2], {"etc/mu300/vpn/not installable.yaml", "config"}} {
		provisionFixtureFile(t, name, provisionTar(t, row))
		if err := provisionPersonal(name, release{}); err == nil {
			t.Fatalf("accepted unusable backup %q", row[0])
		}
	}
}
