package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/jiri-one/easypodcast/server/feed"
)

const userAgent = "EasyPodcast (+https://github.com/jiri-one/easypodcast)"

var app = newLibrary()

type library struct {
	client       func() *feed.Client
	fetchTimeout time.Duration
	mu           sync.Mutex
	ctx          context.Context
	stop         context.CancelFunc
}

func newLibrary() *library {
	ctx, stop := context.WithCancel(context.Background())
	return &library{
		ctx: ctx, stop: stop, fetchTimeout: 80 * time.Second,
		client: sync.OnceValue(func() *feed.Client {
			c := feed.NewClient(userAgent, true)
			transport := c.HTTP.Transport.(*http.Transport)
			transport.Proxy = http.ProxyFromEnvironment
			transport.DisableKeepAlives = true
			return c
		}),
	}
}

func (l *library) cancel() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.stop()
	l.ctx, l.stop = context.WithCancel(context.Background())
}

type request struct {
	URL          string          `json:"url"`
	ETag         string          `json:"etag"`
	LastModified string          `json:"last_modified"`
	BodyHash     *string         `json:"body_hash"`
	Existing     []feed.Identity `json:"existing"`
	Ambiguous    []string        `json:"ambiguous"`
	Incoming     []struct {
		GUID         string `json:"guid"`
		EnclosureURL string `json:"enclosure_url"`
		PublishedAt  *int64 `json:"published_at"`
	} `json:"incoming"`
	Texts       []string            `json:"texts"`
	Query       string              `json:"query"`
	AppleURL    string              `json:"apple_url"`
	YouradioURL string              `json:"youradio_url"`
	OPML        string              `json:"opml"`
	Podcasts    []feed.Subscription `json:"podcasts"`
	large       bool
}

var errInvalidRequest = errors.New("invalid request")
var errUnknownMethod = errors.New("unknown method")

func (l *library) call(method, payload string) (reply []byte, large bool) {
	defer func() {
		if recover() != nil {
			reply = errorReply("internal", "feed library panic")
		}
	}()
	l.mu.Lock()
	ctx := l.ctx
	l.mu.Unlock()
	if method == "fetch" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, l.fetchTimeout)
		defer cancel()
	}
	var input request
	if !utf8.ValidString(payload) || json.Unmarshal([]byte(payload), &input) != nil {
		return errorReply("internal", errInvalidRequest.Error()), false
	}
	result, err := l.dispatch(ctx, method, &input)
	large = input.large
	if err != nil {
		kind := "feed"
		switch {
		case errors.Is(err, errInvalidRequest), errors.Is(err, errUnknownMethod):
			kind = "internal"
		case feed.IsConnection(err):
			kind = "connection"
		}
		return errorReply(kind, err.Error()), large
	}
	reply, err = json.Marshal(map[string]any{"result": result})
	if err != nil {
		return errorReply("internal", "could not encode reply"), large
	}
	switch ctx.Err() {
	case context.DeadlineExceeded:
		return errorReply("connection", feed.ErrTimeout.Error()), large
	case context.Canceled:
		return errorReply("connection", "feed request canceled"), large
	}
	return reply, large
}

func errorReply(kind, message string) []byte {
	reply, _ := json.Marshal(map[string]any{"error": map[string]string{"kind": kind, "message": message}})
	return reply
}

func (l *library) dispatch(ctx context.Context, method string, r *request) (any, error) {
	switch method {
	case "normalize_url", "fetch", "thumbnail":
		address, err := feed.NormalizeURL(r.URL)
		if err != nil {
			return nil, err
		}
		switch method {
		case "normalize_url":
			return map[string]string{"url": address.String()}, nil
		case "thumbnail":
			jpeg, err := l.client().Thumbnail(ctx, r.URL)
			return map[string][]byte{"jpeg": jpeg}, err
		default:
			var previous []string
			if r.BodyHash != nil {
				previous = []string{*r.BodyHash}
			}
			f, err := l.client().Fetch(ctx, address.String(), r.ETag, r.LastModified, previous...)
			r.large = f.Large
			if err != nil {
				return nil, err
			}
			result := fetchResult(f)
			if r.BodyHash != nil {
				result["body_hash"] = f.BodyHash
			}
			return result, nil
		}
	case "match":
		return match(r)
	case "normalize_texts":
		for i, text := range r.Texts {
			r.Texts[i] = feed.NormalizeSearchText(text)
		}
		return map[string]any{"texts": r.Texts}, nil
	case "search_directory":
		query := strings.TrimSpace(r.Query)
		if utf8.RuneCountInString(query) < 2 {
			return nil, feed.Error("q must contain at least two characters")
		}
		apple, err := feed.NormalizeURL(r.AppleURL)
		if err != nil {
			return nil, err
		}
		var youradio *url.URL
		if r.YouradioURL != "" {
			youradio, err = feed.NormalizeURL(r.YouradioURL)
			if err != nil {
				return nil, err
			}
		}
		podcasts, _, err := l.client().SearchDirectory(ctx, query, apple, youradio)
		return map[string]any{"podcasts": podcasts}, err
	case "parse_opml":
		urls, err := feed.ParseOPML(strings.NewReader(r.OPML))
		return map[string]any{"urls": urls}, err
	case "export_opml":
		opml, err := feed.ExportOPML(r.Podcasts)
		return map[string]string{"opml": string(opml)}, err
	default:
		return nil, errUnknownMethod
	}
}
