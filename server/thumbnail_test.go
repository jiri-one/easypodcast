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

func segment(marker byte, data []byte) []byte {
	return slices.Concat([]byte{0xff, marker}, binary.BigEndian.AppendUint16(nil, uint16(len(data)+2)), data)
}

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
	baseline := encodedImage(t, encodeJPEG, tall)
	start := bytes.Index(baseline, []byte{0xff, 0xda})
	// Go writes one scan; repeating it gives an image that decodes the same.
	scans := func(n int) []byte {
		return slices.Concat(baseline[:start], bytes.Repeat(baseline[start:len(baseline)-2], n), baseline[len(baseline)-2:])
	}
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
		{"JPEG with ten scans", scans(10), 100, 200},
		{"JPEG with scan markers in a comment", slices.Concat(baseline[:2],
			segment(0xfe, bytes.Repeat([]byte{0xff, 0xda}, 64)), baseline[2:]), 100, 200},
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
	tooMany := scans(65)
	// Read as a length, the two bytes after a marker that has none would skip the first scan.
	hidden := func(marker byte) []byte {
		return slices.Concat(tooMany[:2], []byte{0xff, marker}, binary.BigEndian.AppendUint16(nil, uint16(start+2)), tooMany[2:])
	}
	for name, body := range map[string][]byte{
		"too many pixels":                     tooLarge,
		"too many JPEG scans":                 tooMany,
		"too many JPEG scans after a 00":      hidden(0x00),
		"too many JPEG scans after a restart": hidden(0xd0),
		"not an image":                        []byte("<html></html>"),
	} {
		if _, err := thumbnail(body); !errors.Is(err, errThumbnailSource) {
			t.Errorf("%s: got %v", name, err)
		}
	}
}

// Many files have a JFIF segment before EXIF and other tags before the
// orientation, and a fill byte may precede any marker.
func withOrientation(body []byte, little bool, orientation uint16) []byte {
	var order binary.AppendByteOrder = binary.BigEndian
	exif := []byte("Exif\x00\x00MM\x00*")
	if little {
		order, exif = binary.LittleEndian, []byte("Exif\x00\x00II*\x00")
	}
	exif = order.AppendUint32(exif, 8)
	exif = order.AppendUint16(exif, 2)
	for _, tag := range [][2]uint16{{0x0100, 256}, {0x0112, orientation}} {
		exif = order.AppendUint16(exif, tag[0])
		exif = order.AppendUint16(exif, 3)
		exif = order.AppendUint32(exif, 1)
		exif = order.AppendUint16(exif, tag[1])
		exif = append(exif, 0, 0)
	}
	exif = append(exif, 0, 0, 0, 0)
	jfif := []byte("JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00")
	return slices.Concat(body[:2], segment(0xe0, jfif), []byte{0xff}, segment(0xe1, exif), body[2:])
}

func TestThumbnailOrientation(t *testing.T) {
	stored := image.NewGray(image.Rect(0, 0, 256, 256))
	for i := range 4 {
		quarter := image.Rect(0, 0, 128, 128).Add(image.Pt(i%2*128, i/2*128))
		draw.Draw(stored, quarter, image.NewUniform(color.Gray{Y: uint8(30 + 60*i)}), image.Point{}, draw.Src)
	}
	body := encodedImage(t, encodeJPEG, stored)
	// The stored quarter that each quarter of the turned image shows, row by row.
	for i, quarters := range [][4]int{{0, 1, 2, 3}, {1, 0, 3, 2}, {3, 2, 1, 0}, {2, 3, 0, 1}, {0, 2, 1, 3}, {2, 0, 3, 1}, {3, 1, 2, 0}, {1, 3, 0, 2}} {
		orientation := i + 1
		data, err := thumbnail(withOrientation(body, i%2 == 0, uint16(orientation)))
		if err != nil {
			t.Fatal(err)
		}
		img, err := jpeg.Decode(bytes.NewReader(data))
		if err != nil {
			t.Fatal(err)
		}
		for j, quarter := range quarters {
			p := image.Pt(32+j%2*64, 32+j/2*64)
			luma := int(color.GrayModel.Convert(img.At(p.X, p.Y)).(color.Gray).Y)
			if want := 30 + 60*quarter; luma < want-12 || luma > want+12 {
				t.Errorf("orientation %d: luma %d at %v, want about %d", orientation, luma, p, want)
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
		target := fmt.Sprintf("/api/episodes/%d/thumbnail", id)
		if image != "" {
			target += "?" + url.Values{"image": {origin.URL + image}}.Encode()
		}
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
	call(1, "", token, http.StatusNotFound)
	call(2, "/cover.png", token, http.StatusNotFound)
	call(3, "/missing.png", token, http.StatusBadGateway)
	call(4, "/cover.png", token, http.StatusNotFound)
}
