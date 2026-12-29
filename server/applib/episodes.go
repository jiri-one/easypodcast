package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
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
	GUID        string `json:"guid"`
	Title       string `json:"title"`
	PublishedAt *int64 `json:"published_at"`
	feed.Episode
	SearchTitle       string `json:"search_title"`
	SearchDescription string `json:"search_description"`
	Fingerprint       string `json:"fingerprint,omitempty"`
}

func (e *episode) appendFingerprintData(buf []byte) []byte {
	for _, value := range []*string{&e.Title, &e.EnclosureURL, e.EnclosureType, e.Link, e.ImageURL,
		&e.Description, &e.SearchTitle, &e.SearchDescription} {
		if value == nil {
			buf = binary.AppendVarint(buf, -1)
		} else {
			buf = binary.AppendVarint(buf, int64(len(*value)))
			buf = append(buf, *value...)
		}
	}
	for _, value := range []*int64{e.PublishedAt, e.DurationSeconds, e.EnclosureLength} {
		if value == nil {
			buf = append(buf, 0)
		} else {
			buf = binary.AppendVarint(append(buf, 1), *value)
		}
	}
	return buf
}

func fetchResult(f feed.Response) map[string]any {
	result := map[string]any{"url": f.URL, "etag": f.ETag, "last_modified": f.LastModified, "document": nil}
	if d := f.Document; d != nil {
		episodes := make([]episode, len(d.Episodes))
		var scratch []byte
		for i, e := range d.Episodes {
			episodes[i] = episode{
				Title: e.Title, PublishedAt: milliseconds(e.PublishedAt), Episode: e,
				SearchTitle: feed.NormalizeSearchText(e.Title), SearchDescription: feed.NormalizeSearchText(e.Description),
			}
			// The matcher may keep the stored GUID when the feed changes it.
			scratch = episodes[i].appendFingerprintData(scratch[:0])
			digest := sha256.Sum256(scratch)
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
	hashes, err := feed.DecodeGUIDHashes(r.Ambiguous)
	if err != nil {
		return nil, errInvalidRequest
	}
	incoming := make([]feed.Episode, len(r.Incoming))
	for i, e := range r.Incoming {
		incoming[i] = feed.Episode{GUID: e.GUID, EnclosureURL: e.EnclosureURL}
		if e.PublishedAt != nil {
			incoming[i].PublishedAt = new(time.UnixMilli(*e.PublishedAt))
		}
	}
	matches, added, err := feed.MatchEpisodes(r.Existing, hashes, incoming)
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
