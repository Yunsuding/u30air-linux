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
	pin := flag.String("pin", "", "首次连接时已核对的 SSH SHA256 指纹")
	personal := flag.String("restore", "", "仅 provision 导入已备份的 VPN 配置")
	flag.Parse()
	var err error
	projectRoot, err = filepath.Abs(*root)
	if err != nil {
		return err
	}
	command := flag.Arg(0)
	if command == "nv" {
		return nvCommand(flag.Args()[1:])
	}
	switch command {
	case "backup", "check", "status", "shadow", "verify", "deploy", "provision", "offline-check":
	default:
		return errors.New("用法 u30ctl [-root 目录] [-pin 指纹] [-restore 文件] check|status|backup|shadow|verify|deploy|provision|offline-check|nv")
	}
	if flag.NArg() != 1 || *personal != "" && command != "provision" && command != "offline-check" {
		return errors.New("参数不适用于该命令")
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
	d, e := connectDevice(projectRoot, *pin)
	if e != nil {
		return e
	}
	defer d.client.Close()
	out, e := d.output(deviceCheck)
	if e != nil {
		return fmt.Errorf("设备或权限检查失败 %w", e)
	}
	fmt.Println(out)
	if command == "check" || command == "status" {
		result, e := d.output("systemctl show u30air-webui mu300-vowifi -p Id -p ActiveState -p MainPID -p MemoryCurrent -p MemoryPeak -p CPUUsageNSec; df -h /; cat /run/mu300/sim-slot")
		fmt.Println(result)
		return e
	}
	if command == "backup" {
		return d.networkBackup(projectRoot)
	}
	if command == "verify" {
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
	return d.deploy(projectRoot, files, full)
}
func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
