package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRollbackReleaseAndPairing(t *testing.T) {
	const root = "../.."
	files, err := loadRelease(root, false, false, false, "")
	if err != nil {
		t.Fatal(err)
	}
	name := filepath.Join(t.TempDir(), "previous.tar.gz")
	makeArchive := func(extra ...[2]string) {
		entries := [][2]string{{"paths", updatePaths(files)}, {"missing", ""}}
		for p, b := range files {
			entries = append(entries, [2]string{p[1:], string(b)})
		}
		raw := provisionTar(t, append(entries, extra...)...)
		provisionFixtureFile(t, name, raw)
		provisionFixtureFile(t, name+".sha256", []byte(digest(raw)+"\n"))
	}
	makeArchive()
	got, err := rollbackRelease(root, name)
	if err != nil || len(got) != len(files) {
		t.Fatal(err)
	}
	for _, path := range []string{"index.html", "app.js", "app.css"} {
		raw, e := os.ReadFile(filepath.Join(root, "u30air-webui", "web", path))
		if e != nil || !bytes.Contains(got[panelBin], bytes.ReplaceAll(raw, []byte("\r\n"), []byte("\n"))) {
			t.Fatalf("missing embedded file %s", path)
		}
	}
	sample := "/opt/mu300/bin/mobile-data"
	files[sample] = append([]byte("# changed\n"), files[sample]...)
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("modified modem script accepted")
	}
	delete(files, sample)
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("incomplete standby set accepted")
	}
	for key := range priorStandby {
		delete(files, key)
	}
	makeArchive()
	if _, err = rollbackRelease(root, name); err != nil {
		t.Fatalf("legacy rollback rejected: %v", err)
	}
	// Verify audited standby sets reject mixed versions and keep valid 64-hex digests.
	for name, set := range map[string]map[string]string{"prevStandby": prevStandby, "deferredStandby": deferredStandby, "ebdcStandby": ebdcStandby, "preAtdWaitStandby": preAtdWaitStandby, "atdWaitStandby": atdWaitStandby, "preColdCheckStandby": preColdCheckStandby} {
		if len(set) != len(priorStandby) {
			t.Fatalf("%s key count mismatch", name)
		}
		for k, h := range set {
			if _, ok := priorStandby[k]; !ok {
				t.Fatalf("%s unexpected key %s", name, k)
			}
			if digest(got[k]) != h && len(h) != 64 {
				t.Fatalf("invalid %s digest for %s", name, k)
			}
		}
	}
	if auditedStandbySet(release{}) {
		t.Fatal("empty release accepted as audited standby set")
	}
	mixed := release{}
	for k := range prevStandby {
		mixed[k] = got[k]
	}
	mixed[sample] = append([]byte("# tampered\n"), got[sample]...)
	if auditedStandbySet(mixed) {
		t.Fatal("tampered prevStandby release accepted as audited standby set")
	}
	partial := release{}
	for k := range prevStandby {
		if k != sample {
			partial[k] = got[k]
		}
	}
	if auditedStandbySet(partial) {
		t.Fatal("incomplete prevStandby release accepted as audited standby set")
	}
	for k := range prevStandby {
		files[k] = append([]byte("# unapproved\n"), got[k]...)
	}
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("unapproved full standby set accepted by rollbackRelease")
	}
	for key := range priorStandby {
		files[key] = got[key]
	}
	delete(files, imsUnit)
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("partial IMS accepted")
	}
	delete(files, imsBin)
	makeArchive()
	if _, err = rollbackRelease(root, name); err != nil {
		t.Fatal(err)
	}
	files[sample] = append([]byte("# changed\n"), got[sample]...)
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("modified dialler accepted in update without IMS")
	}
	files[sample] = got[sample]
	makeArchive()
	if err = os.Remove(name + ".sha256"); err != nil {
		t.Fatal(err)
	}
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("missing checksum accepted")
	}
	provisionFixtureFile(t, name+".sha256", []byte(digest([]byte("changed"))))
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("wrong checksum accepted")
	}
	for _, row := range [][2]string{{"../unexpected", "x"}, {"opt/mu300/bin/u30air-panel", "dup"}, {"etc/mu300/vpn.conf", "forbidden"}, {"paths", "x"}} {
		makeArchive(row)
		if _, err = rollbackRelease(root, name); err == nil {
			t.Fatalf("accepted %q", row[0])
		}
	}
	files[panelUnit] = []byte("incompatible service")
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("incompatible unit accepted")
	}
	files[panelUnit] = got[panelUnit]
	files[panelBin] = got[imsBin]
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("different Go program accepted")
	}
	files[panelBin] = got[panelBin][:64]
	makeArchive()
	if _, err = rollbackRelease(root, name); err == nil {
		t.Fatal("truncated Go program accepted")
	}
}

func TestNetworkBackupChecksum(t *testing.T) {
	name := filepath.Join(t.TempDir(), "config.tar.gz")
	raw := provisionTar(t, [2]string{"etc/mu300/vpn.conf", "ENABLE=0"})
	provisionFixtureFile(t, name, raw)
	for _, tc := range []struct {
		sidecar string
		ok      bool
	}{{digest(raw) + "\n", true}, {digest([]byte("other")), false}, {"", false}} {
		provisionFixtureFile(t, name+".sha256", []byte(tc.sidecar))
		files := release{}
		if err := provisionPersonal(name, files); (err == nil) != tc.ok || !tc.ok && len(files) != 0 {
			t.Fatalf("bad verification result %v", err)
		}
	}
}

