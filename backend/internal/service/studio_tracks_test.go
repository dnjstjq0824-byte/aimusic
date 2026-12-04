package service

import (
	"errors"
	"strings"
	"testing"

	"avibe-platform/backend/internal/domain"
)

func studioStrptr(s string) *string { return &s }

// Bounds beyond TestNormalizeListingPatch (playlist_comments_test.go):
// per-mood length, lyrics length, genre trim + 40-rune edge.
func TestNormalizeListingPatchBounds(t *testing.T) {
	p, err := normalizeListingPatch(TrackListingPatch{
		Genre:  studioStrptr("  ambient  "),
		Lyrics: studioStrptr("  la la  "),
	})
	if err != nil {
		t.Fatalf("valid patch rejected: %v", err)
	}
	if *p.Genre != "ambient" || *p.Lyrics != "la la" {
		t.Fatalf("trim: genre=%q lyrics=%q", *p.Genre, *p.Lyrics)
	}

	if _, err := normalizeListingPatch(TrackListingPatch{
		MoodTags: &[]string{strings.Repeat("m", studioMoodMax+1)},
	}); !errors.Is(err, domain.ErrInvalidInput) {
		t.Fatal("33-rune mood accepted")
	}
	if _, err := normalizeListingPatch(TrackListingPatch{
		Lyrics: studioStrptr(strings.Repeat("l", studioLyricsMax+1)),
	}); !errors.Is(err, domain.ErrInvalidInput) {
		t.Fatal("10001-rune lyrics accepted")
	}

	edges := []TrackListingPatch{
		{Genre: studioStrptr(strings.Repeat("g", studioGenreMax))},
		{MoodTags: &[]string{strings.Repeat("m", studioMoodMax)}},
		{Lyrics: studioStrptr(strings.Repeat("l", studioLyricsMax))},
	}
	for i, patch := range edges {
		if _, err := normalizeListingPatch(patch); err != nil {
			t.Errorf("edge %d: want accept, got %v", i, err)
		}
	}
}

func TestEmptyToNil(t *testing.T) {
	if emptyToNil("") != nil {
		t.Fatal("empty string must map to nil")
	}
	if got := emptyToNil("x"); got == nil || *got != "x" {
		t.Fatalf("non-empty must survive: %v", got)
	}
}
