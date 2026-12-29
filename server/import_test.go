package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const importPath = "/api/podcasts/import"

type importClient struct {
	store
	handler http.Handler
	token   string
}

func newImportClient(t *testing.T) importClient {
	t.Helper()
	t.Setenv("EASYPODCAST_ALLOW_PRIVATE_FEEDS", "true")
	s := integrationStore(t)
	testExec(t, s.db, "INSERT INTO users (username, password_hash) VALUES ('listener', decode('00', 'hex'))")
	token, _, err := s.createDevice(t.Context(), "listener", "Reader")
	if err != nil {
		t.Fatal(err)
	}
	return importClient{s, newAPI(s, newRefresher(s, "EasyPodcast/test", time.Hour)).routes(), token}
}

func (c importClient) request(method, path, body, tag string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	if tag != "" {
		req.Header.Set("If-None-Match", tag)
	}
	w := httptest.NewRecorder()
	c.handler.ServeHTTP(w, req)
	return w
}

func (c importClient) call(t *testing.T, method, path, body string, status int) *httptest.ResponseRecorder {
	t.Helper()
	w := c.request(method, path, body, "")
	if w.Code != status {
		t.Fatalf("%s %s: got %d want %d: %s", method, path, w.Code, status, w.Body)
	}
	return w
}

func (c importClient) send(t *testing.T, body string) []int64 {
	t.Helper()
	ids := response[map[string][]int64](t, c.call(t, "POST", importPath, body, 200))["episode_ids"]
	if ids == nil {
		t.Fatal("expected an episode_ids array")
	}
	return ids
}

func importValue[T any](t *testing.T, c importClient, query string) T {
	t.Helper()
	var value T
	if err := c.db.QueryRow(t.Context(), query).Scan(&value); err != nil {
		t.Fatal(err)
	}
	return value
}

func (c importClient) snapshot(t *testing.T) string {
	t.Helper()
	return importValue[string](t, c, `SELECT jsonb_build_array(
		(SELECT jsonb_agg((p, xmin) ORDER BY id) FROM podcasts p),
		(SELECT jsonb_agg((a, xmin) ORDER BY url) FROM feed_aliases a),
		(SELECT jsonb_agg((e, xmin) ORDER BY id) FROM episodes e),
		(SELECT jsonb_agg((g, xmin) ORDER BY podcast_id, guid_hash) FROM ambiguous_feed_guids g))::text`)
}

var paperEpisodes = []string{
	`{"guid":"flight","title":"Let","published_at":"2026-11-25T10:00:00.123Z","estimated_publication":null,
		"duration_s":3600,"enclosure_url":"https://CDN.invalid:443/a.mp3?part=2#start",
		"enclosure_type":"audio/mpeg","enclosure_length":5000000000,"link":"https://paper.invalid/a#notes",
		"image_url":"https://paper.invalid/a.jpg","description":"Město v mlze","removed_from_feed":false,"feed_order":3}`,
	`{"enclosure_url":"http://paper.invalid/b","title":"Undated","feed_order":5,"id":9000}`,
	`{"guid":"cloud","title":"Cloud","published_at":"2026-11-25T10:00:00.123Z","enclosure_url":"https://paper.invalid/c","feed_order":1}`,
	`{"guid":"past","title":"Archive","estimated_publication":"2026-11-26T14:00:00.789Z","description":"MĚSTO",
		"enclosure_url":"https://paper.invalid/d","removed_from_feed":true,"feed_order":null}`,
	`{"title":"Trailer","enclosure_url":"https://paper.invalid/e","link":"file:///bad","image_url":"relative.jpg","feed_order":0}`,
	`{"title":"Older","enclosure_url":"https://paper.invalid/old","removed_from_feed":true,"feed_order":null}`,
	`{"title":"Later","enclosure_url":"https://paper.invalid/late","removed_from_feed":true,"feed_order":null}`,
}

func paperImport(episodes []string) string {
	return fmt.Sprintf(`{"feed_url":"  HTTPS://Paper.Invalid:443/feed#part  ","aliases":["http://OLD.invalid:80/rss#feed"],
		"title":"Paper Wings","author":"Paper Studio","description":"In the air","image_url":"https://paper.invalid/cover",
		"link":"https://paper.invalid/about#more","subscribed":true,"show_in_new_episodes":false,
		"ambiguous_guids":["%x"],"backup":{"ignored":true},"episodes":[%s]}`,
		sha256.Sum256([]byte("ambiguous")), strings.Join(episodes, ","))
}

