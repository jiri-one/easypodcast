package feed

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/mmcdole/gofeed"
)

const FetchSlots = 8
const fetchTimeout = 60 * time.Second
const maxFeedBytes = 64 << 20
const largeFeedBytes = 8 << 20
const maxFieldBytes = 2 << 10
const maxAddressBytes = 8 << 10

const (
	errInvalidFeedURL  = Error("feed_url must be an HTTP or HTTPS URL without credentials")
	errInvalidRedirect = Error("invalid feed redirect")
	errPrivateFeed     = Error("feed address is not public")
	ErrTimeout         = Error("feed request timed out")
)

type Error string

func (e Error) Error() string { return string(e) }

type Document struct {
	Title       string
	Author      string
	Description string
	ImageURL    *string
	Link        *string
	Episodes    []Episode
}

type Episode struct {
	GUID            string     `json:"guid"`
	Title           string     `json:"title"`
	PublishedAt     *time.Time `json:"published_at"`
	DurationSeconds *int64     `json:"duration_s"`
	EnclosureURL    string     `json:"enclosure_url"`
	EnclosureType   *string    `json:"enclosure_type"`
	EnclosureLength *int64     `json:"enclosure_length"`
	Link            *string    `json:"link"`
	ImageURL        *string    `json:"image_url"`
	Description     string     `json:"description"`
}

type Response struct {
	URL          string
	ETag         string
	LastModified string
	BodyHash     *string
	Document     *Document
}

func NormalizeURL(raw string) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil {
		return nil, errInvalidFeedURL
	}
	host, port := u.Hostname(), u.Port()
	name, zone, zoned := strings.Cut(host, "%")
	host = strings.ToLower(name)
	if zoned {
		host += "%" + zone
	}
	if port == "80" && u.Scheme == "http" || port == "443" && u.Scheme == "https" {
		port = ""
	}
	switch {
	case port != "":
		u.Host = net.JoinHostPort(host, port)
	case strings.HasPrefix(u.Host, "["):
		u.Host = "[" + host + "]"
	default:
		u.Host = host
	}
	u.Fragment = ""
	u.RawFragment = ""
	return u, nil
}

type Client struct {
	HTTP       http.Client
	userAgent  string
	slots      chan struct{}
	parsers    chan struct{}
	reserved   chan struct{}
	large      chan struct{}
	thumbnails *thumbnails
}

func NewClient(userAgent string, allowPrivate bool) *Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	dialer := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	if !allowPrivate {
		dialer.Control = publicFeedAddress
	}
	transport.DialContext = dialer.DialContext
	client := &Client{
		HTTP: http.Client{Transport: transport, CheckRedirect: checkRedirect}, userAgent: userAgent,
		slots: make(chan struct{}, FetchSlots), parsers: make(chan struct{}, 2),
		reserved: make(chan struct{}, 1), large: make(chan struct{}, 1),
	}
	client.thumbnails = newThumbnails(&client.HTTP, userAgent)
	return client
}

func checkRedirect(req *http.Request, via []*http.Request) error {
	// net/http sends the next host the whole previous address, which can hold a private feed's key.
	req.Header.Del("Referer")
	if len(via) >= 10 {
		return errInvalidRedirect
	}
	return nil
}

// Slow response bodies must leave a parser available for the listener.
func (r Client) Background() *Client {
	r.reserved = nil
	return &r
}

func publicFeedAddress(_, address string, _ syscall.RawConn) error {
	endpoint, err := netip.ParseAddrPort(address)
	if err != nil {
		return errPrivateFeed
	}
	ip := endpoint.Addr().Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return errPrivateFeed
	}
	nonPublicFeedNetworks := []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),
		netip.MustParsePrefix("100.64.0.0/10"),
		netip.MustParsePrefix("192.0.0.0/24"),
		netip.MustParsePrefix("198.18.0.0/15"),
		netip.MustParsePrefix("240.0.0.0/4"),
		netip.MustParsePrefix("::/96"),
		netip.MustParsePrefix("64:ff9b::/96"),
		netip.MustParsePrefix("64:ff9b:1::/48"),
		netip.MustParsePrefix("2002::/16"),
	}

	for _, network := range nonPublicFeedNetworks {
		if network.Contains(ip) {
			return errPrivateFeed
		}
	}
	return nil
}

