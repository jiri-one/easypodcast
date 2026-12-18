package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"image"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"runtime/debug"
	"sync"
	"time"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const (
	thumbnailSide      = 128
	maxThumbnailSource = 16 << 20
	// Apple Podcasts caps artwork at 3000 px; a bigger image only costs memory to decode.
	maxThumbnailPixels = 4096 * 4096
	// Each progressive scan decodes the whole image again; encoders write about ten.
	maxJPEGScans        = 64
	thumbnailCacheBytes = 8 << 20
	thumbnailTimeout    = 20 * time.Second
)

var errThumbnailSource = errors.New("episode image unavailable")

// A podcast's episode list shows episode images at 52 dp, so phones fetch a few
// kilobytes from here instead of the publisher's full image.
type thumbnails struct {
	client    http.Client
	userAgent string
	slots     chan struct{}
	// A large image takes hundreds of megabytes to decode on a server without swap.
	decoding sync.Mutex
	mu       sync.Mutex
	cache    map[string][]byte
	order    []string
	size     int
}

func newThumbnails(client http.Client, userAgent string) *thumbnails {
	// Two fetches at a time, so one slow publisher does not hold up the rest.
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
	data, err := t.decode(body)
	if err != nil {
		return nil, err
	}
	t.keep(source, data)
	return data, nil
}

func (t *thumbnails) decode(body []byte) ([]byte, error) {
	t.decoding.Lock()
	defer t.decoding.Unlock()
	// Without this the garbage collector lets a burst of decodes pile up to
	// twice their size before it returns anything.
	defer debug.FreeOSMemory()
	return thumbnail(body)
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
	ctx, cancel := context.WithTimeout(ctx, thumbnailTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, source, nil)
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
	config, format, err := image.DecodeConfig(bytes.NewReader(body))
	if err != nil || config.Width <= 0 || config.Height <= 0 || config.Width*config.Height > maxThumbnailPixels {
		return nil, errThumbnailSource
	}
	var exif []byte
	if format == "jpeg" {
		var scans int
		if exif, scans = jpegHeader(body); scans > maxJPEGScans {
			return nil, errThumbnailSource
		}
	}
	source, _, err := image.Decode(bytes.NewReader(body))
	if err != nil {
		return nil, errThumbnailSource
	}
	// Rows crop covers to a square, so cropping here keeps wide images sharp.
	bounds := source.Bounds()
	side := min(bounds.Dx(), bounds.Dy())
	offset := image.Pt((bounds.Dx()-side)/2, (bounds.Dy()-side)/2)
	crop := image.Rect(0, 0, side, side).Add(bounds.Min.Add(offset))
	size := min(side, thumbnailSide)
	target := image.NewRGBA(image.Rect(0, 0, size, size))
	draw.Draw(target, target.Bounds(), image.White, image.Point{}, draw.Src)
	draw.BiLinear.Scale(target, target.Bounds(), source, crop, draw.Over, nil)
	target = oriented(target, tiffOrientation(exif))
	var out bytes.Buffer
	if err := jpeg.Encode(&out, target, &jpeg.Options{Quality: 80}); err != nil {
		return nil, err
	}
	// The cache counts lengths, so drop the buffer's spare capacity.
	return bytes.Clone(out.Bytes()), nil
}

// Viewers, Flutter's decoder among them, turn a JPEG by its EXIF orientation;
// Go's decoder does not. Scans are counted only after the metadata, which may
// hold any bytes.
func jpegHeader(body []byte) (exif []byte, scans int) {
	i := 2
	for i+4 <= len(body) && body[i] == 0xff {
		marker := body[i+1]
		if marker == 0xff {
			i++
			continue
		}
		length := int(binary.BigEndian.Uint16(body[i+2:]))
		end := i + 2 + length
		// 00 and d0–d9 have no length, so skipping one could hide scans; da starts them.
		if marker == 0 || marker >= 0xd0 && marker <= 0xda || length < 2 || end > len(body) {
			break
		}
		if segment := body[i+4 : end]; exif == nil && marker == 0xe1 && bytes.HasPrefix(segment, []byte("Exif\x00\x00")) {
			exif = segment[6:]
		}
		i = end
	}
	return exif, bytes.Count(body[i:], []byte{0xff, 0xda})
}

func tiffOrientation(tiff []byte) int {
	var order binary.ByteOrder
	switch {
	case bytes.HasPrefix(tiff, []byte("II*\x00")):
		order = binary.LittleEndian
	case bytes.HasPrefix(tiff, []byte("MM\x00*")):
		order = binary.BigEndian
	default:
		return 1
	}
	if len(tiff) < 8 {
		return 1
	}
	ifd := int(order.Uint32(tiff[4:]))
	if ifd < 8 || ifd > len(tiff)-2 {
		return 1
	}
	end := ifd + 2 + 12*int(order.Uint16(tiff[ifd:]))
	for entry := ifd + 2; entry < end && entry+12 <= len(tiff); entry += 12 {
		if order.Uint16(tiff[entry:]) == 0x0112 {
			return int(order.Uint16(tiff[entry+8:]))
		}
	}
	return 1
}

// The middle square of the stored image is also the middle square of the
// turned one, so the thumbnail can be turned after scaling.
func oriented(square *image.RGBA, orientation int) *image.RGBA {
	if orientation < 2 || orientation > 8 {
		return square
	}
	last := square.Bounds().Dx() - 1
	out := image.NewRGBA(square.Bounds())
	for y := 0; y <= last; y++ {
		for x := 0; x <= last; x++ {
			sx, sy := x, y
			switch orientation {
			case 2:
				sx = last - x
			case 3:
				sx, sy = last-x, last-y
			case 4:
				sy = last - y
			case 5:
				sx, sy = y, x
			case 6:
				sx, sy = y, last-x
			case 7:
				sx, sy = last-y, last-x
			case 8:
				sx, sy = last-y, x
			}
			out.SetRGBA(x, y, square.RGBAAt(sx, sy))
		}
	}
	return out
}
