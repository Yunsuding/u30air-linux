package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"runtime/debug"
	"syscall"
)

const engineVersion = "0.3.0"

func imsGoDepVersion() string {
	bi, ok := debug.ReadBuildInfo()
	if !ok || bi == nil {
		return "unknown"
	}
	for _, dep := range bi.Deps {
		if dep.Path == "github.com/damonto/ims-go" {
			return dep.Version
		}
	}
	return "unknown"
}

func engineInfo() map[string]any {
	return map[string]any{
		"ok":             1,
		"engine":         "ims-go",
		"version":        engineVersion,
		"go_version":     runtime.Version(),
		"ims_go_version": imsGoDepVersion(),
		"license":        "GPL-3.0",
		"features":       []string{"vowifi_netstack", "sms", "ussi", "ts43", "voice_signal", "voice_record", "call_id", "browser_audio", "multi_standby"},
	}
}

func cmdVersion() int {
	raw, _ := json.Marshal(engineInfo())
	fmt.Println(string(raw))
	return 0
}

func cmdRun(args []string) int {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	var opts RunOptions
	fs.StringVar(&opts.ConfigPath, "config", "/etc/mu300/vowifi.json", "Path to vowifi.json")
	fs.StringVar(&opts.StatusPath, "status", "/run/mu300/vowifi-status.json", "Path to vowifi-status.json")
	fs.StringVar(&opts.MessagesPath, "messages", "/etc/mu300/vowifi-messages.json", "Path to vowifi-messages.json")
	fs.StringVar(&opts.EventsPath, "events", "/run/mu300/vowifi-events.jsonl", "Path to vowifi-events.jsonl")
	fs.StringVar(&opts.SockPath, "sock", "/run/mu300/vowifi-ctl.sock", "Path to control unix socket")
	fs.StringVar(&opts.PIDPath, "pid", "/run/mu300/vowifi.pid", "Path to daemon PID file")
	fs.StringVar(&opts.CarrierDir, "carrier-dir", envOr("MU300_IMS_GO_CARRIER_DIR", "/etc/mu300/ims-go"), "Directory with optional ims.json and wfc.json")
	fs.StringVar(&opts.CarrierName, "carrier-name", "", "Resolved carrier display name")
	fs.StringVar(&opts.EPDGHost, "epdg-host", "", "Resolved ePDG host override")
	fs.StringVar(&opts.IMSDomain, "ims-domain", "", "Resolved IMS home domain override")
	fs.StringVar(&opts.APN, "apn", "", "Resolved IMS APN override")
	fs.StringVar(&opts.SIPTransport, "sip-transport", "", "Resolved SIP transport override")
	fs.IntVar(&opts.EPDGPort, "epdg-port", 0, "Resolved ePDG port override")
	fs.IntVar(&opts.RegExpires, "reg-expires", 0, "Resolved SIP registration expiration override")
	fs.IntVar(&opts.NATKeepalive, "nat-keepalive", 0, "Resolved NAT keepalive seconds override")
	fs.StringVar(&opts.SMSC, "smsc", "", "Resolved SMSC number override")
	fs.StringVar(&opts.IMEI, "imei", "", "Explicit IMEI override")
	_ = fs.Parse(args)

	mgr, err := newDaemonManager(opts)
	if err != nil {
		fmt.Fprintf(os.Stderr, "mu300-ims-go init failed: %v\n", err)
		return 1
	}

	// The service has a 96 MiB cgroup ceiling. Leave room for stacks,
	// packet queues and temporary recordings. Respect lower user limits.
	if mgr.group != nil && debug.SetMemoryLimit(-1) > 64<<20 {
		debug.SetMemoryLimit(64 << 20)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := mgr.Run(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "mu300-ims-go stopped with error: %v\n", err)
		return 1
	}
	return 0
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "Usage: mu300-ims-go <version|inspect|run> [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "version":
		os.Exit(cmdVersion())
	case "inspect":
		os.Exit(cmdInspect())
	case "run":
		os.Exit(cmdRun(os.Args[2:]))
	default:
		fmt.Fprintf(os.Stderr, "Unknown subcommand: %s\n", os.Args[1])
		os.Exit(2)
	}
}
