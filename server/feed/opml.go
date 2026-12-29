package feed

import (
	"encoding/xml"
	"io"
	"strings"
)

type Subscription struct {
	Title   string  `json:"title"`
	FeedURL string  `json:"feed_url"`
	Link    *string `json:"link"`
}

type opmlDocument struct {
	XMLName xml.Name `xml:"opml"`
	Version string   `xml:"version,attr,omitempty"`
	Title   string   `xml:"head>title,omitempty"`
	Body    *struct {
		Outlines []outline `xml:"outline"`
	} `xml:"body"`
}

type outline struct {
	Text     string    `xml:"text,attr,omitempty"`
	Type     string    `xml:"type,attr,omitempty"`
	XMLURL   string    `xml:"xmlUrl,attr,omitempty"`
	HTMLURL  string    `xml:"htmlUrl,attr,omitempty"`
	Children []outline `xml:"outline"`
}

const errInvalidOPML = Error("invalid OPML document")

func ParseOPML(reader io.Reader) ([]string, error) {
	decoder := xml.NewDecoder(reader)
	var doc opmlDocument
	if err := decoder.Decode(&doc); err != nil || doc.Body == nil {
		return nil, errInvalidOPML
	}
	for {
		token, err := decoder.Token()
		if err == io.EOF {
			break
		}
		switch v := token.(type) {
		case xml.Comment, xml.ProcInst:
			continue
		case xml.CharData:
			if strings.TrimSpace(string(v)) == "" {
				continue
			}
		}
		return nil, errInvalidOPML
	}
	urls := []string{}
	var walk func([]outline)
	walk = func(items []outline) {
		for _, item := range items {
			if item.XMLURL != "" {
				urls = append(urls, item.XMLURL)
			}
			walk(item.Children)
		}
	}
	walk(doc.Body.Outlines)
	return urls, nil
}

func ExportOPML(podcasts []Subscription) ([]byte, error) {
	doc := opmlDocument{Version: "2.0", Title: "EasyPodcast subscriptions"}
	doc.Body = &struct {
		Outlines []outline `xml:"outline"`
	}{}
	for _, p := range podcasts {
		item := outline{Text: p.Title, XMLURL: p.FeedURL, Type: "rss"}
		if p.Link != nil {
			item.HTMLURL = *p.Link
		}
		doc.Body.Outlines = append(doc.Body.Outlines, item)
	}
	data, err := xml.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, err
	}
	return append([]byte(xml.Header), data...), nil
}
