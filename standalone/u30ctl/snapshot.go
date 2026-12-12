package main

import (
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"
)

// The command streams only the files accepted by provisionPersonal. Never
// export authentication identities, session state, or communication history.
func (d *device) networkBackup(root string) error {
	dir := filepath.Join(root, "device-backups", "network")
	if e := os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(dir, ".network-*.part")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	name := filepath.Join(dir, time.Now().Format("20060102-150405.000")+".tar.gz")
	h := sha256.New()
	cmd := `cd /
set --
for p in etc/mu300/vpn etc/mu300/vpn.conf etc/mu300/client_policies.json etc/mu300/dhcp-hosts.conf; do
 if [ -e "$p" ]; then set -- "$@" "$p"; fi
done
test "$#" -gt 0
tar -czf - -- "$@"`
	err := d.run(cmd, nil, io.MultiWriter(f, h), 10*time.Minute)
	if e = f.Close(); err != nil {
		return err
	}
	if e != nil {
		return e
	}
	files := map[string][]byte{}
	if e = provisionPersonal(f.Name(), files); e != nil {
		return e
	}
	if e = os.Rename(f.Name(), name); e != nil {
		return e
	}
	if e = os.WriteFile(name+".sha256", []byte(fmt.Sprintf("%x\n", h.Sum(nil))), 0600); e != nil {
		return e
	}
	fmt.Printf("已验证 %d 个配置文件，保存在 %s\n", len(files), name)
	return nil
}
