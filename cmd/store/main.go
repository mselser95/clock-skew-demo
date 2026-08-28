// cs-store: the shared ordered store the two writers append to.
//
// It is deliberately dumb. It assigns a sequence number and records ITS OWN
// clock at arrival, and it does nothing else -- no reordering, no timestamp
// rewriting, no rejection. A store that fixed the ordering would be answering
// the question this demo asks.
//
// Its clock is the reference frame: one process, one clock, so `recv_ms` is
// the real order events arrived in. The replay never gets to see it, because
// a replay in production does not have it either -- it has only what the
// writers wrote down.
//
// This is the SHELL zone. Reading the wall clock here is correct and expected;
// internal/domain is the zone that may not, and the fitness function enforces
// exactly that boundary.
package main

import (
	"encoding/json"
	"flag"
	"log"
	"net/http"
	"sync"
	"time"

	"github.com/mselser95/clock-skew-demo/internal/domain"
)

type store struct {
	mu     sync.Mutex
	events []domain.Event
}

func (s *store) append(w http.ResponseWriter, r *http.Request) {
	var in domain.Event
	if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	in.Seq = len(s.events)
	in.RecvMS = time.Now().UnixMilli()
	s.events = append(s.events, in)
	out := in
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(out)
}

func (s *store) log(w http.ResponseWriter, _ *http.Request) {
	s.mu.Lock()
	out := make([]domain.Event, len(s.events))
	copy(out, s.events)
	s.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"events": out})
}

func main() {
	addr := flag.String("addr", ":7601", "listen address")
	flag.Parse()

	s := &store{}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /append", s.append)
	mux.HandleFunc("GET /log", s.log)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok\n"))
	})

	srv := &http.Server{Addr: *addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	log.Printf("cs-store listening on %s", *addr)
	if err := srv.ListenAndServe(); err != nil {
		log.Fatal(err)
	}
}
