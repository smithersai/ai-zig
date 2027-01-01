// Command mock is a loopback stand-in for the Vertex :predict embedding method.
//
// Vectors are a pure function of the text, so the same program can write the
// exact matrix a correct client must produce (-truth), using Go's own number
// parser as an independent reference. Faults are drawn from a fixed sequence.
package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"math"
	"math/rand"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const poison = "[[refuse]]"

var (
	addr      = flag.String("addr", "127.0.0.1:0", "loopback address; port 0 picks a free one")
	dim       = flag.Int("dim", 768, "vector size")
	anyDim    = flag.Bool("any-dim", false, "ignore the requested vector size")
	latency   = flag.Duration("latency", 0, "service time per request")
	handshake = flag.Duration("handshake", 0, "extra delay for the first request on a connection")
	maxBatch  = flag.Int("max-batch", 250, "instances allowed per request")
	capacity  = flag.Int("capacity", 0, "answer 429 above this many concurrent requests")
	p429      = flag.Float64("p429", 0, "chance of 429")
	p503      = flag.Float64("p503", 0, "chance of 503")
	pCut      = flag.Float64("pcut", 0, "chance of closing the connection mid-body")
	pMissing  = flag.Float64("pmissing", 0, "chance of a 200 that lacks one prediction")
	pStall    = flag.Float64("pstall", 0, "chance of never answering")
	refuseAt  = flag.Int64("refuse-after", 0, "answer 400 to every request after this many")
	tokenFile = flag.String("token-file", "", "require the bearer token this server writes here")
	tokenUses = flag.Int("token-uses", 0, "replace the token after this many requests")
	truth     = flag.String("truth", "", "write the expected matrix for -corpus here and exit")
	corpus    = flag.String("corpus", "", "one document per line")
	sample    = flag.Int("sample", 0, "print a response with this many rows and exit")
)

const tableSize = 8192

var (
	table [tableSize][]byte // "          -0.0123..." as Vertex pretty-prints it
	value [tableSize]float32
)

func buildTable() {
	r := rand.New(rand.NewSource(4175))
	for i := range table {
		f := r.NormFloat64() * 0.036
		if i%512 == 0 {
			f *= 1e-5 // printed with an exponent
		}
		s := strconv.FormatFloat(float64(float32(f)), 'g', -1, 64)
		if i%3 == 0 {
			s = strconv.FormatFloat(f, 'g', -1, 64) // not exactly an f32
		}
		v, err := strconv.ParseFloat(s, 32)
		if err != nil {
			log.Fatal(err)
		}
		table[i] = []byte("            " + s)
		value[i] = float32(v)
	}
}

func seedOf(text string) (start, step uint64) {
	h := fnv.New64a()
	io.WriteString(h, text)
	s := h.Sum64()
	return s, s>>32 | 1
}

func appendRow(b []byte, text string) []byte {
	b = append(b, "    {\n      \"embeddings\": {\n        \"statistics\": {\n          \"truncated\": false,\n          \"token_count\": "...)
	b = strconv.AppendInt(b, int64(len(strings.Fields(text))), 10)
	b = append(b, "\n        },\n        \"values\": [\n"...)
	at, step := seedOf(text)
	for i := 0; i < *dim; i++ {
		if i > 0 {
			b = append(b, ",\n"...)
		}
		b = append(b, table[at%tableSize]...)
		at += step
	}
	return append(b, "\n        ]\n      }\n    }"...)
}

func appendResponse(b []byte, texts []string) []byte {
	b = append(b, "{\n  \"predictions\": [\n"...)
	for i, t := range texts {
		if i > 0 {
			b = append(b, ",\n"...)
		}
		b = appendRow(b, t)
	}
	return append(b, "\n  ],\n  \"metadata\": {\n    \"billableCharacterCount\": 1\n  }\n}\n"...)
}

type server struct {
	seq, inflight, conns                                    atomic.Int64
	ok, rows, s400, s401, s429, s503, cut, missing, stalled atomic.Int64
	peak                                                    atomic.Int64

	mu     sync.Mutex
	token  string
	uses   int
	serial int
}

func (s *server) rotate() { // with mu held
	s.serial++
	s.uses = 0
	s.token = fmt.Sprintf("FAKE-TOKEN-%d", s.serial)
	if err := os.WriteFile(*tokenFile, []byte(s.token+"\n"), 0o600); err != nil {
		log.Fatal(err)
	}
}