func TestPodcastImportAPI(t *testing.T) {
	c := newImportClient(t)
	body := paperImport(paperEpisodes)
	ids := c.send(t, body)
	if !slices.Equal(ids, []int64{1, 2, 3, 4, 5, 6, 7}) {
		t.Fatalf("import IDs: %v", ids)
	}
	list := c.call(t, "GET", "/api/podcasts", "", 200)
	want := podcast{ID: 1, FeedURL: "https://paper.invalid/feed", Title: "Paper Wings", Author: "Paper Studio",
		Description: "In the air", ImageURL: new("https://paper.invalid/cover"), Link: new("https://paper.invalid/about#more"),
		Subscribed: true, ShowInNewEpisodes: false, EpisodeCount: 7, EpisodesVersion: "1"}
	if got := response[[]podcast](t, list); !reflect.DeepEqual(got, []podcast{want}) {
		t.Fatalf("podcasts: %+v", got)
	}
	if !importValue[bool](t, c, `SELECT etag = '' AND last_modified = '' AND next_refresh_at <= now()
		AND failures = 0 AND fetch_generation = 1 AND feed_episode_order IS NULL FROM podcasts`) {
		t.Fatal("unexpected initial refresh schedule or feed order")
	}
	aliases := importValue[map[string]int64](t, c, "SELECT jsonb_object_agg(url, podcast_id) FROM feed_aliases")
	if !maps.Equal(aliases, map[string]int64{want.FeedURL: 1, "http://old.invalid/rss": 1}) {
		t.Fatalf("aliases: %v", aliases)
	}
	episodes := response[[]episode](t, c.call(t, "GET", "/api/podcasts/1/episodes", "", 200))
	if len(episodes) != len(ids) {
		t.Fatalf("episode count: %d", len(episodes))
	}
	for i, id := range []int64{4, 3, 1, 5, 2, 7, 6} {
		var expected episodeDetail
		if err := json.Unmarshal([]byte(paperEpisodes[id-1]), &expected); err != nil {
			t.Fatal(err)
		}
		expected.ID, expected.PodcastID = id, 1
		if id == 5 {
			expected.Link, expected.ImageURL = nil, nil
		}
		detail := response[episodeDetail](t, c.call(t, "GET", fmt.Sprintf("/api/episodes/%d", id), "", 200))
		if !reflect.DeepEqual(detail, expected) || !reflect.DeepEqual(episodes[i], expected.episode) {
			t.Fatalf("episode %d: got %+v and %+v, want %+v", i, episodes[i], detail, expected)
		}
	}
	if !importValue[bool](t, c, `SELECT array_agg(feed_order ORDER BY id) = ARRAY[3,5,1,NULL,0,NULL,NULL]
		AND count(estimated_publication) = 1 AND max(estimated_publication) = '2026-11-26T14:00:00.789Z'
		AND array_agg(search_text ORDER BY id) = ARRAY['let mesto v mlze','undated ','cloud ','archive mesto','trailer ','older ','later ']
		FROM episodes`) {
		t.Fatal("incorrect order, estimated dates or search text")
	}
	search := c.call(t, "GET", "/api/podcasts/1/search?q=mesto", "", 200)
	if got := search.Body.String(); got != `{"episode_ids":[4,1]}` {
		t.Fatalf("search: %s", got)
	}

	testExec(t, c.db, `UPDATE podcasts SET etag = 'saved', last_modified = 'yesterday', next_refresh_at = now() + interval '1 day'`)
	before := c.snapshot(t)
	if got := c.send(t, body); !slices.Equal(got, ids) || c.snapshot(t) != before {
		t.Fatalf("second import changed the library or returned different IDs: %v", got)
	}
	tag := list.Header().Get("ETag")
	if w := c.request("GET", "/api/podcasts", "", tag); tag == "" || w.Code != 304 || w.Header().Get("ETag") != tag {
		t.Fatalf("podcast list validator changed: %d, %s", w.Code, w.Header().Get("ETag"))
	}

	at := timestamp{time.Now().UTC().Truncate(time.Millisecond)}
	state := stateChange{
		Episodes: []episodeState{{EpisodeID: ids[0], Status: "played", UpdatedAt: at},
			{EpisodeID: ids[3], PositionMS: 20000, DurationMS: new(int64(80000)), UpdatedAt: at}},
		Queue: &queue{EpisodeIDs: []int64{ids[3], ids[1]}, UpdatedAt: at},
	}
	data, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	result := response[stateResult](t, c.call(t, "POST", "/api/state", string(data), 200))
	stored := response[stateChange](t, c.call(t, "GET", "/api/state", "", 200))
	if len(result.Unknown)+len(result.Future) != 0 || !reflect.DeepEqual(stored, state) {
		t.Fatalf("state after import: %+v, %+v", result, stored)
	}
	want.PlayedCount = 1
	if got := response[[]podcast](t, c.call(t, "GET", "/api/podcasts", "", 200)); !reflect.DeepEqual(got, []podcast{want}) {
		t.Fatalf("podcasts with playback: %+v", got)
	}
}

