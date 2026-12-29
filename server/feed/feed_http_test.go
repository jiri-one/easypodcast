package feed

import (
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
)

func TestFeedURLCanonicalizesHostAndPort(t *testing.T) {
	for input, want := range map[string]string{
		"  https://EXample.Invalid:443/Mixed?Case=Keep#ignored ": "https://example.invalid/Mixed?Case=Keep",
		"http://EXample.Invalid:80/feed":                         "http://example.invalid/feed",
		"https://EXample.Invalid:80/feed":                        "https://example.invalid:80/feed",
		"https://[2001:DB8::A]:443/feed":                         "https://[2001:db8::a]/feed",
		"http://[FE80::1%25TestNet]:8080/feed":                   "http://[fe80::1%25TestNet]:8080/feed",
	} {
		u, err := NormalizeURL(input)
		if err != nil || u.String() != want {
			t.Errorf("NormalizeURL(%q) = %v, %v, want %s", input, u, err, want)
		}
	}
}

func TestFetchDecompressedFeedSizeLimit(t *testing.T) {
	const capBytes = 64 << 20
	feed := fixture(t, "first.xml")
	padding := bytes.Repeat([]byte(" "), 64<<10)
	var zipped bytes.Buffer
	gz, err := gzip.NewWriterLevel(&zipped, gzip.BestSpeed)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := gz.Write(feed); err != nil {
		t.Fatal(err)
	}
	for remaining := capBytes - len(feed); remaining > 0; remaining -= len(padding) {
		if _, err := gz.Write(padding[:min(remaining, len(padding))]); err != nil {
			t.Fatal(err)
		}
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	over := bytes.NewBuffer(nil)
	gz.Reset(over)
	if _, err := gz.Write(padding[:1]); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Encoding", "gzip")
		_, _ = w.Write(zipped.Bytes())
		if r.URL.Path == "/over" {
			_, _ = w.Write(over.Bytes())
		}
	}))
	defer server.Close()
	r := NewClient("EasyPodcast/test", true)
	doc, err := r.Fetch(t.Context(), server.URL, "", "", nil)
	if err != nil || doc.Document == nil || len(doc.Document.Episodes) != 2 {
		t.Fatalf("64 MiB feed was not accepted: %v", err)
	}
	if _, err := r.Fetch(t.Context(), server.URL+"/over", "", "", nil); err != errFeedTooLarge {
		t.Fatalf("oversized decompressed feed: %v", err)
	}
}

func TestPublicFeedAddress(t *testing.T) {
	for _, ip := range []string{
		"0.1.2.3", "127.0.0.1", "10.0.0.1", "172.16.0.1", "192.168.1.1", "169.254.2.1", "100.64.0.1",
		"::", "::1", "::ffff:127.0.0.1", "fe80::1%eth0", "fd01::1", "ff02::1", "64:ff9b::c0a8:101",
	} {
		addr := net.JoinHostPort(ip, "80")
		if err := publicFeedAddress("tcp", addr, nil); !errors.Is(err, errPrivateFeed) {
			t.Errorf("accepted %s: %v", addr, err)
		}
	}
	for _, ip := range []string{"8.8.8.8", "2606:4700:4700::1111"} {
		addr := net.JoinHostPort(ip, "443")
		if err := publicFeedAddress("tcp", addr, nil); err != nil {
			t.Errorf("rejected %s: %v", addr, err)
		}
	}
}

func TestFetchChecksResolvedAddressesOnRedirect(t *testing.T) {
	feed := fixture(t, "first.xml")
	var requests atomic.Int32
	private := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		requests.Add(1)
		_, _ = w.Write(feed)
	}))
	defer private.Close()
	privateHost := strings.Replace(private.URL, "127.0.0.1", "localhost", 1)
	redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		http.Redirect(w, req, privateHost, http.StatusFound)
	}))
	defer redirector.Close()
	r := NewClient("EasyPodcast/test", false)
	transport := r.HTTP.Transport.(*http.Transport)
	defer transport.CloseIdleConnections()
	guarded := transport.DialContext
	transport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr == "publisher.invalid:80" {
			return (&net.Dialer{}).DialContext(ctx, network, redirector.Listener.Addr().String())
		}
		return guarded(ctx, network, addr)
	}
	for _, target := range []string{private.URL, privateHost, "http://publisher.invalid/redirect"} {
		if _, err := r.Fetch(t.Context(), target, "", "", nil); !errors.Is(err, errPrivateFeed) {
			t.Errorf("fetch %s: %v, want %v", target, err, errPrivateFeed)
		}
	}
	if requests.Load() != 0 {
		t.Fatal("private feed was contacted")
	}
	allowed := NewClient("EasyPodcast/test", true)
	if res, err := allowed.Fetch(t.Context(), private.URL, "", "", nil); err != nil || res.Document == nil {
		t.Fatalf("private test feed with opt-out: %+v, %v", res, err)
	}
}

