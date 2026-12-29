package feed

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestWaitingForParser(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		listener := NewClient("test", true)
		client := listener.Background()
		const text = "<rss><channel><title>Fixture</title></channel></rss>"
		body := strings.NewReader(text)
		client.HTTP.Transport = feedRoundTripFunc(func(r *http.Request) (*http.Response, error) {
			if r.Header.Get("If-None-Match") != "" {
				return &http.Response{StatusCode: 304, Body: http.NoBody, Request: r}, nil
			}
			if r.URL.Path == "/listener" {
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(text)), Request: r}, nil
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(body), Request: r}, nil
		})
		listener.HTTP.Transport = client.HTTP.Transport
		for range 2 {
			client.parsers <- struct{}{}
		}
		const url = "https://example.invalid/"
		done := make(chan error, 1)
		go func() {
			_, err := client.Fetch(t.Context(), url, "", "", nil)
			done <- err
		}()
		synctest.Wait()
		if body.Len() != len(text) {
			t.Fatal("buffered a body without a parser")
		}
		if _, err := client.Fetch(t.Context(), url, "old", "", nil); err != nil {
			t.Fatal(err)
		}
		if _, err := listener.Fetch(t.Context(), url+"listener", "", "", nil); err != nil {
			t.Fatalf("no parser left for the listener: %v", err)
		}
		ctx, cancel := context.WithTimeout(t.Context(), 80*time.Second)
		defer cancel()
		if _, err := client.Fetch(ctx, url, "", "", nil); !errors.Is(err, ErrTimeout) || ctx.Err() == nil {
			t.Fatalf("caller deadline: %v, %v", err, ctx.Err())
		}
		<-client.parsers
		if err := <-done; err != nil {
			t.Fatalf("parser wait consumed the feed budget: %v", err)
		}
	})
}

func TestFetchBudgetIncludesBodyRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := NewClient("test", true)
		start := time.Now()
		client.HTTP.Transport = feedRoundTripFunc(func(r *http.Request) (*http.Response, error) {
			time.Sleep(45 * time.Second)
			body, writer := io.Pipe()
			go func() {
				<-r.Context().Done()
				writer.CloseWithError(r.Context().Err())
			}()
			return &http.Response{StatusCode: 200, Body: body, Request: r}, nil
		})
		_, err := client.Fetch(t.Context(), "https://example.invalid/", "", "", nil)
		if !errors.Is(err, ErrTimeout) || time.Since(start) != 60*time.Second {
			t.Fatalf("fetch ended after %s with %v", time.Since(start), err)
		}
	})
}
