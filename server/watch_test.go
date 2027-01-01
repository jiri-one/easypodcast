package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http/httptest"
	"strconv"
	"testing"
	"time"
)

func (c testClient) otherDevice(t *testing.T, name string) (testClient, int64) {
	t.Helper()
	token, id, err := c.store.createDevice(t.Context(), name)
	if err != nil {
		t.Fatal(err)
	}
	c.token = token
	return c, id
}

func checkWatch(t *testing.T, w *httptest.ResponseRecorder, want string) {
	t.Helper()
	if got := response[map[string]json.RawMessage](t, w)["watch"]; string(got) != want {
		t.Fatalf("watch: got %s, want %s", got, want)
	}
}

func newWatchTestClient(t *testing.T) testClient {
	t.Helper()
	c := newTestClient(t)
	c.now = func() time.Time { return time.Date(2026, 11, 26, 12, 4, 0, 0, time.UTC) }
	testExec(t, c.store.db, `INSERT INTO podcasts (feed_url, subscribed) VALUES ('https://fixture.invalid', false);
		INSERT INTO episodes (podcast_id, guid, title, enclosure_url, description, search_text)
		SELECT 1, n::text, 'Episode', 'https://fixture.invalid/' || n, '', 'episode ' FROM generate_series(1, 3) n`)
	return c
}

func TestWatchPicks(t *testing.T) {
	phone := newWatchTestClient(t)
	for _, method := range []string{"PUT", "DELETE"} {
		phone.anonymous().call(t, method, "/api/episodes/1/watch", "", 401)
		phone.call(t, method, "/api/episodes/bad/watch", "", 400)
		phone.call(t, method, "/api/episodes/99/watch", "", 404)
	}
	phone.call(t, "PUT", "/api/episodes/2/watch", "", 204)
	checkWatch(t, phone.call(t, "GET", "/api/state", "", 200), "null")
	watch, _ := phone.otherDevice(t, "Watch")
	watch.call(t, "PUT", "/api/watch", `{"downloaded":[2]}`, 204)
	phone.call(t, "PUT", "/api/episodes/1/watch", "", 204)
	phone.call(t, "PUT", "/api/episodes/3/watch", "", 204)
	phone.call(t, "PUT", "/api/episodes/2/watch", "", 204)
	checkWatch(t, watch.call(t, "GET", "/api/state", "", 200), `{"picked":[2,1,3],"downloaded":[2]}`)
	for range 2 {
		phone.call(t, "DELETE", "/api/episodes/2/watch", "", 204)
	}
	checkWatch(t, watch.call(t, "GET", "/api/state", "", 200), `{"picked":[1,3],"downloaded":[2]}`)
	phone.call(t, "PUT", "/api/episodes/2/watch", "", 204)
	watch.call(t, "POST", "/api/logout", "", 204)
	checkWatch(t, phone.call(t, "GET", "/api/state", "", 200), "null")
	replacement, _ := phone.otherDevice(t, "Replacement")
	replacement.call(t, "PUT", "/api/watch", `{"downloaded":[]}`, 204)
	checkWatch(t, replacement.call(t, "GET", "/api/state", "", 200), `{"picked":[1,3,2],"downloaded":[]}`)
}

func TestWatchPicksEndWithStoredStates(t *testing.T) {
	c := newWatchTestClient(t)
	c.call(t, "PUT", "/api/watch", `{"downloaded":[1,2]}`, 204)
	for id := 1; id <= 3; id++ {
		c.call(t, "PUT", fmt.Sprintf("/api/episodes/%d/watch", id), "", 204)
	}
	c.call(t, "POST", "/api/state", `{"episodes":[
		{"episode_id":1,"position_ms":0,"status":"played","updated_at":"2026-11-26T12:00:00Z"},
		{"episode_id":2,"position_ms":0,"status":"dismissed","updated_at":"2026-11-26T12:00:00Z"},
		{"episode_id":3,"position_ms":10000,"status":"","updated_at":"2026-11-26T12:00:00Z"}
	]}`, 200)
	checkWatch(t, c.call(t, "GET", "/api/state", "", 200), `{"picked":[3],"downloaded":[1,2]}`)
	c.call(t, "PUT", "/api/episodes/1/watch", "", 204)
	c.call(t, "PUT", "/api/episodes/2/watch", "", 204)
	c.call(t, "POST", "/api/state", `{"episodes":[
		{"episode_id":1,"position_ms":0,"status":"dismissed","updated_at":"2026-11-26T11:59:59Z"},
		{"episode_id":2,"position_ms":0,"status":"played","updated_at":"2026-11-26T12:00:00Z"},
		{"episode_id":3,"position_ms":0,"status":"played","updated_at":"2026-11-28T12:00:00Z"},
		{"episode_id":3,"position_ms":0,"status":"","updated_at":"2026-11-26T12:01:00Z"}
	]}`, 200)
	checkWatch(t, c.call(t, "GET", "/api/state", "", 200), `{"picked":[3,1,2],"downloaded":[1,2]}`)
}

