package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/jiri-one/easypodcast/server/feed"
)

func checkReply(t *testing.T, data []byte, want string) {
	t.Helper()
	var got, expected any
	if err := json.Unmarshal([]byte(want), &expected); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &got); err != nil || !reflect.DeepEqual(got, expected) {
		t.Fatalf("got %s (%v), want %s", data, err, want)
	}
}

func TestMethods(t *testing.T) {
	l := newLibrary()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.UserAgent() != userAgent || !r.Close {
			t.Errorf("User-Agent %q, close %t", r.UserAgent(), r.Close)
		}
		switch r.URL.Path {
		case "/feed":
			if r.Header.Get("If-None-Match") == "old" && r.Header.Get("If-Modified-Since") == "yesterday" {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("ETag", "v2")
			_, _ = io.WriteString(w, `<rss><channel><title>Čaj</title><item><guid>tea</guid><title>Ráno 🫖</title><description>Řeka</description>
				<pubDate>Thu, 01 Jan 1970 00:01:00 GMT</pubDate><enclosure url="/a.mp3"/></item></channel></rss>`)
		case "/apple":
			_, _ = io.WriteString(w, `{"results":[{"collectionName":"Tea","feedUrl":"https://example.invalid/a"}]}`)
		case "/youradio":
			_, _ = io.WriteString(w, `[{"headline":"Čaj","rss_feed_url":"https://example.invalid/b"}]`)
		case "/cover":
			if err := png.Encode(w, image.NewGray(image.Rect(0, 0, 24, 16))); err != nil {
				t.Error(err)
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	url := server.URL
	tea := episode{Title: "Ráno 🫖", PublishedAt: new(int64(60000)), SearchTitle: "rano 🫖", SearchDescription: "reka",
		Episode: feed.Episode{EnclosureURL: url + "/a.mp3", Description: "Řeka"}}
	digest := sha256.Sum256(tea.appendFingerprintData(nil))
	hash := sha256.Sum256([]byte("dup"))
	known := sha256.Sum256([]byte("old"))
	for _, tc := range []struct{ method, request, want string }{
		{"normalize_url", `{"url":" HTTP://ExAMple.invalid:80/Test#frag "}`, `{"url":"http://example.invalid/Test"}`},
		{"fetch", `{"url":"` + url + `/feed"}`, `{"url":"` + url + `/feed","etag":"v2","last_modified":"",
			"document":{"title":"Čaj","author":"","image_url":null,"description":"","link":null,
			"episodes":[{"guid":"tea","title":"Ráno 🫖","published_at":60000,"duration_s":null,"enclosure_url":"` + url + `/a.mp3",
			"enclosure_type":null,"enclosure_length":null,"link":null,"image_url":null,"description":"Řeka",
			"search_title":"rano 🫖","search_description":"reka","fingerprint":"` + fmt.Sprintf("%x", digest[:8]) + `"}]}}`},
		{"fetch", `{"url":"` + url + `/feed","etag":"old","last_modified":"yesterday"}`,
			`{"url":"` + url + `/feed","etag":"old","last_modified":"yesterday","document":null}`},
		{"preview", `{"url":"` + url + `/feed"}`, `{"description":"","link":null,"episode_count":1,
			"episodes":[{"title":"Ráno 🫖","published_at":60000,"duration_s":null}]}`},
		{"normalize_texts", `{"texts":["Čaj 🍵","nOČNí",""]}`, `{"texts":["caj 🍵","nocni",""]}`},
		{"normalize_texts", `{"texts":[null]}`, `{"texts":[""]}`},
		{"match", fmt.Sprintf(`{"existing":[{"id":7,"guid":"saved","enclosure_url":"a"}],"ambiguous":["%x"],
			"incoming":[{"guid":"old","enclosure_url":"a","published_at":null},{"guid":"dup","enclosure_url":"b","published_at":1234567890123},
			{"guid":"dup","enclosure_url":"c"},{"guid":"dup","enclosure_url":"c"}]}`, known),
			fmt.Sprintf(`{"episodes":[{"index":0,"id":7,"guid":"saved","estimated_publication":1234567890123},
			{"index":1,"id":null,"guid":"","estimated_publication":null},{"index":2,"id":null,"guid":"","estimated_publication":1234567890123}],
			"ambiguous":["%x"]}`, hash)},
		{"match", `{"existing":[],"incoming":[],"ambiguous":[]}`, `{"episodes":[],"ambiguous":[]}`},
		{"match", `{"existing":[null],"incoming":[],"ambiguous":[]}`, `{"episodes":[],"ambiguous":[]}`},
		{"match", `{"existing":[],"incoming":[{}],"ambiguous":[]}`,
			`{"episodes":[{"index":0,"id":null,"guid":"","estimated_publication":null}],"ambiguous":[]}`},
		{"search_directory", `{"query":"caj","apple_url":"` + url + `/apple","youradio_url":"` + url + `/youradio"}`,
			`{"podcasts":[{"feed_url":"https://example.invalid/b","title":"Čaj","author":"","image_url":null},
			{"feed_url":"https://example.invalid/a","title":"Tea","author":"","image_url":null}]}`},
		{"search_directory", `{"query":"caj","apple_url":"` + url + `/apple","youradio_url":null}`,
			`{"podcasts":[{"feed_url":"https://example.invalid/a","title":"Tea","author":"","image_url":null}]}`},
		{"parse_opml", `{"opml":"<opml><body><outline><outline xmlUrl='https://example.invalid/a'/></outline></body></opml>"}`,
			`{"urls":["https://example.invalid/a"]}`},
		{"export_opml", `{"podcasts":[{"title":"Čaj","feed_url":"https://example.invalid/a","link":null},
			{"title":"","feed_url":"https://example.invalid/b","link":null}]}`,
			`{"opml":"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>EasyPodcast subscriptions</title>\n  </head>\n  <body>\n    <outline text=\"Čaj\" type=\"rss\" xmlUrl=\"https://example.invalid/a\"></outline>\n    <outline type=\"rss\" xmlUrl=\"https://example.invalid/b\"></outline>\n  </body>\n</opml>"}`},
	} {
		t.Run(tc.method, func(t *testing.T) {
			checkReply(t, l.call(tc.method, tc.request), `{"result":`+tc.want+`}`)
		})
	}
	data := l.call("thumbnail", `{"url":"`+url+`/cover"}`)
	var thumbnail struct{ Result struct{ JPEG string } }
	if err := json.Unmarshal(data, &thumbnail); err != nil {
		t.Fatal(err)
	}
	body, err := base64.StdEncoding.DecodeString(thumbnail.Result.JPEG)
	if err != nil {
		t.Fatal(err)
	}
	if img, err := jpeg.Decode(bytes.NewReader(body)); err != nil || img.Bounds() != image.Rect(0, 0, 16, 16) {
		t.Fatalf("thumbnail %v, %v", img, err)
	}
}

func TestCallErrors(t *testing.T) {
	l := newLibrary()
	server := httptest.NewServer(http.NotFoundHandler())
	address := `{"url":"` + server.URL + `"}`
	data := l.call("fetch", address)
	server.Close()
	checkReply(t, data, `{"error":{"kind":"feed","message":"feed returned HTTP 404"}}`)
	data = l.call("fetch", address)
	checkReply(t, data, `{"error":{"kind":"connection","message":"feed connection refused"}}`)
	data = l.call("missing", "{}")
	checkReply(t, data, `{"error":{"kind":"internal","message":"unknown method"}}`)
	for _, tc := range []struct{ method, body string }{
		{"normalize_url", "{"}, {"normalize_url", `{"url":42}`},
		{"normalize_texts", `{"texts":["` + "\xff" + `"]}`},
		{"match", `{"existing":[],"incoming":[],"ambiguous":["45"]}`},
		{"match", `{"existing":[],"incoming":[],"ambiguous":["` + strings.Repeat("z", 64) + `"]}`},
	} {
		data = l.call(tc.method, tc.body)
		checkReply(t, data, `{"error":{"kind":"internal","message":"invalid request"}}`)
	}
	for _, tc := range []struct{ method, body string }{{"normalize_url", "null"}, {"fetch", "{}"}} {
		data = l.call(tc.method, tc.body)
		checkReply(t, data, `{"error":{"kind":"feed","message":"feed_url must be an HTTP or HTTPS URL without credentials"}}`)
	}
}

func TestCallRecoversPanic(t *testing.T) {
	l := newLibrary()
	l.client = func() *feed.Client { panic("unreported internal detail") }
	data := l.call("fetch", `{"url":"http://fixture.invalid"}`)
	checkReply(t, data, `{"error":{"kind":"internal","message":"feed library panic"}}`)
}

func TestCancelCalls(t *testing.T) {
	l := newLibrary()
	started := make(chan struct{}, 2)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/later" {
			http.NotFound(w, r)
			return
		}
		started <- struct{}{}
		<-r.Context().Done()
	}))
	defer server.Close()
	defer l.cancel()
	done := make(chan []byte, 2)
	for range 2 {
		go func() { done <- l.call("fetch", `{"url":"`+server.URL+`"}`) }()
	}
	deadline := time.After(5 * time.Second)
	for range 2 {
		select {
		case <-started:
		case <-deadline:
			t.Fatal("fetch did not start")
		}
	}
	l.cancel()
	for range 2 {
		select {
		case data := <-done:
			checkReply(t, data, `{"error":{"kind":"connection","message":"feed request failed"}}`)
		case <-deadline:
			t.Fatal("cancel did not release a fetch")
		}
	}
	data := l.call("fetch", `{"url":"`+server.URL+`/later"}`)
	checkReply(t, data, `{"error":{"kind":"feed","message":"feed returned HTTP 404"}}`)
}

