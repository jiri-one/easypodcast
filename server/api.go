package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jiri-one/easypodcast/server/feed"
)

const maxRequestBytes = 1 << 20
const maxStateWait = 60

type api struct {
	store        store
	refresh      *refresher
	logins       loginLimiter
	loginSlots   chan struct{}
	now          func() time.Time
	shutdown     <-chan struct{}
	stateMu      sync.Mutex
	stateChanged chan struct{}
}

func newAPI(s store, refresh *refresher) *api {
	return &api{
		store: s, refresh: refresh, loginSlots: make(chan struct{}, 2),
		now: time.Now, stateChanged: make(chan struct{}),
	}
}

type apiCall func(http.ResponseWriter, *http.Request)

func (a *api) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", a.health)
	mux.HandleFunc("POST /api/login", a.login)
	mux.HandleFunc("POST /api/logout", a.authenticated(a.logout))
	mux.HandleFunc("POST /api/devices", a.authenticated(a.addDevice))
	mux.HandleFunc("GET /api/podcasts", a.authenticated(a.podcasts))
	mux.HandleFunc("GET /api/podcasts/preview", a.authenticated(a.previewPodcast))
	mux.HandleFunc("POST /api/podcasts", a.authenticated(a.subscribe))
	mux.HandleFunc("POST /api/podcasts/import", a.authenticated(a.importPodcast))
	mux.HandleFunc("DELETE /api/podcasts/{id}", a.authenticated(a.unsubscribe))
	mux.HandleFunc("PUT /api/podcasts/{id}/feed", a.authenticated(a.changeFeed))
	mux.HandleFunc("POST /api/podcasts/{id}/refresh", a.authenticated(a.refreshPodcast))
	mux.HandleFunc("PUT /api/podcasts/{id}/new-episodes", a.authenticated(a.setShowInNewEpisodes))
	mux.HandleFunc("DELETE /api/podcasts/{id}/new-episodes", a.authenticated(a.setShowInNewEpisodes))
	mux.HandleFunc("GET /api/podcasts/{id}/episodes", a.authenticated(a.episodes))
	mux.HandleFunc("GET /api/podcasts/{id}/search", a.authenticated(a.searchEpisodes))
	mux.HandleFunc("GET /api/search", a.authenticated(a.searchEpisodes))
	mux.HandleFunc("GET /api/directory", a.authenticated(a.searchDirectory))
	mux.HandleFunc("GET /api/episodes/{id}", a.authenticated(a.episode))
	mux.HandleFunc("GET /api/episodes/{id}/state", a.authenticated(a.episodeState))
	mux.HandleFunc("GET /api/episodes/{id}/thumbnail", a.authenticated(a.episodeThumbnail))
	mux.HandleFunc("PUT /api/episodes/{id}/watch", a.authenticated(a.setWatchPick))
	mux.HandleFunc("DELETE /api/episodes/{id}/watch", a.authenticated(a.setWatchPick))
	mux.HandleFunc("GET /api/state", a.authenticated(a.state))
	mux.HandleFunc("POST /api/state", a.authenticated(a.updateState))
	mux.HandleFunc("PUT /api/watch", a.authenticated(a.reportWatchDownloads))
	mux.HandleFunc("POST /api/refresh", a.authenticated(a.refreshAll))
	mux.HandleFunc("GET /api/refresh", a.authenticated(a.refreshStatus))
	mux.HandleFunc("GET /api/opml", a.authenticated(a.exportOPML))
	mux.HandleFunc("POST /api/opml", a.authenticated(a.importOPML))
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		apiError(w, http.StatusNotFound, "not found")
	})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Body != nil && r.Body != http.NoBody {
			limited := http.MaxBytesReader(w, r.Body, maxRequestBytes)
			defer limited.Close()
			body, err := io.ReadAll(limited)
			var oversized *http.MaxBytesError
			if errors.As(err, &oversized) {
				apiError(w, http.StatusRequestEntityTooLarge, "body exceeds 1 MiB")
				return
			}
			if err != nil {
				apiError(w, http.StatusBadRequest, "could not read request body")
				return
			}
			r.Body = io.NopCloser(bytes.NewReader(body))
		}
		mux.ServeHTTP(w, r)
	})
}

type deviceContextKey struct{}

