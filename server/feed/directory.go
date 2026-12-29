package feed

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	directoryLimit    = 25
	directoryTimeout  = 8 * time.Second
	maxDirectoryBytes = 1 << 20
)

const errInvalidDirectoryResponse = Error("invalid response")

type DirectoryPodcast struct {
	FeedURL  string  `json:"feed_url"`
	Title    string  `json:"title"`
	Author   string  `json:"author"`
	ImageURL *string `json:"image_url"`
}

func (r *Client) SearchDirectory(ctx context.Context, query string, appleURL, youradioURL *url.URL) (podcasts []DirectoryPodcast, fallbackErr, err error) {
	search, cancel := context.WithTimeout(ctx, directoryTimeout)
	defer cancel()
	apple, err := r.searchAppleDirectory(search, query, appleURL)
	if err != nil {
		return nil, nil, err
	}
	words := strings.Fields(NormalizeSearchText(query))
	if youradioURL == nil || len(words) == 0 ||
		slices.ContainsFunc(apple, func(result DirectoryPodcast) bool { return result.matches(words) }) {
		return apple, nil, nil
	}
	youradio, err := r.searchYouradioDirectory(search, query, youradioURL)
	if err != nil {
		return apple, err, ctx.Err()
	}
	return mergeDirectoryResults(youradio, apple, words), nil, nil
}

func (r *Client) searchAppleDirectory(ctx context.Context, query string, appleURL *url.URL) ([]DirectoryPodcast, error) {
	var response struct {
		Results []struct {
			FeedURL  string `json:"feedUrl"`
			Title    string `json:"collectionName"`
			Author   string `json:"artistName"`
			ImageURL string `json:"artworkUrl100"`
		} `json:"results"`
	}
	params := map[string]string{"term": query, "media": "podcast", "entity": "podcast"}
	if err := r.fetchDirectory(ctx, *appleURL, params, &response); err != nil {
		return nil, err
	}
	if response.Results == nil {
		return nil, errInvalidDirectoryResponse
	}
	results := make([]DirectoryPodcast, 0, min(directoryLimit, len(response.Results)))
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

func (r *Client) searchYouradioDirectory(ctx context.Context, query string, youradioURL *url.URL) ([]DirectoryPodcast, error) {
	var response []struct {
		FeedURL  string `json:"rss_feed_url"`
		Title    string `json:"headline"`
		Author   string `json:"source"`
		ImageURL string `json:"image_square_url"`
	}
	if err := r.fetchDirectory(ctx, *youradioURL, map[string]string{"search": query}, &response); err != nil {
		return nil, err
	}
	if response == nil {
		return nil, errInvalidDirectoryResponse
	}
	results := make([]DirectoryPodcast, 0, len(response))
	for _, item := range response {
		if result, ok := directoryResult(item.FeedURL, item.Title, item.Author, item.ImageURL); ok {
			results = append(results, result)
		}
	}
	return results, nil
}

func mergeDirectoryResults(youradio, apple []DirectoryPodcast, words []string) []DirectoryPodcast {
	seenFeeds := make(map[string]bool, len(apple)+len(youradio))
	appleTitles := make(map[string]bool, len(apple))
	for _, item := range apple {
		seenFeeds[item.FeedURL] = true
		appleTitles[foldedDirectoryTitle(item.Title)] = true
	}
	results := make([]DirectoryPodcast, 0, len(youradio)+len(apple))
	for _, item := range youradio {
		if seenFeeds[item.FeedURL] {
			continue
		}
		seenFeeds[item.FeedURL] = true
		if item.matches(words) && !appleTitles[foldedDirectoryTitle(item.Title)] {
			results = append(results, item)
		}
	}
	results = append(results, apple...)
	return results[:min(len(results), directoryLimit)]
}

func directoryResult(feed, title, author, image string) (DirectoryPodcast, bool) {
	address, err := NormalizeURL(feed)
	title = strings.TrimSpace(title)
	if err != nil || title == "" {
		return DirectoryPodcast{}, false
	}
	return DirectoryPodcast{
		FeedURL:  address.String(),
		Title:    title,
		Author:   strings.TrimSpace(author),
		ImageURL: resolveLink(&url.URL{}, image),
	}, true
}

func (d DirectoryPodcast) matches(words []string) bool {
	text := NormalizeSearchText(d.Title + " " + d.Author)
	for _, word := range words {
		if !strings.Contains(text, word) {
			return false
		}
	}
	return true
}

func foldedDirectoryTitle(title string) string {
	return strings.Join(strings.Fields(NormalizeSearchText(title)), " ")
}

func (r *Client) fetchDirectory(ctx context.Context, address url.URL, params map[string]string, response any) error {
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
	resp, err := r.HTTP.Do(req)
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
