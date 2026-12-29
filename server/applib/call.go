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
	URL          *string `json:"url"`
	ETag         string  `json:"etag"`
	LastModified string  `json:"last_modified"`
	Existing     []struct {
		ID           *int64  `json:"id"`
		GUID         *string `json:"guid"`
		EnclosureURL *string `json:"enclosure_url"`
	} `json:"existing"`
	Ambiguous []string `json:"ambiguous"`
	Incoming  []struct {
		GUID         *string `json:"guid"`
		EnclosureURL *string `json:"enclosure_url"`
		PublishedAt  *int64  `json:"published_at"`
	} `json:"incoming"`
	Texts       []*string           `json:"texts"`
	Query       *string             `json:"query"`
	AppleURL    *string             `json:"apple_url"`
	YouradioURL *string             `json:"youradio_url"`
	OPML        *string             `json:"opml"`
	Podcasts    []feed.Subscription `json:"podcasts"`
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
	result, large, err := l.dispatch(ctx, method, &input)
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

func (l *library) dispatch(ctx context.Context, method string, r *request) (any, bool, error) {
	switch method {
	case "normalize_url", "fetch", "thumbnail":
		if r.URL == nil {
			return nil, false, errInvalidRequest
		}
		address, err := feed.NormalizeURL(*r.URL)
		if err != nil {
			return nil, false, err
		}
		switch method {
		case "normalize_url":
			return map[string]string{"url": address.String()}, false, nil
		case "thumbnail":
			jpeg, err := l.client().Thumbnail(ctx, *r.URL)
			return map[string][]byte{"jpeg": jpeg}, false, err
		default:
			f, err := l.client().Fetch(ctx, address.String(), r.ETag, r.LastModified)
			if err != nil {
				return nil, f.Large, err
			}
			return fetchResult(f), f.Large, nil
		}
	case "match":
		result, err := match(r)
		return result, false, err
	case "normalize_texts":
		if r.Texts == nil {
			return nil, false, errInvalidRequest
		}
		for _, text := range r.Texts {
			if text == nil {
				return nil, false, errInvalidRequest
			}
			*text = feed.NormalizeSearchText(*text)
		}
		return map[string]any{"texts": r.Texts}, false, nil
	case "search_directory":
		if r.Query == nil || r.AppleURL == nil {
			return nil, false, errInvalidRequest
		}
		query := strings.TrimSpace(*r.Query)
		if utf8.RuneCountInString(query) < 2 {
			return nil, false, feed.Error("q must contain at least two characters")
		}
		apple, err := feed.NormalizeURL(*r.AppleURL)
		if err != nil {
			return nil, false, err
		}
		var youradio *url.URL
		if r.YouradioURL != nil {
			youradio, err = feed.NormalizeURL(*r.YouradioURL)
			if err != nil {
				return nil, false, err
			}
		}
		podcasts, _, err := l.client().SearchDirectory(ctx, query, apple, youradio)
		return map[string]any{"podcasts": podcasts}, false, err
	case "parse_opml":
		if r.OPML == nil {
			return nil, false, errInvalidRequest
		}
		urls, err := feed.ParseOPML(strings.NewReader(*r.OPML))
		return map[string]any{"urls": urls}, false, err
	case "export_opml":
		if r.Podcasts == nil {
			return nil, false, errInvalidRequest
		}
		for _, p := range r.Podcasts {
			if p.Title == "" || p.FeedURL == "" {
				return nil, false, errInvalidRequest
			}
		}
		opml, err := feed.ExportOPML(r.Podcasts)
		return map[string]string{"opml": string(opml)}, false, err
	default:
		return nil, false, errUnknownMethod
	}
}
