package main

import (
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPodcastChangeFeedAPI(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	s := integrationStore(t)
	ctx := t.Context()
	feedBody := func(title, directory string) string {
		return fmt.Sprintf("<rss><channel><title>%s</title><link>/%s/show</link>%s%s</channel></rss>", title, directory,
			testRSSItem("one", "Episode one", "", "/"+directory+"/one.mp3"),
			testRSSItem("two", "Episode two", "", "/"+directory+"/two.mp3"))
	}
	const modified = "Fri, 27 Nov 2026 09:15:00 GMT"
	bodies := map[string]string{
		"/old":           feedBody("Paper Hills", "old"),
		"/canonical":     feedBody("Paper Hills Weekly", "new"),
		"/other":         feedBody("Other show", "other"),
		"/unrelated":     testRSS(testRSSItem("different", "Unrelated episode", "", "/different.mp3")),
		"/empty":         testRSS(),
		"/invalid":       "not a feed",
		"/unsubscribing": feedBody("Paper Hills Weekly", "new"),
	}
	var fetches atomic.Int32
	feeds := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		fetches.Add(1)
		switch req.URL.Path {
		case "/moved":
			http.Redirect(w, req, "/canonical", http.StatusPermanentRedirect)
			return
		case "/redirect-to-other":
			http.Redirect(w, req, "/other", http.StatusMovedPermanently)
			return
		case "/canonical":
			if req.Header.Get("If-None-Match") != "" || req.Header.Get("If-Modified-Since") != "" {
				t.Error("feed change sent validators from the old feed")
			}
			w.Header().Set("Last-Modified", modified)
		case "/unsubscribing":
			if _, err := s.db.Exec(req.Context(), "UPDATE podcasts SET subscribed = false WHERE feed_url = $1", "http://"+req.Host+"/old"); err != nil {
				t.Errorf("unsubscribing during fetch: %v", err)
			}
		}
		w.Header().Set("ETag", fmt.Sprintf("%q", req.URL.Path))
		_, _ = io.WriteString(w, bodies[req.URL.Path])
	}))
	t.Cleanup(feeds.Close)
	r := newRefresher(s, "EasyPodcast/test", time.Hour)
	testExec(t, s.db, "INSERT INTO users (username, password_hash) VALUES ('listener', decode('00', 'hex'))")
	token, _, err := s.createDevice(ctx, "listener", "Reader")
	if err != nil {
		t.Fatal(err)
	}
	handler := newAPI(s, r).routes()
	call := func(t *testing.T, method, path, body string, status int) *httptest.ResponseRecorder {
		t.Helper()
		req := httptest.NewRequestWithContext(t.Context(), method, path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		if w.Code != status {
			t.Fatalf("%s %s: got %d want %d: %s", method, path, w.Code, status, w.Body)
		}
		return w
	}
	body := func(address string) string { return fmt.Sprintf(`{"feed_url":%q}`, address) }
	const cataloguePath = "/api/podcasts"
	oldAddress, newAddress := feeds.URL+"/old", feeds.URL+"/canonical"
	p := response[podcast](t, call(t, "POST", cataloguePath, body(oldAddress), 201))
	other := response[podcast](t, call(t, "POST", cataloguePath, body(feeds.URL+"/other"), 201))
	podcastPath := fmt.Sprintf("%s/%d", cataloguePath, p.ID)
	feedPath, episodesPath := podcastPath+"/feed", podcastPath+"/episodes"
	episodes := response[[]episode](t, call(t, "GET", episodesPath, "", 200))
	if len(episodes) != 2 {
		t.Fatalf("expected two episodes, got %+v", episodes)
	}
	now := time.Now()
	if _, err := s.updateState(ctx, stateChange{
		Episodes: []episodeState{{EpisodeID: episodes[0].ID, Status: "played", UpdatedAt: timestamp{now}}},
		Queue:    &queue{EpisodeIDs: []int64{episodes[1].ID}, UpdatedAt: timestamp{now}},
	}, now); err != nil {
		t.Fatal(err)
	}
	beforeState, err := s.state(ctx)
	if err != nil {
		t.Fatal(err)
	}
	testExec(t, s.db, "UPDATE podcasts SET last_error = 'previous failure', failures = 2 WHERE id = $1", p.ID)
	oldTarget, err := s.feedTarget(ctx, p.ID)
	if err != nil {
		t.Fatal(err)
	}
	stale, err := r.feeds.Fetch(ctx, oldTarget.URL, oldTarget.ETag, oldTarget.LastModified)
	if err != nil {
		t.Fatal(err)
	}
	aliases := func(t *testing.T) map[string]int64 {
		t.Helper()
		var found map[string]int64
		if err := s.db.QueryRow(t.Context(), "SELECT jsonb_object_agg(url, podcast_id) FROM feed_aliases").Scan(&found); err != nil {
			t.Fatal(err)
		}
		return found
	}

	moved := response[podcast](t, call(t, "PUT", feedPath, body("  "+feeds.URL+"/moved#section  "), 200))
	if moved.ID != p.ID || moved.FeedURL != newAddress || moved.Title != "Paper Hills Weekly" ||
		moved.Link == nil || *moved.Link != feeds.URL+"/new/show" || moved.EpisodeCount != 2 || moved.PlayedCount != 1 || moved.LastError != nil {
		t.Fatalf("unexpected moved podcast: %+v", moved)
	}
	newTarget, err := s.feedTarget(ctx, p.ID)
	if err != nil || newTarget.Failures != 0 || newTarget.Generation != oldTarget.Generation+1 || newTarget.ETag != `"/canonical"` || newTarget.LastModified != modified {
		t.Fatalf("unexpected fetch target: %+v, %v", newTarget, err)
	}
	if err := s.applyRefresh(ctx, oldTarget, stale, now); err != nil {
		t.Fatal(err)
	}
	updated := response[[]episode](t, call(t, "GET", episodesPath, "", 200))
	if len(updated) != len(episodes) {
		t.Fatalf("episode count changed: %+v", updated)
	}
	for i, e := range updated {
		if e.ID != episodes[i].ID || e.GUID != episodes[i].GUID || e.RemovedFromFeed || e.EnclosureURL != feeds.URL+"/new/"+e.GUID+".mp3" {
			t.Fatalf("unexpected updated episode: %+v", e)
		}
	}
	if state, err := s.state(ctx); err != nil || !reflect.DeepEqual(state, beforeState) {
		t.Fatalf("listening state or queue changed: %+v, %v", state, err)
	}
	wantAliases := map[string]int64{
		oldAddress: p.ID, feeds.URL + "/moved": p.ID, newAddress: p.ID,
		other.FeedURL: other.ID,
	}
	if got := aliases(t); !maps.Equal(got, wantAliases) {
		t.Fatalf("unexpected aliases: %v", got)
	}
	resubscribed := response[podcast](t, call(t, "POST", cataloguePath, body(oldAddress), 200))
	if resubscribed.ID != p.ID || resubscribed.FeedURL != newAddress {
		t.Fatalf("old address did not find the moved podcast: %+v", resubscribed)
	}
	restored := response[podcast](t, call(t, "PUT", feedPath, body(oldAddress), 200))
	if restored.ID != p.ID || restored.FeedURL != oldAddress || restored.Title != p.Title || restored.PlayedCount != 1 {
		t.Fatalf("unexpected restored podcast: %+v", restored)
	}
	if got := response[[]episode](t, call(t, "GET", episodesPath, "", 200)); !reflect.DeepEqual(got, episodes) {
		t.Fatalf("switching back did not restore the episode list: %+v", got)
	}
	beforeFetches := fetches.Load()
	call(t, "PUT", feedPath, body(oldAddress), 200)
	if fetches.Load() != beforeFetches+1 {
		t.Fatal("changing to the current address did not fetch the feed")
	}

	catalogue := call(t, "GET", cataloguePath, "", 200).Body.String()
	storedEpisodes := call(t, "GET", episodesPath, "", 200).Body.String()
	for _, test := range []struct{ name, address, message string }{
		{"other address", other.FeedURL, "feed belongs to another podcast"},
		{"redirect to other podcast", feeds.URL + "/redirect-to-other", "feed belongs to another podcast"},
		{"unrelated feed", feeds.URL + "/unrelated", "feed shares no episodes with this podcast"},
		{"empty feed", feeds.URL + "/empty", "feed shares no episodes with this podcast"},
		{"unusable feed", feeds.URL + "/invalid", "response is not a usable feed"},
		{"invalid URL", "file:///paper-hills.xml", "feed_url must be an HTTP or HTTPS URL without credentials"},
	} {
		t.Run(test.name, func(t *testing.T) {
			w := call(t, "PUT", feedPath, body(test.address), 422)
			if got := response[map[string]string](t, w)["error"]; got != test.message {
				t.Fatalf("got %q, want %q", got, test.message)
			}
			if call(t, "GET", cataloguePath, "", 200).Body.String() != catalogue ||
				call(t, "GET", episodesPath, "", 200).Body.String() != storedEpisodes || !maps.Equal(aliases(t), wantAliases) {
				t.Fatal("rejected change modified the catalogue, episodes or aliases")
			}
		})
	}

	call(t, "PUT", feedPath, body(feeds.URL+"/unsubscribing"), 404)
	if !maps.Equal(aliases(t), wantAliases) || call(t, "GET", episodesPath, "", 200).Body.String() != storedEpisodes {
		t.Fatal("changed a podcast that became unsubscribed during the fetch")
	}
	beforeFetches = fetches.Load()
	call(t, "PUT", feedPath, body(newAddress), 404)
	call(t, "PUT", cataloguePath+"/99999/feed", body(newAddress), 404)
	call(t, "PUT", cataloguePath+"/bad/feed", body(newAddress), 400)
	call(t, "PUT", feedPath, `{"feed_url":42}`, 400)
	if fetches.Load() != beforeFetches {
		t.Fatal("invalid request or unavailable podcast fetched a feed")
	}

	empty := response[podcast](t, call(t, "POST", cataloguePath, body(feeds.URL+"/empty"), 201))
	populated := response[podcast](t, call(t, "PUT", fmt.Sprintf("%s/%d/feed", cataloguePath, empty.ID), body(feeds.URL+"/unrelated"), 200))
	if empty.EpisodeCount != 0 || populated.ID != empty.ID || populated.EpisodeCount != 1 {
		t.Fatalf("could not change the feed of an empty podcast: %+v", populated)
	}
}