func TestFetchDeadlineIncludesSlot(t *testing.T) {
	l := newLibrary()
	if l.fetchTimeout != 80*time.Second {
		t.Fatalf("timeout %v", l.fetchTimeout)
	}
	l.fetchTimeout = 50 * time.Millisecond
	started := make(chan struct{}, feed.FetchSlots)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/waiting" {
			t.Error("fifth request reached the server")
			return
		}
		started <- struct{}{}
		<-r.Context().Done()
	}))
	defer server.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	for range feed.FetchSlots {
		go l.client().Fetch(ctx, server.URL, "", "", nil)
	}
	for range feed.FetchSlots {
		select {
		case <-started:
		case <-time.After(5 * time.Second):
			t.Fatal("could not fill slots")
		}
	}
	for _, method := range []string{"fetch", "preview"} {
		done := make(chan []byte, 1)
		go func() { done <- l.call(method, `{"url":"`+server.URL+`/waiting"}`) }()
		select {
		case data := <-done:
			checkReply(t, data, `{"error":{"kind":"connection","message":"feed request timed out"}}`)
		case <-time.After(2 * time.Second):
			t.Fatalf("%s waiting for a slot exceeded the deadline", method)
		}
	}
}

func TestReleaseMemory(t *testing.T) {
	held := func() uint64 {
		var mem runtime.MemStats
		runtime.ReadMemStats(&mem)
		return mem.HeapSys - mem.HeapReleased
	}
	pages := make([]byte, 64<<20)
	for i := 0; i < len(pages); i += 4096 {
		pages[i] = 1
	}
	runtime.KeepAlive(pages)
	if before := held(); before < 64<<20 {
		t.Fatalf("only %d bytes in use", before)
	}
	releaseMemory()
	if after := held(); after > 32<<20 {
		t.Fatalf("%d bytes not returned", after)
	}
}

func TestFetchBodyHash(t *testing.T) {
	l := newLibrary()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "<rss><channel><title>Test</title></channel></rss>")
	}))
	defer server.Close()
	data := l.call("fetch", `{"url":"`+server.URL+`","body_hash":""}`)
	var reply struct {
		Result struct {
			Hash string `json:"body_hash"`
		}
	}
	if err := json.Unmarshal(data, &reply); err != nil || len(reply.Result.Hash) != 64 {
		t.Fatalf("missing hash: %s", data)
	}
	request := `{"url":"` + server.URL + `","body_hash":"` + reply.Result.Hash + `"}`
	data = l.call("fetch", request)
	checkReply(t, data, `{"result":{"url":"`+server.URL+`","etag":"","last_modified":"","body_hash":"`+reply.Result.Hash+`","document":null}}`)
}