func TestPodcastImportChunks(t *testing.T) {
	items := append(slices.Clone(paperEpisodes), paperEpisodes[0],
		`{"guid":"ambiguous","enclosure_url":"https://paper.invalid/f","feed_order":6}`,
		`{"guid":"ambiguous","enclosure_url":"https://paper.invalid/g","feed_order":7}`)
	const content = `SELECT jsonb_build_array(
		(SELECT to_jsonb(p) - 'episodes_version' - 'fetch_generation' - 'next_refresh_at' FROM podcasts p),
		(SELECT next_refresh_at <= now() AND fetch_generation = episodes_version FROM podcasts),
		(SELECT jsonb_agg(a ORDER BY url) FROM feed_aliases a),
		(SELECT jsonb_agg(e ORDER BY id) FROM episodes e),
		(SELECT jsonb_agg(g ORDER BY guid_hash) FROM ambiguous_feed_guids g))::text`
	whole := newImportClient(t)
	wantIDs := whole.send(t, paperImport(items))
	want := importValue[string](t, whole, content)
	for cut := 0; cut <= len(items); cut++ {
		t.Run(fmt.Sprint(cut), func(t *testing.T) {
			c := newImportClient(t)
			first := c.send(t, paperImport(items[:cut]))
			second := c.send(t, paperImport(items[cut:]))
			if got := append(first, second...); !slices.Equal(got, wantIDs) {
				t.Fatalf("IDs %v, want %v", got, wantIDs)
			}
			if importValue[string](t, c, content) != want {
				t.Fatal("stored rows differ from an unsplit import")
			}
		})
	}
}

func TestPodcastImportSharedEnclosures(t *testing.T) {
	seed := paperImport([]string{
		`{"enclosure_url":"https://paper.invalid/a"}`,
		`{"guid":"moved","enclosure_url":"https://paper.invalid/b"}`,
		`{"guid":"live","enclosure_url":"https://paper.invalid/c"}`,
		`{"guid":"gone","enclosure_url":"https://paper.invalid/d","removed_from_feed":true}`,
		`{"guid":"old","enclosure_url":"https://paper.invalid/e","removed_from_feed":true}`,
		`{"guid":"current","enclosure_url":"https://paper.invalid/e"}`,
	})
	first := []string{
		`{"guid":"one","enclosure_url":"https://paper.invalid/a"}`,
		`{"guid":"moved","enclosure_url":"https://paper.invalid/new"}`,
		`{"guid":"other","enclosure_url":"https://paper.invalid/c"}`,
		`{"enclosure_url":"https://paper.invalid/d","removed_from_feed":true}`,
		`{"guid":"back","enclosure_url":"https://paper.invalid/d"}`,
		`{"enclosure_url":"https://paper.invalid/e"}`,
	}
	second := []string{
		`{"guid":"two","enclosure_url":"https://paper.invalid/a"}`,
		`{"enclosure_url":"https://paper.invalid/new","removed_from_feed":true}`,
		`{"enclosure_url":"https://paper.invalid/c","removed_from_feed":true}`,
		`{"enclosure_url":"https://paper.invalid/d","removed_from_feed":true}`,
	}
	whole, split := newImportClient(t), newImportClient(t)
	for _, c := range []importClient{whole, split} {
		c.send(t, seed)
		testExec(t, c.db, "UPDATE podcasts SET feed_episode_order = ARRAY[1,2,3,6]")
	}
	body := paperImport(append(first, second...))
	got := whole.send(t, body)
	again := whole.send(t, body)
	parts := append(split.send(t, paperImport(first)), split.send(t, paperImport(second))...)
	if !slices.Equal(got, []int64{1, 2, 7, 4, 8, 6, 1, 9, 3, 4}) || !slices.Equal(got, again) || !slices.Equal(got, parts) {
		t.Fatalf("whole %v, repeat %v, split %v", got, again, parts)
	}
}