func TestChangeFeedKeepsPartlyOverlappingHistory(t *testing.T) {
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	s := integrationStore(t)
	kept := testRSSItem("kept", "Kept", "", "/kept.mp3")
	feeds := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path == "/moved" {
			_, _ = io.WriteString(w, testRSS(testRSSItem("added", "Added", "", "/added.mp3"), kept))
			return
		}
		_, _ = io.WriteString(w, testRSS(kept, testRSSItem("dropped", "Dropped", "", "/dropped.mp3")))
	}))
	defer feeds.Close()
	r := newRefresher(s, "EasyPodcast/test", time.Hour)
	ctx := t.Context()
	p, _, err := r.subscribe(ctx, feeds.URL+"/old")
	if err != nil {
		t.Fatal(err)
	}
	episodes := func() map[string]episode {
		t.Helper()
		list, err := s.episodes(ctx, p.ID)
		if err != nil {
			t.Fatal(err)
		}
		byGUID := make(map[string]episode)
		for _, e := range list {
			byGUID[e.GUID] = e
		}
		return byGUID
	}
	before := episodes()
	dropped := before["dropped"].ID
	now := time.Now()
	if _, err := s.updateState(ctx, stateChange{
		Episodes: []episodeState{{EpisodeID: dropped, PositionMS: 60_000, UpdatedAt: timestamp{now}}},
		Queue:    &queue{EpisodeIDs: []int64{dropped}, UpdatedAt: timestamp{now}},
	}, now); err != nil {
		t.Fatal(err)
	}
	beforeState, err := s.state(ctx)
	if err != nil {
		t.Fatal(err)
	}

	if _, err := r.changeFeed(ctx, p.ID, feeds.URL+"/moved"); err != nil {
		t.Fatal(err)
	}
	after := episodes()
	if len(after) != 3 || after["kept"].ID != before["kept"].ID || after["kept"].RemovedFromFeed ||
		after["dropped"].ID != dropped || !after["dropped"].RemovedFromFeed || after["added"].RemovedFromFeed {
		t.Fatalf("unexpected episodes after a partly overlapping feed: %+v", after)
	}
	if state, err := s.state(ctx); err != nil || !reflect.DeepEqual(state, beforeState) {
		t.Fatalf("listening state or queue changed: %+v, %v", state, err)
	}
}