func TestWatchPickKeepsPodcast(t *testing.T) {
	c := newWatchTestClient(t)
	list := c.call(t, "GET", "/api/podcasts", "", 200)
	if list.Body.String() != "[]" {
		t.Fatal(list.Body)
	}
	c.call(t, "PUT", "/api/episodes/2/watch", "", 204)
	got := c.request(t.Context(), "GET", "/api/podcasts", "", list.Header().Get("ETag"))
	if items := response[[]podcast](t, got); len(items) != 1 || items[0].ID != 1 || items[0].Subscribed {
		t.Fatalf("podcast with only a picked episode: %+v", items)
	}
	c.call(t, "DELETE", "/api/episodes/2/watch", "", 204)
	if got := c.call(t, "GET", "/api/podcasts", "", 200); got.Body.String() != "[]" {
		t.Fatal(got.Body)
	}
}

func TestWatchDownloads(t *testing.T) {
	phone := newTestClient(t)
	first, _ := phone.otherDevice(t, "Old watch")
	second, _ := phone.otherDevice(t, "New watch")
	check := func(want string) {
		t.Helper()
		checkWatch(t, phone.call(t, "GET", "/api/state", "", 200), want)
	}
	check("null")
	first.call(t, "PUT", "/api/watch", `{"downloaded":[]}`, 204)
	check(`{"picked":[],"downloaded":[]}`)
	second.call(t, "PUT", "/api/watch", `{"downloaded":[5000000000,7,7]}`, 204)
	first.call(t, "PUT", "/api/watch", `{"downloaded":[8]}`, 204)
	check(`{"picked":[],"downloaded":[5000000000,7,7]}`)
	second.call(t, "POST", "/api/logout", "", 204)
	check(`{"picked":[],"downloaded":[8]}`)
	first.call(t, "POST", "/api/logout", "", 204)
	check("null")
}

func TestWatchRejectsInvalidReports(t *testing.T) {
	c := newTestClient(t)
	c.anonymous().call(t, "PUT", "/api/watch", `{"downloaded":[]}`, 401)
	for _, body := range []string{`{`, `{}`, `{"downloaded":null}`, `{"downloaded":1}`, `{"downloaded":[null]}`, `{"downloaded":[1.5]}`} {
		c.call(t, "PUT", "/api/watch", body, 400)
	}
	checkWatch(t, c.call(t, "GET", "/api/state", "", 200), "null")
}

func (c testClient) startStateWait(t *testing.T, prefer string) (string, <-chan *httptest.ResponseRecorder) {
	t.Helper()
	tag := c.call(t, "GET", "/api/state", "", 200).Header().Get("ETag")
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	t.Cleanup(cancel)
	req := httptest.NewRequestWithContext(ctx, "GET", "/api/state", nil)
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("If-None-Match", tag)
	req.Header.Set("Prefer", prefer)
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		w := httptest.NewRecorder()
		c.handler.ServeHTTP(w, req)
		done <- w
	}()
	select {
	case w := <-done:
		t.Fatalf("wait returned early: %d %s", w.Code, w.Body)
	case <-time.After(100 * time.Millisecond):
	}
	return tag, done
}

