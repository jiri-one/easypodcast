package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jiri-one/easypodcast/server/feed"
)

type podcastImport struct {
	FeedURL           string          `json:"feed_url"`
	Aliases           []string        `json:"aliases"`
	Title             string          `json:"title"`
	Author            string          `json:"author"`
	Description       string          `json:"description"`
	ImageURL          *string         `json:"image_url"`
	Link              *string         `json:"link"`
	Subscribed        bool            `json:"subscribed"`
	ShowInNewEpisodes bool            `json:"show_in_new_episodes"`
	AmbiguousGUIDs    []string        `json:"ambiguous_guids"`
	Episodes          []episodeRecord `json:"episodes"`
}

func (p *podcastImport) UnmarshalJSON(data []byte) error {
	// Replacing invalid bytes could merge distinct GUIDs.
	if !utf8.Valid(data) {
		return errors.New("invalid UTF-8")
	}
	type document podcastImport
	return json.Unmarshal(data, (*document)(p))
}

func (a *api) importPodcast(w http.ResponseWriter, r *http.Request) {
	input := podcastImport{ShowInNewEpisodes: true}
	if !decodeJSON(w, r, &input) {
		return
	}
	addresses := append([]string{input.FeedURL}, input.Aliases...)
	for i, raw := range addresses {
		u, err := feed.NormalizeURL(raw)
		if err != nil || strings.ContainsRune(raw, 0) {
			apiError(w, http.StatusBadRequest, "invalid feed_url or alias")
			return
		}
		addresses[i] = u.String()
	}
	hashes := make([][]byte, len(input.AmbiguousGUIDs))
	for i, value := range input.AmbiguousGUIDs {
		hash, err := hex.DecodeString(value)
		if err != nil || len(hash) != sha256.Size {
			apiError(w, http.StatusBadRequest, "invalid ambiguous GUID hash")
			return
		}
		hashes[i] = hash
	}
	if hasNUL(&input.Title, &input.Author, &input.Description, input.Link, input.ImageURL) {
		apiError(w, http.StatusBadRequest, "invalid podcast text")
		return
	}
	input.Link, input.ImageURL = importLink(input.Link), importLink(input.ImageURL)
	for i := range input.Episodes {
		e := &input.Episodes[i]
		if hasNUL(&e.GUID, &e.Title, &e.Description, &e.EnclosureURL, e.EnclosureType, e.Link, e.ImageURL) ||
			e.DurationSeconds != nil && *e.DurationSeconds < 0 || e.EnclosureLength != nil && *e.EnclosureLength < 0 ||
			e.FeedOrder != nil && *e.FeedOrder < 0 {
			apiError(w, http.StatusBadRequest, "invalid episode")
			return
		}
		address := importLink(&e.EnclosureURL)
		if address == nil {
			apiError(w, http.StatusBadRequest, "invalid enclosure_url")
			return
		}
		e.EnclosureURL = *address
		e.Link, e.ImageURL = importLink(e.Link), importLink(e.ImageURL)
	}

	ids, err := a.store.importPodcast(r.Context(), input, addresses, hashes)
	var issue feed.Error
	switch {
	case errors.As(err, &issue):
		apiError(w, http.StatusUnprocessableEntity, issue.Error())
	case databaseSQLState(err) == "54000":
		apiError(w, http.StatusBadRequest, "feed address or GUID too long")
	case err != nil:
		storeError(w, r, err)
	default:
		jsonReply(w, r, http.StatusOK, map[string][]int64{"episode_ids": ids})
	}
}

func hasNUL(fields ...*string) bool {
	for _, value := range fields {
		if value != nil && strings.ContainsRune(*value, 0) {
			return true
		}
	}
	return false
}

func importLink(value *string) *string {
	if value == nil {
		return nil
	}
	if _, err := feed.NormalizeURL(*value); err != nil {
		return nil
	}
	// Feed refreshes compare enclosure URLs verbatim.
	return new(strings.TrimSpace(*value))
}

func (s store) importPodcast(ctx context.Context, input podcastImport, addresses []string, hashes [][]byte) ([]int64, error) {
	ids := make([]int64, len(input.Episodes))
	err := s.withFeedLock(ctx, func(tx pgx.Tx) error {
		var id int64
		err := tx.QueryRow(ctx, `SELECT podcast_id FROM unnest($1::text[]) WITH ORDINALITY AS input(url, position)
			JOIN feed_aliases USING (url) ORDER BY position LIMIT 1`, addresses).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			err = tx.QueryRow(ctx, `INSERT INTO podcasts (feed_url, title, author, description, image_url, link,
				subscribed, show_in_new_episodes) VALUES ($1,$2,$3,$4,$5,$6,$7,$8) RETURNING id`,
				addresses[0], input.Title, input.Author, input.Description, input.ImageURL, input.Link,
				input.Subscribed, input.ShowInNewEpisodes).Scan(&id)
		} else if err == nil && input.Subscribed {
			_, err = tx.Exec(ctx, "UPDATE podcasts SET subscribed = true, next_refresh_at = now() WHERE id = $1 AND NOT subscribed", id)
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO feed_aliases (url, podcast_id)
			SELECT unnest($1::text[]), $2 ON CONFLICT DO NOTHING`, addresses, id); err != nil {
			return err
		}

		existing, known, err := episodeHistory(ctx, tx, id, true)
		if err != nil {
			return err
		}
		incoming := make([]feed.Episode, len(input.Episodes))
		for i, e := range input.Episodes {
			incoming[i] = e.Episode
		}
		matches, discovered, err := feed.MatchImportedEpisodes(existing, append(known, hashes...), incoming)
		if err != nil {
			return err
		}
		if err := saveAmbiguousGUIDs(ctx, tx, id, append(hashes, discovered...)); err != nil {
			return err
		}
		var batch pgx.Batch
		for _, match := range matches {
			if match.ID != nil {
				ids[match.Index] = *match.ID
				continue
			}
			e := input.Episodes[match.Index]
			e.GUID = match.GUID
			e.insert(&batch, id, &ids[match.Index])
		}
		if batch.Len() != 0 {
			batch.Queue(`UPDATE podcasts SET episodes_version = episodes_version + 1, fetch_generation = fetch_generation + 1,
				etag = '', last_modified = '', next_refresh_at = now() WHERE id = $1`, id)
			if err := tx.SendBatch(ctx, &batch).Close(); err != nil {
				return err
			}
		}
		for _, match := range matches {
			for _, i := range match.RepeatedIndexes {
				ids[i] = ids[match.Index]
			}
		}
		return nil
	})
	return ids, err
}