type feedBodyError struct{ err error }

func (r feedBodyError) Read([]byte) (int, error) { return 0, r.err }
func (r feedBodyError) Close() error             { return nil }

func TestFetchRetainsBodyReadTimeout(t *testing.T) {
	r := NewClient("EasyPodcast/test", true)
	r.HTTP.Transport = feedRoundTripFunc(func(req *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: http.StatusOK,
			Body:       feedBodyError{err: fmt.Errorf("reading fixture-secret: %w", context.DeadlineExceeded)},
			Request:    req,
		}, nil
	})
	if _, err := r.Fetch(t.Context(), "http://feed.invalid", "", "", nil); !errors.Is(err, ErrTimeout) || !IsConnection(err) {
		t.Fatalf("feed body timeout: %v", err)
	}
}

func TestFetchRetainsTLSFailure(t *testing.T) {
	publisher := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.WriteString(w, "<rss/>")
	}))
	defer publisher.Close()
	r := NewClient("EasyPodcast/test", true)
	if _, err := r.Fetch(t.Context(), publisher.URL, "", "", nil); err != Error("feed TLS certificate not accepted") {
		t.Fatalf("feed TLS verification: %v", err)
	}
}

type feedRoundTripFunc func(*http.Request) (*http.Response, error)

func (fn feedRoundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return fn(r) }

func TestFeedTransportErrors(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want Error
	}{
		{context.DeadlineExceeded, ErrTimeout},
		{&net.DNSError{IsNotFound: true}, "feed host not found"},
		{&net.DNSError{}, "feed DNS lookup failed"},
		{syscall.ECONNRESET, "feed connection reset"},
		{errInvalidRedirect, errInvalidRedirect},
		{io.ErrUnexpectedEOF, "could not read feed"},
	} {
		err := &url.Error{Op: "Get", URL: "https://feed.invalid/?token=fixture-secret", Err: tc.err}
		if got := feedTransportError(err, "could not read feed"); !errors.Is(got, tc.want) {
			t.Errorf("for %T got %q, want %q", tc.err, got, tc.want)
		}
	}
}

func TestConnectionErrors(t *testing.T) {
	for _, tc := range []struct {
		err        error
		connection bool
	}{
		{context.DeadlineExceeded, true}, {context.Canceled, true},
		{&net.DNSError{IsNotFound: true}, true}, {&net.DNSError{}, true}, {syscall.ECONNRESET, true}, {syscall.ECONNREFUSED, true},
		{&net.OpError{Op: "dial", Err: syscall.ENETUNREACH}, true},
		{io.ErrUnexpectedEOF, true}, {errInvalidRedirect, false}, {errPrivateFeed, false},
		{&net.AddrError{Err: "invalid port"}, false},
	} {
		got := feedTransportError(&url.Error{Op: "Get", Err: tc.err}, "feed request failed")
		var problem Error
		if IsConnection(got) != tc.connection || !errors.As(got, &problem) || got.Error() != problem.Error() {
			t.Errorf("%v became %v (connection %t)", tc.err, got, IsConnection(got))
		}
	}
}

func TestFetchInvalidRedirect(t *testing.T) {
	for _, location := range []string{"ftp://fixture.invalid/feed", "http://%"} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Location", location)
			w.WriteHeader(http.StatusFound)
		}))
		t.Cleanup(server.Close)
		if _, err := NewClient("EasyPodcast/test", true).Fetch(t.Context(), server.URL, "", "", nil); err == nil || IsConnection(err) {
			t.Errorf("redirect to %q: %v", location, err)
		}
	}
}

func TestFetchBrokenFeedIsNotConnection(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "<rss><channel><title>Fixture</channel>")
	}))
	defer server.Close()
	if _, err := NewClient("EasyPodcast/test", true).Fetch(t.Context(), server.URL, "", "", nil); err != errUnusableFeed || IsConnection(err) {
		t.Fatalf("got %v", err)
	}
}

