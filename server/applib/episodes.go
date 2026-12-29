package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"time"

	"github.com/jiri-one/easypodcast/server/feed"
)

func milliseconds(t *time.Time) *int64 {
	if t == nil {
		return nil
	}
	return new(t.UnixMilli())
}

type episode struct {
	GUID              string  `json:"guid"`
	Title             string  `json:"title"`
	PublishedAt       *int64  `json:"published_at"`
	DurationSeconds   *int64  `json:"duration_s"`
	EnclosureURL      string  `json:"enclosure_url"`
	EnclosureType     *string `json:"enclosure_type"`
	EnclosureLength   *int64  `json:"enclosure_length"`
	Link              *string `json:"link"`
	ImageURL          *string `json:"image_url"`
	Description       string  `json:"description"`
	SearchTitle       string  `json:"search_title"`
	SearchDescription string  `json:"search_description"`
	Fingerprint       string  `json:"fingerprint,omitempty"`
}

func fetchResult(f feed.Response) map[string]any {
	result := map[string]any{"url": f.URL, "etag": f.ETag, "last_modified": f.LastModified, "document": nil}
	if d := f.Document; d != nil {
		episodes := make([]episode, len(d.Episodes))
		for i, e := range d.Episodes {
			episodes[i] = episode{
				Title: e.Title, PublishedAt: milliseconds(e.PublishedAt), DurationSeconds: e.DurationSeconds,
				EnclosureURL: e.EnclosureURL, EnclosureType: e.EnclosureType, EnclosureLength: e.EnclosureLength,
				Link: e.Link, ImageURL: e.ImageURL, Description: e.Description,
				SearchTitle: feed.NormalizeSearchText(e.Title), SearchDescription: feed.NormalizeSearchText(e.Description),
			}
			// The matcher may keep the stored GUID when the feed changes it.
			data, _ := json.Marshal(episodes[i])
			digest := sha256.Sum256(data)
			episodes[i].GUID, episodes[i].Fingerprint = e.GUID, hex.EncodeToString(digest[:8])
		}
		result["document"] = map[string]any{
			"title": d.Title, "author": d.Author, "description": d.Description, "image_url": d.ImageURL, "link": d.Link, "episodes": episodes,
		}
	}
	return result
}

type matchedEpisode struct {
	Index                int    `json:"index"`
	ID                   *int64 `json:"id"`
	GUID                 string `json:"guid"`
	EstimatedPublication *int64 `json:"estimated_publication"`
}

func match(r *request) (map[string]any, error) {
	if r.Existing == nil || r.Ambiguous == nil || r.Incoming == nil {
		return nil, errInvalidRequest
	}
	existing := make([]feed.Identity, len(r.Existing))
	for i, e := range r.Existing {
		if e.ID == nil || e.GUID == nil || e.EnclosureURL == nil {
			return nil, errInvalidRequest
		}
		existing[i] = feed.Identity{ID: *e.ID, GUID: *e.GUID, EnclosureURL: *e.EnclosureURL}
	}
	hashes := make([][]byte, len(r.Ambiguous))
	for i, s := range r.Ambiguous {
		hash, err := hex.DecodeString(s)
		if err != nil || len(hash) != sha256.Size {
			return nil, errInvalidRequest
		}
		hashes[i] = hash
	}
	incoming := make([]feed.Episode, len(r.Incoming))
	for i, e := range r.Incoming {
		if e.GUID == nil || e.EnclosureURL == nil {
			return nil, errInvalidRequest
		}
		incoming[i] = feed.Episode{GUID: *e.GUID, EnclosureURL: *e.EnclosureURL}
		if e.PublishedAt != nil {
			incoming[i].PublishedAt = new(time.UnixMilli(*e.PublishedAt))
		}
	}
	matches, added, err := feed.MatchEpisodes(existing, hashes, incoming)
	if err != nil {
		return nil, err
	}
	episodes := make([]matchedEpisode, len(matches))
	for i, m := range matches {
		episodes[i] = matchedEpisode{m.Index, m.ID, m.GUID, milliseconds(m.EstimatedPublication)}
	}
	ambiguous := make([]string, len(added))
	for i, hash := range added {
		ambiguous[i] = hex.EncodeToString(hash)
	}
	return map[string]any{"episodes": episodes, "ambiguous": ambiguous}, nil
}