func TestPodcastImportExisting(t *testing.T) {
	c := newImportClient(t)
	c.send(t, `{"feed_url":"https://other.invalid/feed","subscribed":true,"title":"Other"}`)
	c.send(t, `{"feed_url":"https://wings.invalid/feed","aliases":["https://wings.invalid/old"],
		"title":"Wings","author":"Studio","description":"Original","link":"file:///bad","image_url":"bad",
		"subscribed":false,"show_in_new_episodes":false,"episodes":[
			{"guid":"one","enclosure_url":"https://wings.invalid/1","title":"One","removed_from_feed":true},
			{"enclosure_url":"https://wings.invalid/2","description":"Two","feed_order":1},
			{"guid":"three","enclosure_url":"https://wings.invalid/3"}]}`)
	const original = "SELECT jsonb_agg((e, xmin) ORDER BY id)::text FROM episodes e WHERE id <= 3"
	before := importValue[string](t, c, original)
	const byAlias = `{"feed_url":"https://new.invalid/show",
		"aliases":["https://extra.invalid/show","https://Wings.invalid:443/old#part","https://other.invalid/feed"],
		"subscribed":false,"show_in_new_episodes":true,"title":"Replacement","episodes":[
			{"guid":"one","enclosure_url":"https://new.invalid/remaster","title":"Changed"},
			{"guid":"two","enclosure_url":"https://wings.invalid/2","removed_from_feed":true},
			{"enclosure_url":"https://wings.invalid/3","title":"Another"},
			{"guid":"new","enclosure_url":"https://new.invalid/4","removed_from_feed":true},
			{"guid":"three","enclosure_url":"https://wings.invalid/3"},
			{"guid":"new","enclosure_url":"https://new.invalid/4","title":"Repeat"}]}`
	for range 2 {
		if got := c.send(t, byAlias); !slices.Equal(got, []int64{1, 2, 3, 4, 3, 4}) {
			t.Fatalf("matched IDs: %v", got)
		}
	}
	if importValue[string](t, c, original) != before || !importValue[bool](t, c, "SELECT podcast_id = 2 AND removed_from_feed FROM episodes WHERE id = 4") {
		t.Fatal("matched or archived episode changed")
	}
	want := podcast{ID: 2, FeedURL: "https://wings.invalid/feed", Title: "Wings", Author: "Studio",
		Description: "Original", EpisodeCount: 4, EpisodesVersion: "2"}
	check := func() {
		t.Helper()
		if got, err := c.podcast(t.Context(), 2); err != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("podcast: %+v, want %+v, %v", got, want, err)
		}
	}
	check()
	testExec(t, c.db, "UPDATE podcasts SET next_refresh_at = now() + interval '1 day', etag = 'keep' WHERE id = 2")
	c.send(t, `{"feed_url":"https://NEW.invalid/show#part","aliases":["https://other.invalid/feed"],"subscribed":true}`)
	want.Subscribed = true
	check()
	if !importValue[bool](t, c, "SELECT etag = 'keep' AND next_refresh_at <= now() FROM podcasts WHERE id = 2") {
		t.Fatal("subscription alone lost validators or left the feed unscheduled")
	}
	c.send(t, byAlias)
	check()
	aliases := importValue[map[string]int64](t, c, "SELECT jsonb_object_agg(url, podcast_id) FROM feed_aliases")
	if !maps.Equal(aliases, map[string]int64{"https://other.invalid/feed": 1, want.FeedURL: 2,
		"https://wings.invalid/old": 2, "https://new.invalid/show": 2, "https://extra.invalid/show": 2}) {
		t.Fatalf("alias owners: %v", aliases)
	}
}

