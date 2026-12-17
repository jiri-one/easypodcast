package main

import (
	"bytes"
	"context"
	"encoding/binary"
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
	"net/url"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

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

// gif.Encode would move the frame to the screen's corner.
func encodeGIF(b *bytes.Buffer, img image.Image) error {
	frame := img.(*image.Paletted)
	screen := image.Config{ColorModel: frame.Palette, Width: frame.Rect.Max.X, Height: frame.Rect.Max.Y}
	return gif.EncodeAll(b, &gif.GIF{Image: []*image.Paletted{frame}, Delay: []int{0}, Config: screen})
}

func TestThumbnail(t *testing.T) {
	gray := color.Gray{Y: 200}
	wide := image.NewGray(image.Rect(0, 0, 512, 256))
	draw.Draw(wide, image.Rect(128, 0, 384, 256), image.NewUniform(gray), image.Point{}, draw.Src)
	tall := image.NewGray(image.Rect(0, 0, 100, 400))
	draw.Draw(tall, image.Rect(0, 150, 100, 250), image.NewUniform(gray), image.Point{}, draw.Src)
	frame := image.NewPaletted(image.Rect(100, 50, 400, 350), color.Palette{color.Black, gray})
	draw.Draw(frame, frame.Bounds(), image.NewUniform(gray), image.Point{}, draw.Src)
	for _, tc := range []struct {
		name string
		body []byte
		side int
		luma uint8
	}{
		{"wide JPEG with a gray middle", encodedImage(t, encodeJPEG, wide), 128, 200},
		{"tall PNG with a gray middle", encodedImage(t, encodePNG, tall), 100, 200},
		{"small transparent PNG", encodedImage(t, encodePNG, image.NewNRGBA(image.Rect(0, 0, 60, 90))), 60, 255},
		{"GIF frame away from the origin", encodedImage(t, encodeGIF, frame), 128, 200},
		// One gray that decodes to luma 50.
		{"WebP", fixture(t, "cover.webp"), 128, 50},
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
			if got := img.Bounds().Size(); got != image.Pt(tc.side, tc.side) {
				t.Fatalf("size %v, want %d square", got, tc.side)
			}
			for _, p := range []image.Point{{tc.side / 2, tc.side / 2}, {2, 2}} {
				luma := color.GrayModel.Convert(img.At(p.X, p.Y)).(color.Gray).Y
				if d := int(luma) - int(tc.luma); d < -8 || d > 8 {
					t.Fatalf("luma %d at %v, want about %d", luma, p, tc.luma)
				}
			}
		})
	}
	tooLarge := encodedImage(t, encodePNG, image.NewGray(image.Rect(0, 0, 4097, 4096)))
	baseline := encodedImage(t, encodeJPEG, tall)
	scans := bytes.Repeat([]byte{0xff, 0xda}, 64)
	manyScans := slices.Concat(baseline[:2], []byte{0xff, 0xfe, 0, byte(len(scans) + 2)}, scans, baseline[2:])
	for name, body := range map[string][]byte{
		"too many pixels":     tooLarge,
		"too many JPEG scans": manyScans,
		"not an image":        []byte("<html></html>"),
	} {
		if _, err := thumbnail(body); !errors.Is(err, errThumbnailSource) {
			t.Errorf("%s: got %v", name, err)
		}
	}
}

func withOrientation(body []byte, little bool, orientation uint16) []byte {
	var order binary.AppendByteOrder = binary.BigEndian
	exif := []byte("Exif\x00\x00MM\x00*")
	if little {
		order, exif = binary.LittleEndian, []byte("Exif\x00\x00II*\x00")
	}
	exif = order.AppendUint32(exif, 8)
	exif = order.AppendUint16(exif, 1)
	exif = order.AppendUint16(exif, 0x0112)
	exif = order.AppendUint16(exif, 3)
	exif = order.AppendUint32(exif, 1)
	exif = order.AppendUint16(exif, orientation)
	exif = append(exif, 0, 0, 0, 0, 0, 0)
	return slices.Concat(body[:2], []byte{0xff, 0xe1, 0, byte(len(exif) + 2)}, exif, body[2:])
}

