package feed

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"testing"
	"time"
)

func TestMatchEpisodes(t *testing.T) {
	item := func(guid, url string) Episode { return Episode{GUID: guid, EnclosureURL: url} }
	one, two, three := int64(1), int64(2), int64(3)
	hash := sha256.Sum256([]byte("dup"))
	known := [][]byte{hash[:]}
	hashA, hashB := sha256.Sum256([]byte("a")), sha256.Sum256([]byte("b"))
	older, newer := time.Unix(100, 0), time.Unix(200, 0)
	for _, tc := range []struct {
		name     string
		existing []Identity
		known    [][]byte
		incoming []Episode
		want     []Match
		hashes   [][]byte
	}{
		{
			name:     "GUID first even when the new address matches another episode",
			existing: []Identity{{1, "a", "old"}, {2, "", "new"}},
			incoming: []Episode{item("a", "new"), item("", "new"), item("b", "new")},
			want:     []Match{{Index: 0, ID: &one, GUID: "a", RepeatedIndexes: []int{1}}, {Index: 2, ID: &two, GUID: "b"}},
		},
		{
			name:     "address takes over stored GUID",
			existing: []Identity{{1, "a", "x"}, {2, "", "y"}},
			incoming: []Episode{item("", "x"), item("", "y"), item("a", "z")},
			want:     []Match{{Index: 0, ID: &one, GUID: "a", RepeatedIndexes: []int{2}}, {Index: 1, ID: &two}},
		},
		{
			name:     "first GUID for stored address",
			existing: []Identity{{1, "", "x"}},
			incoming: []Episode{item("a", "x"), item("b", "x"), item("", "x")},
			want:     []Match{{Index: 0, ID: &one, GUID: "a"}, {Index: 1, GUID: "b", RepeatedIndexes: []int{2}}},
		},
		{
			name:     "same GUID and address repeated",
			incoming: []Episode{item("dup", "x"), item("dup", "x"), item("dup", "x")},
			want:     []Match{{Index: 0, GUID: "dup", RepeatedIndexes: []int{1, 2}}},
		},
		{
			name:     "several distinct addresses for one GUID",
			existing: []Identity{{1, "old", "x"}, {2, "dup", "old"}},
			incoming: []Episode{item("dup", "x"), item("dup", "x"), item("dup", "y")},
			want:     []Match{{Index: 0, ID: &one, GUID: "old", RepeatedIndexes: []int{1}}, {Index: 2}},
			hashes:   known,
		},
		{
			name:     "new hashes in stable order",
			incoming: []Episode{item("a", "1"), item("a", "2"), item("b", "3"), item("b", "4")},
			want:     []Match{{Index: 0}, {Index: 1}, {Index: 2}, {Index: 3}},
			hashes:   [][]byte{hashB[:], hashA[:]},
		},
		{
			name:     "previous ambiguity survives a single address",
			existing: []Identity{{1, "dup", "old"}, {2, "", "y"}},
			known:    known,
			incoming: []Episode{item("dup", "y")},
			want:     []Match{{Index: 0, ID: &two}},
		},
		{
			name:     "new guidless item matched twice",
			incoming: []Episode{item("", "x"), item("", "x"), item("later", "x"), item("", "y")},
			want:     []Match{{Index: 0, RepeatedIndexes: []int{1, 2}}, {Index: 3}},
		},
		{
			name:     "archived episode returns but live address wins",
			existing: []Identity{{3, "live", "x"}, {1, "archived", "x"}, {2, "", "x"}},
			incoming: []Episode{item("", "x"), item("archived", "new"), item("other", "x")},
			want:     []Match{{Index: 0, ID: &three, GUID: "live"}, {Index: 1, ID: &one, GUID: "archived"}, {Index: 2, ID: &two, GUID: "other"}},
		},
		{
			name: "estimates include dates of skipped items and prefer a following date",
			incoming: []Episode{item("", "a"), {EnclosureURL: "b", PublishedAt: &newer}, item("", "c"),
				{EnclosureURL: "a", PublishedAt: &older}, item("", "d")},
			want: []Match{
				{Index: 0, EstimatedPublication: &newer, RepeatedIndexes: []int{3}}, {Index: 1},
				{Index: 2, EstimatedPublication: &older}, {Index: 4, EstimatedPublication: &older},
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stored, incoming := slices.Clone(tc.existing), slices.Clone(tc.incoming)
			got, hashes, err := MatchEpisodes(tc.existing, tc.known, tc.incoming)
			if err != nil || !reflect.DeepEqual(got, tc.want) || !reflect.DeepEqual(hashes, tc.hashes) {
				t.Fatalf("matches %+v, hashes %x, error %v, want %+v and %x", got, hashes, err, tc.want, tc.hashes)
			}
			if !slices.Equal(stored, tc.existing) || !slices.Equal(incoming, tc.incoming) {
				t.Fatal("matching changed its inputs")
			}
		})
	}
}

func TestMatchEpisodeLimits(t *testing.T) {
	existing := make([]Identity, 50_000)
	known := make([][]byte, len(existing))
	for i := range existing {
		existing[i] = Identity{ID: int64(i + 1), EnclosureURL: fmt.Sprint(i)}
		hash := sha256.Sum256([]byte(existing[i].EnclosureURL))
		known[i] = hash[:]
	}
	if _, _, err := MatchEpisodes(nil, append(known, known[0]), nil); err != nil {
		t.Fatal(err)
	}
	extra := sha256.Sum256([]byte("extra"))
	if _, _, err := MatchEpisodes(nil, append(known, extra[:]), nil); !errors.Is(err, Error("podcast has reached the ambiguous GUID limit")) {
		t.Fatalf("too many known GUIDs: %v", err)
	}
	duplicate := []Episode{{GUID: "dup", EnclosureURL: "0"}, {GUID: "dup", EnclosureURL: "new"}}
	for _, tc := range []struct {
		name              string
		stored, ambiguous int
		want              Error
	}{
		{"at both limits", 49_999, 49_999, ""},
		{"episode limit", 50_000, 49_999, "podcast has reached the stored episode limit"},
		{"ambiguous limit first", 50_000, 50_000, "podcast has reached the ambiguous GUID limit"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, hashes, err := MatchEpisodes(existing[:tc.stored], known[:tc.ambiguous], duplicate)
			if tc.want == "" {
				if err != nil || len(got) != 2 || len(hashes) != 1 {
					t.Fatalf("at limit: %+v, %x, %v", got, hashes, err)
				}
			} else if !errors.Is(err, tc.want) || got != nil || hashes != nil {
				t.Fatalf("got %+v, %x, %v, want %v", got, hashes, err, tc.want)
			}
		})
	}
}
