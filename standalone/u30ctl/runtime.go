package main

import (
	"errors"
	"fmt"
	"path"
	"sort"
	"strings"
)

// Compare the on-disk files with the pinned release (or a validated backup)
// and also check the running executables. A PID transition is inconclusive.
func runtimeScript(files release) string {
	var b strings.Builder
	b.WriteString(`check_file(){
  test -f "$1" && test ! -L "$1" || { echo "missing $1"; exit 1; }
  if test "$3" = executable; then test -x "$1" || { echo "not executable $1"; exit 1; }; fi
  sum=$(sha256sum "$1")
  test "$2" = "${sum%% *}" || { echo "SHA256 $1"; exit 1; }
}
check_unit(){
  test "$(systemctl show -p LoadState --value "$1")" = loaded &&
  test "$(systemctl show -p FragmentPath --value "$1")" = "$2" &&
  test "$(systemctl show -p NeedDaemonReload --value "$1")" = no || { echo "$1 定义未加载"; exit 1; }
}
check_process(){
  state=$(systemctl show -p ActiveState --value "$1")
  if test "$1" = mu300-vowifi.service && test "$state" = inactive; then
   echo "IMS 未启动，仅核验磁盘文件"
   return
  fi
  test "$state" = active || { echo "$1 not active"; exit 1; }
  pid=$(systemctl show -p MainPID --value "$1")
  case "$pid" in ''|0|*[!0-9]*) echo "$1 PID"; exit 1;; esac
  sum=$(sha256sum "/proc/$pid/exe")
  test "$2" = "${sum%% *}" || { echo "SHA256 $1 PID=$pid"; exit 1; }
  test "$(systemctl show -p MainPID --value "$1")" = "$pid" && systemctl is-active --quiet "$1" || { echo "$1 PID changed"; exit 1; }
  echo "$1 PID=$pid SHA256=$2"
}
`)
	paths := make([]string, 0, len(files))
	for p := range files {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	for _, p := range paths {
		kind := "data"
		if strings.Contains(p, "/bin/") {
			kind = "executable"
		}
		fmt.Fprintf(&b, "check_file %s %s %s\n", shellQuote(p), digest(files[p]), kind)
	}
	fmt.Fprintf(&b, "check_process u30air-webui.service %s\n", digest(files[panelBin]))
	if data, ok := files[imsBin]; ok {
		fmt.Fprintf(&b, "check_process mu300-vowifi.service %s\n", digest(data))
	}
	if digest(files[imsUnit]) == readyUplinkUnit {
		b.WriteString(`test "$(systemctl show -p LoadState --value u30air-uplink-ready.service)" = loaded || { echo '缺少启动联网服务'; exit 1; }
test "$(systemctl show -p NeedDaemonReload --value mu300-vowifi.service)" = no || { echo 'IMS 服务定义未加载'; exit 1; }
`)
	}
	for _, p := range atdUnitPaths() {
		if files[p] != nil {
			fmt.Fprintf(&b, "check_unit %s %s\n", path.Base(p), p)
		}
	}
	return b.String()
}
func (d *device) verifyRuntime(files release) error {
	if len(files[panelBin]) == 0 {
		return errors.New("缺少面板程序")
	}
	out, err := d.output(runtimeScript(files))
	if err != nil {
		return fmt.Errorf("磁盘或运行版本未通过校验 %s %w", out, err)
	}
	if files[imsBin] == nil {
		fmt.Println("本回退包未包含 IMS，未验证其版本")
	}
	fmt.Printf("已核对 %d 个运行时文件\n%s\n", len(files), out)
	return nil
}
