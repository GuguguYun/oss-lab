// fakellm: a small OpenAI / Anthropic compatible fake model server for measuring the
// overhead of gateways and AI platforms. No model, no network, fixed replies.
//
//	-addr :9100        listen address (PORT env var wins when set, for spawners like llama-swap)
//	-ttft 0            delay before the first token / before a non-streaming reply
//	-itl 0             delay between streamed tokens
//	-tokens 16         tokens per reply when the request has no max_tokens
//	-word "hi "        text of one token
//	-dim 384           embedding size
//
// GET /_stats returns request counts per path; POST /_reset clears them.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

var (
	addr   = flag.String("addr", ":9100", "listen address")
	ttft   = flag.Duration("ttft", 0, "delay before first token")
	itl    = flag.Duration("itl", 0, "delay between tokens")
	tokens = flag.Int("tokens", 16, "default tokens per reply")
	word   = flag.String("word", "hi ", "text of one token")
	dim    = flag.Int("dim", 384, "embedding dimension")
	capTok = flag.Int("cap", 0, "if > 0, never reply with more than this many tokens")
	quiet  = flag.Bool("quiet", true, "no per-request log")
	boot   = flag.Duration("boot", 0, "sleep before listening (process start cost)")
	load   = flag.Duration("load", 0, "after listening, answer 503 'Loading model' for this long (like llama-server)")

	started time.Time
	rules   ruleFlags

	mu     sync.Mutex
	counts = map[string]int{}
)

// -rule 'substring=>reply': when the raw request body contains substring, the whole reply is that text
// (e.g. answer "No" to a guardrail's "Should ... be blocked (Yes or No)?" prompt).
type ruleFlags []string

func (r *ruleFlags) String() string     { return strings.Join(*r, ";") }
func (r *ruleFlags) Set(v string) error { *r = append(*r, v); return nil }

func ruleReply(body []byte) (string, bool) {
	for _, r := range rules {
		k, v, ok := strings.Cut(r, "=>")
		if ok && strings.Contains(string(body), k) {
			return v, true
		}
	}
	return "", false
}

type req struct {
	Model         string          `json:"model"`
	Stream        bool            `json:"stream"`
	MaxTokens     int             `json:"max_tokens"`
	MaxCompTokens int             `json:"max_completion_tokens"`
	StreamOptions json.RawMessage `json:"stream_options"`
	Input         json.RawMessage `json:"input"`
	Messages      json.RawMessage `json:"messages"`
	Prompt        json.RawMessage `json:"prompt"`
	fixed         string
	hasFixed      bool
}

func count(p string) {
	mu.Lock()
	counts[p]++
	mu.Unlock()
}

func nTokens(r req) int {
	n := *tokens
	if r.MaxCompTokens > 0 {
		n = r.MaxCompTokens
	} else if r.MaxTokens > 0 {
		n = r.MaxTokens
	}
	if *capTok > 0 && n > *capTok {
		n = *capTok
	}
	return n
}

func promptTokens(r req) int {
	return (len(r.Messages)+len(r.Prompt)+len(r.Input))/4 + 1
}

func writeJSON(w http.ResponseWriter, v any) {
	b, _ := json.Marshal(v)
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", fmt.Sprint(len(b)))
	w.Write(b)
}

func sse(w http.ResponseWriter, f http.Flusher, event string, v any) {
	b, _ := json.Marshal(v)
	if event != "" {
		fmt.Fprintf(w, "event: %s\n", event)
	}
	fmt.Fprintf(w, "data: %s\n\n", b)
	f.Flush()
}

func decode(w http.ResponseWriter, r *http.Request) (req, bool) {
	var q req
	body, err := io.ReadAll(r.Body)
	if err != nil {
		http.Error(w, err.Error(), 400)
		return q, false
	}
	if len(body) > 0 {
		if err := json.Unmarshal(body, &q); err != nil {
			http.Error(w, `{"error":{"message":"bad json"}}`, 400)
			return q, false
		}
	}
	if q.Model == "" {
		q.Model = "fake-model"
	}
	q.fixed, q.hasFixed = ruleReply(body)
	return q, true
}