func TestWatchStateWait(t *testing.T) {
	reader := newWatchTestClient(t)
	watch, _ := reader.otherDevice(t, "Watch")
	replacement, _ := reader.otherDevice(t, "Replacement")
	other, _ := reader.otherDevice(t, "Other reader")
	const unchanged = ""
	var tag string
	var done <-chan *httptest.ResponseRecorder
	write := func(c testClient, method, path, body string, status int, want string) {
		t.Helper()
		if done == nil {
			tag, done = reader.startStateWait(t, "wait=50")
		}
		signal := reader.stateChanges()
		c.call(t, method, path, body, status)
		if want == unchanged {
			if signal != reader.stateChanges() {
				t.Fatal("no-op write woke a waiter")
			}
			w := reader.request(t.Context(), "GET", "/api/state", "", tag)
			if w.Code != 304 || w.Header().Get("ETag") != tag {
				t.Fatal("no-op write changed the validator")
			}
			return
		}
		if signal == reader.stateChanges() {
			t.Fatal("write did not wake a waiter")
		}
		w := <-done
		done = nil
		if w.Code != 200 || w.Header().Get("ETag") == tag || w.Header().Get("Preference-Applied") != "wait=50" {
			t.Fatalf("expected a new state after the wait: %d %v %s", w.Code, w.Header(), w.Body)
		}
		checkWatch(t, w, want)
	}
	push := func(at, status, want string) {
		t.Helper()
		body := fmt.Sprintf(`{"episodes":[{"episode_id":1,"position_ms":0,"status":%q,"updated_at":"2026-11-26T%s:00Z"}]}`, status, at)
		write(watch, "POST", "/api/state", body, 200, want)
	}

	const pick = "/api/episodes/1/watch"
	const empty = `{"picked":[],"downloaded":[]}`
	const picked = `{"picked":[1],"downloaded":[]}`
	const downloaded = `{"picked":[1],"downloaded":[1]}`
	const finished = `{"picked":[],"downloaded":[1]}`
	write(watch, "PUT", "/api/watch", `{}`, 400, unchanged)
	write(reader, "PUT", "/api/episodes/99/watch", "", 404, unchanged)
	write(reader, "DELETE", "/api/episodes/99/watch", "", 404, unchanged)
	write(reader, "PUT", pick, "", 204, "null")
	write(watch, "PUT", "/api/watch", `{"downloaded":[]}`, 204, picked)
	write(watch, "PUT", "/api/watch", `{"downloaded":[]}`, 204, unchanged)
	write(reader, "PUT", pick, "", 204, unchanged)
	write(reader, "DELETE", pick, "", 204, empty)
	write(reader, "DELETE", pick, "", 204, unchanged)
	write(reader, "PUT", pick, "", 204, picked)
	write(watch, "PUT", "/api/watch", `{"downloaded":[1]}`, 204, downloaded)
	write(watch, "PUT", "/api/watch", `{"downloaded":[1]}`, 204, unchanged)
	push("12:01", "", downloaded)
	push("12:00", "played", unchanged)
	push("12:02", "played", finished)
	write(reader, "PUT", pick, "", 204, downloaded)
	push("12:03", "dismissed", finished)
	write(replacement, "PUT", "/api/watch", `{"downloaded":[]}`, 204, empty)
	write(other, "POST", "/api/logout", "", 204, unchanged)
	write(watch, "POST", "/api/logout", "", 204, empty)
	write(replacement, "POST", "/api/logout", "", 204, "null")
}

func TestWatchWritesRollBack(t *testing.T) {
	c := newWatchTestClient(t)
	c.call(t, "PUT", "/api/watch", `{"downloaded":[]}`, 204)
	c.call(t, "PUT", "/api/episodes/1/watch", "", 204)
	before := c.call(t, "GET", "/api/state", "", 200)
	signal := c.stateChanges()
	testExec(t, c.store.db, "ALTER TABLE server_metadata ADD CHECK (false) NOT VALID")
	c.call(t, "PUT", "/api/watch", `{"downloaded":[1]}`, 500)
	c.call(t, "PUT", "/api/episodes/2/watch", "", 500)
	c.call(t, "DELETE", "/api/episodes/1/watch", "", 500)
	c.call(t, "POST", "/api/state", `{"episodes":[{"episode_id":1,"position_ms":0,"status":"played","updated_at":"2026-11-26T12:00:00Z"}]}`, 500)
	c.call(t, "POST", "/api/logout", "", 500)
	after := c.call(t, "GET", "/api/state", "", 200)
	if signal != c.stateChanges() || after.Header().Get("ETag") != before.Header().Get("ETag") || after.Body.String() != before.Body.String() {
		t.Fatalf("failed writes changed state or woke a waiter: %s", after.Body)
	}
}

func TestRevokeWatch(t *testing.T) {
	for _, all := range []bool{false, true} {
		for _, reported := range []bool{false, true} {
			t.Run(fmt.Sprintf("all=%t/reported=%t", all, reported), func(t *testing.T) {
				c := newTestClient(t)
				watch, id := c.otherDevice(t, "Watch")
				if reported {
					watch.call(t, "PUT", "/api/watch", `{"downloaded":[]}`, 204)
				}
				target := strconv.FormatInt(id, 10)
				if all {
					target = "--all"
				}
				tag, done := c.startStateWait(t, "wait=1")
				if err := devicesCommand(t.Context(), c.store, []string{"revoke", target}, io.Discard); err != nil {
					t.Fatal(err)
				}
				w := <-done
				if reported {
					if w.Code != 200 || w.Header().Get("ETag") == tag {
						t.Fatalf("removing a report did not advance state: %d %s", w.Code, w.Body)
					}
					checkWatch(t, w, "null")
				} else if w.Code != 304 || w.Header().Get("ETag") != tag {
					t.Fatalf("revoking a device without a report changed state: %d %s", w.Code, w.Body)
				}
				watch.call(t, "GET", "/api/state", "", 401)
			})
		}
	}
}
