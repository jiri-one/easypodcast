package feed

import (
	"cmp"
	"slices"
	"time"
)

const previewEpisodes = 5

type Preview[T any] struct {
	Description  string              `json:"description"`
	Link         *string             `json:"link"`
	EpisodeCount int                 `json:"episode_count"`
	Episodes     []PreviewEpisode[T] `json:"episodes"`
}

type PreviewEpisode[T any] struct {
	Title           string `json:"title"`
	PublishedAt     *T     `json:"published_at"`
	DurationSeconds *int64 `json:"duration_s"`
}

func NewPreview[T any](d *Document, timestamp func(*time.Time) *T) Preview[T] {
	dates := estimatedPublications(d.Episodes)
	order := make([]int, len(d.Episodes))
	for i, e := range d.Episodes {
		order[i] = i
		dates[i] = cmp.Or(e.PublishedAt, dates[i])
	}
	slices.SortStableFunc(order, func(i, j int) int {
		a, b := dates[i], dates[j]
		switch {
		case a == b:
			return 0
		case a == nil:
			return 1
		case b == nil:
			return -1
		default:
			return b.Compare(*a)
		}
	})
	episodes := make([]PreviewEpisode[T], min(previewEpisodes, len(order)))
	for i := range episodes {
		e := d.Episodes[order[i]]
		episodes[i] = PreviewEpisode[T]{e.Title, timestamp(e.PublishedAt), e.DurationSeconds}
	}
	return Preview[T]{d.Description, d.Link, len(d.Episodes), episodes}
}
