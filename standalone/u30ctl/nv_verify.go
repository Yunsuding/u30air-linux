package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

const nvGPTSize = 34 * 512

var nvPartitionRE = regexp.MustCompile(`^mmcblk0p([1-9][0-9]*)$`)

type nvSpan struct {
	index          int
	start, sectors uint64
}

func nvLayout(text string) (map[string]nvSpan, error) {
	parts := map[string]nvSpan{}
	for _, line := range strings.Split(text, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 {
			continue
		}
		if len(f) != 3 || !nvPartitionRE.MatchString(f[0]) {
			return nil, errors.New("分区表行格式无效")
		}
		index, e := strconv.Atoi(strings.TrimPrefix(f[0], "mmcblk0p"))
		start, e1 := strconv.ParseUint(f[1], 10, 55)
		size, e2 := strconv.ParseUint(f[2], 10, 54)
		if e != nil || e1 != nil || e2 != nil || size == 0 || parts[f[0]].index != 0 {
			return nil, errors.New("分区号、起始扇区或长度无效")
		}
		parts[f[0]] = nvSpan{index, start, size}
	}
	if len(parts) == 0 {
		return nil, errors.New("缺少分区表")
	}
	return parts, nil
}

func nvSizes(layout, names string) (map[string]int64, error) {
	parts, err := nvLayout(layout)
	if err != nil {
		return nil, err
	}
	sizes := map[string]int64{}
	recognized := map[string]bool{}
	for _, name := range append(nvRequired(), nvStockImages...) {
		recognized[name] = true
	}
	seen := map[string]bool{}
	for _, line := range strings.Split(names, "\n") {
		f := strings.Fields(line)
		if len(f) < 3 || f[len(f)-2] != "->" {
			continue
		}
		name, device := f[len(f)-3], filepath.Base(f[len(f)-1])
		if !recognized[name] {
			continue
		}
		span, ok := parts[device]
		if !ok || seen[device] || sizes[name] != 0 {
			return nil, fmt.Errorf("分区 %s 缺失映射或名称冲突", name)
		}
		seen[device] = true
		sizes[name] = int64(span.sectors) * 512
	}
	for _, name := range nvRequired() {
		if sizes[name] <= 0 {
			return nil, fmt.Errorf("缺少必需分区映射 %s，禁止继续安装", name)
		}
	}
	return sizes, nil
}

func nvCheckGPT(b []byte, layout string) error {
	if len(b) != nvGPTSize || string(b[512:520]) != "EFI PART" {
		return errors.New("GPT 头文件大小或签名无效")
	}
	le := binary.LittleEndian
	header := b[512:1024]
	n := le.Uint32(header[12:])
	if n < 92 || n > 512 || le.Uint64(header[24:]) != 1 {
		return errors.New("不是有效的主 GPT 头")
	}
	tmp := append([]byte(nil), header[:n]...)
	clear(tmp[16:20])
	if crc32.ChecksumIEEE(tmp) != le.Uint32(header[16:]) {
		return errors.New("GPT 头 CRC32 不符")
	}
	start := le.Uint64(header[72:])
	count, stride := le.Uint32(header[80:]), le.Uint32(header[84:])
	length := uint64(count) * uint64(stride)
	if start < 2 || start >= 34 || stride < 128 || length == 0 || length > (34-start)*512 {
		return errors.New("GPT 分区条目不完整")
	}
	table := b[start*512 : start*512+length]
	if crc32.ChecksumIEEE(table) != le.Uint32(header[88:]) {
		return errors.New("GPT 分区条目 CRC32 不符")
	}
	entries, err := nvLayout(layout)
	if err != nil {
		return err
	}
	for _, span := range entries {
		if uint64(span.index) > uint64(count) {
			return errors.New("系统分区表超出 GPT 记录范围")
		}
		p := table[(span.index-1)*int(stride):]
		if le.Uint64(p[32:]) != span.start || le.Uint64(p[40:]) != span.start+span.sectors-1 {
			return fmt.Errorf("分区 mmcblk0p%d 的 GPT 与系统布局不一致", span.index)
		}
	}
	return nil
}

