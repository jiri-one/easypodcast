package feed

import (
	"reflect"
	"strconv"
	"testing"
	"time"
)

func TestPreview(t *testing.T) {
	first, second, third := new(time.Unix(1, 0)), new(time.Unix(2, 0)), new(time.Unix(3, 0))
	length := new(int64(300))
	d := Document{Description: "A radio diary", Link: new("https://radio.invalid"), Episodes: []Episode{
		{Title: "Oldest", PublishedAt: first},
		{Title: "Second", PublishedAt: second},
		{Title: "Extra"},
		{Title: "Latest", PublishedAt: third, DurationSeconds: length},
		{Title: "Same date", PublishedAt: new(*third)},
		{Title: "Afterword"},
	}}
	want := Preview[time.Time]{"A radio diary", d.Link, 6, []PreviewEpisode[time.Time]{
		{"Extra", nil, nil}, {"Latest", third, length}, {"Same date", third, nil},
		{"Afterword", nil, nil}, {"Second", second, nil},
	}}
	asTime := func(t *time.Time) *time.Time { return t }
	if got := NewPreview(&d, asTime); !reflect.DeepEqual(got, want) {
		t.Fatalf("preview: %+v", got)
	}
	d = Document{Episodes: []Episode{{Title: "B"}, {Title: "A"}}}
	want = Preview[time.Time]{"", nil, 2, []PreviewEpisode[time.Time]{{"B", nil, nil}, {"A", nil, nil}}}
	if got := NewPreview(&d, asTime); !reflect.DeepEqual(got, want) {
		t.Fatalf("undated: %+v", got)
	}
	if got := NewPreview(&Document{}, asTime); got.EpisodeCount != 0 || got.Episodes == nil || len(got.Episodes) != 0 {
		t.Fatalf("empty: %+v", got)
	}
}

func TestPreviewKeepsFeedOrderOfTies(t *testing.T) {
	older, newer := new(time.Unix(1, 0)), new(time.Unix(2, 0))
	var d Document
	// An unstable sort would keep the order of up to 12 episodes.
	for i := range 20 {
		e := Episode{Title: strconv.Itoa(i), PublishedAt: newer}
		if i%7 == 3 {
			e.PublishedAt = older
		}
		d.Episodes = append(d.Episodes, e)
	}
	preview := NewPreview(&d, func(t *time.Time) *time.Time { return t })
	for i, want := range []string{"0", "1", "2", "4", "5"} {
		if got := preview.Episodes[i].Title; got != want {
			t.Fatalf("episode %d: got %s, want %s", i, got, want)
		}
	}
}
