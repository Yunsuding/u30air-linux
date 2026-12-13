package main

import (
	"testing"

	"github.com/damonto/ims-go"
	"github.com/damonto/ims-go/wfcsetup"
)

func TestOnlyUniqueRegisteredNumberIsPublished(t *testing.T) {
	const own = "+12025550100"
	for _, tc := range []struct {
		name string
		reg  ims.RegistrationInfo
		want string
	}{
		{"unique", ims.RegistrationInfo{Registered: true, MSISDN: own}, own},
		{"not yet registered", ims.RegistrationInfo{}, own},
		{"missing after refresh", ims.RegistrationInfo{Registered: true}, ""},
		{"conflicting identities", ims.RegistrationInfo{Registered: true, MSISDNAmbiguous: true, AssociatedURIs: []string{"tel:" + own, "sip:+12025550101@ims.example"}}, ""},
		{"local number", ims.RegistrationInfo{Registered: true, AssociatedURIs: []string{"tel:5550100;phone-context=+1202"}}, ""},
		{"extension", ims.RegistrationInfo{Registered: true, AssociatedURIs: []string{"tel:" + own + ";ext=12"}}, ""},
		{"SIP identifier", ims.RegistrationInfo{Registered: true, AssociatedURIs: []string{"sip:001012345678912@ims.example;user=ip"}}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := smsTestManager(t)
			m.applyRegistrationLocked(ims.RegistrationInfo{Registered: true, MSISDN: own})
			m.applyRegistrationLocked(tc.reg)
			if got := m.statusSnapshot(); !got.Registered || got.MSISDN != tc.want {
				t.Fatal("incorrect registration identity after update")
			}
			m.recordEntitlementResult(wfcsetup.Result{MSISDN: "+12025550101"}, "", m.sessionID)
			if got := m.statusSnapshot(); got.MSISDN != tc.want || got.Entitlement == nil {
				t.Fatal("entitlement changed the registered identity")
			}
			m.setRegisteredLocked(false)
			if got := m.statusSnapshot(); got.Registered || got.MSISDN != "" {
				t.Fatal("stale number after registration lost")
			}
		})
	}
}

func TestNewSessionDropsPriorCardMetadata(t *testing.T) {
	t.Setenv("MU300_VOWIFI_PROFILES_DIR", t.TempDir())
	m := startupManager(t, "{}", RunOptions{StatusPath: t.TempDir() + "/status"})
	a := simIdentity{iccid: "8944109900001234"}
	b := simIdentity{iccid: "8944109900011234"} // Same masked identifier.
	if err := m.applySessionIdentity(a); err != nil {
		t.Fatal(err)
	}
	old := m.sessionID
	m.applyRegistrationLocked(ims.RegistrationInfo{Registered: true, MSISDN: "+12025550100"})
	m.entitlement = &EntitlementSnapshot{MSISDN: "+12025550100"}
	m.innerIP4, m.innerIP6, m.pcscfIP, m.epdgIP = "ip4", "ip6", "pcscf", "epdg"
	if err := m.applySessionIdentity(b); err != nil {
		t.Fatal(err)
	}
	if m.recordEntitlementResult(wfcsetup.Result{MSISDN: "+12025550100"}, "", old) {
		t.Fatal("accepted late entitlement response from the previous session")
	}
	if p := m.statusSnapshot(); p.ICCIDMasked != maskICCID(b.iccid) || p.Registered || p.MSISDN != "" || p.Entitlement != nil || p.InnerIP4 != "" || p.InnerIP6 != "" || p.PCSCFIP != "" || p.EPDGIP != "" {
		t.Fatal("new session inherited previous card data")
	}
}