func chat(w http.ResponseWriter, r *http.Request, completions bool) {
	q, ok := decode(w, r)
	if !ok {
		return
	}
	n := nTokens(q)
	pt := promptTokens(q)
	id := fmt.Sprintf("chatcmpl-%d", time.Now().UnixNano())
	created := time.Now().Unix()
	obj := "chat.completion"
	if completions {
		obj = "text_completion"
	}
	usage := map[string]int{"prompt_tokens": pt, "completion_tokens": n, "total_tokens": pt + n}
	if !q.Stream {
		time.Sleep(*ttft + time.Duration(n)*(*itl))
		text := strings.Repeat(*word, n)
		if q.hasFixed {
			text = q.fixed
		}
		var choice map[string]any
		if completions {
			choice = map[string]any{"index": 0, "text": text, "finish_reason": "stop", "logprobs": nil}
		} else {
			choice = map[string]any{"index": 0, "message": map[string]any{"role": "assistant", "content": text}, "finish_reason": "stop"}
		}
		writeJSON(w, map[string]any{"id": id, "object": obj, "created": created, "model": q.Model,
			"choices": []any{choice}, "usage": usage})
		return
	}
	f, _ := w.(http.Flusher)
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(200)
	f.Flush()
	time.Sleep(*ttft)
	obj += ".chunk"
	if completions {
		obj = "text_completion"
	}
	includeUsage := strings.Contains(string(q.StreamOptions), "true")
	piece := *word
	if q.hasFixed {
		n, piece = 1, q.fixed
	}
	for i := 0; i < n; i++ {
		if i > 0 && *itl > 0 {
			time.Sleep(*itl)
		}
		var choice map[string]any
		if completions {
			choice = map[string]any{"index": 0, "text": piece, "finish_reason": nil}
		} else {
			delta := map[string]any{"content": piece}
			if i == 0 {
				delta["role"] = "assistant"
			}
			choice = map[string]any{"index": 0, "delta": delta, "finish_reason": nil}
		}
		sse(w, f, "", map[string]any{"id": id, "object": obj, "created": created, "model": q.Model, "choices": []any{choice}})
	}
	var last map[string]any
	if completions {
		last = map[string]any{"index": 0, "text": "", "finish_reason": "stop"}
	} else {
		last = map[string]any{"index": 0, "delta": map[string]any{}, "finish_reason": "stop"}
	}
	fin := map[string]any{"id": id, "object": obj, "created": created, "model": q.Model, "choices": []any{last}}
	if !includeUsage {
		fin["usage"] = usage
	}
	sse(w, f, "", fin)
	if includeUsage {
		sse(w, f, "", map[string]any{"id": id, "object": obj, "created": created, "model": q.Model, "choices": []any{}, "usage": usage})
	}
	fmt.Fprint(w, "data: [DONE]\n\n")
	f.Flush()
}

func messages(w http.ResponseWriter, r *http.Request) {
	q, ok := decode(w, r)
	if !ok {
		return
	}
	n := nTokens(q)
	pt := promptTokens(q)
	id := fmt.Sprintf("msg_%d", time.Now().UnixNano())
	if !q.Stream {
		time.Sleep(*ttft + time.Duration(n)*(*itl))
		writeJSON(w, map[string]any{"id": id, "type": "message", "role": "assistant", "model": q.Model,
			"content":     []any{map[string]any{"type": "text", "text": strings.Repeat(*word, n)}},
			"stop_reason": "end_turn", "stop_sequence": nil,
			"usage": map[string]int{"input_tokens": pt, "output_tokens": n}})
		return
	}
	f, _ := w.(http.Flusher)
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(200)
	f.Flush()
	time.Sleep(*ttft)
	sse(w, f, "message_start", map[string]any{"type": "message_start", "message": map[string]any{"id": id, "type": "message", "role": "assistant", "model": q.Model, "content": []any{}, "stop_reason": nil, "usage": map[string]int{"input_tokens": pt, "output_tokens": 1}}})
	sse(w, f, "content_block_start", map[string]any{"type": "content_block_start", "index": 0, "content_block": map[string]any{"type": "text", "text": ""}})
	for i := 0; i < n; i++ {
		if i > 0 && *itl > 0 {
			time.Sleep(*itl)
		}
		sse(w, f, "content_block_delta", map[string]any{"type": "content_block_delta", "index": 0, "delta": map[string]any{"type": "text_delta", "text": *word}})
	}
	sse(w, f, "content_block_stop", map[string]any{"type": "content_block_stop", "index": 0})
	sse(w, f, "message_delta", map[string]any{"type": "message_delta", "delta": map[string]any{"stop_reason": "end_turn", "stop_sequence": nil}, "usage": map[string]int{"output_tokens": n}})
	sse(w, f, "message_stop", map[string]any{"type": "message_stop"})
}

