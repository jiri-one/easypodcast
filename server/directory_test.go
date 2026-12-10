package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func directoryRefresher(t *testing.T, address string) *refresher {
	t.Helper()
	r := newRefresher(store{}, "EasyPodcast/test", time.Hour)
	r.directoryURL = directoryTestURL(t, address)
	return r
}

func directoryTestURL(t *testing.T, address string) *url.URL {
	t.Helper()
	u, err := feedURL(address)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestDirectoryRequest(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	var requests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		requests.Add(1)
		if req.Method != http.MethodGet || req.UserAgent() != "EasyPodcast/test" {
			t.Errorf("unexpected method or User-Agent: %s %q", req.Method, req.UserAgent())
		}
		query := req.URL.Query()
		for key, want := range map[string]string{
			"term": "noční vlak", "media": "podcast", "entity": "podcast", "limit": "25", "country": "CZ",
		} {
			if values := query[key]; len(values) != 1 || values[0] != want {
				t.Errorf("%s = %q, want %q", key, values, want)
			}
		}
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		_, _ = io.WriteString(w, "\n\n\n"+`{"results":[]}`)
	}))
	defer upstream.Close()
	const config = "country=CZ&limit=50&term=old&media=music&entity=album"
	r := directoryRefresher(t, upstream.URL+"?"+config)
	for range cap(r.slots) {
		r.slots <- struct{}{}
	}
	w := httptest.NewRecorder()
	newAPI(store{}, r).searchDirectory(w, httptest.NewRequest(http.MethodGet, "/api/directory?q=+no%C4%8Dn%C3%AD+vlak+", nil))
	if w.Code != http.StatusOK || w.Body.String() != "[]" {
		t.Fatalf("directory response: %d %s", w.Code, w.Body.String())
	}
	if requests.Load() != 1 || r.directoryURL.RawQuery != config {
		t.Fatal("directory search sent multiple requests or changed its configuration")
	}
}