func nvFile(path string, limit int64) (*os.File, os.FileInfo, error) {
	info, e := os.Lstat(path)
	if e != nil {
		return nil, nil, e
	}
	if !info.Mode().IsRegular() || info.Size() <= 0 || (limit > 0 && info.Size() > limit) {
		return nil, nil, fmt.Errorf("%s 文件缺失、长度不符或不是常规文件", filepath.Base(path))
	}
	f, e := os.Open(path)
	if e != nil {
		return nil, nil, e
	}
	current, e := f.Stat()
	if e != nil || !os.SameFile(info, current) {
		f.Close()
		return nil, nil, errors.New("校验期间文件已变更")
	}
	return f, info, nil
}
func nvSmall(path string) ([]byte, error) {
	f, _, e := nvFile(path, 2<<20)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, 2<<20))
}
func nvHash(path string, size int64) (string, error) {
	f, st, e := nvFile(path, size)
	if e != nil {
		return "", e
	}
	defer f.Close()
	if size > 0 && st.Size() != size {
		return "", fmt.Errorf("%s 的镜像长度与分区或清单不符", filepath.Base(path))
	}
	h := sha256.New()
	if n, e := io.Copy(h, f); e != nil || n != st.Size() {
		return "", errors.New("无法完整读取待校验文件")
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
func nvVerify(dir, serial string) (map[string]string, error) {
	data, e := nvSmall(filepath.Join(dir, "sha256sums.txt"))
	if e != nil {
		return nil, e
	}
	return nvValidate(dir, serial, string(data))
}
func nvValidate(dir, serial, sums string) (map[string]string, error) {
	layout, e := nvSmall(filepath.Join(dir, "gpt-layout.txt"))
	if e != nil {
		return nil, e
	}
	names, e := nvSmall(filepath.Join(dir, "by-name.txt"))
	if e != nil {
		return nil, e
	}
	sizes, e := nvSizes(string(layout), string(names))
	if e != nil {
		return nil, e
	}
	gpt, e := nvSmall(filepath.Join(dir, "gpt-header.bin"))
	if e != nil {
		return nil, e
	}
	if e = nvCheckGPT(gpt, string(layout)); e != nil {
		return nil, e
	}
	allowed := map[string]int64{"gpt-header.bin": nvGPTSize, "by-name.txt": 0, "gpt-layout.txt": 0, "nv-device.json": 0}
	for part, size := range sizes {
		allowed[part+".img"] = size
	}
	hashes := map[string]string{}
	for _, line := range strings.Split(sums, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 {
			continue
		}
		if len(f) != 2 || !nvDigest.MatchString(f[0]) {
			return nil, errors.New("备份校验清单格式有误")
		}
		name := strings.TrimPrefix(f[1], "*")
		size, ok := allowed[name]
		if !ok || hashes[name] != "" {
			return nil, errors.New("清单中存在重复分区或未允许的路径")
		}
		have, e := nvHash(filepath.Join(dir, name), size)
		if e != nil {
			return nil, e
		}
		if have != strings.ToLower(f[0]) {
			return nil, fmt.Errorf("备份文件 %s 哈希不符", name)
		}
		hashes[name] = have
	}
	for _, name := range nvRequired() {
		if hashes[name+".img"] == "" {
			return nil, fmt.Errorf("必需镜像 %s 未校验", name)
		}
	}
	if hashes["gpt-header.bin"] == "" {
		return nil, errors.New("清单缺少 GPT 校验值")
	}
	entries, e := os.ReadDir(dir)
	if e != nil {
		return nil, e
	}
	for _, ent := range entries {
		if (strings.EqualFold(filepath.Ext(ent.Name()), ".img") || ent.Name() == "nv-device.json") && hashes[ent.Name()] == "" {
			return nil, errors.New("目录混入未校验的分区镜像或设备元数据")
		}
	}
	// Python backups have no identity file. Permit their offline checks, but
	// never claim to have matched an explicit serial without a verified binding.
	if hashes["nv-device.json"] != "" {
		raw, e := nvSmall(filepath.Join(dir, "nv-device.json"))
		if e != nil {
			return nil, e
		}
		var id nvIdentity
		if json.Unmarshal(raw, &id) != nil || id.Version != 1 || !nvSerial.MatchString(id.Serial) || !nvU30.MatchString(id.Model) ||
			hashes["gpt-layout.txt"] == "" || hashes["by-name.txt"] == "" {
			return nil, errors.New("设备身份或分区布局元数据不完整")
		}
		if serial != "" && id.Serial != serial {
			return nil, errors.New("备份与指定的设备序列号不匹配")
		}
	} else if serial != "" {
		return nil, errors.New("旧备份没有序列号，可省略 --serial 仅检查文件完整性")
	}
	return hashes, nil
}
