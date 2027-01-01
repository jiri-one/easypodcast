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