type connectionError struct{ problem Error }

func (e connectionError) Error() string { return e.problem.Error() }
func (e connectionError) Unwrap() error { return e.problem }

func IsConnection(err error) bool {
	var connection connectionError
	return errors.As(err, &connection) || errors.Is(err, context.Canceled)
}

func feedTransportError(err error, fallback Error) error {
	var network net.Error
	var address *net.AddrError
	var request *url.Error
	var dns *net.DNSError
	var cert *tls.CertificateVerificationError
	var hostname x509.HostnameError
	var unknownCA x509.UnknownAuthorityError
	var invalidCert x509.CertificateInvalidError
	switch {
	case errors.Is(err, errInvalidRedirect):
		return errInvalidRedirect
	case errors.Is(err, errPrivateFeed):
		return errPrivateFeed
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &network) && network.Timeout():
		return connectionError{ErrTimeout}
	case errors.As(err, &dns):
		if dns.IsNotFound {
			return connectionError{"feed host not found"}
		}
		return connectionError{"feed DNS lookup failed"}
	case errors.As(err, &cert), errors.As(err, &hostname), errors.As(err, &unknownCA), errors.As(err, &invalidCert):
		return Error("feed TLS certificate not accepted")
	case errors.Is(err, syscall.ECONNREFUSED):
		return connectionError{"feed connection refused"}
	case errors.Is(err, syscall.ECONNRESET):
		return connectionError{"feed connection reset"}
	case errors.Is(err, context.Canceled):
		return connectionError{fallback}
	case fallback == errUnusableFeed, errors.As(err, &address):
		return fallback
	// net/http reports a malformed Location before calling CheckRedirect.
	case errors.As(err, &request) && (strings.HasPrefix(request.Err.Error(), "failed to parse Location header") ||
		strings.HasPrefix(request.Err.Error(), "unsupported protocol scheme")):
		return fallback
	default:
		return connectionError{fallback}
	}
}

// Only the app keeps a body hash. Pass an empty string on its first fetch.
func (r *Client) Fetch(ctx context.Context, address, etag, lastModified string, previousHash ...*string) (Response, error) {
	select {
	case r.slots <- struct{}{}:
		defer func() { <-r.slots }()
	case <-ctx.Done():
		return Response{}, feedTransportError(ctx.Err(), "feed request canceled")
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	canonical := address
	permanent := true
	client := r.HTTP
	client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		u, err := NormalizeURL(req.URL.String())
		if err != nil {
			return errInvalidRedirect
		}
		code, target := req.Response.StatusCode, storable(u.String())
		permanent = permanent && target != "" && (code == http.StatusMovedPermanently || code == http.StatusPermanentRedirect)
		if permanent {
			canonical = target
		}
		return checkRedirect(req, via)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return Response{}, Error("invalid feed URL")
	}
	req.Header.Set("User-Agent", r.userAgent)
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}
	if lastModified != "" {
		req.Header.Set("If-Modified-Since", lastModified)
	}
	deadline := time.Now().Add(fetchTimeout)
	timer := time.AfterFunc(fetchTimeout, cancel)
	defer timer.Stop()
	resp, err := client.Do(req)
	if err != nil {
		if !timer.Stop() {
			err = context.DeadlineExceeded
		}
		return Response{}, feedTransportError(err, "feed request failed")
	}
	defer resp.Body.Close()
	result := Response{URL: canonical, ETag: storable(resp.Header.Get("ETag")), LastModified: storable(resp.Header.Get("Last-Modified"))}
	if len(previousHash) > 0 {
		result.BodyHash = previousHash[0]
	}
	if resp.StatusCode == http.StatusNotModified && (etag != "" || lastModified != "") {
		if result.ETag == "" {
			result.ETag = etag
		}
		if result.LastModified == "" {
			result.LastModified = lastModified
		}
		return result, nil
	}
	if resp.StatusCode != http.StatusOK {
		return Response{}, Error(fmt.Sprintf("feed returned HTTP %d", resp.StatusCode))
	}
	if resp.ContentLength > maxFeedBytes {
		return result, errFeedTooLarge
	}
	// Pause the feed budget in the queue, but never the caller's deadline.
	if !timer.Stop() {
		return Response{}, connectionError{ErrTimeout}
	}
	remaining := time.Until(deadline)
	select {
	case r.parsers <- struct{}{}:
		defer func() { <-r.parsers }()
	case r.reserved <- struct{}{}:
		defer func() { <-r.reserved }()
	case <-ctx.Done():
		return Response{}, feedTransportError(ctx.Err(), "feed request canceled")
	}
	timer.Reset(remaining)
	err = r.parseFeedBody(ctx, resp, &result)
	if !timer.Stop() {
		err = connectionError{ErrTimeout}
	}
	return result, err
}

