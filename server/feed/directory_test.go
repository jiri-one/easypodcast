package feed

import (
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"sync/atomic"
	"testing"
)

func directoryTestURL(t *testing.T, address string) *url.URL {
	t.Helper()
	u, err := NormalizeURL(address)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestDirectoryWithoutFetchSlot(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, `{"results":[]}`)
	}))
	defer upstream.Close()
	r := NewClient("EasyPodcast/test", true)
	for range cap(r.slots) {
		r.slots <- struct{}{}
	}
	results, fallbackErr, err := r.SearchDirectory(t.Context(), "test", directoryTestURL(t, upstream.URL), nil)
	if err != nil || fallbackErr != nil || len(results) != 0 {
		t.Fatalf("directory response: %v, %v, %v", results, fallbackErr, err)
	}
}

func TestYouradioFallback(t *testing.T) {
	r := NewClient("EasyPodcast/test", true)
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
	apple := directoryTestURL(t, upstream.URL+"/apple")
	youradio := directoryTestURL(t, upstream.URL+"/youradio?"+config)
	got, fallbackErr, err := r.SearchDirectory(t.Context(), query, apple, youradio)
	if fallbackErr != nil {
		t.Fatal(fallbackErr)
	}
	image := "https://images.example/night.jpg"
	want := []DirectoryPodcast{
		{FeedURL: "https://feeds.example/a", Title: "Půlnoční! spoje", Author: "Příměstské vlaky", ImageURL: &image},
		{FeedURL: "https://feeds.example/b", Title: "Vlak pod noční! oblohou"},
		{FeedURL: "https://feeds.example/c", Title: "Půlnoční! spoje", Author: "Vlak"},
		{FeedURL: "https://feeds.example/shared", Title: "Podzemní dráha"},
		{FeedURL: "https://feeds.example/apple-title", Title: "VláK \t ve  TMĚ"},
	}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("directory results = %+v (%v), want %+v", got, err, want)
	}
	if requests.Load() != 1 || youradio.RawQuery != config {
		t.Fatal("fallback sent the wrong number of requests or changed its configuration")
	}
}

func TestYouradioFallbackLimit(t *testing.T) {
	r := NewClient("EasyPodcast/test", true)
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
	apple := directoryTestURL(t, upstream.URL+"/apple")
	youradio := directoryTestURL(t, upstream.URL+"/youradio")
	got, fallbackErr, err := r.SearchDirectory(t.Context(), "singing", apple, youradio)
	if fallbackErr != nil {
		t.Fatal(fallbackErr)
	}
	if err != nil || len(got) != 25 || got[0].Title != "Singing coral" || got[1].Title != "A singing kite" {
		t.Fatalf("unexpected capped results: %+v, %v", got, err)
	}
	for i, result := range got[2:] {
		if result.Title != fmt.Sprintf("Music %d", i) {
			t.Errorf("Apple result %d: %+v", i, result)
		}
	}
}
