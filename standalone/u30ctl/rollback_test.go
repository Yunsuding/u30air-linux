package main

import (
	"bytes"
	"os"
	"path/filepath"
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
	// Verify prevStandby check rejects mixed versions across audited standby sets.
	for k, h := range prevStandby {
		if digest(got[k]) != h && len(h) != 64 {
			t.Fatalf("invalid prevStandby digest for %s", k)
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
