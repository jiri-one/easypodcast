package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestStateWait(t *testing.T) {
	s := integrationStore(t)
	testExec(t, s.db, `INSERT INTO users (username, password_hash) VALUES ('listener', decode('00', 'hex'));
		INSERT INTO podcasts (feed_url) VALUES ('https://fixture.invalid');
		INSERT INTO episodes (podcast_id, guid, title, enclosure_url, description, search_text)
			VALUES (1, 'fixture', 'Episode', 'https://fixture.invalid/audio.mp3', '', 'episode ')`)
	reader, _, err := s.createDevice(t.Context(), "listener", "Reader")
	if err != nil {
		t.Fatal(err)
	}
	writer, _, err := s.createDevice(t.Context(), "listener", "Writer")
	if err != nil {
		t.Fatal(err)
	}
	a := newAPI(s, nil)
	a.now = func() time.Time { return time.Date(2026, 11, 26, 12, 0, 0, 0, time.UTC) }
	server := httptest.NewUnstartedServer(nil)
	server.Config = newHTTPServer("", a)
	disconnected := make(chan struct{}, 1)
	routes := server.Config.Handler
	server.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		routes.ServeHTTP(w, r)
		if r.Context().Err() != nil {
			select {
			case disconnected <- struct{}{}:
			default:
			}
		}
	})
	server.Start()
	t.Cleanup(server.Close)
	client := server.Client()
	client.Timeout = 3 * time.Second
	type reply struct {
		status int
		header http.Header
		body   []byte
		err    error
	}
	send := func(ctx context.Context, method, tag, prefer, token, body string) reply {
		r, err := http.NewRequestWithContext(ctx, method, server.URL+"/api/state", strings.NewReader(body))
		if err != nil {
			return reply{err: err}
		}
		r.Header.Set("Authorization", "Bearer "+token)
		if tag != "" {
			r.Header.Set("If-None-Match", tag)
		}
		if prefer != "" {
			r.Header.Set("Prefer", prefer)
		}
		res, err := client.Do(r)
		if err != nil {
			return reply{err: err}
		}
		defer res.Body.Close()
		data, err := io.ReadAll(res.Body)
		return reply{res.StatusCode, res.Header, data, err}
	}
	check := func(t *testing.T, got reply, status int, preference string) {
		t.Helper()
		if got.err != nil || got.status != status || got.header.Get("Preference-Applied") != preference {
			t.Fatalf("got HTTP %d with Preference-Applied %q: %s (%v), want %d with %q",
				got.status, got.header.Get("Preference-Applied"), got.body, got.err, status, preference)
		}
	}
	startWait := func(t *testing.T, ctx context.Context, tag, prefer string) <-chan reply {
		t.Helper()
		done := make(chan reply, 1)
		go func() { done <- send(ctx, http.MethodGet, tag, prefer, reader, "") }()
		select {
		case got := <-done:
			t.Fatalf("request returned before the wait ended: HTTP %d, %v", got.status, got.err)
		case <-time.After(100 * time.Millisecond):
		}
		return done
	}

	first := send(t.Context(), http.MethodGet, "", "", reader, "")
	check(t, first, 200, "")
	tag := first.header.Get("ETag")
	t.Run("preference and conditional response", func(t *testing.T) {
		for _, prefer := range []string{"", "wait=0", "wait=-1", "wait=1.5", "wait=two", "wait"} {
			got := send(t.Context(), http.MethodGet, tag, prefer, reader, "")
			check(t, got, 304, "")
			if len(got.body) != 0 || got.header.Get("ETag") != tag {
				t.Fatalf("conditional response lost its validator or included a body: %+v", got)
			}
		}
		check(t, send(t.Context(), http.MethodGet, `"other"`, "handling=lenient, WAIT = 5; example", reader, ""), 200, "wait=5")
		check(t, send(t.Context(), http.MethodGet, "", "wait=61", reader, ""), 200, "wait=60")
	})
	t.Run("timeout and no-op write", func(t *testing.T) {
		start := time.Now()
		done := startWait(t, t.Context(), tag, "wait=1")
		changed := a.stateChanges()
		check(t, send(t.Context(), http.MethodPost, "", "", writer, `{}`), 200, "")
		select {
		case <-changed:
			t.Fatal("no-op write signalled a state change")
		default:
		}
		got := <-done
		check(t, got, 304, "wait=1")
		if time.Since(start) < time.Second || len(got.body) != 0 || got.header.Get("ETag") != tag {
			t.Fatalf("unexpected timeout reply after %s: %+v", time.Since(start), got)
		}
	})
	t.Run("committed write", func(t *testing.T) {
		done := startWait(t, t.Context(), tag, "wait=50")
		const update = `{"episodes":[{"episode_id":1,"position_ms":120000,"status":"","updated_at":"2026-11-26T12:00:00.000Z"}],"queue":{"episode_ids":[1],"updated_at":"2026-11-26T12:00:00.000Z"}}`
		check(t, send(t.Context(), http.MethodPost, "", "", writer, update), 200, "")
		got := <-done
		check(t, got, 200, "wait=50")
		var state stateSnapshot
		if err := json.Unmarshal(got.body, &state); err != nil {
			t.Fatal(err)
		}
		if len(state.Episodes) != 1 || state.Episodes[0].PositionMS != 120000 ||
			state.Queue == nil || len(state.Queue.EpisodeIDs) != 1 || state.Queue.EpisodeIDs[0] != 1 {
			t.Fatalf("waiter did not read the committed state: %s", got.body)
		}
		if newTag := got.header.Get("ETag"); newTag == "" || newTag == tag {
			t.Fatalf("write did not advance the ETag: %q", newTag)
		} else {
			tag = newTag
		}
	})
	t.Run("disconnect", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		done := startWait(t, ctx, tag, "wait=50")
		cancel()
		if got := <-done; !errors.Is(got.err, context.Canceled) {
			t.Fatalf("client did not cancel: %v", got.err)
		}
		select {
		case <-disconnected:
		case <-time.After(2 * time.Second):
			t.Fatal("waiter did not stop when the client disconnected")
		}
	})
	t.Run("shutdown", func(t *testing.T) {
		done := startWait(t, t.Context(), tag, "wait=50")
		for range s.db.Config().MaxConns {
			conn, err := s.db.Acquire(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Release()
		}
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		defer cancel()
		if err := server.Config.Shutdown(ctx); err != nil {
			t.Fatalf("wait held up shutdown: %v", err)
		}
		check(t, <-done, 304, "wait=50")
	})
}
