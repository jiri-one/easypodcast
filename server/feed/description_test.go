package feed

import (
	"net/url"
	"strings"
	"testing"
)

func FuzzPlainText(f *testing.F) {
	base, _ := url.Parse("https://example.invalid/")
	for _, text := range []string{"", "Zprávy\nna večer", " a\t \nb\r", "x\u00a0y", "&amp;", "<a href='/'>note</a>",
		"x\xffy", strings.Repeat("a", maxDescriptionChars+1)} {
		f.Add(text)
	}
	f.Fuzz(func(t *testing.T, text string) {
		if got, want := plainText(text, base), htmlDescription(text, base); got != want {
			t.Fatalf("plainText(%q) = %q, want %q", text, got, want)
		}
	})
}
