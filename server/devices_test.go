package main

import (
	"bytes"
	"encoding/json"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestAddDevice(t *testing.T) {
	phone := newTestClient(t)
	revision, err := phone.store.currentStateRevision(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	add := func() testClient {
		t.Helper()
		w := phone.request(t.Context(), "POST", "/api/devices", `{"device_name":" Žofie's watch "}`, "")
		if w.Code != 201 || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("add device returned HTTP %d, Cache-Control %q", w.Code, w.Header().Get("Cache-Control"))
		}
		result := response[struct {
			Token    string `json:"token"`
			ID       int64  `json:"device_id"`
			ServerID string `json:"server_id"`
		}](t, w)
		if result.Token == phone.token || result.ServerID != revision.ServerID {
			t.Fatal("expected a separate token on the same server")
		}
		var out bytes.Buffer
		if err := devicesCommand(t.Context(), phone.store, []string{"list"}, &out); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), "\n"+strconv.FormatInt(result.ID, 10)+"\t"+`" Žofie's watch "`+"\t") {
			t.Fatal("device list is missing the new device id and name")
		}
		watch := phone
		watch.token = result.Token
		watch.call(t, "GET", "/api/state", "", 200)
		return watch
	}

	watch := add()
	watch.call(t, "POST", "/api/logout", "", 204)
	watch.call(t, "GET", "/api/state", "", 401)
	phone.call(t, "GET", "/api/state", "", 200)

	watch = add()
	phone.call(t, "POST", "/api/logout", "", 204)
	phone.call(t, "GET", "/api/state", "", 401)
	watch.call(t, "GET", "/api/state", "", 200)
}

func TestAddDeviceRejectsInvalidRequests(t *testing.T) {
	phone := newTestClient(t)
	phone.anonymous().call(t, "POST", "/api/devices", `{"device_name":"Watch"}`, 401)
	for _, body := range []string{`{}`, `{"device_name":" \t "}`, `{"device_name":"a\u0000b"}`, `{`} {
		phone.call(t, "POST", "/api/devices", body, 400)
		phone.anonymous().call(t, "POST", "/api/login", body, 400)
	}
}

func TestDeviceCommands(t *testing.T) {
	s := integrationStore(t)
	ctx := t.Context()
	if err := s.setPassword(ctx, "listener", "fixture password"); err != nil {
		t.Fatal(err)
	}
	handler := newAPI(s, nil).routes()
	type loginResult struct {
		Token string `json:"token"`
		ID    int64  `json:"device_id"`
	}
	login := func(name string) loginResult {
		t.Helper()
		body, err := json.Marshal(map[string]string{"username": "listener", "password": "fixture password", "device_name": name})
		if err != nil {
			t.Fatal(err)
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, httptest.NewRequest("POST", "/api/login", bytes.NewReader(body)))
		if w.Code != 200 {
			t.Fatalf("login returned HTTP %d", w.Code)
		}
		return response[loginResult](t, w)
	}
	checkAccess := func(token string, want int) {
		t.Helper()
		req := httptest.NewRequest("GET", "/api/state", nil)
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("access returned HTTP %d, want %d", w.Code, want)
		}
	}

	const firstName = "Reader\tA\n"
	first, second := login(firstName), login("Kitchen speaker")
	created := time.Date(2025, 10, 1, 8, 10, 0, 123_000_000, time.UTC)
	testExec(t, s.db, "UPDATE devices SET created_at = $2, last_seen_at = $2 WHERE id = $1", first.ID, created)
	checkAccess(first.Token, 200)

	var out bytes.Buffer
	if err := devicesCommand(ctx, s, []string{"list"}, &out); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n")
	if strings.Contains(out.String(), first.Token) || strings.Contains(out.String(), second.Token) {
		t.Fatal("device list exposed a token")
	}
	if len(lines) != 3 || lines[0] != "ID\tDEVICE NAME\tCREATED\tLAST SEEN" {
		t.Fatal("device list did not return two rows with a header")
	}
	fields := strings.Split(lines[1], "\t")
	if len(fields) != 4 || fields[0] != strconv.FormatInt(first.ID, 10) ||
		fields[1] != strconv.Quote(firstName) || fields[2] != created.Format(timestampLayout) {
		t.Fatal("wrong device id, name, or creation time")
	}
	seen, err := time.Parse(timestampLayout, fields[3])
	if err != nil || !seen.After(created) {
		t.Fatal("authenticated request did not advance last seen")
	}
	fields = strings.Split(lines[2], "\t")
	if len(fields) != 4 || fields[0] != strconv.FormatInt(second.ID, 10) ||
		fields[1] != `"Kitchen speaker"` || fields[2] == "-" || fields[2] != fields[3] {
		t.Fatal("new login did not set creation and last seen times")
	}
	testExec(t, s.db, "UPDATE devices SET last_seen_at = created_at - interval '1 minute' WHERE id = $1", second.ID)
	checkAccess(second.Token, 200)
	var recent bool
	if err := s.db.QueryRow(ctx, "SELECT last_seen_at = created_at - interval '1 minute' FROM devices WHERE id = $1", second.ID).
		Scan(&recent); err != nil || !recent {
		t.Fatalf("authenticated request rewrote a recent last seen time: %v", err)
	}

	revoke := []string{"revoke", strconv.FormatInt(first.ID, 10)}
	if err := devicesCommand(ctx, s, revoke, &out); err != nil {
		t.Fatal(err)
	}
	checkAccess(first.Token, 401)
	checkAccess(second.Token, 200)
	if err := devicesCommand(ctx, s, revoke, &out); err == nil {
		t.Fatal("revoking an unknown device succeeded")
	}
	if err := devicesCommand(ctx, s, []string{"revoke", "-1"}, &out); err == nil {
		t.Fatal("invalid device id was accepted")
	}
	out.Reset()
	if err := devicesCommand(ctx, s, []string{"list"}, &out); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out.String(), strconv.Quote(firstName)) || !strings.Contains(out.String(), `"Kitchen speaker"`) {
		t.Fatal("device list did not reflect revocation")
	}
	third := login("Desk speaker")
	t.Setenv("EASYPODCAST_DATABASE_URL", testDatabaseURL(t, s.db).String())
	for range 2 {
		if err := run(ctx, []string{"devices", "revoke", "--all"}); err != nil {
			t.Fatal(err)
		}
	}
	checkAccess(second.Token, 401)
	checkAccess(third.Token, 401)
	if devices, err := s.devices(ctx); err != nil || len(devices) != 0 {
		t.Fatalf("devices remained after revoke --all: %d, %v", len(devices), err)
	}
}
