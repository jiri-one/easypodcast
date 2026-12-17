package main

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

// A 300×150 lossy WebP of one gray that decodes to luma 50.
const webpCover = "UklGRowAAABXRUJQVlA4IIAAAABwDQCdASosAZYAPtFosVMoJiSioCgBABoJaW7hdrEbQAnsA99snIe+2TkPfbJyHvtk5D32ych77ZOQ99snIe+2TkPfbJyHvtk5D32ych77ZOQ99snIe+2TkPfbJyHvtk5D32ych77ZOQ99snIe+2TkPfasAAD+/2puAAAAAAAAAA=="

func encodedImage(t *testing.T, encode func(*bytes.Buffer, image.Image) error, img image.Image) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func encodePNG(b *bytes.Buffer, img image.Image) error  { return png.Encode(b, img) }
func encodeJPEG(b *bytes.Buffer, img image.Image) error { return jpeg.Encode(b, img, nil) }
func encodeGIF(b *bytes.Buffer, img image.Image) error  { return gif.Encode(b, img, nil) }

func filled(img draw.Image, c color.Color) image.Image {
	draw.Draw(img, img.Bounds(), image.NewUniform(c), image.Point{}, draw.Src)
	return img
}

func TestThumbnail(t *testing.T) {
	webp, err := base64.StdEncoding.DecodeString(webpCover)
	if err != nil {
		t.Fatal(err)
	}
	gray := color.Gray{Y: 200}
	for _, tc := range []struct {
		name          string
		body          []byte
		width, height int
		luma          uint8
	}{
		{"wide JPEG", encodedImage(t, encodeJPEG, filled(image.NewRGBA(image.Rect(0, 0, 512, 256)), gray)), 128, 64, 200},
		{"tall PNG", encodedImage(t, encodePNG, filled(image.NewGray(image.Rect(0, 0, 100, 400)), gray)), 32, 128, 200},
		{"small transparent PNG", encodedImage(t, encodePNG, image.NewNRGBA(image.Rect(0, 0, 60, 90))), 60, 90, 255},
		{"GIF", encodedImage(t, encodeGIF, image.NewPaletted(image.Rect(0, 0, 300, 300), color.Palette{gray})), 128, 128, 200},
		{"WebP", webp, 128, 64, 50},
	} {
		t.Run(tc.name, func(t *testing.T) {
			data, err := thumbnail(tc.body)
			if err != nil {
				t.Fatal(err)
			}
			img, err := jpeg.Decode(bytes.NewReader(data))
			if err != nil {
				t.Fatal(err)
			}
			if got := img.Bounds().Size(); got != image.Pt(tc.width, tc.height) {
				t.Fatalf("size %v, want %dx%d", got, tc.width, tc.height)
			}
			luma := color.GrayModel.Convert(img.At(tc.width/2, tc.height/2)).(color.Gray).Y
			if d := int(luma) - int(tc.luma); d < -8 || d > 8 {
				t.Fatalf("luma %d, want about %d", luma, tc.luma)
			}
		})
	}
	tooLarge := encodedImage(t, encodePNG, image.NewGray(image.Rect(0, 0, maxThumbnailPixels/1024+1, 1024)))
	for name, body := range map[string][]byte{"too many pixels": tooLarge, "not an image": []byte("<html></html>")} {
		if _, err := thumbnail(body); !errors.Is(err, errThumbnailSource) {
			t.Errorf("%s: got %v", name, err)
		}
	}
}