func TestRedirectsKeepAddressPrivate(t *testing.T) {
	var requests, leaks int
	other := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		requests++
		if r.Referer() != "" {
			leaks++
		}
	}))
	defer other.Close()
	server := httptest.NewServer(http.RedirectHandler(other.URL, http.StatusFound))
	defer server.Close()
	client := NewClient("EasyPodcast/test", true)
	private := server.URL + "/?auth=fixture-secret"
	_, _ = client.Fetch(t.Context(), private, "", "", nil)
	_, _ = client.Thumbnail(t.Context(), private)
	address, _ := url.Parse(private)
	_ = client.fetchDirectory(t.Context(), *address, nil, nil)
	if requests != 3 || leaks != 0 {
		t.Fatalf("%d of %d requests carried the previous address", leaks, requests)
	}
}

func TestRedirectLoop(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		http.Redirect(w, r, "/again", http.StatusFound)
	}))
	defer server.Close()
	client := NewClient("EasyPodcast/test", true)
	if _, err := client.Fetch(t.Context(), server.URL, "", "", nil); err != errInvalidRedirect || requests.Load() != 10 {
		t.Errorf("feed: %v after %d requests", err, requests.Load())
	}
	if _, err := client.Thumbnail(t.Context(), server.URL); err == nil || IsConnection(err) || requests.Load() != 20 {
		t.Errorf("thumbnail: %v after %d requests", err, requests.Load())
	}
}

func TestFetchDropsUnstorableValues(t *testing.T) {
	long := strings.Repeat("x", maxFieldBytes)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/moved" {
			w.Header().Set("Location", "/feed?"+r.URL.RawQuery)
			w.WriteHeader(http.StatusMovedPermanently)
			return
		}
		w.Header().Set("ETag", "caf\xe9")
		w.Header().Set("Last-Modified", long+"x")
		_, _ = io.WriteString(w, "<rss><channel><title>Fixture</title></channel></rss>")
	}))
	defer server.Close()
	client := NewClient("EasyPodcast/test", true)
	for query, want := range map[string]string{"a": "/feed?a", long: "/moved?" + long, "\xff": "/moved?\xff"} {
		got, err := client.Fetch(t.Context(), server.URL+"/moved?"+query, "", "", nil)
		if err != nil || got.URL != server.URL+want || got.ETag != "" || got.LastModified != "" || got.Document == nil {
			t.Errorf("%.10q: %.60q, %v", query, got.URL, err)
		}
	}
}

func TestFetchHashUsesBodyAndFinalAddress(t *testing.T) {
	client := NewClient("EasyPodcast/test", true)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if path := r.URL.Query().Get("to"); path != "" {
			http.Redirect(w, r, path, http.StatusFound)
			return
		}
		if r.Header.Get("If-None-Match") == "v1" {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		_, _ = io.WriteString(w, `<rss><channel><title>Show</title><item><enclosure url="ep.mp3"/></item></channel></rss>`)
	}))
	defer server.Close()
	url := server.URL + "?to=/one/rss"
	first, err := client.Fetch(t.Context(), url, "", "", new(""))
	if err != nil || first.Document == nil || first.BodyHash == nil || *first.BodyHash == "" {
		t.Fatalf("first: %+v, %v", first, err)
	}
	for _, etag := range []string{"", "v1"} {
		same, err := client.Fetch(t.Context(), url, etag, "", first.BodyHash)
		if err != nil || same.Document != nil || same.BodyHash == nil || *same.BodyHash != *first.BodyHash {
			t.Fatalf("repeat with ETag %q: %+v, %v", etag, same, err)
		}
	}
	moved, err := client.Fetch(t.Context(), server.URL+"?to=/two/rss", "", "", first.BodyHash)
	if err != nil || moved.BodyHash == nil || *moved.BodyHash == *first.BodyHash || moved.Document == nil ||
		moved.Document.Episodes[0].EnclosureURL != server.URL+"/two/ep.mp3" {
		t.Fatalf("new base: %+v, %v", moved, err)
	}
	full, err := client.Fetch(t.Context(), url, "", "", nil)
	if err != nil || full.Document == nil || full.BodyHash != nil {
		t.Fatalf("unconditional: %+v, %v", full, err)
	}
}