func TestDirectoryMapping(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"results":[
			{"collectionName":"Missing feed"},
			{"feedUrl":"ftp://feeds.example/a","collectionName":"FTP"},
			{"feedUrl":"https://user:pw@feeds.example/a","collectionName":"Credentials"},
			{"feedUrl":"","collectionName":"Empty feed"},
			{"feedUrl":"https://feeds.example/a","collectionName":"  "},
			{"feedUrl":" HTTPS://FEEDS.example:443/a ","collectionName":" First show ",
			 "artistName":" First author ","artworkUrl100":"https://images.example/first.jpg"},
			{"feedUrl":"https://feeds.example/a","collectionName":"Duplicate"},
			{"feedUrl":"https://feeds.example/b","collectionName":"Second show","artworkUrl100":"javascript:void(0)"},
			{"feedUrl":"https://feeds.example/c","collectionName":"Third show","artworkUrl100":"//images.example/third.jpg"},
			{"feedUrl":"https://feeds.example/d","collectionName":"Fourth show","artworkUrl100":"https://user:pw@images.example/fourth.jpg"}`)
		for i := range 26 {
			_, _ = fmt.Fprintf(w, `,{"feedUrl":"https://feeds.example/%d","collectionName":"Show %d"}`, i, i)
		}
		_, _ = io.WriteString(w, `]}`)
	}))
	defer upstream.Close()
	r := directoryRefresher(t, upstream.URL)
	results, err := r.searchDirectory(t.Context(), "test")
	if err != nil || len(results) != directoryLimit {
		t.Fatalf("got %d results, %v", len(results), err)
	}
	first := results[0]
	if first.FeedURL != "https://feeds.example/a" || first.Title != "First show" || first.Author != "First author" ||
		first.ImageURL == nil || *first.ImageURL != "https://images.example/first.jpg" || first.Subscribed {
		t.Fatalf("first result: %+v", first)
	}
	for i, title := range []string{"Second show", "Third show", "Fourth show"} {
		item := results[i+1]
		if item.Title != title || item.Author != "" || item.ImageURL != nil {
			t.Errorf("result %d: %+v", i+1, item)
		}
	}
	for i, item := range results[4:] {
		if item.Title != fmt.Sprintf("Show %d", i) || item.ImageURL != nil {
			t.Errorf("result %d: %+v", i+4, item)
		}
	}
}

func TestDirectoryResponseFailures(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	for _, tc := range []struct {
		name   string
		status int
		body   string
		reason string
	}{
		{"unavailable", 503, "", "HTTP 503"},
		{"HTML", 200, "<html>proxy error</html>", "invalid response"},
		{"missing results", 200, `{"resultCount":0}`, "invalid response"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer upstream.Close()
			expectDirectoryFailure(t, directoryRefresher(t, upstream.URL), tc.reason)
		})
	}
	t.Run("oversized after decompression", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Encoding", "gzip")
			compressed := gzip.NewWriter(w)
			_, _ = io.WriteString(compressed, strings.Repeat(" ", maxDirectoryBytes)+`{"results":[]}`)
			_ = compressed.Close()
		}))
		defer upstream.Close()
		expectDirectoryFailure(t, directoryRefresher(t, upstream.URL), "response too large")
	})
	t.Run("endless", func(t *testing.T) {
		upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			chunk := []byte(strings.Repeat(" ", 64<<10))
			for sent := 0; req.Context().Err() == nil; sent += len(chunk) {
				// Socket buffers alone can take a few megabytes.
				if sent > 64*maxDirectoryBytes {
					t.Error("directory body was read far past its limit")
					return
				}
				_, _ = w.Write(chunk)
			}
		}))
		defer upstream.Close()
		expectDirectoryFailure(t, directoryRefresher(t, upstream.URL), "response too large")
	})
}

func TestDirectoryTransportFailures(t *testing.T) {
	t.Run("transport error", func(t *testing.T) {
		r := directoryRefresher(t, "https://directory.example/search")
		r.client.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			deadline, ok := req.Context().Deadline()
			if !ok || time.Until(deadline) > 8*time.Second || time.Until(deadline) <= 0 {
				t.Errorf("unexpected directory deadline: %v", deadline)
			}
			return nil, errors.New("confidential transport details")
		})
		expectDirectoryFailure(t, r, "directory request failed")
	})
	t.Run("client gone", func(t *testing.T) {
		r := directoryRefresher(t, "https://directory.example/search")
		r.client.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
			return nil, req.Context().Err()
		})
		logs := recordDirectoryWarnings(t)
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		w := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodGet, "/api/directory?q=listener-query", nil)
		newAPI(store{}, r).searchDirectory(w, request.WithContext(ctx))
		if w.Code != http.StatusBadGateway || logs.Len() != 0 {
			t.Fatalf("client gone: %d, log %q", w.Code, logs.String())
		}
	})
	t.Run("private address", func(t *testing.T) {
		t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "false")
		upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
			t.Error("request reached loopback")
		}))
		defer upstream.Close()
		expectDirectoryFailure(t, directoryRefresher(t, upstream.URL), errPrivateFeed.Error())
	})
}

func expectDirectoryFailure(t *testing.T, r *refresher, reason string) {
	t.Helper()
	logs := recordDirectoryWarnings(t)
	w := httptest.NewRecorder()
	newAPI(store{}, r).searchDirectory(w, httptest.NewRequest(http.MethodGet, "/api/directory?q=listener-query", nil))
	if w.Code != http.StatusBadGateway || w.Body.String() != `{"error":"podcast directory unavailable"}` {
		t.Fatalf("directory failure: %d %s", w.Code, w.Body.String())
	}
	checkDirectoryWarning(t, logs.String(), "apple", reason, r.directoryURL.Hostname())
}

func recordDirectoryWarnings(t *testing.T) *bytes.Buffer {
	t.Helper()
	logs := new(bytes.Buffer)
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(logs, nil)))
	t.Cleanup(func() { slog.SetDefault(previous) })
	return logs
}

func checkDirectoryWarning(t *testing.T, log, directory, reason, host string) {
	t.Helper()
	if strings.Count(log, "level=WARN") != 1 || !strings.Contains(log, "Podcast directory request failed") ||
		!strings.Contains(log, "directory="+directory) || !strings.Contains(log, reason) ||
		strings.Contains(log, "listener-query") || strings.Contains(log, host) ||
		strings.Contains(log, "confidential transport details") {
		t.Fatalf("unexpected log: %s", log)
	}
}

func TestConfigureDirectory(t *testing.T) {
	t.Setenv("EASYPODCAST_REFRESH_INTERVAL", "")
	t.Setenv("EASYPODCAST_YOURADIO_URL", "off")
	t.Setenv("EASYPODCAST_DIRECTORY_URL", "")
	r, err := configureRefresher(store{})
	if err != nil || r.directoryURL == nil || r.directoryURL.String() != "https://itunes.apple.com/search" {
		t.Fatalf("default directory: %v, %v", r, err)
	}
	t.Setenv("EASYPODCAST_DIRECTORY_URL", "off")
	r, err = configureRefresher(store{})
	if err != nil || r.directoryURL != nil {
		t.Fatalf("directory was not disabled: %v, %v", r, err)
	}
	for _, address := range []string{"ftp://x.example", "https://user:pw@x.example/", "not a url"} {
		t.Setenv("EASYPODCAST_DIRECTORY_URL", address)
		if _, err := configureRefresher(store{}); err == nil ||
			err.Error() != "EASYPODCAST_DIRECTORY_URL must be an HTTP or HTTPS URL or off" {
			t.Errorf("invalid directory URL %q: %v", address, err)
		}
	}
}

func TestConfigureYouradio(t *testing.T) {
	t.Setenv("EASYPODCAST_REFRESH_INTERVAL", "")
	t.Setenv("EASYPODCAST_DIRECTORY_URL", "off")
	t.Setenv("EASYPODCAST_YOURADIO_URL", "")
	r, err := configureRefresher(store{})
	if err != nil || r.youradioURL == nil || r.youradioURL.String() != "https://api.youradio.cz/news/v2.0/shows" {
		t.Fatalf("default Youradio directory: %v, %v", r, err)
	}
	t.Setenv("EASYPODCAST_YOURADIO_URL", "off")
	r, err = configureRefresher(store{})
	if err != nil || r.youradioURL != nil {
		t.Fatalf("Youradio was not disabled: %v, %v", r, err)
	}
	for _, address := range []string{"ftp://x.example", "https://user:pw@x.example/", "not a url"} {
		t.Setenv("EASYPODCAST_YOURADIO_URL", address)
		if _, err := configureRefresher(store{}); err == nil ||
			err.Error() != "EASYPODCAST_YOURADIO_URL must be an HTTP or HTTPS URL or off" {
			t.Errorf("invalid Youradio URL %q: %v", address, err)
		}
	}
}

func TestYouradioFallback(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	const query = "VLAK\tNoCni!"
	var requests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/apple":
			_, _ = io.WriteString(w, `{"results":[
				{"feedUrl":"https://feeds.example/shared","collectionName":"Podzemní dráha"},
				{"feedUrl":"https://feeds.example/apple-title","collectionName":"VláK \t ve  TMĚ"}
			]}`)
		case "/youradio":
			requests.Add(1)
			if req.Method != http.MethodGet || req.UserAgent() != "EasyPodcast/test" {
				t.Errorf("unexpected method or User-Agent: %s %q", req.Method, req.UserAgent())
			}
			wantParams := url.Values{"search": {query}, "limit": {"25"}, "lang": {"cs"}, "tag": {"a", "b"}}
			if got := req.URL.Query(); !reflect.DeepEqual(got, wantParams) {
				t.Errorf("Youradio query = %v, want %v", got, wantParams)
			}
			_, _ = io.WriteString(w, `[
				{"rss_feed_url":"https://feeds.example/punctuation","headline":"Noční vlak"},
				{"rss_feed_url":"https://feeds.example/partial","headline":"Noční! hlídka","description":"Vlak"},
				{"headline":"Noční! vlak"},
				{"rss_feed_url":"ftp://feeds.example/invalid","headline":"Noční! vlak"},
				{"rss_feed_url":"https://feeds.example/no-title","headline":"  ","source":"Noční! vlak"},
				{"rss_feed_url":" HTTPS://FEEDS.example:443/shared#feed ","headline":"Noční! vlak"},
				{"rss_feed_url":"https://feeds.example/youradio-title","headline":"Vlak ve tmě","source":"Noční!"},
				{"rss_feed_url":" HTTPS://FEEDS.example:443/a#feed ","headline":"  Půlnoční! spoje  ",
				 "source":"  Příměstské vlaky  ","image_square_url":" https://images.example/night.jpg ",
				 "archived":true,"active":false,"visible":false,"private":true},
				{"rss_feed_url":"https://feeds.example/a","headline":"Noční! vlak"},
				{"rss_feed_url":"https://feeds.example/b","headline":"Vlak pod noční! oblohou","image_square_url":"javascript:void(0)"},
				{"rss_feed_url":"https://feeds.example/c","headline":"Půlnoční! spoje","source":"Vlak"},
				{"rss_feed_url":"https://feeds.example/d","headline":"Ranní spoj"},
				{"rss_feed_url":"https://feeds.example/d","headline":"Noční! vlak"}
			]`)
		default:
			t.Errorf("unexpected directory path %q", req.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()
	const config = "search=old&limit=50&lang=cs&tag=a&tag=b"
	r := directoryRefresher(t, upstream.URL+"/apple")
	r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio?"+config)
	got, err := r.searchDirectory(t.Context(), query)
	image := "https://images.example/night.jpg"
	want := []directoryPodcast{
		{FeedURL: "https://feeds.example/a", Title: "Půlnoční! spoje", Author: "Příměstské vlaky", ImageURL: &image},
		{FeedURL: "https://feeds.example/b", Title: "Vlak pod noční! oblohou"},
		{FeedURL: "https://feeds.example/c", Title: "Půlnoční! spoje", Author: "Vlak"},
		{FeedURL: "https://feeds.example/shared", Title: "Podzemní dráha"},
		{FeedURL: "https://feeds.example/apple-title", Title: "VláK \t ve  TMĚ"},
	}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("directory results = %+v (%v), want %+v", got, err, want)
	}
	if requests.Load() != 1 || r.youradioURL.RawQuery != config {
		t.Fatal("fallback sent the wrong number of requests or changed its configuration")
	}
}

func TestYouradioFallbackLimit(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/youradio" {
			_, _ = io.WriteString(w, `[
				{"rss_feed_url":"https://feeds.example/coral","headline":"Singing coral"},
				{"rss_feed_url":"https://feeds.example/kite","headline":"A singing kite"}
			]`)
			return
		}
		_, _ = io.WriteString(w, `{"results":[`)
		for i := range 25 {
			if i > 0 {
				_, _ = io.WriteString(w, ",")
			}
			_, _ = fmt.Fprintf(w, `{"feedUrl":"https://feeds.example/music/%d","collectionName":"Music %d"}`, i, i)
		}
		_, _ = io.WriteString(w, `]}`)
	}))
	defer upstream.Close()
	r := directoryRefresher(t, upstream.URL+"/apple")
	r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
	got, err := r.searchDirectory(t.Context(), "singing")
	if err != nil || len(got) != 25 || got[0].Title != "Singing coral" || got[1].Title != "A singing kite" {
		t.Fatalf("unexpected capped results: %+v, %v", got, err)
	}
	for i, result := range got[2:] {
		if result.Title != fmt.Sprintf("Music %d", i) {
			t.Errorf("Apple result %d: %+v", i, result)
		}
	}
}

func TestYouradioFallbackSkipped(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	const appleReply = `{"results":[
		{"feedUrl":"https://feeds.example/desk","collectionName":"Psací stůl"},
		{"feedUrl":"https://feeds.example/window","collectionName":"Ranní okno","artistName":"Studio 2"}
	]}`
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/apple":
			_, _ = io.WriteString(w, appleReply)
		case "/broken":
			w.WriteHeader(http.StatusServiceUnavailable)
		default:
			t.Errorf("unexpected directory request to %q", req.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()
	for _, tc := range []struct {
		name     string
		query    string
		disabled bool
	}{
		{"title match", "ranni okno", false},
		{"title and author match", "ranni okno studio 2", false},
		{"Youradio off", "podzim", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := directoryRefresher(t, upstream.URL+"/apple")
			if !tc.disabled {
				r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
			}
			got, err := r.searchDirectory(t.Context(), tc.query)
			want := []directoryPodcast{
				{FeedURL: "https://feeds.example/desk", Title: "Psací stůl"},
				{FeedURL: "https://feeds.example/window", Title: "Ranní okno", Author: "Studio 2"},
			}
			if err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("directory results = %+v (%v), want %+v", got, err, want)
			}
		})
	}
	t.Run("Apple failure", func(t *testing.T) {
		r := directoryRefresher(t, upstream.URL+"/broken")
		r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
		expectDirectoryFailure(t, r, "HTTP 503")
	})
	t.Run("directory off", func(t *testing.T) {
		r := newRefresher(store{}, "EasyPodcast/test", time.Hour)
		r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
		w := httptest.NewRecorder()
		newAPI(store{}, r).searchDirectory(w, httptest.NewRequest(http.MethodGet, "/api/directory?q=ranni+okno", nil))
		if w.Code != http.StatusNotFound || w.Body.String() != `{"error":"podcast directory is off"}` {
			t.Fatalf("directory off: %d %s", w.Code, w.Body.String())
		}
	})
}

func TestYouradioFallbackFailures(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	for _, tc := range []struct {
		name   string
		status int
		body   string
		reason string
	}{
		{"unavailable", 503, "", "HTTP 503"},
		{"invalid JSON", 200, "[", "invalid response"},
		{"null array", 200, "null", "invalid response"},
		{"too large", 200, strings.Repeat(" ", maxDirectoryBytes) + "[]", "response too large"},
		{"transport error", 0, "", "directory request failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				if req.URL.Path == "/apple" {
					_, _ = io.WriteString(w, `{"results":[]}`)
					return
				}
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer upstream.Close()
			r := directoryRefresher(t, upstream.URL+"/apple")
			r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
			if tc.status == 0 {
				transport := r.client.Transport
				r.client.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
					if req.URL.Path == "/youradio" {
						return nil, fmt.Errorf("confidential transport details: %s", req.URL)
					}
					return transport.RoundTrip(req)
				})
			}
			logs := recordDirectoryWarnings(t)
			w := httptest.NewRecorder()
			newAPI(store{}, r).searchDirectory(w, httptest.NewRequest(http.MethodGet, "/api/directory?q=listener-query", nil))
			if w.Code != http.StatusOK || w.Body.String() != "[]" {
				t.Fatalf("Youradio failure: %d %s", w.Code, w.Body.String())
			}
			checkDirectoryWarning(t, logs.String(), "youradio", tc.reason, r.youradioURL.Hostname())
		})
	}
}

func TestYouradioFallbackWithoutMatches(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	var requests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/apple" {
			_, _ = io.WriteString(w, `{"results":[]}`)
			return
		}
		requests.Add(1)
		_, _ = io.WriteString(w, `[{"rss_feed_url":"https://feeds.example/other","headline":"Other show"}]`)
	}))
	defer upstream.Close()
	r := directoryRefresher(t, upstream.URL+"/apple")
	r.youradioURL = directoryTestURL(t, upstream.URL+"/youradio")
	for _, tc := range []struct {
		query    string
		requests int32
	}{{"listener-query", 1}, {"%CC%81%CC%81", 0}} {
		w := httptest.NewRecorder()
		newAPI(store{}, r).searchDirectory(w, httptest.NewRequest(http.MethodGet, "/api/directory?q="+tc.query, nil))
		if got := requests.Swap(0); w.Code != http.StatusOK || w.Body.String() != "[]" || got != tc.requests {
			t.Fatalf("no matches for %q: %d %s, %d Youradio requests", tc.query, w.Code, w.Body.String(), got)
		}
	}
}

func TestYouradioFallbackClientGone(t *testing.T) {
	r := directoryRefresher(t, "https://apple.example/search")
	r.youradioURL = directoryTestURL(t, "https://youradio.example/shows")
	ctx, cancel := context.WithCancel(t.Context())
	r.client.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
		if req.URL.Host == r.directoryURL.Host {
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(
				`{"results":[{"feedUrl":"https://feeds.example/sound","collectionName":"Folding Sounds"}]}`,
			))}, nil
		}
		cancel()
		return nil, req.Context().Err()
	})
	logs := recordDirectoryWarnings(t)
	w := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/directory?q=listener-query", nil)
	newAPI(store{}, r).searchDirectory(w, request.WithContext(ctx))
	if w.Code != http.StatusBadGateway || logs.Len() != 0 {
		t.Fatalf("client gone during Youradio: %d, log %q", w.Code, logs.String())
	}
}

func TestYouradioFallbackSharesDeadline(t *testing.T) {
	r := directoryRefresher(t, "https://apple.example/search")
	r.youradioURL = directoryTestURL(t, "https://youradio.example/shows")
	logs := recordDirectoryWarnings(t)
	var appleDeadline time.Time
	r.client.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
		deadline, _ := req.Context().Deadline()
		if req.URL.Host == r.directoryURL.Host {
			appleDeadline = deadline
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(
				`{"results":[{"feedUrl":"https://feeds.example/sound","collectionName":"Folding Sounds"}]}`,
			))}, nil
		}
		if !deadline.Equal(appleDeadline) {
			t.Errorf("Youradio deadline %v differs from Apple's %v", deadline, appleDeadline)
		}
		return nil, context.DeadlineExceeded
	})
	got, err := r.searchDirectory(t.Context(), "listener-query")
	want := []directoryPodcast{{FeedURL: "https://feeds.example/sound", Title: "Folding Sounds"}}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("directory results = %+v (%v), want %+v", got, err, want)
	}
	checkDirectoryWarning(t, logs.String(), "youradio", errFeedTimeout.Error(), r.youradioURL.Hostname())
}
