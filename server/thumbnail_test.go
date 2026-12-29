package main

import (
	"bytes"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

func TestEpisodeThumbnailAPI(t *testing.T) {
	c := newTestClient(t)
	var cover bytes.Buffer
	if err := png.Encode(&cover, image.NewGray(image.Rect(0, 0, 300, 300))); err != nil {
		t.Fatal(err)
	}
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/cover.png" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(cover.Bytes())
	}))
	t.Cleanup(origin.Close)
	testExec(t, c.store.db, `INSERT INTO podcasts (feed_url) VALUES ('https://fixture.invalid');
		INSERT INTO episodes (podcast_id, guid, title, enclosure_url, description, search_text)
			SELECT 1, 'episode-' || n, 'Episode', 'https://fixture.invalid/' || n || '.mp3', '', '' FROM generate_series(1, 3) n`)
	testExec(t, c.store.db, `UPDATE episodes SET image_url = $1 || CASE id WHEN 1 THEN '/cover.png' ELSE '/missing.png' END
		WHERE id IN (1, 3)`, origin.URL)
	thumbnail := func(id int, image string) string {
		target := fmt.Sprintf("/api/episodes/%d/thumbnail", id)
		if image != "" {
			target += "?" + url.Values{"image": {origin.URL + image}}.Encode()
		}
		return target
	}
	c.anonymous().call(t, "GET", thumbnail(1, "/cover.png"), "", http.StatusUnauthorized)
	w := c.call(t, "GET", thumbnail(1, "/cover.png"), "", http.StatusOK)
	if img, err := jpeg.Decode(w.Body); w.Header().Get("Content-Type") != "image/jpeg" || err != nil || img.Bounds().Dx() != 128 {
		t.Fatalf("thumbnail %q: %v, %v", w.Header().Get("Content-Type"), img, err)
	}
	c.call(t, "GET", thumbnail(1, "/old.png"), "", http.StatusNotFound)
	c.call(t, "GET", thumbnail(1, ""), "", http.StatusNotFound)
	c.call(t, "GET", thumbnail(2, "/cover.png"), "", http.StatusNotFound)
	c.call(t, "GET", thumbnail(3, "/missing.png"), "", http.StatusBadGateway)
	c.call(t, "GET", thumbnail(4, "/cover.png"), "", http.StatusNotFound)
}
