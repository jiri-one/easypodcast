package feed

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/text/unicode/norm"
)

// Through Latin Extended-A each character folds to one independent rune.
var latinSearch = func() []rune {
	latin := make([]rune, 0x180)
	for i := range latin {
		latin[i] = rune(i)
	}
	return []rune(normalizeUnicode(string(latin)))
}()

func NormalizeSearchText(text string) string {
	for i, r := range text {
		if r < rune(len(latinSearch)) {
			continue
		}
		if r == utf8.RuneError || !norm.NFD.PropertiesString(text[i:]).BoundaryAfter() ||
			unicode.Is(unicode.Mn, r) || unicode.ToLower(r) != r {
			return normalizeUnicode(text)
		}
	}
	return strings.Map(func(r rune) rune {
		if r < rune(len(latinSearch)) {
			return latinSearch[r]
		}
		return r
	}, text)
}

func normalizeUnicode(text string) string {
	folded := strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Mn, r) {
			return -1
		}
		return unicode.ToLower(r)
	}, norm.NFD.String(text))
	return norm.NFC.String(folded)
}
