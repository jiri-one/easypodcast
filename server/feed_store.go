package main

import (
	"context"
	"errors"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jiri-one/easypodcast/server/feed"
)

func (s store) withFeedWriter(ctx context.Context, fn func() error) error {
	select {
	case s.feedWrites <- struct{}{}:
		defer func() { <-s.feedWrites }()
	case <-ctx.Done():
		return ctx.Err()
	}
	return fn()
}

func (s store) withFeedLock(ctx context.Context, fn func(pgx.Tx) error) error {
	return s.withFeedWriter(ctx, func() error {
		return pgx.BeginFunc(ctx, s.db, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock($1)", feedLock); err != nil {
				return err
			}
			return fn(tx)
		})
	})
}

const resubscribeSQL = `UPDATE podcasts p SET subscribed = true,
		next_refresh_at = CASE WHEN p.subscribed THEN p.next_refresh_at ELSE now() END
		FROM feed_aliases a WHERE a.url = $1 AND a.podcast_id = p.id RETURNING p.id`

func (s store) resubscribe(ctx context.Context, address string) (int64, error) {
	var id int64
	err := s.withFeedWriter(ctx, func() error {
		return s.db.QueryRow(ctx, resubscribeSQL, address).Scan(&id)
	})
	return id, err
}

func migrateFeedAliases(ctx context.Context, tx pgx.Tx) error {
	type alias struct {
		URL       string
		PodcastID int64
	}
	rows, err := tx.Query(ctx, "SELECT url, podcast_id FROM feed_aliases ORDER BY podcast_id, url")
	if err != nil {
		return err
	}
	aliases, err := pgx.CollectRows(rows, pgx.RowToStructByPos[alias])
	if err != nil {
		return err
	}
	var batch pgx.Batch
	for _, a := range aliases {
		u, err := feed.NormalizeURL(a.URL)
		if err == nil && u.String() != a.URL {
			batch.Queue("INSERT INTO feed_aliases (url, podcast_id) VALUES ($1,$2) ON CONFLICT DO NOTHING", u.String(), a.PodcastID)
		}
	}
	return tx.SendBatch(ctx, &batch).Close()
}

const feedTargetColumns = "id, feed_url, etag, last_modified, failures, fetch_generation"

func (s store) feedTarget(ctx context.Context, id int64) (feedTarget, error) {
	var f feedTarget
	err := s.db.QueryRow(ctx, "SELECT "+feedTargetColumns+" FROM podcasts WHERE id = $1 AND subscribed", id).
		Scan(&f.ID, &f.URL, &f.ETag, &f.LastModified, &f.Failures, &f.Generation)
	return f, err
}

func (s store) addFeed(ctx context.Context, original string, result feed.Response, next time.Time) (int64, bool, error) {
	var id int64
	var added bool
	err := s.withFeedLock(ctx, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT podcast_id FROM feed_aliases WHERE url IN ($1,$2)
			ORDER BY (url = $1) DESC LIMIT 1`, original, result.URL).Scan(&id)
		switch {
		case err == nil:
			if _, err := tx.Exec(ctx, "UPDATE podcasts SET subscribed = true WHERE id = $1", id); err != nil {
				return err
			}
		case errors.Is(err, pgx.ErrNoRows):
			if err := tx.QueryRow(ctx, "INSERT INTO podcasts (feed_url) VALUES ($1) RETURNING id", result.URL).Scan(&id); err != nil {
				return err
			}
			if err := saveFeed(ctx, tx, id, result, next); err != nil {
				return err
			}
			added = true
		default:
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO feed_aliases (url, podcast_id) VALUES ($1,$3), ($2,$3)
			ON CONFLICT DO NOTHING`, original, result.URL, id)
		return err
	})
	return id, added, err
}

func saveFeedAlias(ctx context.Context, tx pgx.Tx, id int64, address string, conflict feed.Error) error {
	var owner int64
	if err := tx.QueryRow(ctx, `INSERT INTO feed_aliases (url, podcast_id) VALUES ($1,$2)
		ON CONFLICT (url) DO UPDATE SET url = EXCLUDED.url RETURNING podcast_id`, address, id).Scan(&owner); err != nil {
		return err
	}
	if owner != id {
		return conflict
	}
	return nil
}