func TestThumbnailOrientation(t *testing.T) {
	stored := image.NewGray(image.Rect(0, 0, 256, 256))
	draw.Draw(stored, stored.Bounds(), image.NewUniform(color.Gray{Y: 200}), image.Point{}, draw.Src)
	draw.Draw(stored, image.Rect(128, 0, 256, 128), image.Black, image.Point{}, draw.Src)
	body := encodedImage(t, encodeJPEG, stored)
	for _, tc := range []struct {
		orientation uint16
		little      bool
		black       image.Point
	}{{1, false, image.Pt(96, 32)}, {3, true, image.Pt(32, 96)}, {6, false, image.Pt(96, 96)}, {8, true, image.Pt(32, 32)}} {
		data, err := thumbnail(withOrientation(body, tc.little, tc.orientation))
		if err != nil {
			t.Fatal(err)
		}
		img, err := jpeg.Decode(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range []image.Point{{32, 32}, {96, 32}, {32, 96}, {96, 96}} {
			if luma := color.GrayModel.Convert(img.At(p.X, p.Y)).(color.Gray).Y; (p == tc.black) != (luma < 100) {
				t.Errorf("orientation %d: luma %d at %v", tc.orientation, luma, p)
			}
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

func TestThumbnailSlots(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	cover := encodedImage(t, encodePNG, image.NewGray(image.Rect(0, 0, 8, 8)))
	release := make(chan struct{})
	var active atomic.Int32
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		active.Add(1)
		<-release
		_, _ = w.Write(cover)
	}))
	t.Cleanup(origin.Close)
	thumbnails := newRefresher(store{}, "EasyPodcast/test", time.Hour).thumbnails
	var fetches sync.WaitGroup
	for i := range 3 {
		fetches.Go(func() {
			if _, err := thumbnails.get(t.Context(), fmt.Sprintf("%s/%d.png", origin.URL, i)); err != nil {
				t.Error(err)
			}
		})
	}
	for deadline := time.Now().Add(5 * time.Second); active.Load() < 2 && time.Now().Before(deadline); {
		time.Sleep(time.Millisecond)
	}
	// A third slot would have let the last fetch reach the origin by now.
	time.Sleep(50 * time.Millisecond)
	if n := active.Load(); n != 2 {
		t.Errorf("%d fetches at once, want 2", n)
	}
	gone, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := thumbnails.get(gone, origin.URL+"/late.png"); !errors.Is(err, context.Canceled) {
		t.Errorf("a caller that gave up while waiting got %v", err)
	}
	close(release)
	fetches.Wait()
}

func TestThumbnailCache(t *testing.T) {
	thumbnails := newThumbnails(http.Client{}, "EasyPodcast/test")
	half := make([]byte, 4<<20)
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
	call := func(id int, image, token string, want int) *httptest.ResponseRecorder {
		t.Helper()
		w := httptest.NewRecorder()
		target := fmt.Sprintf("/api/episodes/%d/thumbnail?%s", id, url.Values{"image": {origin.URL + image}}.Encode())
		req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, target, nil)
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		handler.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("episode %d: got %d %q, want %d", id, w.Code, w.Body, want)
		}
		return w
	}
	call(1, "/cover.png", "", http.StatusUnauthorized)
	w := call(1, "/cover.png", token, http.StatusOK)
	if img, err := jpeg.Decode(w.Body); w.Header().Get("Content-Type") != "image/jpeg" || err != nil || img.Bounds().Dx() != thumbnailSide {
		t.Fatalf("thumbnail %q: %v, %v", w.Header().Get("Content-Type"), img, err)
	}
	call(1, "/old.png", token, http.StatusNotFound)
	call(2, "/cover.png", token, http.StatusNotFound)
	call(3, "/missing.png", token, http.StatusBadGateway)
	call(4, "/cover.png", token, http.StatusNotFound)
}