func (a *api) authenticated(next apiCall) apiCall {
	return func(w http.ResponseWriter, r *http.Request) {
		scheme, token, ok := strings.Cut(r.Header.Get("Authorization"), " ")
		if !ok || !strings.EqualFold(scheme, "Bearer") {
			apiError(w, http.StatusUnauthorized, "valid bearer token required")
			return
		}
		id, err := a.store.deviceID(r.Context(), token)
		if errors.Is(err, pgx.ErrNoRows) {
			apiError(w, http.StatusUnauthorized, "valid bearer token required")
			return
		}
		if err != nil {
			storeError(w, r, err)
			return
		}
		w.Header().Set("Cache-Control", "private, no-cache")
		next(w, r.WithContext(context.WithValue(r.Context(), deviceContextKey{}, id)))
	}
}

func jsonReply(w http.ResponseWriter, r *http.Request, status int, value any) {
	data, err := json.Marshal(value)
	if err != nil {
		storeError(w, r, err)
		return
	}
	writeJSON(w, status, data)
}

func writeJSON(w http.ResponseWriter, status int, data []byte) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_, _ = w.Write(data)
}

func conditionalJSON(w http.ResponseWriter, r *http.Request, value any) {
	data, err := json.Marshal(value)
	if err != nil {
		storeError(w, r, err)
		return
	}
	tag := fmt.Sprintf("\"%x\"", sha256.Sum256(data))
	if !respondNotModified(w, r, tag) {
		w.Header().Set("ETag", tag)
		writeJSON(w, http.StatusOK, data)
	}
}

func respondNotModified(w http.ResponseWriter, r *http.Request, tag string) bool {
	if !matchesETag(r, tag) {
		return false
	}
	w.Header().Set("ETag", tag)
	w.WriteHeader(http.StatusNotModified)
	return true
}

func matchesETag(r *http.Request, tag string) bool {
	value := strings.TrimPrefix(tag, "W/")
	for _, field := range r.Header.Values("If-None-Match") {
		for part := range strings.SplitSeq(field, ",") {
			part = strings.TrimSpace(part)
			if part == "*" || strings.TrimPrefix(part, "W/") == value {
				return true
			}
		}
	}
	return false
}

func apiError(w http.ResponseWriter, status int, message string) {
	data, _ := json.Marshal(map[string]string{"error": message})
	writeJSON(w, status, data)
}

func storeError(w http.ResponseWriter, r *http.Request, err error) {
	if errors.Is(err, pgx.ErrNoRows) {
		apiError(w, http.StatusNotFound, "not found")
		return
	}
	status := http.StatusInternalServerError
	attrs := []slog.Attr{slog.String("method", r.Method), slog.String("route", r.Pattern), slog.Int("status", status)}
	switch code := databaseSQLState(err); {
	case code != "":
		attrs = append(attrs, slog.String("sqlstate", code))
	case errors.Is(err, context.Canceled):
		attrs = append(attrs, slog.String("reason", "context canceled"))
	case errors.Is(err, context.DeadlineExceeded):
		attrs = append(attrs, slog.String("reason", "context deadline exceeded"))
	}
	slog.LogAttrs(r.Context(), slog.LevelError, "Could not complete request", attrs...)
	apiError(w, status, "internal server error")
}

func decodeJSON(w http.ResponseWriter, r *http.Request, out any) bool {
	decoder := json.NewDecoder(r.Body)
	if err := decoder.Decode(out); err != nil || decoder.Decode(new(any)) != io.EOF {
		apiError(w, http.StatusBadRequest, "invalid JSON body")
		return false
	}
	return true
}

func pathID(w http.ResponseWriter, r *http.Request) (int64, bool) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		apiError(w, http.StatusBadRequest, "invalid id")
		return 0, false
	}
	return id, true
}

func (a *api) health(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := a.store.checkSchema(ctx); err != nil {
		apiError(w, http.StatusServiceUnavailable, "database unavailable")
		return
	}
	jsonReply(w, r, http.StatusOK, map[string]string{"status": "ok"})
}

func validDeviceName(name string) bool {
	return strings.TrimSpace(name) != "" && !strings.ContainsRune(name, 0)
}

