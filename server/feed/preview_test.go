package feed

import (
	"reflect"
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
