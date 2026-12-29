package feed

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"slices"
	"time"
)

const maxStoredFeedEpisodes = 50_000
const errStoredEpisodeLimit = Error("podcast has reached the stored episode limit")

type Identity struct {
	ID           int64  `json:"id"`
	GUID         string `json:"guid"`
	EnclosureURL string `json:"enclosure_url"`
}

type Match struct {
	Index                int
	ID                   *int64
	GUID                 string
	EstimatedPublication *time.Time
	RepeatedIndexes      []int
}

// The first address match wins, so callers put live episodes before archived ones, each by ID.
func MatchEpisodes(existing []Identity, hashes [][]byte, incoming []Episode) ([]Match, [][]byte, error) {
	return matchEpisodes(existing, hashes, incoming, false)
}

func MatchImportedEpisodes(existing []Identity, hashes [][]byte, incoming []Episode) ([]Match, [][]byte, error) {
	return matchEpisodes(existing, hashes, incoming, true)
}

func matchEpisodes(existing []Identity, hashes [][]byte, incoming []Episode, keepStored bool) ([]Match, [][]byte, error) {
	counts := make(map[string]int)
	repeated := make(map[[2]string]bool)
	for _, e := range incoming {
		key := [2]string{e.GUID, e.EnclosureURL}
		if e.GUID != "" && !repeated[key] {
			repeated[key] = true
			counts[e.GUID]++
		}
	}
	ambiguous, newHashes, err := ambiguousGUIDs(hashes, counts)
	if err != nil {
		return nil, nil, err
	}
	byGUID := make(map[string]*Identity)
	byURL := make(map[string]*Identity)
	guidlessByURL := make(map[string]*Identity)
	for _, stored := range existing {
		e := &stored
		if _, exists := byURL[e.EnclosureURL]; !exists {
			byURL[e.EnclosureURL] = e
		}
		if e.GUID == "" {
			if _, exists := guidlessByURL[e.EnclosureURL]; !exists {
				guidlessByURL[e.EnclosureURL] = e
			}
		} else {
			byGUID[e.GUID] = e
		}
	}
	estimates := estimatedPublications(incoming)
	seen := make(map[*Identity]int)
	matches := make([]Match, 0, len(incoming))
	added := 0
	for i, e := range incoming {
		if ambiguous[e.GUID] {
			e.GUID = ""
		}
		match := byGUID[e.GUID]
		if match == nil {
			if e.GUID == "" {
				match = byURL[e.EnclosureURL]
			} else {
				match = guidlessByURL[e.EnclosureURL]
			}
		}
		if first, ok := seen[match]; ok {
			matches[first].RepeatedIndexes = append(matches[first].RepeatedIndexes, i)
			continue
		}
		if e.GUID == "" && match != nil {
			e.GUID = match.GUID
		}
		var id *int64
		if match == nil {
			added++
			if len(existing)+added > maxStoredFeedEpisodes {
				return nil, nil, errStoredEpisodeLimit
			}
			match = &Identity{}
		} else {
			id = &match.ID
		}
		seen[match] = len(matches)
		matches = append(matches, Match{Index: i, ID: id, GUID: e.GUID, EstimatedPublication: estimates[i]})
		// Later chunks see only the identities the import actually stores.
		if keepStored && id != nil {
			continue
		}
		match.GUID = e.GUID
		if !keepStored || byURL[e.EnclosureURL] == nil {
			byURL[e.EnclosureURL] = match
		}
		if e.GUID == "" {
			guidlessByURL[e.EnclosureURL] = match
		} else {
			byGUID[e.GUID] = match
			if guidlessByURL[e.EnclosureURL] == match {
				delete(guidlessByURL, e.EnclosureURL)
			}
		}
	}
	return matches, newHashes, nil
}

func DecodeGUIDHashes(values []string) ([][]byte, error) {
	hashes := make([][]byte, len(values))
	for i, value := range values {
		hash, err := hex.DecodeString(value)
		if err != nil || len(hash) != sha256.Size {
			return nil, Error("invalid ambiguous GUID hash")
		}
		hashes[i] = hash
	}
	return hashes, nil
}

func ambiguousGUIDs(hashes [][]byte, counts map[string]int) (map[string]bool, [][]byte, error) {
	known := make(map[string]bool, len(hashes))
	for _, hash := range hashes {
		known[string(hash)] = true
	}
	ambiguous := make(map[string]bool)
	var newHashes [][]byte
	for guid, count := range counts {
		if guid == "" {
			continue
		}
		hash := sha256.Sum256([]byte(guid))
		if known[string(hash[:])] {
			ambiguous[guid] = true
		} else if count > 1 {
			ambiguous[guid] = true
			newHashes = append(newHashes, hash[:])
		}
	}
	if len(known)+len(newHashes) > maxStoredFeedEpisodes {
		return nil, nil, Error("podcast has reached the ambiguous GUID limit")
	}
	slices.SortFunc(newHashes, bytes.Compare)
	return ambiguous, newHashes, nil
}

func estimatedPublications(incoming []Episode) []*time.Time {
	estimates := make([]*time.Time, len(incoming))
	var nearest *time.Time
	for i := len(incoming) - 1; i >= 0; i-- {
		if published := incoming[i].PublishedAt; published != nil {
			nearest = published
		} else {
			estimates[i] = nearest
		}
	}
	nearest = nil
	for i, e := range incoming {
		if e.PublishedAt != nil {
			nearest = e.PublishedAt
		} else if estimates[i] == nil {
			estimates[i] = nearest
		}
	}
	return estimates
}
