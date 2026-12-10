package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
)

const (
	directoryLimit    = 25
	directoryTimeout  = 8 * time.Second
	maxDirectoryBytes = 1 << 20
)

var errInvalidDirectoryResponse = errors.New("invalid response")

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
	address, err := feedURL(value)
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
	search, cancel := context.WithTimeout(ctx, directoryTimeout)
	defer cancel()
	apple, err := r.searchAppleDirectory(search, query)
	if err != nil {
		logDirectoryFailure(ctx, "apple", err)
		return nil, err
	}
	if r.youradioURL == nil {
		return apple, nil
	}
	words := strings.Fields(normalizeSearchText(query))
	if slices.ContainsFunc(apple, func(result directoryPodcast) bool { return result.matches(words) }) {
		return apple, nil
	}
	youradio, err := r.searchYouradioDirectory(search, query)
	if err != nil {
		logDirectoryFailure(ctx, "youradio", err)
		return apple, nil
	}
	return mergeDirectoryResults(youradio, apple, words), nil
}

func logDirectoryFailure(ctx context.Context, directory string, err error) {
	if ctx.Err() == nil {
		slog.Warn("Podcast directory request failed", "directory", directory, "reason", err.Error())
	}
}

func (r *refresher) searchAppleDirectory(ctx context.Context, query string) ([]directoryPodcast, error) {
	var response struct {
		Results []struct {
			FeedURL  string `json:"feedUrl"`
			Title    string `json:"collectionName"`
			Author   string `json:"artistName"`
			ImageURL string `json:"artworkUrl100"`
		} `json:"results"`
	}
	params := map[string]string{"term": query, "media": "podcast", "entity": "podcast"}
	if err := r.fetchDirectory(ctx, *r.directoryURL, params, &response); err != nil {
		return nil, err
	}
	if response.Results == nil {
		return nil, errInvalidDirectoryResponse
	}
	results := make([]directoryPodcast, 0, min(directoryLimit, len(response.Results)))
	seen := make(map[string]bool, cap(results))
	for _, item := range response.Results {
		result, ok := directoryResult(item.FeedURL, item.Title, item.Author, item.ImageURL)
		if !ok || seen[result.FeedURL] {
			continue
		}
		seen[result.FeedURL] = true
		results = append(results, result)
		if len(results) == directoryLimit {
			break
		}
	}
	return results, nil
}

func (r *refresher) searchYouradioDirectory(ctx context.Context, query string) ([]directoryPodcast, error) {
	var response []struct {
		FeedURL  string `json:"rss_feed_url"`
		Title    string `json:"headline"`
		Author   string `json:"source"`
		ImageURL string `json:"image_square_url"`
	}
	if err := r.fetchDirectory(ctx, *r.youradioURL, map[string]string{"search": query}, &response); err != nil {
		return nil, err
	}
	if response == nil {
		return nil, errInvalidDirectoryResponse
	}
	results := make([]directoryPodcast, 0, len(response))
	for _, item := range response {
		if result, ok := directoryResult(item.FeedURL, item.Title, item.Author, item.ImageURL); ok {
			results = append(results, result)
		}
	}
	return results, nil
}

func mergeDirectoryResults(youradio, apple []directoryPodcast, words []string) []directoryPodcast {
	seenFeeds := make(map[string]bool, len(apple)+len(youradio))
	appleTitles := make(map[string]bool, len(apple))
	for _, item := range apple {
		seenFeeds[item.FeedURL] = true
		appleTitles[foldedDirectoryTitle(item.Title)] = true
	}
	results := make([]directoryPodcast, 0, len(youradio)+len(apple))
	for _, item := range youradio {
		if seenFeeds[item.FeedURL] || !item.matches(words) {
			continue
		}
		seenFeeds[item.FeedURL] = true
		if !appleTitles[foldedDirectoryTitle(item.Title)] {
			results = append(results, item)
		}
	}
	results = append(results, apple...)
	return results[:min(len(results), directoryLimit)]
}

func directoryResult(feed, title, author, image string) (directoryPodcast, bool) {
	address, err := feedURL(feed)
	title = strings.TrimSpace(title)
	if err != nil || title == "" {
		return directoryPodcast{}, false
	}
	return directoryPodcast{
		FeedURL:  address.String(),
		Title:    title,
		Author:   strings.TrimSpace(author),
		ImageURL: resolveLink(&url.URL{}, image),
	}, true
}

func (d directoryPodcast) matches(words []string) bool {
	text := normalizeSearchText(d.Title + " " + d.Author)
	for _, word := range words {
		if !strings.Contains(text, word) {
			return false
		}
	}
	return true
}

func foldedDirectoryTitle(title string) string {
	return strings.Join(strings.Fields(normalizeSearchText(title)), " ")
}

func (r *refresher) fetchDirectory(ctx context.Context, address url.URL, params map[string]string, response any) error {
	query := address.Query()
	for name, value := range params {
		query.Set(name, value)
	}
	query.Set("limit", strconv.Itoa(directoryLimit))
	address.RawQuery = query.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address.String(), nil)
	if err != nil {
		return errors.New("invalid directory URL")
	}
	req.Header.Set("User-Agent", r.userAgent)
	resp, err := r.client.Do(req)
	if err != nil {
		return feedTransportError(err, "directory request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxDirectoryBytes+1))
	if err != nil {
		return feedTransportError(err, "could not read directory response")
	}
	if len(body) > maxDirectoryBytes {
		return errors.New("response too large")
	}
	if err := json.Unmarshal(body, response); err != nil {
		return errInvalidDirectoryResponse
	}
	return nil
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
