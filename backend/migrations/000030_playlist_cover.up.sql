-- 2026-12-04 playlist cover upload.
-- Owner-uploaded cover: the API re-encodes the image (square JPEG) into the
-- public media bucket under covers/playlists/<playlistId>/<sha256>.jpg and
-- stores the key here. NULL = the auto-generated track mosaic.
ALTER TABLE playlists ADD COLUMN IF NOT EXISTS cover_object_key TEXT;
