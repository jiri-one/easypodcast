package feed

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/xml"
	"errors"
	"io"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/mmcdole/gofeed"
	"github.com/mmcdole/gofeed/atom"
	jsonfeed "github.com/mmcdole/gofeed/json"
	"github.com/mmcdole/gofeed/rss"
	"golang.org/x/net/html/charset"
)

const (
	maxFeedDepth    = 256
	maxFeedItems    = 10_000
	maxFeedElements = 250_000
	// Room for a base address, or for a hundred namespaces at namespaceCost each.
	maxInherited    = 2 << 10
	namespaceCost   = 20
	maxAtomHTMLWork = 16 << 20

	errUnusableFeed = Error("response is not a usable feed")
	errFeedTooLarge = Error("feed is too large")
	errFeedTooDeep  = Error("feed is nested too deeply")
	errTooManyItems = Error("feed has too many items")
	errAtomMarkup   = Error("Atom feed contains too much HTML markup")
)

func boundedFeed(ctx context.Context, body []byte) (*gofeed.Feed, error) {
	f, err := parseBoundedFeed(ctx, body)
	if errors.Is(err, errUnusableFeed) && !utf8.Valid(body) {
		f, err = parseBoundedFeed(ctx, bytes.ToValidUTF8(body, []byte("\uFFFD")))
	}
	return f, err
}

type feedReader struct {
	ctx context.Context
	io.Reader
}

func (r feedReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.Reader.Read(p)
}

func parseBoundedFeed(ctx context.Context, body []byte) (parsed *gofeed.Feed, resultErr error) {
	if len(body) > maxFeedBytes {
		return nil, errFeedTooLarge
	}
	if err := ctx.Err(); err != nil {
		return nil, feedTransportError(err, "feed request canceled")
	}
	prefix := bytes.TrimLeft(body, " \t\r\n\uFEFF")
	var kind gofeed.FeedType
	switch {
	case bytes.HasPrefix(prefix, []byte("{")):
		kind = gofeed.FeedTypeJSON
		if hasJSONNUL(body) {
			return nil, errUnusableFeed
		}
		var feed struct{ Items jsonItemLimit }
		if bytes.Count(body, []byte("{"))+bytes.Count(body, []byte("[")) > maxFeedElements {
			return nil, errFeedTooLarge
		}
		if err := json.Unmarshal(body, &feed); err != nil {
			if errors.Is(err, errTooManyItems) {
				return nil, err
			}
			return nil, errUnusableFeed
		}
	case bytes.HasPrefix(prefix, []byte("<")):
		// The XML limits must see the same control bytes as gofeed.
		if i := slices.IndexFunc(body, invalidXMLControl); i >= 0 {
			clean := append(make([]byte, 0, len(body)), body[:i]...)
			for _, b := range body[i:] {
				if !invalidXMLControl(b) {
					clean = append(clean, b)
				}
			}
			body = clean
		}
		var err error
		if kind, err = checkFeedXML(feedReader{ctx, bytes.NewReader(body)}); err != nil {
			return nil, err
		}
	default:
		return nil, errUnusableFeed
	}
	defer func() {
		// Malformed JSON Feed arrays can make gofeed's translator panic.
		if recover() != nil {
			parsed, resultErr = nil, errUnusableFeed
		}
	}()
	f, err := parseFeedType(kind, feedReader{ctx, bytes.NewReader(body)})
	if err := ctx.Err(); err != nil {
		return nil, feedTransportError(err, "feed request canceled")
	}
	if err != nil || f == nil || strings.TrimSpace(f.Title) == "" {
		return nil, errUnusableFeed
	}
	return f, nil
}

// gofeed.Parser.Parse detects the type from the first 4 KB only.
func parseFeedType(kind gofeed.FeedType, r io.Reader) (*gofeed.Feed, error) {
	var feed any
	var err error
	var translator gofeed.Translator
	switch kind {
	case gofeed.FeedTypeJSON:
		feed, err = new(jsonfeed.Parser).Parse(r)
		translator = new(gofeed.DefaultJSONTranslator)
	case gofeed.FeedTypeAtom:
		feed, err = new(atom.Parser).Parse(r)
		translator = new(gofeed.DefaultAtomTranslator)
	default:
		feed, err = new(rss.Parser).Parse(r)
		translator = &gofeed.DefaultRSSTranslator{DisableContentImageScan: true}
	}
	if err != nil {
		return nil, err
	}
	return translator.Translate(feed)
}

func invalidXMLControl(r byte) bool {
	return r < 0x20 && r != '\t' && r != '\n' && r != '\r'
}

func hasJSONNUL(body []byte) bool {
	escape := []byte(`\u0000`)
	for {
		i := bytes.Index(body, escape)
		if i == -1 {
			return false
		}
		start := i
		for start > 0 && body[start-1] == '\\' {
			start--
		}
		if (i-start)%2 == 0 {
			return true
		}
		body = body[i+len(escape):]
	}
}

