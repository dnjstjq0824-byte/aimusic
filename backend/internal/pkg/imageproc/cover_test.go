package imageproc

import (
	"bytes"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"testing"
)

func fill(w, h int, at func(x, y int) color.RGBA) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, at(x, y))
		}
	}
	return img
}

func encPNG(t *testing.T, img image.Image) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func decode(t *testing.T, data []byte) image.Image {
	t.Helper()
	img, format, err := image.Decode(bytes.NewReader(data))
	if err != nil || format != "jpeg" {
		t.Fatalf("output not a jpeg: %v %q", err, format)
	}
	return img
}

// near compares colors with JPEG tolerance.
func near(c color.Color, want color.RGBA) bool {
	r, g, b, _ := c.RGBA()
	d := func(a uint32, w uint8) bool {
		v := int(a>>8) - int(w)
		return v > -40 && v < 40
	}
	return d(r, want.R) && d(g, want.G) && d(b, want.B)
}

var (
	red  = color.RGBA{255, 0, 0, 255}
	blue = color.RGBA{0, 0, 255, 255}
	grn  = color.RGBA{0, 255, 0, 255}
	yel  = color.RGBA{255, 255, 0, 255}
)

func TestSquareJPEGCentersAndKeepsSmallSides(t *testing.T) {
	// 800x400: red left half, blue right half; center square = x 200..600.
	src := fill(800, 400, func(x, _ int) color.RGBA {
		if x < 400 {
			return red
		}
		return blue
	})
	out, err := SquareJPEG(encPNG(t, src))
	if err != nil {
		t.Fatal(err)
	}
	img := decode(t, out)
	if b := img.Bounds(); b.Dx() != 400 || b.Dy() != 400 {
		t.Fatalf("size %v, want 400x400 (no upscale)", b)
	}
	if !near(img.At(50, 200), red) || !near(img.At(350, 200), blue) {
		t.Fatalf("center crop wrong: left=%v right=%v", img.At(50, 200), img.At(350, 200))
	}
}

func TestSquareJPEGDownscalesTo600(t *testing.T) {
	out, err := SquareJPEG(encPNG(t, fill(1200, 1600, func(int, int) color.RGBA { return grn })))
	if err != nil {
		t.Fatal(err)
	}
	if b := decode(t, out).Bounds(); b.Dx() != CoverSide || b.Dy() != CoverSide {
		t.Fatalf("size %v, want %dx%d", b, CoverSide, CoverSide)
	}
}

func TestSquareJPEGRejects(t *testing.T) {
	small := encPNG(t, fill(299, 1000, func(int, int) color.RGBA { return red }))
	if _, err := SquareJPEG(small); !errors.Is(err, ErrTooSmall) {
		t.Fatalf("small: %v", err)
	}
	var g bytes.Buffer
	pal := image.NewPaletted(image.Rect(0, 0, 400, 400), color.Palette{red, blue})
	if err := gif.Encode(&g, pal, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := SquareJPEG(g.Bytes()); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("gif: %v", err)
	}
	if _, err := SquareJPEG([]byte("<svg xmlns='http://www.w3.org/2000/svg'/>")); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("svg: %v", err)
	}
	if _, err := SquareJPEG(bombHeader(t, 20000, 20000)); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("bomb: %v", err)
	}
}

// bombHeader is a PNG whose IHDR claims w x h but carries no pixel data:
// only DecodeConfig may read it.
func bombHeader(t *testing.T, w, h uint32) []byte {
	t.Helper()
	ihdr := make([]byte, 13)
	binary.BigEndian.PutUint32(ihdr[0:4], w)
	binary.BigEndian.PutUint32(ihdr[4:8], h)
	ihdr[8], ihdr[9] = 8, 2 // 8-bit RGB
	var b bytes.Buffer
	b.WriteString("\x89PNG\r\n\x1a\n")
	_ = binary.Write(&b, binary.BigEndian, uint32(len(ihdr)))
	chunk := append([]byte("IHDR"), ihdr...)
	b.Write(chunk)
	_ = binary.Write(&b, binary.BigEndian, crc32.ChecksumIEEE(chunk))
	return b.Bytes()
}

func TestSquareJPEGFlattensAlpha(t *testing.T) {
	out, err := SquareJPEG(encPNG(t, fill(400, 400, func(int, int) color.RGBA { return color.RGBA{} })))
	if err != nil {
		t.Fatal(err)
	}
	if c := decode(t, out).At(200, 200); !near(c, background) {
		t.Fatalf("transparent -> %v, want background", c)
	}
}

// quadrants: TL red, TR blue, BL green, BR yellow.
func quadrants(n int) *image.RGBA {
	return fill(n, n, func(x, y int) color.RGBA {
		switch {
		case x < n/2 && y < n/2:
			return red
		case y < n/2:
			return blue
		case x < n/2:
			return grn
		default:
			return yel
		}
	})
}

// withOrientation inserts an EXIF APP1 (big-endian TIFF, one IFD entry)
// right after the JPEG SOI marker.
func withOrientation(t *testing.T, img image.Image, o uint16) []byte {
	t.Helper()
	var j bytes.Buffer
	if err := jpeg.Encode(&j, img, &jpeg.Options{Quality: 95}); err != nil {
		t.Fatal(err)
	}
	tiff := []byte("MM\x00\x2a\x00\x00\x00\x08")
	entry := make([]byte, 2+12+4)
	binary.BigEndian.PutUint16(entry[0:2], 1)
	binary.BigEndian.PutUint16(entry[2:4], 0x0112)
	binary.BigEndian.PutUint16(entry[4:6], 3) // SHORT
	binary.BigEndian.PutUint32(entry[6:10], 1)
	binary.BigEndian.PutUint16(entry[10:12], o)
	payload := append([]byte("Exif\x00\x00"), append(tiff, entry...)...)
	seg := []byte{0xFF, 0xE1, 0, 0}
	binary.BigEndian.PutUint16(seg[2:4], uint16(len(payload)+2))
	src := j.Bytes()
	out := append([]byte{}, src[:2]...)
	out = append(out, seg...)
	out = append(out, payload...)
	return append(out, src[2:]...)
}

func TestSquareJPEGAppliesExifOrientation(t *testing.T) {
	data := withOrientation(t, quadrants(400), 6) // stored rotated: display = 90deg CW
	if got := jpegOrientation(data); got != 6 {
		t.Fatalf("orientation read %d, want 6", got)
	}
	out, err := SquareJPEG(data)
	if err != nil {
		t.Fatal(err)
	}
	img := decode(t, out)
	// 90deg CW: bottom-left (green) -> top-left, top-left (red) -> top-right.
	if !near(img.At(100, 100), grn) || !near(img.At(300, 100), red) || !near(img.At(100, 300), yel) {
		t.Fatalf("rotation wrong: TL=%v TR=%v BL=%v", img.At(100, 100), img.At(300, 100), img.At(100, 300))
	}
	// Re-encoded output carries no EXIF.
	if jpegOrientation(out) != 1 || bytes.Contains(out, []byte("Exif\x00\x00")) {
		t.Fatal("output kept EXIF")
	}
}
