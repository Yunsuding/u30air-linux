package main

import (
	"encoding/json"
	"errors"
	"maps"
	"os"
	"slices"
	"strings"
)

const euJournalPath = "/etc/mu300/webui-euicc-download.json"

// Allowlist only. No activation data, raw identifiers, operator responses or logs.
// The journal is updated under the existing write/deployment lock, never per APDU.
type euJournal struct {
	ID                      string
	Slot, Started, Finished int
	Phase, Chip, Profiles   string
	Count                   int
	APDUs                   int `json:",omitempty"`
	Warning                 bool
	Previous                []string
}

func euReadJournal() (euJournal, error) {
	var j euJournal
	b, err := os.ReadFile(pathFor(euJournalPath))
	if errors.Is(err, os.ErrNotExist) {
		return j, nil
	}
	if err != nil || json.Unmarshal(b, &j) != nil || !euOperationID.MatchString(j.ID) ||
		(j.Slot != 1 && j.Slot != 2) || j.Started <= 0 || len(j.Previous) > 63 ||
		!slices.Contains([]string{"starting", "submitting", "done", "failed", "checked", "unconfirmed"}, j.Phase) {
		return euJournal{}, errors.New("写卡记录无法读取，已保留原件，请核对设备")
	}
	for _, id := range j.Previous {
		if !euOperationID.MatchString(id) {
			return euJournal{}, errors.New("写卡历史编号无效")
		}
	}
	return j, nil
}

func euSaveJournal(j euJournal) error {
	return saveDurableJSON(euJournalPath, j)
}

// Caller holds the deployment lock and euState. An interrupted write blocks
// even a new operation ID until the operator explicitly checks the result.
func euReserveJournal(id string, slot, started int) M {
	last, err := euReadJournal()
	if err != nil {
		return euRejectDownload(err.Error())
	}
	if id == last.ID || slices.Contains(last.Previous, id) {
		return euUnknown("该任务已受理，请按原编号查询，勿重复写卡")
	}
	if last.Phase == "submitting" || last.Phase == "unconfirmed" {
		euRestoreLocked(last)
		r := euRejectDownload("上次写卡结果仍待核实，请先核对号码与回执")
		r["pending_slot"] = last.Slot
		return r
	}
	if last.ID != "" {
		last.Previous = append(last.Previous, last.ID)
	}
	j := euJournal{ID: id, Slot: slot, Started: started, Phase: "starting",
		Previous: last.Previous[max(0, len(last.Previous)-63):]}
	if euSaveJournal(j) != nil {
		return euRejectDownload("无法记录写卡任务，未提交激活码")
	}
	euRememberJournalLocked(j)
	return nil
}

// Use the same ID window on acceptance and recovery, without a second FIFO.
func euRememberJournalLocked(j euJournal) {
	euState.accepted = make(map[string]bool, len(j.Previous)+1)
	for _, previous := range j.Previous {
		euState.accepted[previous] = true
	}
	euState.accepted[j.ID] = true
}

func euBeforeSubmit(id, eid string, before map[string]euProfile) bool {
	j, err := euReadJournal()
	if err != nil || j.ID != id || j.Phase != "starting" {
		return false
	}
	j.Phase, j.Chip, j.Count = "submitting", commDigest(id+eid), len(before)
	j.Profiles = commDigest(id + strings.Join(slices.Sorted(maps.Keys(before)), ","))
	return euSaveJournal(j) == nil
}

func euFinishJournal(id string, job M) bool {
	j, err := euReadJournal()
	if err != nil || j.ID != id {
		return false
	}
	j.APDUs = num(job["apdu_count"], 0)
	j.Phase, j.Finished, j.Warning = str(job["phase"]), num(job["finished_at"], 0), str(job["warning"]) != ""
	return euSaveJournal(j) == nil
}

func euRecoverDownload() {
	j, err := euReadJournal()
	if err != nil || j.ID == "" {
		return
	}
	euState.Lock()
	defer euState.Unlock()
	euRestoreLocked(j)
}

func euRestoreLocked(j euJournal) {
	euRememberJournalLocked(j)
	job := M{"running": false, "recovered": true, "slot": j.Slot, "operation_id": j.ID,
		"phase": j.Phase, "started_at": j.Started, "finished_at": j.Finished, "logs": []string{}}
	if j.APDUs > 0 {
		job["apdu_count"] = j.APDUs
	}
	switch j.Phase {
	case "done":
		job["ok"], job["msg"] = 1, "上次写卡已完成，请查看当前号码及回执"
		if j.Warning {
			job["warning"] = "后续操作需人工核对"
		}
	case "failed", "starting":
		job["phase"], job["ok"], job["error"] = "failed", 0, "上次写卡未完成，请核对卡片"
		if j.Phase == "starting" {
			job["error"] = "上次任务在提交激活码前中断"
		}
	case "checked":
		job["msg"] = "已人工核对上次写卡结果"
	default:
		job["phase"], job["needs_confirmation"] = "unconfirmed", true
		job["msg"] = "上次写卡结果待核实，请刷新号码与回执，勿重复提交激活码"
	}
	euState.job = job
}

// Compare only an explicit fresh read. A new profile alone cannot prove that
// this operation succeeded, and must never trigger a download or activation.
func euCheckRecovered(slot int, view M) {
	if !truth(view["ok"]) || !truth(view["profiles_ok"]) {
		return
	}
	euState.Lock()
	defer euState.Unlock()
	job := euState.job
	if !truth(job["needs_confirmation"]) || job["slot"] != slot {
		return
	}
	j, err := euReadJournal()
	if err != nil || j.ID == "" || j.ID != job["operation_id"] || j.Chip == "" {
		return
	}
	var ids []string
	for _, p := range arr(view["profiles"]) {
		ids = append(ids, str(obj(p)["iccid"]))
	}
	slices.Sort(ids)
	msg := "当前芯片与写卡前不符"
	if j.Chip == commDigest(j.ID+str(obj(view["chip"])["eid"])) {
		switch {
		case commDigest(j.ID+strings.Join(ids, ",")) == j.Profiles:
			msg = "当前芯片的号码列表未变化"
		case len(ids) > j.Count:
			msg = "当前芯片的号码数量已增加"
		default:
			msg = "当前芯片的号码列表已变化"
		}
	}
	job["msg"] = msg + "，请人工核对号码和回执，勿重复写卡"
	job["compared"] = true
}

func euAcknowledge(id string, slot int) M {
	euState.Lock()
	defer euState.Unlock()
	job := euState.job
	if !euOperationID.MatchString(id) || job["operation_id"] != id || job["slot"] != slot ||
		truth(job["running"]) || !truth(job["needs_confirmation"]) {
		return failure("请先刷新并核对原写卡任务")
	}
	release, err := euBeginWrite()
	if err != nil {
		return failure(err.Error())
	}
	defer release()
	checked := maps.Clone(job)
	checked["phase"], checked["needs_confirmation"], checked["msg"] = "checked", false, "已人工核对上次写卡结果"
	if !euFinishJournal(id, checked) {
		return failure("无法保存核对结果，请重新查询")
	}
	euState.job = checked
	return M{"ok": 1}
}