func TestPodcastImportAmbiguousGUIDs(t *testing.T) {
	c := newImportClient(t)
	const address = `"feed_url":"https://paper.invalid/feed"`
	c.send(t, `{`+address+`,"episodes":[
		{"guid":"server","enclosure_url":"https://paper.invalid/a"},
		{"guid":"client","enclosure_url":"https://paper.invalid/b"},
		{"guid":"both","enclosure_url":"https://paper.invalid/c"}]}`)
	server, client, both := sha256.Sum256([]byte("server")), sha256.Sum256([]byte("client")), sha256.Sum256([]byte("both"))
	c.send(t, fmt.Sprintf(`{%s,"ambiguous_guids":["%x","%x"]}`, address, server, both))
	const episodes = `"episodes":[
		{"guid":"server","enclosure_url":"https://paper.invalid/d"},
		{"guid":"client","enclosure_url":"https://paper.invalid/e"},
		{"guid":"both","enclosure_url":"https://paper.invalid/f"},
		{"guid":"discovered","enclosure_url":"https://paper.invalid/g"},
		{"guid":"discovered","enclosure_url":"https://paper.invalid/h"}]`
	body := fmt.Sprintf(`{%s,"ambiguous_guids":["%X","%x","%x"],%s}`, address, client, both, client, episodes)
	for _, doc := range []string{body, `{` + address + `,` + episodes + `}`} {
		if got := c.send(t, doc); !slices.Equal(got, []int64{4, 5, 6, 7, 8}) {
			t.Fatalf("ambiguous GUIDs: %v", got)
		}
	}
	if !importValue[bool](t, c, `SELECT (SELECT count(*) = 4 FROM ambiguous_feed_guids)
		AND (SELECT count(*) = 5 FROM episodes WHERE guid = '' AND id > 3)`) {
		t.Fatal("missing ambiguity history or stored an ambiguous GUID")
	}
}

func TestPodcastImportRefresh(t *testing.T) {
	c := newImportClient(t)
	const modified = "Fri, 27 Nov 2026 09:15:00 GMT"
	var calls, conditional atomic.Int32
	original := testRSSItem("first", "First", "", "/a")
	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := calls.Add(1)
		w.Header().Set("ETag", `"original"`)
		w.Header().Set("Last-Modified", modified)
		if r.Header.Get("If-None-Match") != "" || r.Header.Get("If-Modified-Since") != "" {
			conditional.Add(1)
			w.WriteHeader(304)
			return
		}
		if n == 1 {
			_, _ = io.WriteString(w, testRSS(original))
			return
		}
		_, _ = io.WriteString(w, testRSS(
			`<item><title>Third</title><description>Clear weather</description><enclosure url="/c"/></item>`,
			testRSSItem("second", "Second", "", "/remaster"), original))
	}))
	defer feed.Close()
	c.call(t, "POST", "/api/podcasts", fmt.Sprintf(`{"feed_url":%q}`, feed.URL), 201)
	const refresh = "/api/podcasts/1/refresh"
	c.call(t, "POST", refresh, "", 204)
	if conditional.Load() != 1 {
		t.Fatal("expected a conditional request before the import")
	}
	body := fmt.Sprintf(`{"feed_url":%q,"episodes":[
		{"guid":"second","enclosure_url":"https://paper.invalid/b","feed_order":1},
		{"enclosure_url":%q,"description":"Fog","feed_order":null,"removed_from_feed":true},
		{"guid":"missing","enclosure_url":"https://paper.invalid/d","feed_order":0}]}`, feed.URL, feed.URL+"/c")
	if ids := c.send(t, body); !slices.Equal(ids, []int64{2, 3, 4}) || calls.Load() != 2 {
		t.Fatalf("import IDs %v, feed requests %d", ids, calls.Load())
	}
	if !importValue[bool](t, c, `SELECT episodes_version = 2 AND next_refresh_at <= now() FROM podcasts`) {
		t.Fatal("import did not advance the version and make the feed due")
	}
	c.call(t, "POST", refresh, "", 204)
	if calls.Load() != 3 || conditional.Load() != 1 {
		t.Fatal("expected an unconditional fetch after import")
	}
	items := response[[]episode](t, c.call(t, "GET", "/api/podcasts/1/episodes", "", 200))
	if len(items) != 4 || items[0].ID != 3 || items[1].ID != 2 || items[2].ID != 1 || items[3].ID != 4 ||
		items[0].RemovedFromFeed || items[1].RemovedFromFeed || items[2].RemovedFromFeed || !items[3].RemovedFromFeed ||
		items[1].EnclosureURL != feed.URL+"/remaster" {
		t.Fatal("expected the three live episodes in feed order followed by the missing episode")
	}
	if !importValue[bool](t, c, "SELECT feed_order IS NULL FROM episodes WHERE id = 4") {
		t.Fatal("archived episode kept its old feed position")
	}
	detail := response[episodeDetail](t, c.call(t, "GET", "/api/episodes/3", "", 200))
	if detail.Description != "Clear weather" {
		t.Fatalf("refreshed description: %q", detail.Description)
	}
}