func TestRuntimeSetDigestBindsPathsAndContents(t *testing.T) {
	a, b := []byte("first"), []byte("second")
	files := release{"/z": b, "/a": a}
	want := digest([]byte(digest(a) + "  /a\n" + digest(b) + "  /z\n"))
	if got := runtimeSetDigest(files); got != want {
		t.Fatalf("unstable release fingerprint %s", got)
	}
	for _, invalid := range []release{
		{"/z": a, "/a": b},
		{"/z": b},
		{"/z": b, "/b": a},
		{"/z": b, "/a": a, "/x": b},
	} {
		if runtimeSetDigest(invalid) == want {
			t.Fatal("snapshot member change not detected")
		}
	}
}

func TestDeferredStandbyAndPriorPanelUnitRollback(t *testing.T) {
	const root = "../.."
	const legacy128MUnit = "[Unit]\nDescription=U30Air Linux Modern Lightweight WebUI Daemon\nAfter=network.target network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nUser=root\nWorkingDirectory=/opt/u30air-webui\nExecStart=/opt/mu300/bin/u30air-panel\nEnvironment=GOMEMLIMIT=48MiB\nRestart=always\nRestartSec=5\nMemoryHigh=64M\nMemoryMax=128M\nStandardOutput=journal\nStandardError=journal\n\n[Install]\nWantedBy=multi-user.target\n"
	if digest([]byte(legacy128MUnit)) != priorPanelUnit {
		t.Fatalf("legacy128MUnit fixture digest mismatch: %s", digest([]byte(legacy128MUnit)))
	}
	// Build a temporary release tree simulating bumped MemoryMax and updated standby scripts.
	tempRoot := t.TempDir()
	copyTree := func(src, dst string) []byte {
		raw, e := os.ReadFile(src)
		if e != nil {
			t.Fatal(e)
		}
		if e := os.MkdirAll(filepath.Dir(dst), 0755); e != nil {
			t.Fatal(e)
		}
		if e := os.WriteFile(dst, raw, 0644); e != nil {
			t.Fatal(e)
		}
		return raw
	}
	sums := map[string]string{}
	for dest, rel := range map[string]string{
		panelBin: "standalone/go-runtime/u30air-panel",
		vpnTimer: "standalone/go-runtime/u30air-merge.conf",
		imsBin:   "standalone/device-runtime/opt-mu300/bin/mu300-ims-go",
		imsUnit:  "standalone/device-runtime/systemd/mu300-vowifi.service",
	} {
		raw := copyTree(filepath.Join(root, rel), filepath.Join(tempRoot, rel))
		sums[dest] = digest(raw)
	}
	newUnit := []byte(strings.Replace(legacy128MUnit, "MemoryMax=128M", "MemoryMax=256M", 1))
	if err := os.WriteFile(filepath.Join(tempRoot, "standalone/go-runtime/u30air-webui.service"), newUnit, 0644); err != nil {
		t.Fatal(err)
	}
	sums[panelUnit] = digest(newUnit)
	for k := range priorStandby {
		rel := filepath.Join("standalone/device-runtime/opt-mu300/bin", filepath.Base(k))
		raw := copyTree(filepath.Join(root, rel), filepath.Join(tempRoot, rel))
		sums[k] = digest(raw)
	}
	sumsPath := filepath.Join(tempRoot, "standalone/go-runtime/checksums.json")
	updatedSums, err := json.Marshal(sums)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sumsPath, updatedSums, 0644); err != nil {
		t.Fatal(err)
	}

	got, err := loadRelease(tempRoot, false, false, false, "")
	if err != nil {
		t.Fatal(err)
	}
	archiveFiles := release{}
	for k, v := range got {
		archiveFiles[k] = v
	}
	archiveFiles[panelUnit] = []byte(legacy128MUnit)
	name := filepath.Join(t.TempDir(), "previous.tar.gz")
	pack := func(f release) {
		entries := [][2]string{{"paths", updatePaths(f)}, {"missing", ""}}
		for p, b := range f {
			entries = append(entries, [2]string{p[1:], string(b)})
		}
		raw := provisionTar(t, entries...)
		provisionFixtureFile(t, name, raw)
		provisionFixtureFile(t, name+".sha256", []byte(digest(raw)+"\n"))
	}
	pack(archiveFiles)
	restored, err := rollbackRelease(tempRoot, name)
	if err != nil {
		t.Fatalf("expected rollback with priorPanelUnit to pass, got: %v", err)
	}
	if digest(restored[panelUnit]) != priorPanelUnit {
		t.Fatalf("unexpected restored panelUnit digest: %s", digest(restored[panelUnit]))
	}
	// Mixing a standby script with an unapproved modification must still fail.
	bad := release{}
	for k, v := range archiveFiles {
		bad[k] = v
	}
	bad["/opt/mu300/bin/mu300-ussd"] = append(bytes.Clone(got["/opt/mu300/bin/mu300-ussd"]), []byte("# mixed\n")...)
	pack(bad)
	if _, err := rollbackRelease(tempRoot, name); err == nil {
		t.Fatal("mixed deferred standby archive should be rejected")
	}
	// Unapproved panelUnit (neither newUnit nor priorPanelUnit) must still fail.
	badUnit := release{}
	for k, v := range archiveFiles {
		badUnit[k] = v
	}
	badUnit[panelUnit] = []byte(strings.Replace(legacy128MUnit, "MemoryMax=128M", "MemoryMax=999M", 1))
	pack(badUnit)
	if _, err := rollbackRelease(tempRoot, name); err == nil {
		t.Fatal("unapproved panelUnit should be rejected")
	}
}
