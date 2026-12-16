package main

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Only the short state and provision checks survive cleanup of /tmp. A
// per-job file avoids confusing a later deploy with a disconnected one.
const stateWriter = `
write_state(){
 local state=${deploy_state:-job-state}
 {
  echo "$1"
  if test "$1" = success && test -f deferred; then cat running deferred; fi
 } > "$state.tmp" && mv -f "$state.tmp" "$state"
}
`

func launchTransaction(dir, id, mode, reuseIMS string) string {
	return `set -eu
cd ` + dir + `
export deploy_state=/run/u30ctl-` + id + `/state
` + stateWriter + `
write_state installing
if /bin/bash ./apply.sh ` + dir + " " + mode + " " + reuseIMS + `; then
 write_state success
elif test "$?" = 6 || test -f rollback-error; then
 write_state incomplete
elif test -f space-low; then
 write_state space-low
elif test -f ims-restart-required; then
 write_state ims-protected
elif test -f esim-busy; then
 write_state blocked
elif test -f rollback-done; then
 write_state rolled-back
else
 write_state failed
fi
sleep 90
rm -rf -- ` + dir
}

// Read a single atomic snapshot. Convert the deadline to seconds remaining
// using the same device clock as apply.sh, independent of the host clock.
func readDeployState(id string) string {
	return `state=/run/u30ctl-` + id + `/state
if ! test -f "$state"; then echo unknown; exit 0; fi
result=$(cat "$state")
case "$result" in
 "ready "*)
  read -r up _ < /proc/uptime
  echo ready
  echo $(( ${result#ready } - ${up%%.*} ));;
 *) printf '%s\n' "$result";;
esac`
}

func writeDecision(dir, id, marker string) string {
	return `read -r phase deadline < /run/u30ctl-` + id + `/state
read -r up _ < /proc/uptime
if test "$phase" = ready && test "${up%%.*}" -lt "$deadline"; then touch ` + dir + "/" + marker + `; fi`
}

func verifyBefore(start, outer time.Time, remaining string, verify func(context.Context) error) error {
	seconds, err := strconv.Atoi(remaining)
	if err != nil || seconds > 210 {
		return errors.New("设备验收时限无效")
	}
	if seconds <= 0 {
		return context.DeadlineExceeded
	}
	// Charge the entire round trip to the budget. Leave room for the
	// decision over SSH and one second for truncating /proc/uptime.
	end := start.Add(time.Duration(seconds) * time.Second)
	if outer.Before(end) {
		end = outer
	}
	end = end.Add(-31 * time.Second)
	if time.Until(end) <= 0 {
		return context.DeadlineExceeded
	}
	ctx, cancel := context.WithDeadline(context.Background(), end)
	defer cancel()
	// Restore includes an SSH digest check which may block independently of
	// HTTP request cancellation. Only this caller can send the decision.
	done := make(chan error, 1)
	go func() { done <- verify(ctx) }()
	select {
	case err := <-done:
		if time.Until(end) <= 0 {
			return context.DeadlineExceeded
		}
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

var deployID = regexp.MustCompile(`^[A-Za-z0-9]{8}$`)
var errTargetSpace = errors.New("目标分区空间不足，未停止面板，请检查可用空间")
var errRollbackIncomplete = errors.New("回滚未完全确认 (incomplete)，请手工核对本机原件、面板 /api/ping、运行程序摘要与 IMS 注册，确认空闲后再恢复")

func (d *device) deployStatus(id string) error {
	result, err := d.output(readDeployState(id))
	if err != nil {
		return err
	}
	state, report, _ := strings.Cut(result, "\n")
	switch state {
	case "installing":
		fmt.Println("正在安装")
	case "ready":
		fmt.Println("设备等待验收，剩余秒数", report)
	case "confirming":
		fmt.Println("已收到确认，设备正在复查服务")
	case "rolling-back":
		fmt.Println("设备正在回滚")
	case "success":
		fmt.Println("部署成功", report)
	case "ims-protected":
		return errIMSProtected
	case "blocked":
		return errors.New("设备忙，本次未停止面板")
	case "rolled-back":
		return errors.New("验收未通过，已执行回滚，请核对服务")
	case "incomplete":
		return errRollbackIncomplete
	case "space-low":
		return errTargetSpace
	case "failed":
		return errors.New("部署失败，请核对服务和备份")
	default:
		return errors.New("未查到任务，请核对任务号和设备重启情况")
	}
	return nil
}