func TestPodcastImportDuringRefresh(t *testing.T) {
	c := newImportClient(t)
	started, release := make(chan struct{}), make(chan struct{})
	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(started)
		select {
		case <-release:
			_, _ = io.WriteString(w, testRSS(testRSSItem("stale", "Stale", "", "/old")))
		case <-r.Context().Done():
		case <-t.Context().Done():
		}
	}))
	t.Cleanup(feed.Close)
	body := fmt.Sprintf(`{"feed_url":%q,"subscribed":true}`, feed.URL)
	c.send(t, body)
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() { done <- c.request("POST", "/api/podcasts/1/refresh", "", "") }()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("refresh did not start")
	}
	c.send(t, fmt.Sprintf(`{"feed_url":%q,"episodes":[{"enclosure_url":"https://paper.invalid/a"}]}`, feed.URL))
	after := c.snapshot(t)
	close(release)
	select {
	case w := <-done:
		if w.Code != 204 || c.snapshot(t) != after {
			t.Fatalf("stale refresh changed the library or failed: %d %s", w.Code, w.Body)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("refresh did not finish")
	}
}

func TestPodcastImportErrors(t *testing.T) {
	c := newImportClient(t)
	c.send(t, paperImport(paperEpisodes))
	c.call(t, "DELETE", "/api/podcasts/1", "", 204)
	before := c.snapshot(t)
	anonymous := c
	anonymous.token = ""
	anonymous.call(t, "POST", importPath, paperImport(paperEpisodes), 401)
	c.call(t, "POST", importPath, strings.Repeat(" ", maxRequestBytes+1), 413)
	if c.snapshot(t) != before {
		t.Fatal("unauthorized or oversized request changed the library")
	}
	const start = `{"feed_url":"https://paper.invalid/feed","subscribed":true,"aliases":["https://paper.invalid/new"],`
	const episodes = start + `"episodes":[{"enclosure_url":"https://paper.invalid/new"},`
	const item = episodes + `{"enclosure_url":"https://paper.invalid/b",`
	var long strings.Builder
	for i := range 200 {
		fmt.Fprintf(&long, "%x", sha256.Sum256([]byte(fmt.Sprint(i))))
	}
	for name, body := range map[string]string{
		"malformed": `{`, "trailing": paperImport(nil) + `{}`, "null": `null`,
		"invalid UTF-8":          item + `"guid":"` + "\xff" + `"}]}`,
		"missing feed":           `{"aliases":["https://paper.invalid/feed"]}`,
		"invalid feed":           `{"feed_url":"file:///bad"}`,
		"invalid alias":          `{"feed_url":"https://paper.invalid/feed","aliases":["https://x.invalid","relative"]}`,
		"missing enclosure":      episodes + `{}]}`,
		"relative enclosure":     episodes + `{"enclosure_url":"/audio"}]}`,
		"non-HTTP enclosure":     episodes + `{"enclosure_url":"ftp://paper.invalid/episode"}]}`,
		"missing host":           episodes + `{"enclosure_url":"https:///episode"}]}`,
		"short hash":             start + `"ambiguous_guids":["abcd"]}`,
		"nonhex hash":            start + `"ambiguous_guids":["` + strings.Repeat("z", 64) + `"]}`,
		"duration":               item + `"duration_s":-1}]}`,
		"length":                 item + `"enclosure_length":-1}]}`,
		"order":                  item + `"feed_order":-1}]}`,
		"order overflow":         item + `"feed_order":2147483648}]}`,
		"date":                   item + `"published_at":"yesterday"}]}`,
		"podcast NUL":            start + `"author":"a\u0000b"}`,
		"episode NUL":            item + `"title":"\u0000"}]}`,
		"nullable NUL":           item + `"enclosure_type":"audio\u0000"}]}`,
		"optional NUL":           start + `"image_url":"\u0000"}`,
		"oversized indexed GUID": episodes + `{"enclosure_url":"https://paper.invalid/long","guid":"` + long.String() + `"}]}`,
		"oversized alias":        `{"feed_url":"https://new.invalid","aliases":["https://paper.invalid/` + long.String() + `"]}`,
	} {
		t.Run(name, func(t *testing.T) {
			w := c.call(t, "POST", importPath, body, 400)
			if response[map[string]string](t, w)["error"] == "" || c.snapshot(t) != before {
				t.Fatal("missing error message or partial import")
			}
			if (name == "short hash" || name == "nonhex hash") && w.Body.String() != `{"error":"invalid ambiguous GUID hash"}` {
				t.Fatalf("unexpected hash error: %s", w.Body)
			}
		})
	}
}

