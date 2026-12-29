package main

import (
	"context"
	"errors"
	"time"

	"github.com/jiri-one/easypodcast/server/feed"
)

const opmlTimeout = 80 * time.Second

type opmlFailure struct {
	FeedURL string `json:"feed_url"`
	Error   string `json:"error"`
}

type opmlResult struct {
	Added    int           `json:"added"`
	Existing int           `json:"existing"`
	Failed   []opmlFailure `json:"failed"`
}

func (r *refresher) importOPML(ctx context.Context, urls []string) (opmlResult, error) {
	type outcome struct {
		finished bool
		added    bool
		issue    feed.Error
	}
	outcomes := make([]outcome, len(urls))
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	runWorkers(ctx, len(urls), feed.FetchSlots, func(i int) {
		_, added, err := r.subscribe(ctx, urls[i])
		var issue feed.Error
		switch {
		case err == nil, errors.As(err, &issue):
			outcomes[i] = outcome{true, added, issue}
		case errors.Is(err, context.DeadlineExceeded):
			outcomes[i] = outcome{finished: true, issue: feed.ErrTimeout}
		case ctx.Err() == nil:
			cancel(err)
		}
	})

	result := opmlResult{Failed: []opmlFailure{}}
	interruption := context.Cause(ctx)
	timedOut := errors.Is(interruption, context.DeadlineExceeded)
	for i, item := range outcomes {
		switch {
		case !item.finished:
			if timedOut {
				result.Failed = append(result.Failed, opmlFailure{urls[i], "not imported in time, import the file again"})
			}
		case item.issue != "":
			result.Failed = append(result.Failed, opmlFailure{urls[i], item.issue.Error()})
		case item.added:
			result.Added++
		default:
			result.Existing++
		}
	}
	if timedOut {
		interruption = nil
	}
	return result, interruption
}
