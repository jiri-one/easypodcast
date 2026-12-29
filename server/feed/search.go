package feed

import (
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

func NormalizeSearchText(text string) string {
	folded := strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Mn, r) {
			return -1
		}
		return unicode.ToLower(r)
	}, norm.NFD.String(text))
	return norm.NFC.String(folded)
}
