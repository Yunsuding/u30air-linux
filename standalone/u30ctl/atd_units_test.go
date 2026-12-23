package main

import (
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestSelectAtdUnits(t *testing.T) {
	paths := atdUnitPaths()
	line := func(sum, p string) string { return sum + "  " + p }
	probe := func(sums ...string) string {
		var out []string
		for i, sum := range sums {
			out = append(out, line(sum, paths[i]))
		}
		return strings.Join(out, "\n")
	}
	for version := range 3 {
		got, skipped, err := selectAtdUnits(probe(atdUnits[paths[0]][version], atdUnits[paths[1]][version], atdUnits[paths[2]][version], atdUnits[paths[3]][version]))
		if err != nil || len(skipped) != 0 || len(got) != 4 {
			t.Fatal(version, got, skipped, err)
		}
	}
	// One of another unit, an edited one and an unused one are left alone.
	got, skipped, err := selectAtdUnits(probe(atdUnits[paths[1]][0], atdUnits[paths[1]][2], digest([]byte("edited")), "unused"))
	if err != nil || len(skipped) != 3 || len(got) != 1 || !got[paths[1]] {
		t.Fatal(got, skipped, err)
	}
	for _, bad := range []string{"", probe("unused", "unused", "unused"), probe("unused", "unused", "unused", "unused") + "\n" + line("unused", paths[0]),
		probe("unused", "unused", "unused") + "\n" + line("unused", panelUnit), "sudo: noise"} {
		if _, _, err := selectAtdUnits(bad); err == nil {
			t.Fatalf("accepted probe %q", bad)
		}
	}
}

func TestAtdUnitProbe(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no shell")
	}
	for _, scenario := range []string{"used", "masked-by-kernel", "query-fails"} {
		dir, paths := t.TempDir(), atdUnitPaths()
		provisionFixtureFile(t, filepath.Join(dir, paths[0][1:]), []byte("unit"))
		if err := os.MkdirAll(filepath.Join(dir, paths[1][1:]), 0700); err != nil {
			t.Fatal(err)
		}
		// Windows may refuse to make these. They are then absent, with the same result.
		for target, link := range map[string]string{"/dev/null": paths[2], filepath.Base(paths[0]): paths[3]} {
			if err := os.Symlink(target, filepath.Join(dir, link[1:])); err != nil && runtime.GOOS != "windows" {
				t.Fatal(err)
			}
		}
		script := strings.ReplaceAll(atdUnitProbe(), " /etc/", " ./etc/")
		if strings.Contains(script, " /etc/") {
			t.Fatal("untranslated path")
		}
		pre := `systemctl(){ if test "$scenario" = query-fails; then return 1; elif test "$scenario" = used; then echo "./etc/systemd/system/$5"; else echo "/run/systemd/generator.early/$5"; fi; }` + "\nset -eu\n"
		cmd := exec.Command(sh, "-c", pre+script)
		cmd.Dir, cmd.Env = dir, append(os.Environ(), "scenario="+scenario)
		raw, err := cmd.CombinedOutput()
		if scenario == "query-fails" {
			if err == nil {
				t.Fatalf("a failed query passed as unused %s", raw)
			}
			continue
		}
		if err != nil {
			t.Fatalf("%v %s", err, raw)
		}
		out := strings.ReplaceAll(strings.ReplaceAll(string(raw), "*", " "), "./etc/", "/etc/")
		unused := 4
		if scenario == "used" {
			unused = 3
		}
		if _, _, err := selectAtdUnits(out); err != nil || strings.Count(out, "unused ") != unused || strings.Contains(out, digest([]byte("unit"))+" ") != (scenario == "used") {
			t.Fatalf("%s %v %s", scenario, err, out)
		}
	}
}