func (r *Client) parseFeedBody(ctx context.Context, resp *http.Response, result *Response) error {
	body, err := io.ReadAll(io.LimitReader(resp.Body, largeFeedBytes+1))
	if err != nil {
		return feedTransportError(err, "could not read feed")
	}
	if len(body) > largeFeedBytes {
		select {
		case r.large <- struct{}{}:
			defer func() { <-r.large }()
		case <-ctx.Done():
			return feedTransportError(ctx.Err(), "feed request canceled")
		}
		buffer := bytes.NewBuffer(body)
		if _, err := buffer.ReadFrom(io.LimitReader(resp.Body, int64(maxFeedBytes+1-len(body)))); err != nil {
			return feedTransportError(err, "could not read feed")
		}
		body = buffer.Bytes()
	}
	if result.BodyHash != nil {
		if len(body) > maxFeedBytes {
			return errFeedTooLarge
		}
		// Relative links depend on the final URL, even after a temporary redirect.
		h := sha256.New()
		io.WriteString(h, resp.Request.URL.String()+"\x00")
		h.Write(body)
		digest := hex.EncodeToString(h.Sum(nil))
		if digest == *result.BodyHash {
			if err := ctx.Err(); err != nil {
				return feedTransportError(err, "feed request canceled")
			}
			return nil
		}
		result.BodyHash = &digest
	}
	result.Document, err = parseFeed(ctx, body, resp.Request.URL)
	return err
}

// PostgreSQL can neither index longer values nor store invalid UTF-8.
func storable(value string) string {
	if len(value) > maxFieldBytes || !utf8.ValidString(value) {
		return ""
	}
	return value
}

func clip(s string, limit int) string {
	if len(s) <= limit {
		return s
	}
	for limit > 0 && !utf8.RuneStart(s[limit]) {
		limit--
	}
	return s[:limit]
}