type jsonItemLimit struct{}

func (*jsonItemLimit) UnmarshalJSON(data []byte) error {
	var items []struct{}
	if err := json.Unmarshal(data, &items); err != nil {
		return err
	}
	if len(items) > maxFeedItems {
		return errTooManyItems
	}
	return nil
}

var xmlBase = xml.Name{Space: "http://www.w3.org/XML/1998/namespace", Local: "base"}

func checkFeedXML(reader io.Reader) (gofeed.FeedType, error) {
	d := xml.NewDecoder(reader)
	d.Strict = false
	d.CharsetReader = charset.NewReaderLabel
	depth, items, elements := 0, 0, 0
	isAtom, baseSeen := false, false
	// gofeed copies the namespaces in scope for each element and puts xml:base into each address.
	var inherited [maxFeedDepth + 1]int
	var rich atomHTMLLimit
	for {
		offset := d.InputOffset()
		token, err := d.Token()
		if err != nil {
			return 0, feedTransportError(err, errUnusableFeed)
		}
		if rich.depth != 0 {
			if _, closing := token.(xml.EndElement); closing && depth == rich.depth {
				if err := rich.finish(offset); err != nil {
					return 0, err
				}
			} else {
				if _, text := token.(xml.CharData); !text {
					rich.plain = false
				}
				rich.markup += htmlMarkers(token)
			}
		}
		switch tag := token.(type) {
		case xml.StartElement:
			depth++
			elements++
			if depth > maxFeedDepth {
				return 0, errFeedTooDeep
			}
			if elements > maxFeedElements {
				return 0, errFeedTooLarge
			}
			inherited[depth] = inherited[depth-1]
			for _, attr := range tag.Attr {
				if attr.Name == xmlBase {
					inherited[depth] += len(attr.Value)
					baseSeen = baseSeen || isAtom || depth == 1
				} else if attr.Name.Space == "xmlns" || attr.Name.Local == "xmlns" {
					inherited[depth] += namespaceCost
				}
			}
			if inherited[depth] > maxInherited {
				return 0, errFeedTooLarge
			}
			name := strings.ToLower(tag.Name.Local)
			if name == "item" || name == "entry" {
				items++
				if items > maxFeedItems {
					return 0, errTooManyItems
				}
			}
			if depth == 1 {
				isAtom = name == "feed"
			} else if isAtom && rich.depth == 0 {
				kind := atomRichText(tag)
				if kind != "" {
					rich.depth, rich.start, rich.markup = depth, d.InputOffset(), 0
					rich.plain = kind == "html" && !baseSeen
				}
			}
		case xml.EndElement:
			depth--
			if depth == 0 {
				if isAtom {
					return gofeed.FeedTypeAtom, nil
				}
				return gofeed.FeedTypeRSS, nil
			}
		}
	}
}

func atomRichText(tag xml.StartElement) string {
	for _, attr := range tag.Attr {
		if attr.Name.Local == "type" {
			value := strings.ToLower(attr.Value)
			if strings.Contains(value, "xhtml") {
				return "xhtml"
			}
			if value == "html" {
				return "html"
			}
		}
	}
	return ""
}

type atomHTMLLimit struct {
	plain  bool
	depth  int
	start  int64
	markup int64
	work   int64
}

func (limit *atomHTMLLimit) finish(end int64) error {
	limit.depth = 0
	// gofeed skips the HTML tree for escaped or CDATA text without an xml:base.
	if limit.plain {
		return nil
	}
	size := end - limit.start
	tags := limit.markup + 1
	// Atom's HTML tree builder can recreate formatting elements at each tag.
	limit.work += (size + 128*tags) * tags
	if size > maxDescriptionBytes || limit.work > maxAtomHTMLWork {
		return errAtomMarkup
	}
	return nil
}

func htmlMarkers(token xml.Token) int64 {
	switch t := token.(type) {
	case xml.StartElement:
		count := 1
		for _, attr := range t.Attr {
			count += strings.Count(attr.Value, "<") + strings.Count(attr.Value, "&")
		}
		return int64(count)
	case xml.EndElement:
		return 1
	case xml.CharData:
		return int64(bytes.Count(t, []byte("<")) + bytes.Count(t, []byte("&")))
	case xml.Comment:
		return int64(1 + bytes.Count(t, []byte("<")) + bytes.Count(t, []byte("&")))
	case xml.Directive:
		return int64(1 + bytes.Count(t, []byte("<")) + bytes.Count(t, []byte("&")))
	case xml.ProcInst:
		return int64(1 + bytes.Count(t.Inst, []byte("<")) + bytes.Count(t.Inst, []byte("&")))
	default:
		return 0
	}
}
