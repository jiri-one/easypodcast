package feed

import (
	"strings"
	"testing"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

func checkSearchText(t *testing.T, text string) {
	folded := strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Mn, r) {
			return -1
		}
		return unicode.ToLower(r)
	}, norm.NFD.String(text))
	if got, want := NormalizeSearchText(text), norm.NFC.String(folded); got != want {
		t.Fatalf("NormalizeSearchText(%q) = %q, want %q", text, got, want)
	}
}

func TestNormalizeSearchText(t *testing.T) {
	for r := rune(0); r <= utf8.MaxRune; r++ {
		s := string(r)
		checkSearchText(t, s)
		checkSearchText(t, "Ř"+s+"E")
		checkSearchText(t, "\u0301"+s+"\u0308")
		checkSearchText(t, "\u1100"+s+"\u1161")
	}
}

func FuzzNormalizeSearchText(f *testing.F) {
	for _, s := range []string{"Příběh – ČÍST", "Å" + strings.Repeat("\u0301", 31), "\u1100\u1161\u11a8", "a\xffÉ"} {
		f.Add(s)
	}
	f.Fuzz(checkSearchText)
}
