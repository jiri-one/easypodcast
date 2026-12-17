package main

import (
	"bytes"
	"context"
	"errors"
	"image"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"sync"
	"time"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const (
	thumbnailSide      = 128
	maxThumbnailSource = 16 << 20
	// Apple Podcasts caps artwork at 3000 px; a bigger image only costs memory to decode.
	maxThumbnailPixels  = 4096 * 4096
	thumbnailCacheBytes = 8 << 20
	thumbnailTimeout    = 20 * time.Second
)

var errThumbnailSource = errors.New("episode image unavailable")

// Lists show episode images at about 44 dp, so phones fetch a few kilobytes
// from here instead of the publisher's full image.
type thumbnails struct {
	client    http.Client
	userAgent string
	slots     chan struct{}
	mu        sync.Mutex
	cache     map[string][]byte
	order     []string
	size      int
}

func newThumbnails(client http.Client, userAgent string) *thumbnails {
	// Two decodes at a time bound the memory full-size images take.
	return &thumbnails{client: client, userAgent: userAgent, slots: make(chan struct{}, 2), cache: map[string][]byte{}}
}

func (t *thumbnails) get(ctx context.Context, source string) ([]byte, error) {
	if data, ok := t.cached(source); ok {
		return data, nil
	}
	select {
	case t.slots <- struct{}{}:
		defer func() { <-t.slots }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if data, ok := t.cached(source); ok {
		return data, nil
	}
	body, err := t.fetch(ctx, source)
	if err != nil {
		return nil, err
	}
	data, err := thumbnail(body)
	if err != nil {
		return nil, err
	}
	t.keep(source, data)
	return data, nil
}

func (t *thumbnails) cached(source string) ([]byte, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	data, ok := t.cache[source]
	return data, ok
}

func (t *thumbnails) keep(source string, data []byte) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, ok := t.cache[source]; ok {
		return
	}
	t.cache[source] = data
	t.order = append(t.order, source)
	t.size += len(data)
	for t.size > thumbnailCacheBytes {
		oldest := t.order[0]
		t.order = t.order[1:]
		t.size -= len(t.cache[oldest])
		delete(t.cache, oldest)
	}
}

func (t *thumbnails) fetch(ctx context.Context, source string) ([]byte, error) {
	u, err := feedURL(source)
	if err != nil {
		return nil, errThumbnailSource
	}
	ctx, cancel := context.WithTimeout(ctx, thumbnailTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return nil, errThumbnailSource
	}
	req.Header.Set("User-Agent", t.userAgent)
	resp, err := t.client.Do(req)
	if err != nil {
		return nil, errThumbnailSource
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || resp.ContentLength > maxThumbnailSource {
		return nil, errThumbnailSource
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxThumbnailSource+1))
	if err != nil || len(body) > maxThumbnailSource {
		return nil, errThumbnailSource
	}
	return body, nil
}

func thumbnail(body []byte) ([]byte, error) {
	config, _, err := image.DecodeConfig(bytes.NewReader(body))
	if err != nil || config.Width <= 0 || config.Height <= 0 || config.Width*config.Height > maxThumbnailPixels {
		return nil, errThumbnailSource
	}
	source, _, err := image.Decode(bytes.NewReader(body))
	if err != nil {
		return nil, errThumbnailSource
	}
	bounds := source.Bounds()
	width, height := bounds.Dx(), bounds.Dy()
	if width > thumbnailSide || height > thumbnailSide {
		if width >= height {
			width, height = thumbnailSide, max(1, (height*thumbnailSide+width/2)/width)
		} else {
			width, height = max(1, (width*thumbnailSide+height/2)/height), thumbnailSide
		}
	}
	target := image.NewRGBA(image.Rect(0, 0, width, height))
	draw.Draw(target, target.Bounds(), image.White, image.Point{}, draw.Src)
	draw.BiLinear.Scale(target, target.Bounds(), source, bounds, draw.Over, nil)
	var out bytes.Buffer
	if err := jpeg.Encode(&out, target, &jpeg.Options{Quality: 80}); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}