func (s store) changeFeed(ctx context.Context, id int64, original string, result feed.Response, next time.Time) (podcast, error) {
	var p podcast
	err := s.withFeedLock(ctx, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, "SELECT true FROM podcasts WHERE id = $1 AND subscribed FOR UPDATE", id).Scan(new(bool)); err != nil {
			return err
		}
		for _, address := range slices.Compact([]string{original, result.URL}) {
			if err := saveFeedAlias(ctx, tx, id, address, "feed belongs to another podcast"); err != nil {
				return err
			}
		}
		var lastEpisodeID *int64
		if err := tx.QueryRow(ctx, "SELECT max(id) FROM episodes WHERE podcast_id = $1", id).Scan(&lastEpisodeID); err != nil {
			return err
		}
		if err := saveFeed(ctx, tx, id, result, next); err != nil {
			return err
		}
		if lastEpisodeID != nil {
			var overlaps bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM episodes
				WHERE podcast_id = $1 AND id <= $2 AND NOT removed_from_feed)`, id, *lastEpisodeID).Scan(&overlaps); err != nil {
				return err
			}
			if !overlaps {
				return feed.Error("feed shares no episodes with this podcast")
			}
		}
		// Read before commit so the reply cannot show a concurrent change.
		var err error
		p, err = scanPodcast(tx.QueryRow(ctx, podcastByID, id))
		return err
	})
	return p, err
}

func (s store) applyRefresh(ctx context.Context, target feedTarget, result feed.Response, next time.Time) error {
	return s.withFeedLock(ctx, func(tx pgx.Tx) error {
		var generation int64
		if err := tx.QueryRow(ctx, "SELECT fetch_generation FROM podcasts WHERE id = $1 FOR UPDATE", target.ID).Scan(&generation); err != nil {
			return err
		}
		if generation != target.Generation {
			return nil
		}
		if result.URL != target.URL {
			if err := saveFeedAlias(ctx, tx, target.ID, result.URL, "feed redirects to another known podcast"); err != nil {
				return err
			}
		}
		return saveFeed(ctx, tx, target.ID, result, next)
	})
}

func saveFeed(ctx context.Context, tx pgx.Tx, id int64, result feed.Response, next time.Time) error {
	_, err := tx.Exec(ctx, `UPDATE podcasts SET feed_url = $2, etag = $3, last_modified = $4, next_refresh_at = $5,
		last_success_at = now(), last_error = NULL, failures = 0, fetch_generation = fetch_generation + 1 WHERE id = $1`,
		id, result.URL, result.ETag, result.LastModified, next)
	if err != nil || result.Document == nil {
		return err
	}
	f := result.Document
	_, err = tx.Exec(ctx, `UPDATE podcasts SET title = $2, author = $3, description = $4, image_url = $5, link = $6 WHERE id = $1`,
		id, f.Title, f.Author, f.Description, f.ImageURL, f.Link)
	if err != nil {
		return err
	}
	return saveEpisodes(ctx, tx, id, f.Episodes)
}

func episodeHistory(ctx context.Context, tx pgx.Tx, podcastID int64, importing bool) ([]feed.Identity, [][]byte, error) {
	source := " FROM episodes WHERE podcast_id = $1 ORDER BY removed_from_feed, id"
	if importing {
		// Later chunks must not change earlier address matches on retry.
		source = episodeListFrom + " ORDER BY feed.position IS NULL, id"
	}
	rows, err := tx.Query(ctx, "SELECT id, guid, enclosure_url"+source, podcastID)
	if err != nil {
		return nil, nil, err
	}
	existing, err := pgx.CollectRows(rows, pgx.RowToStructByPos[feed.Identity])
	if err != nil {
		return nil, nil, err
	}
	rows, err = tx.Query(ctx, "SELECT guid_hash FROM ambiguous_feed_guids WHERE podcast_id = $1", podcastID)
	if err != nil {
		return nil, nil, err
	}
	hashes, err := pgx.CollectRows(rows, pgx.RowTo[[]byte])
	return existing, hashes, err
}

func saveAmbiguousGUIDs(ctx context.Context, tx pgx.Tx, podcastID int64, hashes [][]byte) error {
	if len(hashes) == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO ambiguous_feed_guids (podcast_id, guid_hash)
		SELECT $1, unnest($2::bytea[]) ON CONFLICT DO NOTHING`, podcastID, hashes)
	return err
}

