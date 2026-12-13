package main

import "testing"

// Same first six and last four digits as euTestA, distinct full identity.
const simOtherMaskOwner = "8901234999999993456"

func TestSIMIdentityConflictPreservesFullNumbers(t *testing.T) {
	simSandbox(t)
	mask := simMaskICCID(euTestA)
	if mask != simMaskICCID(simOtherMaskOwner) {
		t.Fatal("fixture requires a mask collision")
	}
	commFixture(t, "/proc/240", "")
	commFixture(t, voState, M{"pid": 240, "state": "registered", "registered": true, "slot": 2, "iccid_masked": mask, "msisdn": "+12025550103"})
	commFixture(t, simCardsFile, M{"cards": M{
		euTestA:           M{"phone": "+12025550101", "phone_source": "ims", "nickname": "A"},
		simOtherMaskOwner: M{"phone": "+12025550102", "phone_source": "ims", "nickname": "B"},
	}})
	commFixture(t, voConf, M{"card_policies": M{euTestA: M{"label": "A"}, simOtherMaskOwner: M{"label": "B"}}})
	before := readText(simCardsFile)
	labels, phones := simContacts(voLive(), true)
	if phones[euTestA] != "+12025550101" || phones[simOtherMaskOwner] != "+12025550102" || readText(simCardsFile) != before {
		t.Fatal("ambiguous IMS number replaced a card's saved number")
	}
	for _, key := range []string{mask, simSuffix(euTestA)} {
		if voPhone(phones, key) != "" || labels[key] != "" {
			t.Fatal("ambiguous alias inherited a label or phone")
		}
	}
	view := euEnrich(M{"profiles": []M{{"iccid": euTestA, "iccid_masked": mask}}})
	profile := obj(arr(view["profiles"])[0])
	if profile["iccid_ambiguous"] != true || profile["phone"] != "+12025550101" {
		t.Fatal("a single-slot view concealed a known mask collision")
	}
	commFixture(t, voMessages, []M{{"slot": 2, "iccid_masked": mask, "peer": "test"}})
	page := voInboxAPI("inbox", M{"include_cellular": false})
	rows := commListOf(page["items"])
	if len(rows) != 1 || rows[0]["card_phone"] != "" || rows[0]["card_label"] != "SIM 2" {
		t.Fatal("inbox attributed a message to an ambiguous policy")
	}
}

func TestSIMIdentityEmptyCardStillConflicts(t *testing.T) {
	for _, origin := range []string{"card", "slot", "profile", "policy", "reminder"} {
		t.Run(origin, func(t *testing.T) {
			simSandbox(t)
			cards := M{euTestA: M{"phone": "+12025550101", "nickname": "A"}}
			switch origin {
			case "card":
				cards[simOtherMaskOwner] = M{}
			case "slot":
				commFixture(t, simSlotFile, M{"1": M{"iccid": simOtherMaskOwner}})
			case "profile":
				euCachePut(2, M{"ok": 1, "profiles": []M{{"iccid": simOtherMaskOwner}}})
			case "policy":
				commFixture(t, voConf, M{"card_policies": M{simOtherMaskOwner: M{}}})
			case "reminder":
				commFixture(t, voKeepPath, M{"cards": M{simOtherMaskOwner: M{}}})
			}
			commFixture(t, simCardsFile, M{"cards": cards})
			labels, phones := simContacts(M{"state": "registered", "registered": true, "iccid_masked": simMaskICCID(euTestA), "msisdn": "+12025550102"}, false)
			for _, key := range []string{simOtherMaskOwner, simMaskICCID(euTestA), simSuffix(euTestA)} {
				if voPhone(phones, key) != "" || labels[key] != "" {
					t.Fatal("empty record inherited another card's number or label")
				}
			}
			if phones[euTestA] != "+12025550101" || labels[euTestA] != "A" {
				t.Fatal("lost exact identity")
			}
		})
	}
}

func TestSIMIdentityNoSuffixFallbackWhenMaskIsKnown(t *testing.T) {
	simSandbox(t)
	const other = "8911110000000003456"
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"phone": "+12025550101", "nickname": "A"}}})
	labels, phones := simContacts(nil, false)
	if phones[simSuffix(euTestA)] != "+12025550101" || labels[simSuffix(euTestA)] != "A" {
		t.Fatal("lost unique legacy suffix lookup")
	}
	raw := M{"slot": 2, "iccid_masked": simMaskICCID(other)}
	if r := voNormalize(raw, labels, phones); r["card_label"] != "SIM 2" || r["card_phone"] != "" {
		t.Fatal("different prefix matched the same suffix")
	}
	labels, phones = simContacts(M{"registered": true, "iccid_masked": simMaskICCID(other), "msisdn": "+12025550102"}, false)
	if labels[simSuffix(other)] != "" || phones[simSuffix(other)] != "" || phones[simMaskICCID(other)] != "+12025550102" {
		t.Fatal("uncached live mask inherited another card's suffix")
	}
	commFixture(t, simSlotFile, M{"1": M{"iccid": other}})
	labels, phones = simContacts(nil, false)
	if labels[simSuffix(other)] != "" || phones[simSuffix(other)] != "" || phones[simMaskICCID(euTestA)] != "+12025550101" {
		t.Fatal("suffix ambiguity affected exact masks")
	}
}

func TestSIMIdentityRequiresLiveRegistration(t *testing.T) {
	simSandbox(t)
	commFixture(t, simSlotFile, M{"1": M{"iccid": euTestA}})
	st := M{"pid": 240, "state": "registered", "registered": true, "iccid_masked": simMaskICCID(euTestA), "msisdn": "+12025550101"}
	commFixture(t, voState, st)
	if simCardPhones()[euTestA] != "" {
		t.Fatal("dead process supplied identity")
	}
	commFixture(t, "/proc/240", "")
	st["registered"] = false
	commFixture(t, voState, st)
	if simCardPhones()[euTestA] != "" {
		t.Fatal("unregistered process supplied identity")
	}
	st["registered"], st["state"] = true, "backoff_wait"
	commFixture(t, voState, st)
	if simCardPhones()[euTestA] != "" {
		t.Fatal("reconnecting process supplied identity")
	}
	st["state"] = "registered"
	commFixture(t, voState, st)
	if got := simCardPhones(); got[euTestA] != "+12025550101" || got[simMaskICCID(euTestA)] != got[euTestA] {
		t.Fatal("lost unique registered number")
	}
	commFixture(t, simCardsFile, M{"cards": M{euTestA: M{"phone": "+12025550102", "phone_source": "manual"}}})
	if simCardPhones()[euTestA] != "+12025550102" {
		t.Fatal("IMS overrode a manual number")
	}
}
