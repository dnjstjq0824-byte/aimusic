// Package imageproc turns user-uploaded images into safe, uniform covers.
//
// Every upload is decoded and re-encoded: the stored file is always a fresh
// baseline JPEG produced here, never the user's bytes, so metadata (EXIF GPS
// etc.) and polyglot payloads do not survive.
package imageproc

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	_ "image/png" // register decoder
	"io"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp" // register decoder
)

const (
	// MaxUploadBytes bounds the request body the caller should accept.
	MaxUploadBytes = 5 << 20
	// MaxPixels bounds width*height before decoding (decompression bombs).
	MaxPixels = 40_000_000
	// MinSide is the smallest accepted short edge.
	MinSide = 300
	// CoverSide is the output edge; smaller (>= MinSide) sources keep their size.
	CoverSide = 600
	// JPEGQuality for the re-encoded cover.
	JPEGQuality = 85
)

var (
	ErrUnsupported = errors.New("unsupported image format (jpeg, png or webp)")
	ErrTooLarge    = errors.New("image dimensions too large")
	ErrTooSmall    = errors.New("image too small")
)

// background fills transparent areas (PNG/WebP alpha) before JPEG encoding;
// it matches the app's dark surface so logos with alpha look intentional.
var background = color.RGBA{R: 0x12, G: 0x12, B: 0x16, A: 0xff}

// SquareJPEG validates data and returns a centered square JPEG cover.
func SquareJPEG(data []byte) ([]byte, error) {
	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return nil, ErrUnsupported
	}
	switch format {
	case "jpeg", "png", "webp":
	default:
		return nil, ErrUnsupported
	}
	if cfg.Width <= 0 || cfg.Height <= 0 || int64(cfg.Width)*int64(cfg.Height) > MaxPixels {
		return nil, ErrTooLarge
	}
	if min(cfg.Width, cfg.Height) < MinSide {
		return nil, ErrTooSmall
	}
	src, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, ErrUnsupported
	}
	b := src.Bounds()
	side := min(b.Dx(), b.Dy())
	crop := image.Rect(0, 0, side, side).Add(image.Pt(
		b.Min.X+(b.Dx()-side)/2,
		b.Min.Y+(b.Dy()-side)/2,
	))
	out := min(side, CoverSide)
	dst := image.NewRGBA(image.Rect(0, 0, out, out))
	draw.Draw(dst, dst.Bounds(), &image.Uniform{C: background}, image.Point{}, draw.Src)
	draw.CatmullRom.Scale(dst, dst.Bounds(), src, crop, draw.Over, nil)
	// A centered square crop commutes with the EXIF rotations/mirrors, so the
	// orientation fix can run on the small output instead of the source.
	if format == "jpeg" {
		dst = orient(dst, jpegOrientation(data))
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, dst, &jpeg.Options{Quality: JPEGQuality}); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// orient applies EXIF orientation o (1..8) to a square image.
func orient(img *image.RGBA, o int) *image.RGBA {
	if o < 2 || o > 8 {
		return img
	}
	n := img.Bounds().Dx()
	out := image.NewRGBA(img.Bounds())
	for y := 0; y < n; y++ {
		for x := 0; x < n; x++ {
			var sx, sy int
			switch o {
			case 2: // mirror horizontal
				sx, sy = n-1-x, y
			case 3: // rotate 180
				sx, sy = n-1-x, n-1-y
			case 4: // mirror vertical
				sx, sy = x, n-1-y
			case 5: // transpose
				sx, sy = y, x
			case 6: // rotate 90 CW
				sx, sy = y, n-1-x
			case 7: // transverse
				sx, sy = n-1-y, n-1-x
			case 8: // rotate 90 CCW
				sx, sy = n-1-y, x
			}
			out.SetRGBA(x, y, img.RGBAAt(sx, sy))
		}
	}
	return out
}

// jpegOrientation reads the EXIF Orientation tag (0x0112) from a JPEG's
// APP1 segment; 1 (normal) when absent or unreadable.
func jpegOrientation(data []byte) int {
	r := bytes.NewReader(data)
	var marker [2]byte
	if _, err := io.ReadFull(r, marker[:]); err != nil || marker != [2]byte{0xFF, 0xD8} {
		return 1
	}
	for {
		if _, err := io.ReadFull(r, marker[:]); err != nil || marker[0] != 0xFF {
			return 1
		}
		if marker[1] == 0xDA || marker[1] == 0xD9 { // start of scan / end
			return 1
		}
		var lenBuf [2]byte
		if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
			return 1
		}
		segLen := int(binary.BigEndian.Uint16(lenBuf[:])) - 2
		if segLen < 0 {
			return 1
		}
		seg := make([]byte, segLen)
		if _, err := io.ReadFull(r, seg); err != nil {
			return 1
		}
		if marker[1] == 0xE1 && len(seg) > 14 && string(seg[:6]) == "Exif\x00\x00" {
			return tiffOrientation(seg[6:])
		}
	}
}

func tiffOrientation(t []byte) int {
	if len(t) < 8 {
		return 1
	}
	var bo binary.ByteOrder
	switch string(t[:2]) {
	case "II":
		bo = binary.LittleEndian
	case "MM":
		bo = binary.BigEndian
	default:
		return 1
	}
	ifd := int(bo.Uint32(t[4:8]))
	if ifd < 8 || ifd+2 > len(t) {
		return 1
	}
	count := int(bo.Uint16(t[ifd : ifd+2]))
	for i := 0; i < count; i++ {
		e := ifd + 2 + i*12
		if e+12 > len(t) {
			return 1
		}
		if bo.Uint16(t[e:e+2]) == 0x0112 {
			v := int(bo.Uint16(t[e+8 : e+10]))
			if v >= 1 && v <= 8 {
				return v
			}
			return 1
		}
	}
	return 1
}
