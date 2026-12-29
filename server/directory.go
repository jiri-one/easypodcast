package main

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jiri-one/easypodcast/server/feed"
)

type directoryPodcast struct {
	FeedURL    string  `json:"feed_url"`
	Title      string  `json:"title"`
	Author     string  `json:"author"`
	ImageURL   *string `json:"image_url"`
	Subscribed bool    `json:"subscribed"`
}

func configuredDirectoryURL(name, defaultURL string) (*url.URL, error) {
	value := os.Getenv(name)
	switch value {
	case "off":
		return nil, nil
	case "":
		value = defaultURL
	}
	address, err := feed.NormalizeURL(value)
	if err != nil {
		return nil, fmt.Errorf("%s must be an HTTP or HTTPS URL or off", name)
	}
	return address, nil
}

func (a *api) searchDirectory(w http.ResponseWriter, r *http.Request) {
	if a.refresh.directoryURL == nil {
		apiError(w, http.StatusNotFound, "podcast directory is off")
		return
	}
	query := strings.TrimSpace(r.URL.Query().Get("q"))
	if utf8.RuneCountInString(query) < 2 {
		apiError(w, http.StatusBadRequest, "q must contain at least two characters")
		return
	}
	results, err := a.refresh.searchDirectory(r.Context(), query)
	if err != nil {
		apiError(w, http.StatusBadGateway, "podcast directory unavailable")
		return
	}
	if err := a.store.markDirectorySubscriptions(r.Context(), results); err != nil {
		storeError(w, r, err)
		return
	}
	jsonReply(w, r, http.StatusOK, results)
}

func (r *refresher) searchDirectory(ctx context.Context, query string) ([]directoryPodcast, error) {
	podcasts, fallbackErr, err := r.feeds.SearchDirectory(ctx, query, r.directoryURL, r.youradioURL)
	if fallbackErr != nil {
		logDirectoryFailure(ctx, "youradio", fallbackErr)
	} else if err != nil {
		logDirectoryFailure(ctx, "apple", err)
	}
	if err != nil {
		return nil, err
	}
	results := make([]directoryPodcast, len(podcasts))
	for i, p := range podcasts {
		results[i] = directoryPodcast{FeedURL: p.FeedURL, Title: p.Title, Author: p.Author, ImageURL: p.ImageURL}
	}
	return results, nil
}

func logDirectoryFailure(ctx context.Context, directory string, err error) {
	if ctx.Err() == nil {
		slog.Warn("Podcast directory request failed", "directory", directory, "reason", err.Error())
	}
}

func (s store) markDirectorySubscriptions(ctx context.Context, results []directoryPodcast) error {
	if len(results) == 0 {
		return nil
	}
	feeds := make([]string, len(results))
	for i, result := range results {
		feeds[i] = result.FeedURL
	}
	rows, err := s.db.Query(ctx, `SELECT a.url FROM feed_aliases a
		JOIN podcasts p ON p.id = a.podcast_id WHERE p.subscribed AND a.url = ANY($1)`, feeds)
	if err != nil {
		return err
	}
	subscribed, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return err
	}
	for i := range results {
		results[i].Subscribed = slices.Contains(subscribed, results[i].FeedURL)
	}
	return nil
}