type episodeRecord struct {
	feed.Episode
	EstimatedPublication *time.Time `json:"estimated_publication"`
	RemovedFromFeed      bool       `json:"removed_from_feed"`
	FeedOrder            *int32     `json:"feed_order"`
}

func (e episodeRecord) values() []any {
	return []any{e.GUID, e.Title, e.PublishedAt, e.DurationSeconds, e.EnclosureURL, e.EnclosureType,
		e.EnclosureLength, e.Link, e.ImageURL, e.Description, e.EstimatedPublication}
}

func (e episodeRecord) insert(batch *pgx.Batch, podcastID int64, id *int64) {
	batch.Queue(`INSERT INTO episodes (guid, title, published_at, duration_s, enclosure_url, enclosure_type,
		enclosure_length, link, image_url, description, estimated_publication, search_text, podcast_id, removed_from_feed, feed_order)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15) RETURNING id`,
		append(e.values(), episodeSearchText(e.Title, e.Description), podcastID, e.RemovedFromFeed, e.FeedOrder)...).
		QueryRow(func(row pgx.Row) error { return row.Scan(id) })
}

func saveEpisodes(ctx context.Context, tx pgx.Tx, podcastID int64, incoming []feed.Episode) error {
	existing, hashes, err := episodeHistory(ctx, tx, podcastID, false)
	if err != nil {
		return err
	}
	matches, newHashes, err := feed.MatchEpisodes(existing, hashes, incoming)
	if err != nil {
		return err
	}
	if err := saveAmbiguousGUIDs(ctx, tx, podcastID, newHashes); err != nil {
		return err
	}
	var batch, search pgx.Batch
	live := make([]int64, len(matches))
	changed := false
	for i, match := range matches {
		e := episodeRecord{Episode: incoming[match.Index], EstimatedPublication: match.EstimatedPublication}
		e.GUID = match.GUID
		if match.ID == nil {
			e.insert(&batch, podcastID, &live[i])
			changed = true
		} else {
			batch.Queue(`UPDATE episodes SET guid = $1, title = $2, published_at = $3, duration_s = $4,
				enclosure_url = $5, enclosure_type = $6, enclosure_length = $7, link = $8, image_url = $9,
				description = $10, estimated_publication = $11, removed_from_feed = false WHERE id = $12 AND
				(removed_from_feed OR ROW(guid, title, published_at, duration_s, enclosure_url, enclosure_type,
				enclosure_length, link, image_url, description, estimated_publication) IS DISTINCT FROM
				ROW($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11))`, append(e.values(), *match.ID)...).
				Exec(func(tag pgconn.CommandTag) error {
					if tag.RowsAffected() != 0 {
						search.Queue("UPDATE episodes SET search_text = $1 WHERE id = $2", episodeSearchText(e.Title, e.Description), *match.ID)
						changed = true
					}
					return nil
				})
			live[i] = *match.ID
		}
	}
	if err := tx.SendBatch(ctx, &batch).Close(); err != nil {
		return err
	}
	if err := tx.SendBatch(ctx, &search).Close(); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `UPDATE episodes SET removed_from_feed = true, feed_order = NULL
		WHERE podcast_id = $1 AND NOT removed_from_feed AND NOT (id = ANY($2))`, podcastID, live)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE podcasts SET feed_episode_order = $2, episodes_version = episodes_version + 1
		WHERE id = $1 AND ($3 OR feed_episode_order IS DISTINCT FROM $2)`, podcastID, live, changed || tag.RowsAffected() != 0)
	return err
}