func TestRollbackAtdUnits(t *testing.T) {
	const root = "../.."
	base, err := loadRelease(root, false, false, false, "")
	if err != nil {
		t.Fatal(err)
	}
	units, err := loadAtdUnits(root)
	if err != nil {
		t.Fatal(err)
	}
	name := filepath.Join(t.TempDir(), "previous.tar.gz")
	check := func(files release, paths string) (release, error) {
		entries := [][2]string{{"paths", paths}, {"missing", ""}}
		for p, b := range files {
			entries = append(entries, [2]string{p[1:], string(b)})
		}
		raw := provisionTar(t, entries...)
		provisionFixtureFile(t, name, raw)
		provisionFixtureFile(t, name+".sha256", []byte(digest(raw)+"\n"))
		return rollbackRelease(root, name)
	}
	all := maps.Clone(base)
	maps.Copy(all, units)
	// The version a device ran before: with every unit, with some, with none.
	older := maps.Clone(all)
	unit := atdUnitPaths()[0]
	for _, p := range atdUnitPaths() {
		text := string(units[p])
		from, to := strings.Index(text, "# the modem driver"), strings.Index(text, "After=mu300-vendor")
		note := ""
		if !strings.Contains(p, "atd4") && !strings.Contains(p, "atd5") {
			note = "# the SIPC tty only exists once the vendor modem stack is up; mu300-atd waits in-script\n"
		}
		older[p] = []byte(text[:from] + note + text[to:])
		if digest(older[p]) != atdUnits[p][1] {
			t.Fatalf("%s is not the previous release", p)
		}
	}
	some := maps.Clone(all)
	delete(some, atdUnitPaths()[2])
	delete(some, atdUnitPaths()[3])
	for label, files := range map[string]release{"none": base, "all": all, "older": older, "some": some} {
		got, err := check(files, updatePaths(files))
		if err != nil || len(got) != len(files) || string(got[unit]) != string(files[unit]) {
			t.Fatalf("%s: %d of %d %v", label, len(got), len(files), err)
		}
	}
	edited := maps.Clone(all)
	edited[unit] = append([]byte("# edited\n"), units[unit]...)
	if _, err := check(edited, updatePaths(edited)); err == nil {
		t.Fatal("edited unit accepted")
	}
	swapped := maps.Clone(all)
	swapped[unit] = units[atdUnitPaths()[1]]
	if _, err := check(swapped, updatePaths(swapped)); err == nil {
		t.Fatal("content of another unit accepted")
	}
	if _, err := check(all, updatePaths(base)); err == nil {
		t.Fatal("unlisted unit accepted")
	}
	if _, err := check(base, updatePaths(all)); err == nil {
		t.Fatal("listed but missing unit accepted")
	}
}

func TestKeepAtdUnits(t *testing.T) {
	paths := atdUnitPaths()
	archive := release{panelBin: []byte("panel"), paths[0]: []byte("old"), paths[1]: []byte("old")}
	known := map[string]bool{paths[0]: true, paths[3]: true}
	got := keepAtdUnits(archive, known)
	if len(got) != 2 || string(got[paths[0]]) != "old" || len(archive) != 3 {
		t.Fatal("a rollback must restore its own copy, and not over an edited unit", got)
	}
	if atdUnitsUnchanged(got, known) != nil || atdUnitsUnchanged(archive, known) == nil {
		t.Fatal("a unit edited during the preparation must stop the deployment")
	}
	if hasAtdUnits(release{panelBin: nil, paths[0]: nil}) || !hasAtdUnits(got) {
		t.Fatal("wrong unit detection")
	}
}

func TestVerifyAtdUnitLoaded(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no shell")
	}
	p := atdUnitPaths()[0]
	script := runtimeScript(release{panelBin: []byte("x"), p: []byte("unit")})
	call := "check_unit mu300-atd.service " + p + "\n"
	if strings.Count(script, call) != 1 || strings.Contains(runtimeScript(release{panelBin: []byte("x")}), "\ncheck_unit ") {
		t.Fatal(script)
	}
	body := script[strings.Index(script, "check_unit(){"):strings.Index(script, "check_process(){")]
	for state, ok := range map[string]bool{"loaded " + p + " no": true, "loaded " + p + " yes": false, "masked /dev/null no": false, "loaded /run/other no": false} {
		pre := "systemctl(){ case $3 in LoadState) echo ${s%% *};; FragmentPath) t=${s#* }; echo ${t% *};; *) echo ${s##* };; esac; }\nset -eu\n"
		cmd := exec.Command(sh, "-c", pre+body+call)
		cmd.Env = append(os.Environ(), "s="+state, "MSYS_NO_PATHCONV=1", "MSYS2_ENV_CONV_EXCL=*")
		if out, err := cmd.CombinedOutput(); (err == nil) != ok {
			t.Fatalf("%s %v %s", state, err, out)
		}
	}
}