func (a *api) login(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	var input struct {
		Username   string `json:"username"`
		Password   string `json:"password"`
		DeviceName string `json:"device_name"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	if !validDeviceName(input.DeviceName) || strings.ContainsRune(input.Username, 0) {
		apiError(w, http.StatusBadRequest, "invalid username or device name")
		return
	}
	select {
	case a.loginSlots <- struct{}{}:
		defer func() { <-a.loginSlots }()
	case <-r.Context().Done():
		return
	default:
		w.Header().Set("Retry-After", "1")
		apiError(w, http.StatusTooManyRequests, "login is busy")
		return
	}
	finish, wait := a.logins.start(r)
	if wait > 0 {
		w.Header().Set("Retry-After", strconv.FormatInt(int64((wait+time.Second-1)/time.Second), 10))
		apiError(w, http.StatusTooManyRequests, "too many login attempts")
		return
	}
	failed := false
	defer func() { finish(failed) }()
	valid, err := a.store.verifyPassword(r.Context(), input.Username, input.Password)
	if err != nil {
		storeError(w, r, err)
		return
	}
	if !valid {
		failed = true
		apiError(w, http.StatusUnauthorized, "wrong credentials")
		return
	}
	a.issueToken(w, r, input.DeviceName, http.StatusOK)
}

func (a *api) addDevice(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	var input struct {
		DeviceName string `json:"device_name"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	if !validDeviceName(input.DeviceName) {
		apiError(w, http.StatusBadRequest, "invalid device name")
		return
	}
	a.issueToken(w, r, input.DeviceName, http.StatusCreated)
}

func (a *api) issueToken(w http.ResponseWriter, r *http.Request, name string, status int) {
	revision, err := a.store.currentStateRevision(r.Context())
	if err != nil {
		storeError(w, r, err)
		return
	}
	token, id, err := a.store.createDevice(r.Context(), name)
	if err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, status, struct {
		Token    string `json:"token"`
		DeviceID int64  `json:"device_id"`
		ServerID string `json:"server_id"`
	}{token, id, revision.ServerID})
}

func (a *api) logout(w http.ResponseWriter, r *http.Request) {
	id := r.Context().Value(deviceContextKey{}).(int64)
	changed, err := a.store.revokeDevices(r.Context(), &id)
	a.finishStateChange(w, r, changed, err)
}

func (a *api) finishStateChange(w http.ResponseWriter, r *http.Request, changed bool, err error) {
	if err != nil {
		storeError(w, r, err)
		return
	}
	if changed {
		a.notifyStateChanged()
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) podcasts(w http.ResponseWriter, r *http.Request) {
	items, err := a.store.podcasts(r.Context(), false)
	if err != nil {
		storeError(w, r, err)
		return
	}
	conditionalJSON(w, r, items)
}

func (a *api) previewPodcast(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), feedOperationTimeout)
	defer cancel()
	address, err := feed.NormalizeURL(r.URL.Query().Get("feed_url"))
	if err != nil {
		apiError(w, http.StatusUnprocessableEntity, err.Error())
		return
	}
	result, err := a.refresh.feeds.Fetch(ctx, address.String(), "", "", nil)
	if err != nil {
		apiError(w, http.StatusUnprocessableEntity, err.Error())
		return
	}
	jsonReply(w, r, http.StatusOK, feed.NewPreview(result.Document, nullableTimestamp))
}

