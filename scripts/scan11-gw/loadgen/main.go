// loadgen: fixed-concurrency HTTP load generator for LLM endpoints.
// Prints one JSON line: latency and (for SSE) time-to-first-token percentiles, rps, errors.
//
//	loadgen -url http://127.0.0.1:8080/v1/chat/completions -body '{"model":"m","messages":[...]}' \
//	        -c 50 -n 2000 -warmup 50 [-stream] [-H 'Authorization: Bearer x'] [-label name]
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type hdrs []string

func (h *hdrs) String() string     { return strings.Join(*h, ",") }
func (h *hdrs) Set(v string) error { *h = append(*h, v); return nil }

type sample struct {
	lat, ttft time.Duration
	ok        bool
	bytes     int64
	chunks    int
}

func pct(d []time.Duration, p float64) float64 {
	if len(d) == 0 {
		return 0
	}
	i := int(float64(len(d)-1) * p)
	return float64(d[i].Microseconds()) / 1000
}

func main() {
	url := flag.String("url", "", "target url")
	method := flag.String("method", "POST", "method")
	body := flag.String("body", "", "request body, or @file")
	c := flag.Int("c", 1, "concurrency")
	n := flag.Int("n", 100, "requests")
	warm := flag.Int("warmup", 10, "warmup requests (not counted)")
	stream := flag.Bool("stream", false, "read SSE and record time to first data event with text")
	label := flag.String("label", "", "label in output")
	timeout := flag.Duration("timeout", 120*time.Second, "per-request timeout")
	showErr := flag.Bool("show-errors", true, "print first error body to stderr")
	var hs hdrs
	flag.Var(&hs, "H", "header 'K: V' (repeatable)")
	flag.Parse()

	payload := []byte(*body)
	if strings.HasPrefix(*body, "@") {
		b, err := os.ReadFile((*body)[1:])
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
		payload = b
	}
	tr := &http.Transport{MaxIdleConns: *c * 2, MaxIdleConnsPerHost: *c * 2, MaxConnsPerHost: 0, DisableCompression: true}
	cl := &http.Client{Transport: tr, Timeout: *timeout}
	var printed int32

	one := func() sample {
		var rd io.Reader
		if len(payload) > 0 {
			rd = bytes.NewReader(payload)
		}
		rq, _ := http.NewRequest(*method, *url, rd)
		if len(payload) > 0 {
			rq.Header.Set("Content-Type", "application/json")
		}
		for _, h := range hs {
			k, v, _ := strings.Cut(h, ":")
			rq.Header.Set(strings.TrimSpace(k), strings.TrimSpace(v))
		}
		t0 := time.Now()
		resp, err := cl.Do(rq)
		if err != nil {
			if atomic.AddInt32(&printed, 1) == 1 && *showErr {
				fmt.Fprintln(os.Stderr, "error:", err)
			}
			return sample{lat: time.Since(t0)}
		}
		defer resp.Body.Close()
		s := sample{ok: resp.StatusCode/100 == 2}
		if !s.ok {
			b, _ := io.ReadAll(resp.Body)
			if atomic.AddInt32(&printed, 1) == 1 && *showErr {
				fmt.Fprintf(os.Stderr, "status %d: %.400s\n", resp.StatusCode, b)
			}
			s.lat = time.Since(t0)
			return s
		}
		if *stream {
			br := bufio.NewReaderSize(resp.Body, 64*1024)
			for {
				line, err := br.ReadBytes('\n')
				s.bytes += int64(len(line))
				if bytes.HasPrefix(line, []byte("data:")) {
					s.chunks++
					if s.ttft == 0 && (bytes.Contains(line, []byte(`"content":"`)) && !bytes.Contains(line, []byte(`"content":""`)) ||
						bytes.Contains(line, []byte(`"text":"`)) && !bytes.Contains(line, []byte(`"text":""`)) ||
						bytes.Contains(line, []byte(`"textResponse":"`)) && !bytes.Contains(line, []byte(`"textResponse":""`))) {
						s.ttft = time.Since(t0)
					}
				}
				if err != nil {
					break
				}
			}
		} else {
			nb, _ := io.Copy(io.Discard, resp.Body)
			s.bytes = nb
		}
		s.lat = time.Since(t0)
		return s
	}

	run := func(total int) ([]sample, time.Duration) {
		out := make([]sample, total)
		var next int64 = -1
		var wg sync.WaitGroup
		t0 := time.Now()
		for w := 0; w < *c; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for {
					i := atomic.AddInt64(&next, 1)
					if i >= int64(total) {
						return
					}
					out[i] = one()
				}
			}()
		}
		wg.Wait()
		return out, time.Since(t0)
	}
	if *warm > 0 {
		run(*warm)
	}
	res, wall := run(*n)
	var lat, ttft []time.Duration
	errs := 0
	var chunks int
	var by int64
	for _, s := range res {
		if !s.ok {
			errs++
			continue
		}
		lat = append(lat, s.lat)
		if s.ttft > 0 {
			ttft = append(ttft, s.ttft)
		}
		chunks += s.chunks
		by += s.bytes
	}
	sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
	sort.Slice(ttft, func(i, j int) bool { return ttft[i] < ttft[j] })
	ok := len(lat)
	if ok == 0 {
		ok = 1
	}
	o := map[string]any{
		"label": *label, "c": *c, "n": *n, "errors": errs,
		"rps":     float64(len(lat)) / wall.Seconds(),
		"lat_p50": pct(lat, .5), "lat_p90": pct(lat, .9), "lat_p99": pct(lat, .99), "lat_max": pct(lat, 1),
		"ttft_p50": pct(ttft, .5), "ttft_p90": pct(ttft, .9), "ttft_p99": pct(ttft, .99),
		"ttft_n": len(ttft), "chunks_per_req": float64(chunks) / float64(ok), "bytes_per_req": float64(by) / float64(ok),
	}
	b, _ := json.Marshal(o)
	fmt.Println(string(b))
}
