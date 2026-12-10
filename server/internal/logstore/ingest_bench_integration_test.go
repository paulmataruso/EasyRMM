//go:build integration

package logstore_test

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/logstore/logstoretest"
)

// BenchmarkIngest measures what the server spends to store what agents send:
// one request of eight blocks of twenty events each (the shape of a busy
// computer's minute, sources of the kind the collector reads), with the
// block opened, its facts and bloom filter computed and everything stored in
// one transaction. It reports events per second and the cost of an event,
// for sizing: a thousand computers at 17 million events a day are 200 events
// a second on average and about 1,000 at the peak.
//
//	EASYRMM_TEST_DATABASE_URL=... go test -tags integration -run '^$' -bench Ingest ./server/internal/logstore/
func BenchmarkIngest(b *testing.B) {
	logs, _ := logstoretest.New(b)
	st := logstore.New(logs, logstoretest.Quiet)
	ctx := context.Background()
	dev := logstore.Device{ID: uuid.New(), Organization: uuid.New(), Site: uuid.New()}
	const blocks, perBlock = agentproto.MaxCollectedBlocks, 20
	sources := []string{"windows.security", "windows.system", "linux.nginx", "linux.auth", "windows.application"}
	seq := int64(0)
	next := func() agentproto.CollectedBatch {
		var bt agentproto.CollectedBatch
		for i := range blocks {
			src := sources[i%len(sources)]
			evs := make([]logblock.Event, perBlock)
			for j := range evs {
				n := seq*perBlock + int64(j)
				evs[j] = logblock.Event{Time: time.Now().UTC().Add(-time.Duration(perBlock-j) * time.Second), Level: "info", ID: fmt.Sprint(4600 + n%40),
					Message: fmt.Sprintf("An account was logged on. Subject: user%d from 10.%d.%d.%d via %s", n%500, n%250, n%200, n%100, src),
					Fields:  map[string]string{"TargetUserName": fmt.Sprintf("user%d", n%500), "IpAddress": fmt.Sprintf("10.%d.%d.%d", n%250, n%200, n%100)}}
			}
			s, err := logblock.Seal(src, logblock.ClassFor(src), evs)
			if err != nil {
				b.Fatal(err)
			}
			seq++
			bt.Blocks = append(bt.Blocks, agentproto.CollectedBlock{Seq: seq, Source: src, Class: s.Class, Start: s.Start, End: s.End,
				Count: s.Count, Raw: s.Raw, Codec: s.Codec, Data: s.Data})
		}
		return bt
	}
	b.ReportAllocs()
	b.ResetTimer()
	events := 0
	for b.Loop() {
		b.StopTimer()
		bt := next()
		b.StartTimer()
		if _, err := st.Ingest(ctx, dev, bt); err != nil {
			b.Fatal(err)
		}
		events += blocks * perBlock
	}
	el := b.Elapsed().Seconds()
	b.ReportMetric(float64(events)/el, "events/s")
	b.ReportMetric(el*1e6/float64(max(events, 1)), "µs/event")
}
