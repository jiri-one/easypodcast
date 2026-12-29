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
	"time"
)

func TestEpisodeThumbnailAPI(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	s := integrationStore(t)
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
	if img, err := jpeg.Decode(w.Body); w.Header().Get("Content-Type") != "image/jpeg" || err != nil || img.Bounds().Dx() != 128 {
		t.Fatalf("thumbnail %q: %v, %v", w.Header().Get("Content-Type"), img, err)
	}
	call(1, "/old.png", token, http.StatusNotFound)
	call(1, "", token, http.StatusNotFound)
	call(2, "/cover.png", token, http.StatusNotFound)
	call(3, "/missing.png", token, http.StatusBadGateway)
	call(4, "/cover.png", token, http.StatusNotFound)
}
