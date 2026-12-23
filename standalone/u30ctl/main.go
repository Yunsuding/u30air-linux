package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

var projectRoot string

func run() error {
	root := flag.String("root", ".", "仓库根目录")
	keepIMS := flag.Bool("keep-ims", false, "若升级或回退需要重启 IMS 则在停止面板前中止")
	confirm := flag.Bool("confirm-reprovision", false, "确认在已安装设备上重新执行 provision，覆盖底座并停用旧服务")
	pin := flag.String("pin", "", "首次连接时已核对的 SSH SHA256 指纹")
	personal := flag.String("restore", "", "网络配置备份或部署原件，取决于子命令")
	flag.Parse()
	var err error
	projectRoot, err = filepath.Abs(*root)
	if err != nil {
		return err
	}
	command := flag.Arg(0)
	if *confirm && command != "provision" {
		return errors.New("-confirm-reprovision 仅适用于 provision")
	}
	if *keepIMS && command != "deploy" && command != "rollback" {
		return errors.New("-keep-ims 仅适用于 deploy 或 rollback")
	}
	if command == "nv" {
		return nvCommand(flag.Args()[1:])
	}
	expectedArgs := 1
	switch command {
	case "deploy-status":
		expectedArgs = 2
		if !deployID.MatchString(flag.Arg(1)) {
			return errors.New("用法 u30ctl deploy-status 八位任务号")
		}
	case "snapshot", "rollback-check", "rollback", "backup", "check", "status", "shadow", "verify", "deploy", "provision", "offline-check", "version":
	default:
		return errors.New("用法 u30ctl [-root 目录] [-pin 指纹] [-restore 文件] check|status|backup|snapshot|rollback-check|rollback|shadow|verify|deploy|deploy-status 任务号|provision|offline-check|version|nv")
	}
	restore := command == "rollback" || command == "rollback-check"
	if flag.NArg() != expectedArgs || *personal != "" && !restore && command != "provision" && command != "offline-check" {
		return errors.New("参数不适用于该命令")
	}
	if command == "version" {
		fmt.Printf("u30ctl v%s\n", ctlVersion)
		return nil
	}
	if command == "offline-check" {
		files, e := loadRelease(projectRoot, true, true, true, *personal)
		if e != nil {
			return e
		}
		data, e := files.archive()
		if e != nil {
			return e
		}
		fmt.Println("离线包已校验", len(files), "项", len(data), "字节")
		return nil
	}
	var originals release
	if restore {
		if *personal == "" {
			return errors.New("请用 -restore 明确指定可信的 previous.tar.gz 部署原件")
		}
		originals, err = rollbackRelease(projectRoot, *personal)
		if err != nil {
			return err
		}
		fmt.Printf("已核对 %d 个文件，目标面板 SHA256 %s\n", len(originals), digest(originals[panelBin]))
		if originals[imsBin] == nil {
			fmt.Println("仅回退面板及配套文件，保留设备现有 IMS")
		} else {
			fmt.Println("包含 IMS，目标程序 SHA256", digest(originals[imsBin]))
		}
		if command == "rollback-check" {
			return nil
		}
	}
	d, e := connectDevice(projectRoot, *pin)
	if e != nil {
		return e
	}
	defer d.client.Close()
	if command == "deploy-status" {
		return d.deployStatus(flag.Arg(1))
	}
	out, e := d.output(deviceCheck)
	if e != nil {
		return fmt.Errorf("设备或权限检查失败 %w", e)
	}
	fmt.Println(out)
	if command == "check" || command == "status" {
		result, e := d.output("systemctl show u30air-webui mu300-vowifi -p Id -p ActiveState -p MainPID -p MemoryCurrent -p MemoryPeak -p CPUUsageNSec; df -h /; if test -f /run/mu300/sim-slot; then cat /run/mu300/sim-slot; else echo '卡槽状态未就绪'; fi")
		fmt.Println(result)
		return e
	}
	if command == "snapshot" {
		return d.snapshot(projectRoot)
	}
	if command == "rollback" {
		return d.deploy(projectRoot, originals, false, true, *keepIMS, false)
	}
	if command == "backup" {
		return d.networkBackup(projectRoot)
	}
	if command == "verify" {
		files, err := loadRelease(projectRoot, false, false, false, "")
		if err != nil {
			return err
		}
		if files, err = d.addAtdUnits(projectRoot, files); err != nil {
			return err
		}
		if err := d.verifyRuntime(files); err != nil {
			return err
		}
		return d.verifyWeb(projectRoot, "8080", true)
	}
	full := command == "provision"
	state, e := d.output("test ! -x /mnt/mu300-disk/extra/vpn-mihomo/bin/mihomo || echo vpn; test ! -f /etc/mu300/power.conf || echo power; :")
	if e != nil {
		return e
	}
	files, e := loadRelease(projectRoot, full, !strings.Contains(state, "vpn"), !strings.Contains(state, "power"), *personal)
	if e != nil {
		return e
	}
	if command == "shadow" {
		return d.shadow(projectRoot, files)
	}
	return d.deploy(projectRoot, files, full, false, *keepIMS, *confirm)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