func embeddings(w http.ResponseWriter, r *http.Request) {
	q, ok := decode(w, r)
	if !ok {
		return
	}
	items := 1
	var arr []json.RawMessage
	if json.Unmarshal(q.Input, &arr) == nil && len(arr) > 0 {
		items = len(arr)
	}
	time.Sleep(*ttft)
	vec := make([]float64, *dim)
	for i := range vec {
		vec[i] = float64((i%7)+1) / 10
	}
	data := make([]any, items)
	for i := range data {
		data[i] = map[string]any{"object": "embedding", "index": i, "embedding": vec}
	}
	pt := promptTokens(q)
	writeJSON(w, map[string]any{"object": "list", "model": q.Model, "data": data,
		"usage": map[string]int{"prompt_tokens": pt, "total_tokens": pt}})
}

func main() {
	flag.Var(&rules, "rule", "substring=>reply (repeatable)")
	flag.Parse()
	if p := os.Getenv("PORT"); p != "" {
		*addr = ":" + p
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		count(r.Method + " " + r.URL.Path)
		if !*quiet {
			log.Printf("%s %s", r.Method, r.URL.Path)
		}
		p := strings.TrimSuffix(r.URL.Path, "/")
		switch {
		case p == "/_stats":
			mu.Lock()
			defer mu.Unlock()
			writeJSON(w, counts)
		case p == "/_reset":
			mu.Lock()
			counts = map[string]int{}
			mu.Unlock()
			writeJSON(w, map[string]bool{"ok": true})
		case p == "/health" || p == "" || p == "/v1":
			if time.Since(started) < *load {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(503)
				w.Write([]byte(`{"error":{"code":503,"message":"Loading model","type":"unavailable_error"}}`))
				return
			}
			writeJSON(w, map[string]string{"status": "ok"})
		case p == "/v1/traces" || p == "/v1/metrics" || p == "/v1/logs":
			// OTLP/HTTP sink: an empty protobuf Export*ServiceResponse
			io.Copy(io.Discard, r.Body)
			w.Header().Set("Content-Type", "application/x-protobuf")
			w.WriteHeader(200)
		case strings.HasSuffix(p, "/models"):
			ids := []string{"fake-model", "gpt-4o-mini", "gpt-4o", "gpt-3.5-turbo", "text-embedding-3-small"}
			data := []any{}
			for _, id := range ids {
				data = append(data, map[string]any{"id": id, "object": "model", "created": 1700000000, "owned_by": "fake"})
			}
			writeJSON(w, map[string]any{"object": "list", "data": data})
		case strings.HasSuffix(p, "/chat/completions"):
			chat(w, r, false)
		case strings.HasSuffix(p, "/completions"):
			chat(w, r, true)
		case strings.HasSuffix(p, "/embeddings"):
			embeddings(w, r)
		case strings.HasSuffix(p, "/messages"):
			messages(w, r)
		default:
			http.Error(w, `{"error":{"message":"not found"}}`, 404)
		}
	})
	time.Sleep(*boot)
	started = time.Now()
	log.Printf("fakellm listening on %s ttft=%s itl=%s tokens=%d boot=%s load=%s", *addr, *ttft, *itl, *tokens, *boot, *load)
	srv := &http.Server{Addr: *addr, Handler: mux}
	log.Fatal(srv.ListenAndServe())
}
