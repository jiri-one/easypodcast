package main

import (
	"testing"
	"time"

	"github.com/jiri-one/easypodcast/server/feed"
)

func TestEpisodeFingerprint(t *testing.T) {
	input := []feed.Episode{
		{}, {Title: "x"}, {Description: "x"}, {EnclosureURL: "x"},
		{EnclosureType: new("")}, {Link: new("")}, {ImageURL: new("")},
		{EnclosureType: new("x")}, {Link: new("x")}, {ImageURL: new("x")},
		{DurationSeconds: new(int64(0))}, {EnclosureLength: new(int64(0))}, {PublishedAt: new(time.UnixMilli(0))},
		{DurationSeconds: new(int64(1))}, {EnclosureLength: new(int64(1))}, {PublishedAt: new(time.UnixMilli(-1))},
		{Title: "xy", EnclosureURL: "z"}, {Title: "x", EnclosureURL: "yz"},
	}
	result := fetchResult(feed.Response{Document: &feed.Document{Episodes: input}})
	episodes := result["document"].(map[string]any)["episodes"].([]episode)
	seen := make(map[string]int)
	for i, e := range episodes {
		if j, ok := seen[e.Fingerprint]; ok {
			t.Fatalf("same fingerprint for cases %d and %d", i, j)
		}
		seen[e.Fingerprint] = i
	}
	if got := episodes[0].Fingerprint; got != "152cfb8ab07d3d49" {
		t.Fatalf("empty episode fingerprint changed to %q", got)
	}
}
