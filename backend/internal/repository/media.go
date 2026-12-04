package repository

import (
	"os"
	"strings"
)

// MediaBaseURL returns the public base serving the public media bucket
// (playlist covers). It mirrors the handler CDN fallback: CDN_BASE_URL
// first, then the direct S3 endpoint plus public bucket. Empty when no
// public base is configured (R2 without a CDN in front): callers then omit
// CoverURL and clients fall back to the generative mosaic.
func MediaBaseURL() string {
	if base := strings.TrimRight(strings.TrimSpace(os.Getenv("CDN_BASE_URL")), "/"); base != "" {
		return base
	}
	if strings.TrimSpace(os.Getenv("STORAGE_DRIVER")) == "r2" {
		return ""
	}
	endpoint := strings.TrimRight(strings.TrimSpace(os.Getenv("S3_ENDPOINT")), "/")
	if endpoint == "" {
		endpoint = "http://localhost:4566"
	}
	bucket := strings.TrimSpace(os.Getenv("S3_PUBLIC_HLS_BUCKET"))
	if bucket == "" {
		bucket = "local-hls"
	}
	return endpoint + "/" + bucket
}

// MediaURL resolves a public-bucket object key to its servable URL, or ""
// when no public base is configured.
func MediaURL(key string) string {
	base := MediaBaseURL()
	if base == "" {
		return ""
	}
	return base + "/" + strings.TrimPrefix(strings.TrimSpace(key), "/")
}
