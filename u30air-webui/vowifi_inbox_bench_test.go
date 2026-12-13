package main

import (
	"fmt"
	"testing"
)

// Exercise the full 500-row IMS history with no SIM or network access.
// Include response serialization and report uncompressed bytes separately.
func BenchmarkVoInbox(b *testing.B) {
	old := testRoot
	testRoot = b.TempDir()
	b.Cleanup(func() { testRoot = old })
	rows := make([]M, 500)
	for i := range rows {
		rows[i] = M{"id": fmt.Sprintf("sms-%d", i), "slot": 1, "channel": "vowifi", "peer": fmt.Sprintf("peer-%02d", i%8),
			"kind": "sms", "time": fmt.Sprintf("2026-01-01 %02d:%02d:00", i/60, i%60), "text": "Fixture message for offline inbox measurement."}
	}
	if err := saveJSON(voMessages, M{"version": 1, "items": rows}); err != nil {
		b.Fatal(err)
	}
	for _, mode := range []string{"compact", "page", "unchanged"} {
		b.Run(mode, func(b *testing.B) {
			q := M{"compact": true, "include_cellular": false}
			if mode != "compact" {
				q["page_size"], q["view"] = 40, "timeline"
			}
			first := voInboxAPI("inbox", q)
			if num(first["count"], 0) != len(rows) {
				b.Fatal("incomplete history")
			}
			if mode == "unchanged" {
				q["revision"], q["known"] = first["revision"], first["item_keys"]
				if !truth(voInboxAPI("inbox", q)["unchanged"]) {
					b.Fatal("missing fast path")
				}
			}
			b.ReportAllocs()
			var size int
			for b.Loop() {
				size = len(commJSON(voInboxAPI("inbox", q)))
			}
			b.ReportMetric(float64(size), "response-B")
		})
	}
}