func parseFeed(ctx context.Context, body []byte, base *url.URL) (*Document, error) {
	f, err := boundedFeed(ctx, body)
	if err != nil {
		return nil, err
	}
	result := &Document{}
	result.Title = clip(strings.TrimSpace(f.Title), maxFieldBytes)
	result.Description = plainText(f.Description, base)
	result.Link = resolveLink(base, f.Link)
	if len(f.Authors) > 0 {
		result.Author = clip(f.Authors[0].Name, maxFieldBytes)
	}
	if f.Image != nil {
		result.ImageURL = resolveLink(base, f.Image.URL)
	}
	size := 0
	for _, item := range f.Items {
		if err := ctx.Err(); err != nil {
			return nil, feedTransportError(err, "feed request canceled")
		}
		enclosure, address := mediaEnclosure(base, item.Enclosures)
		if enclosure == nil {
			continue
		}
		description := item.Description
		if item.Content != "" {
			description = item.Content
		}
		e := Episode{
			GUID: storable(strings.TrimSpace(item.GUID)), Title: clip(item.Title, maxFieldBytes), PublishedAt: item.PublishedParsed,
			EnclosureURL: address, EnclosureType: nonempty(clip(enclosure.Type, maxFieldBytes)),
			EnclosureLength: nonnegativeInt(enclosure.Length), Link: resolveLink(base, item.Link),
			Description: plainText(description, base)}
		if item.Image != nil {
			e.ImageURL = resolveLink(base, item.Image.URL)
		}
		if item.ITunesExt != nil {
			e.DurationSeconds = durationSeconds(item.ITunesExt.Duration)
		}
		// A long base address in every link can outgrow the feed itself.
		for _, text := range []*string{&e.EnclosureURL, &e.Description, e.Link, e.ImageURL} {
			if text != nil {
				size += len(*text)
			}
		}
		if size > maxFeedBytes {
			return nil, errFeedTooLarge
		}
		result.Episodes = append(result.Episodes, e)
	}
	if err := ctx.Err(); err != nil {
		return nil, feedTransportError(err, "feed request canceled")
	}
	return result, nil
}

func mediaEnclosure(base *url.URL, enclosures []*gofeed.Enclosure) (*gofeed.Enclosure, string) {
	var fallback *gofeed.Enclosure
	var fallbackURL string
	for _, enclosure := range enclosures {
		address := resolveLink(base, enclosure.URL)
		if address == nil {
			continue
		}
		mediaType, _, err := mime.ParseMediaType(enclosure.Type)
		if err != nil && mediaType == "" {
			mediaType = strings.ToLower(strings.TrimSpace(enclosure.Type))
		}
		if strings.HasPrefix(mediaType, "audio/") || strings.HasPrefix(mediaType, "video/") ||
			mediaType == "application/ogg" {
			return enclosure, *address
		}
		resolved, _ := url.Parse(*address)
		switch strings.ToLower(path.Ext(resolved.Path)) {
		case ".mp3", ".m4a", ".m4b", ".m4v", ".aac", ".ogg", ".oga", ".opus", ".flac", ".wav", ".mp4", ".webm", ".mov":
			return enclosure, *address
		case ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".avif", ".bmp", ".tif", ".tiff", ".html", ".htm", ".txt":
			continue
		}
		if fallback == nil && !strings.HasPrefix(mediaType, "image/") && !strings.HasPrefix(mediaType, "text/") {
			fallback, fallbackURL = enclosure, *address
		}
	}
	return fallback, fallbackURL
}

func resolveLink(base *url.URL, value string) *string {
	value = strings.TrimSpace(value)
	if value == "" {
		return nil
	}
	ref, err := base.Parse(value)
	if err != nil || (ref.Scheme != "http" && ref.Scheme != "https") || ref.Hostname() == "" || ref.User != nil {
		return nil
	}
	resolved := ref.String()
	if len(resolved) > maxAddressBytes {
		return nil
	}
	return &resolved
}

func nonempty(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func nonnegativeInt(s string) *int64 {
	n, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
	if err != nil || n < 0 {
		return nil
	}
	return &n
}

func durationSeconds(value string) *int64 {
	parts := strings.Split(value, ":")
	if len(parts) == 1 {
		n := nonnegativeInt(value)
		if n == nil || *n == 0 {
			return nil
		}
		return n
	}
	if len(parts) > 3 {
		return nil
	}
	var seconds int64
	for i, part := range parts {
		n := nonnegativeInt(part)
		if n == nil || *n >= 60 && i > 0 || *n > 1<<31 {
			return nil
		}
		seconds = seconds*60 + *n
	}
	if seconds == 0 {
		return nil
	}
	return &seconds
}