func (a *api) subscribe(w http.ResponseWriter, r *http.Request) {
	var input struct {
		FeedURL string `json:"feed_url"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	p, added, err := a.refresh.subscribe(r.Context(), input.FeedURL)
	var issue feed.Error
	switch {
	case errors.As(err, &issue):
		apiError(w, http.StatusUnprocessableEntity, issue.Error())
	case err != nil:
		storeError(w, r, err)
	case added:
		jsonReply(w, r, http.StatusCreated, p)
	default:
		jsonReply(w, r, http.StatusOK, p)
	}
}

func (a *api) unsubscribe(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	if err := a.store.unsubscribe(r.Context(), id); err != nil {
		storeError(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) changeFeed(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	var input struct {
		FeedURL string `json:"feed_url"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	p, err := a.refresh.changeFeed(r.Context(), id, input.FeedURL)
	var issue feed.Error
	switch {
	case errors.As(err, &issue):
		apiError(w, http.StatusUnprocessableEntity, issue.Error())
	case err != nil:
		storeError(w, r, err)
	default:
		jsonReply(w, r, http.StatusOK, p)
	}
}

func (a *api) refreshPodcast(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), feedOperationTimeout)
	defer cancel()
	target, err := a.store.feedTarget(ctx, id)
	if err == nil {
		err = a.refresh.refresh(ctx, target, a.refresh.feeds)
	}
	var problem feed.Error
	switch {
	case errors.Is(r.Context().Err(), context.Canceled):
		return
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		apiError(w, http.StatusGatewayTimeout, "feed refresh timed out")
	case errors.As(err, &problem):
		logFeedRefreshFailure(id, problem)
		w.WriteHeader(http.StatusNoContent)
	case err != nil:
		storeError(w, r, err)
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

func (a *api) setShowInNewEpisodes(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	if err := a.store.setShowInNewEpisodes(r.Context(), id, r.Method == http.MethodPut); err != nil {
		storeError(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) episodes(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	items, err := a.store.episodes(r.Context(), id)
	if err != nil {
		storeError(w, r, err)
		return
	}
	conditionalJSON(w, r, items)
}

func (a *api) searchEpisodes(w http.ResponseWriter, r *http.Request) {
	search := a.store.searchAllEpisodes
	if r.PathValue("id") != "" {
		id, ok := pathID(w, r)
		if !ok {
			return
		}
		search = func(ctx context.Context, words []string, played *bool) ([]int64, error) {
			return a.store.searchEpisodes(ctx, id, words, played)
		}
	}
	params, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		apiError(w, http.StatusBadRequest, "invalid query parameters")
		return
	}
	var played *bool
	if values, present := params["played"]; present {
		if len(values) != 1 || (values[0] != "true" && values[0] != "false") {
			apiError(w, http.StatusBadRequest, "played must be true or false")
			return
		}
		value := values[0] == "true"
		played = &value
	}
	query := strings.TrimSpace(feed.NormalizeSearchText(params.Get("q")))
	if utf8.RuneCountInString(query) < 2 {
		apiError(w, http.StatusBadRequest, "q must contain at least two characters")
		return
	}
	if strings.ContainsRune(query, 0) {
		apiError(w, http.StatusBadRequest, "q must be valid text")
		return
	}
	ids, err := search(r.Context(), strings.Fields(query), played)
	if err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, http.StatusOK, map[string][]int64{"episode_ids": ids})
}

func (a *api) episode(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	detail, err := a.store.episode(r.Context(), id)
	if err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, http.StatusOK, detail)
}

func (a *api) episodeThumbnail(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	detail, err := a.store.episode(r.Context(), id)
	if err != nil {
		storeError(w, r, err)
		return
	}
	// The app files the reply under the address it knows, which a feed refresh
	// may since have changed.
	if detail.ImageURL == nil || *detail.ImageURL != r.URL.Query().Get("image") {
		apiError(w, http.StatusNotFound, "episode has no such image")
		return
	}
	data, err := a.refresh.feeds.Thumbnail(r.Context(), *detail.ImageURL)
	if err != nil {
		apiError(w, http.StatusBadGateway, feed.ErrThumbnailSource.Error())
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	_, _ = w.Write(data)
}

func (a *api) episodeState(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	state, err := a.store.episodeState(r.Context(), id)
	if err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, http.StatusOK, map[string]*episodeState{"state": state})
}

func (a *api) state(w http.ResponseWriter, r *http.Request) {
	wait := preferredWait(r.Header)
	if wait > 0 {
		w.Header().Set("Preference-Applied", "wait="+strconv.Itoa(wait))
	}
	if len(r.Header.Values("If-None-Match")) > 0 {
		// Taken before the revision read, so a commit in between still ends the wait.
		changed := a.stateChanges()
		revision, err := a.store.currentStateRevision(r.Context())
		if err != nil {
			storeError(w, r, err)
			return
		}
		if wait > 0 && matchesETag(r, revision.etag()) {
			select {
			case <-r.Context().Done():
				return
			case <-a.shutdown:
				// Shutdown must not wait for a database connection.
				respondNotModified(w, r, revision.etag())
				return
			case <-changed:
			case <-time.After(time.Duration(wait) * time.Second):
			}
			if revision, err = a.store.currentStateRevision(r.Context()); err != nil {
				storeError(w, r, err)
				return
			}
		}
		if respondNotModified(w, r, revision.etag()) {
			return
		}
	}
	snapshot, err := a.store.state(r.Context())
	if err != nil {
		storeError(w, r, err)
		return
	}
	tag := snapshot.etag()
	if respondNotModified(w, r, tag) {
		return
	}
	w.Header().Set("ETag", tag)
	jsonReply(w, r, http.StatusOK, struct {
		stateSnapshot
		ServerTime timestamp `json:"server_time"`
	}{snapshot, timestamp{a.now()}})
}