func (s *server) authorized(r *http.Request) bool {
	if *tokenFile == "" {
		return true
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if *tokenUses > 0 && s.uses >= *tokenUses {
		s.rotate()
	}
	s.uses++
	return r.Header.Get("Authorization") == "Bearer "+s.token
}

func refuse(w http.ResponseWriter, n *atomic.Int64, code int, status, message string) {
	n.Add(1)
	w.Header().Set("Content-Type", "application/json; charset=UTF-8")
	w.WriteHeader(code)
	fmt.Fprintf(w, "{\n  \"error\": {\n    \"code\": %d,\n    \"message\": %q,\n    \"status\": %q\n  }\n}\n", code, message, status)
}

type firstUse struct{ used atomic.Bool }
type connKey struct{}

var buffers = sync.Pool{New: func() any { return new([]byte) }}

func (s *server) predict(w http.ResponseWriter, r *http.Request) {
	seq := s.seq.Add(1)
	inflight := s.inflight.Add(1)
	defer s.inflight.Add(-1)
	for p := s.peak.Load(); inflight > p && !s.peak.CompareAndSwap(p, inflight); p = s.peak.Load() {
	}
	var in struct {
		Instances []struct {
			Content string `json:"content"`
		} `json:"instances"`
		Parameters struct {
			OutputDimensionality int `json:"outputDimensionality"`
		} `json:"parameters"`
	}
	err := json.NewDecoder(r.Body).Decode(&in)
	if !s.authorized(r) {
		refuse(w, &s.s401, 401, "UNAUTHENTICATED", "Request had invalid authentication credentials.")
		return
	}
	rng := rand.New(rand.NewSource(seq))
	draw := rng.Float64()
	hit := func(p float64) bool { draw -= p; return draw < 0 }
	switch {
	case *capacity > 0 && inflight > int64(*capacity), hit(*p429):
		refuse(w, &s.s429, 429, "RESOURCE_EXHAUSTED", "Quota exceeded.")
		return
	case hit(*p503):
		refuse(w, &s.s503, 503, "UNAVAILABLE", "The service is currently unavailable.")
		return
	case hit(*pStall):
		s.stalled.Add(1)
		<-r.Context().Done()
		return
	}
	cut, missing := hit(*pCut), hit(*pMissing)

	bad := *refuseAt > 0 && seq > *refuseAt || err != nil || len(in.Instances) == 0 || len(in.Instances) > *maxBatch || (!*anyDim && in.Parameters.OutputDimensionality != *dim)
	texts := make([]string, len(in.Instances))
	for i, x := range in.Instances {
		texts[i] = x.Content
		bad = bad || x.Content == "" || strings.Contains(x.Content, poison)
	}
	delay := *latency
	if c := r.Context().Value(connKey{}).(*firstUse); !c.used.Swap(true) {
		delay += *handshake
	}
	time.Sleep(delay)
	if bad {
		refuse(w, &s.s400, 400, "INVALID_ARGUMENT", "Request contains an invalid argument.")
		return
	}

	if missing && !cut {
		drop := rng.Intn(len(texts))
		texts = append(texts[:drop], texts[drop+1:]...)
	}
	buf := buffers.Get().(*[]byte)
	defer buffers.Put(buf)
	*buf = appendResponse((*buf)[:0], texts)
	w.Header().Set("Content-Type", "application/json; charset=UTF-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(*buf)))
	if cut {
		s.cut.Add(1)
		w.Write((*buf)[:rng.Intn(len(*buf))])
		panic(http.ErrAbortHandler)
	}
	if missing {
		s.missing.Add(1)
	} else {
		s.ok.Add(1)
		s.rows.Add(int64(len(texts)))
	}
	w.Write(*buf)
}

func (s *server) stats(w http.ResponseWriter, _ *http.Request) {
	json.NewEncoder(w).Encode(map[string]int64{
		"requests": s.seq.Load(), "connections": s.conns.Load(), "peak_concurrency": s.peak.Load(),
		"ok": s.ok.Load(), "rows_served": s.rows.Load(), "400": s.s400.Load(), "401": s.s401.Load(),
		"429": s.s429.Load(), "503": s.s503.Load(), "cut": s.cut.Load(), "missing": s.missing.Load(),
		"stalled": s.stalled.Load(),
	})
}

func writeTruth() error {
	text, err := os.ReadFile(*corpus)
	if err != nil {
		return err
	}
	var out []byte
	for _, line := range strings.Split(strings.TrimSuffix(string(text), "\n"), "\n") {
		at, step := seedOf(line)
		refused := line == "" || strings.Contains(line, poison)
		for i := 0; i < *dim; i++ {
			v := value[at%tableSize]
			if refused {
				v = 0
			}
			out = binary.LittleEndian.AppendUint32(out, math.Float32bits(v))
			at += step
		}
	}
	return os.WriteFile(*truth, out, 0o600)
}

func main() {
	flag.Parse()
	buildTable()
	if *truth != "" {
		if err := writeTruth(); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *sample > 0 {
		texts := make([]string, *sample)
		for i := range texts {
			texts[i] = fmt.Sprintf("sample document %d", i)
		}
		os.Stdout.Write(appendResponse(nil, texts))
		return
	}
	if host, _, err := net.SplitHostPort(*addr); err != nil || !net.ParseIP(host).IsLoopback() {
		log.Fatal("refusing to listen beyond loopback")
	}
	s := &server{}
	if *tokenFile != "" {
		s.rotate()
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/publishers/google/models/{call}", s.predict)
	mux.HandleFunc("GET /stats", s.stats)
	srv := &http.Server{
		Handler: mux, ErrorLog: log.New(io.Discard, "", 0),
		ConnContext: func(ctx context.Context, _ net.Conn) context.Context {
			s.conns.Add(1)
			return context.WithValue(ctx, connKey{}, &firstUse{})
		},
	}
	ln, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(ln.Addr()) // the caller waits for this line
	log.Fatal(srv.Serve(ln))
}