func TestThumbnailFetch(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	cover := encodedImage(t, encodePNG, image.NewGray(image.Rect(0, 0, 256, 256)))
	var hits atomic.Int32
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if agent := r.Header.Get("User-Agent"); agent != "EasyPodcast/test" {
			t.Errorf("User-Agent %q", agent)
		}
		switch r.URL.Path {
		case "/cover.png":
			_, _ = w.Write(cover)
		case "/gone.png":
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write(cover)
		case "/huge.png":
			_, _ = w.Write(cover)
			_, _ = w.Write(make([]byte, maxThumbnailSource))
		}
	}))
	t.Cleanup(origin.Close)
	thumbnails := newRefresher(store{}, "EasyPodcast/test", time.Hour).thumbnails
	for range 2 {
		data, err := thumbnails.get(t.Context(), origin.URL+"/cover.png")
		if err != nil {
			t.Fatal(err)
		}
		if img, err := jpeg.Decode(bytes.NewReader(data)); err != nil || img.Bounds().Dx() != thumbnailSide {
			t.Fatalf("thumbnail %v, %v", img, err)
		}
	}
	if hits.Load() != 1 {
		t.Fatalf("origin served the cover %d times", hits.Load())
	}
	for _, path := range []string{"/gone.png", "/huge.png", "/missing"} {
		if _, err := thumbnails.get(t.Context(), origin.URL+path); !errors.Is(err, errThumbnailSource) {
			t.Errorf("%s: got %v", path, err)
		}
	}

	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "false")
	hits.Store(0)
	guarded := newRefresher(store{}, "EasyPodcast/test", time.Hour).thumbnails
	if _, err := guarded.get(t.Context(), origin.URL+"/cover.png"); !errors.Is(err, errThumbnailSource) || hits.Load() != 0 {
		t.Fatalf("private address: %v after %d requests", err, hits.Load())
	}
}

func TestThumbnailCache(t *testing.T) {
	thumbnails := newThumbnails(http.Client{}, "EasyPodcast/test")
	half := make([]byte, thumbnailCacheBytes/2)
	thumbnails.keep("first", half)
	thumbnails.keep("first", half)
	thumbnails.keep("second", half)
	if _, ok := thumbnails.cached("first"); !ok {
		t.Fatal("first thumbnail dropped while the cache had room")
	}
	thumbnails.keep("third", []byte{1})
	for source, want := range map[string]bool{"first": false, "second": true, "third": true} {
		if _, ok := thumbnails.cached(source); ok != want {
			t.Errorf("%s cached %v, want %v", source, ok, want)
		}
	}
}

func TestEpisodeThumbnailAPI(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	s := integrationStore(t)
	cover := encodedImage(t, encodePNG, image.NewGray(image.Rect(0, 0, 300, 300)))
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/cover.png" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(cover)
	}))
	t.Cleanup(origin.Close)
	testExec(t, s.db, `INSERT INTO users (username, password_hash) VALUES ('listener', decode('00', 'hex'));
		INSERT INTO podcasts (feed_url) VALUES ('https://fixture.invalid');
		INSERT INTO episodes (podcast_id, guid, title, enclosure_url, description, search_text)
			SELECT 1, 'episode-' || n, 'Episode', 'https://fixture.invalid/' || n || '.mp3', '', '' FROM generate_series(1, 3) n`)
	testExec(t, s.db, `UPDATE episodes SET image_url = $1 || CASE id WHEN 1 THEN '/cover.png' ELSE '/missing.png' END
		WHERE id IN (1, 3)`, origin.URL)
	token, _, err := s.createDevice(t.Context(), "listener", "Reader")
	if err != nil {
		t.Fatal(err)
	}
	handler := newAPI(s, newRefresher(s, "EasyPodcast/test", time.Hour)).routes()
	call := func(id int, token string, want int) *httptest.ResponseRecorder {
		t.Helper()
		w := httptest.NewRecorder()
		req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, fmt.Sprintf("/api/episodes/%d/thumbnail", id), nil)
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		handler.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("episode %d: got %d %q, want %d", id, w.Code, w.Body, want)
		}
		return w
	}
	call(1, "", http.StatusUnauthorized)
	w := call(1, token, http.StatusOK)
	if img, err := jpeg.Decode(w.Body); w.Header().Get("Content-Type") != "image/jpeg" || err != nil || img.Bounds().Dx() != thumbnailSide {
		t.Fatalf("thumbnail %q: %v, %v", w.Header().Get("Content-Type"), img, err)
	}
	call(2, token, http.StatusNotFound)
	call(3, token, http.StatusBadGateway)
	call(4, token, http.StatusNotFound)
}