func preferredWait(header http.Header) int {
	for _, field := range header.Values("Prefer") {
		for preference := range strings.SplitSeq(field, ",") {
			preference, _, _ = strings.Cut(preference, ";")
			name, value, _ := strings.Cut(preference, "=")
			if strings.EqualFold(strings.TrimSpace(name), "wait") {
				seconds, err := strconv.Atoi(strings.TrimSpace(value))
				if err != nil || seconds <= 0 {
					return 0
				}
				return min(seconds, maxStateWait)
			}
		}
	}
	return 0
}

func (a *api) stateChanges() <-chan struct{} {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	return a.stateChanged
}

func (a *api) notifyStateChanged() {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	close(a.stateChanged)
	a.stateChanged = make(chan struct{})
}

func (r stateRevision) etag() string {
	// The server clock changes even when the state representation is otherwise equivalent.
	return fmt.Sprintf(`W/"state-%s-%d"`, r.ServerID, r.version)
}

func (a *api) updateState(w http.ResponseWriter, r *http.Request) {
	var input *struct {
		stateChange
		ServerID *string `json:"server_id"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	if input == nil {
		apiError(w, http.StatusBadRequest, "invalid state")
		return
	}
	input.expectedServerID = input.ServerID
	result, err := a.store.updateState(r.Context(), input.stateChange, a.now())
	switch {
	case errors.Is(err, errServerIDChanged):
		jsonReply(w, r, http.StatusConflict, map[string]string{"error": err.Error(), "server_id": result.ServerID})
	case errors.Is(err, errInvalidState):
		apiError(w, http.StatusBadRequest, err.Error())
	case err != nil:
		storeError(w, r, err)
	default:
		if result.changed {
			a.notifyStateChanged()
		}
		jsonReply(w, r, http.StatusOK, result)
	}
}

func (a *api) setWatchPick(w http.ResponseWriter, r *http.Request) {
	id, ok := pathID(w, r)
	if !ok {
		return
	}
	changed, err := a.store.setWatchPick(r.Context(), id, r.Method == http.MethodPut)
	a.finishStateChange(w, r, changed, err)
}

func (a *api) reportWatchDownloads(w http.ResponseWriter, r *http.Request) {
	var input struct {
		Downloaded []*int64 `json:"downloaded"`
	}
	if !decodeJSON(w, r, &input) {
		return
	}
	if input.Downloaded == nil || slices.Contains(input.Downloaded, nil) {
		apiError(w, http.StatusBadRequest, "downloaded must be a list of episode IDs")
		return
	}
	id := r.Context().Value(deviceContextKey{}).(int64)
	changed, err := a.store.reportWatchDownloads(r.Context(), id, input.Downloaded)
	a.finishStateChange(w, r, changed, err)
}

func (a *api) refreshAll(w http.ResponseWriter, r *http.Request) {
	jsonReply(w, r, http.StatusAccepted, a.refresh.requestRefresh())
}

func (a *api) refreshStatus(w http.ResponseWriter, r *http.Request) {
	jsonReply(w, r, http.StatusOK, a.refresh.status())
}

func (a *api) exportOPML(w http.ResponseWriter, r *http.Request) {
	podcasts, err := a.store.podcasts(r.Context(), true)
	if err != nil {
		storeError(w, r, err)
		return
	}
	subscriptions := make([]feed.Subscription, len(podcasts))
	for i, p := range podcasts {
		subscriptions[i] = feed.Subscription{Title: p.Title, FeedURL: p.FeedURL, Link: p.Link}
	}
	data, err := feed.ExportOPML(subscriptions)
	if err != nil {
		storeError(w, r, err)
		return
	}
	w.Header().Set("Content-Type", "text/x-opml; charset=utf-8")
	_, _ = w.Write(data)
}

func (a *api) importOPML(w http.ResponseWriter, r *http.Request) {
	addresses, err := feed.ParseOPML(r.Body)
	if err != nil {
		apiError(w, http.StatusBadRequest, err.Error())
		return
	}
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), opmlTimeout)
	defer cancel()
	result, err := a.refresh.importOPML(ctx, addresses)
	if err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, http.StatusOK, result)
}
