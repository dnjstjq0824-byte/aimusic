package repository

import (
	"testing"
)

func TestMediaURLPrefersCDNBase(t *testing.T) {
	t.Setenv("CDN_BASE_URL", "https://avibemusic.com/local-hls/")
	t.Setenv("STORAGE_DRIVER", "r2")
	got := MediaURL("covers/playlists/p1/abc.jpg")
	want := "https://avibemusic.com/local-hls/covers/playlists/p1/abc.jpg"
	if got != want {
		t.Fatalf("MediaURL = %q, want %q", got, want)
	}
}

func TestMediaURLFallsBackToLocalEndpoint(t *testing.T) {
	t.Setenv("CDN_BASE_URL", "")
	t.Setenv("STORAGE_DRIVER", "")
	t.Setenv("S3_ENDPOINT", "http://localhost:14566")
	t.Setenv("S3_PUBLIC_HLS_BUCKET", "local-hls")
	got := MediaURL("/covers/playlists/p1/abc.jpg")
	want := "http://localhost:14566/local-hls/covers/playlists/p1/abc.jpg"
	if got != want {
		t.Fatalf("MediaURL = %q, want %q", got, want)
	}
}

func TestMediaURLDefaultsLocalBucket(t *testing.T) {
	t.Setenv("CDN_BASE_URL", "")
	t.Setenv("STORAGE_DRIVER", "")
	t.Setenv("S3_ENDPOINT", "")
	t.Setenv("S3_PUBLIC_HLS_BUCKET", "")
	got := MediaURL("covers/playlists/p1/abc.jpg")
	want := "http://localhost:4566/local-hls/covers/playlists/p1/abc.jpg"
	if got != want {
		t.Fatalf("MediaURL = %q, want %q", got, want)
	}
}

func TestMediaURLEmptyWithoutPublicBase(t *testing.T) {
	t.Setenv("CDN_BASE_URL", "")
	t.Setenv("STORAGE_DRIVER", "r2")
	if got := MediaURL("covers/playlists/p1/abc.jpg"); got != "" {
		t.Fatalf("MediaURL = %q, want empty", got)
	}
}
