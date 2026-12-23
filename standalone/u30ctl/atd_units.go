package main

import (
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// The AT channel units and every version of them this project has shipped, the
// current one first. A unit is replaced or restored only if its content is
// listed here. One the owner has edited, masked or never installed is left
// alone: it must not block a panel update either.
var atdUnits = map[string][]string{
	sysdir + "mu300-atd.service": {
		"021063f7f83a4b394294a9ae7b8e6e370699986edf02ccfbc6f99f22957f20f8",
		"0b72888f1f4b37b8f3ac81fdd80f1d64b0fd80866e5eba9e432dbeee84646710",
		"5064c8182f02d42790a0d282733d3377062f05cd317bc2ada00fb8f7265d9162",
	},
	sysdir + "mu300-atd2.service": {
		"76867714972965aa21282539edfc55fd94b3eecc0d391325fbb3509b692f7207",
		"ce6c089fc539f8a17ddb9e1636d7f31655e4f880a6352d8e2442b26e28232e18",
		"42a3af73a5aeb8d6214d54eda3b2fe6ca2a2548e7196e84b1bcae7d49f5156a9",
	},
	sysdir + "mu300-atd4.service": {
		"9fffd39ada08b359147aa01ff89381d1d4a4df920795bc55132c9d146e3603e5",
		"3f8ccd1dfa6e2109654bafe418477abdd5c46bd6c47a8cf821059a7a2546f541",
		"3f0735eb0865f9880b97dff0ed507e921f531200b0d7aedccd24577250a9b18b",
	},
	sysdir + "mu300-atd5.service": {
		"674f15a990a1015520937574f28b80a1d378b8fc63f668786140a2866e325331",
		"510b7e4f3897ba8258853e2361805d564c4bf4f5e19eb69dd9adf202dd2fa915",
		"0ea987ab96d63fdce09f869953c237d4f9008e4644954070d9c9579178aacf82",
	},
}

func atdUnitPaths() []string { return slices.Sorted(maps.Keys(atdUnits)) }

func loadAtdUnits(root string) (release, error) {
	files := release{}
	for p, sums := range atdUnits {
		b, err := os.ReadFile(filepath.Join(root, "standalone", "device-runtime", "systemd", filepath.Base(p)))
		if err != nil {
			return nil, err
		}
		if digest(b) != sums[0] {
			return nil, fmt.Errorf("%s 与锁定版本不一致", p)
		}
		files[p] = b
	}
	return files, nil
}

// systemd has to use the file itself: a mask on the kernel command line, for
// one, leaves it in place and unused. A failed query ends the probe (set -e).
func atdUnitProbe() string {
	return "for f in " + strings.Join(atdUnitPaths(), " ") + `; do
 used=
 if test -f "$f" && test ! -L "$f"; then used=$(systemctl show -p FragmentPath --value "${f##*/}"); fi
 if test "$used" = "$f"; then sha256sum "$f"; else echo "unused $f"; fi
done`
}

// selectAtdUnits returns the units that may be replaced, those whose installed
// version is a known one, and describes the others.
func selectAtdUnits(probe string) (map[string]bool, []string, error) {
	installed := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(probe), "\n") {
		sum, p, ok := strings.Cut(strings.TrimSpace(line), " ")
		p = strings.TrimSpace(p)
		if !ok || atdUnits[p] == nil || installed[p] != "" {
			return nil, nil, errors.New("无法确认设备上的 AT 服务文件")
		}
		installed[p] = sum
	}
	known, skipped := map[string]bool{}, []string{}
	for _, p := range atdUnitPaths() {
		switch sum := installed[p]; {
		case sum == "":
			return nil, nil, errors.New("无法确认设备上的 AT 服务文件")
		case sum == "unused":
			skipped = append(skipped, "设备未使用独立的 "+p+"（不存在、已屏蔽或另有定义），保留原样")
		case !slices.Contains(atdUnits[p], sum):
			skipped = append(skipped, p+" 不是已知版本，保留原样，请自行核对启动条件")
		default:
			known[p] = true
		}
	}
	return known, skipped, nil
}

func (d *device) replaceableAtdUnits() (map[string]bool, []string, error) {
	out, err := d.output(atdUnitProbe())
	if err != nil {
		return nil, nil, fmt.Errorf("读取 AT 服务文件失败 %w", err)
	}
	return selectAtdUnits(out)
}

func hasAtdUnits(files release) bool {
	return slices.ContainsFunc(atdUnitPaths(), func(p string) bool { return files[p] != nil })
}

// addAtdUnits returns files with the current version of every unit that may be
// replaced on the device.
func (d *device) addAtdUnits(root string, files release) (release, error) {
	units, err := loadAtdUnits(root)
	if err != nil {
		return nil, err
	}
	known, skipped, err := d.replaceableAtdUnits()
	if err != nil {
		return nil, err
	}
	for _, s := range skipped {
		fmt.Println(s)
	}
	maps.Copy(units, files)
	return keepAtdUnits(units, known), nil
}

// keepAtdUnits drops the units that may not be replaced. A rollback restores
// its own copies, but never over an edited unit.
func keepAtdUnits(files release, known map[string]bool) release {
	files = maps.Clone(files)
	for p := range atdUnits {
		if !known[p] {
			delete(files, p)
		}
	}
	return files
}

// atdUnitsUnchanged rejects a unit that was edited while the files were being
// uploaded and backed up. The transaction itself compares the device with that
// backup under the lock, so a later edit is found there.
func atdUnitsUnchanged(files release, known map[string]bool) error {
	for p := range atdUnits {
		if files[p] != nil && !known[p] {
			return fmt.Errorf("%s 在准备期间被修改，未部署，请重新运行", p)
		}
	}
	return nil
}