func TestPodcastImportLimits(t *testing.T) {
	c := newImportClient(t)
	c.send(t, `{"feed_url":"https://full.invalid","subscribed":false}`)
	testExec(t, c.db, `INSERT INTO episodes (podcast_id, guid, title, enclosure_url, removed_from_feed, description, search_text)
		SELECT 1, '', 'Archive', 'https://full.invalid/' || n, true, '', 'archive ' FROM generate_series(1,49999) n;
		INSERT INTO ambiguous_feed_guids (podcast_id, guid_hash)
		SELECT 1, sha256(n::text::bytea) FROM generate_series(1,49999) n`)
	hash := sha256.Sum256([]byte("last"))
	last := fmt.Sprintf(`{"feed_url":"https://full.invalid","ambiguous_guids":["%x","%X"],
		"episodes":[{"enclosure_url":"https://full.invalid/last"}]}`, hash, hash)
	for range 2 {
		if ids := c.send(t, last); !slices.Equal(ids, []int64{50000}) {
			t.Fatalf("at the limit: %v", ids)
		}
	}
	const start = `{"feed_url":"https://full.invalid","aliases":["https://extra.invalid"],"subscribed":true,`
	for body, message := range map[string]string{
		start + `"episodes":[{"enclosure_url":"https://full.invalid/extra"}]}`:           "podcast has reached the stored episode limit",
		start + fmt.Sprintf(`"ambiguous_guids":["%x"]}`, sha256.Sum256([]byte("extra"))): "podcast has reached the ambiguous GUID limit",
	} {
		w := c.call(t, "POST", importPath, body, 422)
		if got := response[map[string]string](t, w)["error"]; got != message {
			t.Fatalf("got %q, want %q", got, message)
		}
		if !importValue[bool](t, c, `SELECT NOT subscribed AND episodes_version = 1 AND (SELECT count(*) = 1 FROM feed_aliases)
			AND (SELECT count(*) = 50000 FROM episodes) AND (SELECT count(*) = 50000 FROM ambiguous_feed_guids) FROM podcasts`) {
			t.Fatal("rejected import changed the library")
		}
	}
}

func TestPodcastImportOneMiB(t *testing.T) {
	c := newImportClient(t)
	const count = 1000
	items := make([]string, count)
	for i := range items {
		items[i] = fmt.Sprintf(`{"guid":"g%d","enclosure_url":"https://paper.invalid/%d","title":"Flight %d",
			"feed_order":%d,"description":"%s"}`, i, i, i, i, strings.Repeat("Wings over the city. ", 44))
	}
	body := paperImport(items)
	body += strings.Repeat(" ", maxRequestBytes-len(body))
	start := time.Now()
	ids := c.send(t, body)
	t.Logf("%d bytes, %d episodes in %v", len(body), len(ids), time.Since(start))
	if len(ids) != count || ids[0] != 1 || ids[count-1] != count {
		t.Fatal("incomplete import")
	}
}
