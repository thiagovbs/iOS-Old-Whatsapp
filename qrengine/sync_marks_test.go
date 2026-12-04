//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
	"time"
)

func TestSyncedMarksApplyAfterHistoryImport(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	const owner, chat, id = "owner", "123456@g.us", "known"
	now := time.Now()
	if err := store.syncStar(ctx, owner, chat, id, true, now.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	if err := store.syncStar(ctx, owner, chat, id, false, now.Add(-time.Second).UnixMilli()); err != nil {
		t.Fatal(err)
	}
	if err := store.syncMessagePin(ctx, owner, chat, id, now.Add(time.Hour).Unix(), now.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	message := chatMessage{ID: id, Chat: chat, Remote: chat, Time: now.Unix(), Text: "text"}
	for _, account := range []string{owner, "other"} {
		if _, err := store.save(ctx, account, nil, []chatMessage{message}); err != nil {
			t.Fatal(err)
		}
		results, _, err := store.messages(ctx, account, chat, 10)
		expected := account == owner
		if err != nil || len(results) != 1 || results[0].Starred != expected || results[0].Pinned != expected {
			t.Fatalf("marks in account %s: %+v, %v", account, results, err)
		}
	}
	if err := store.syncMessagePin(ctx, owner, chat, id, 0, now.Add(time.Second).UnixMilli()); err != nil {
		t.Fatal(err)
	}
	results, _, err := store.messages(ctx, owner, chat, 10)
	if err != nil || len(results) != 1 || results[0].Pinned || !results[0].Starred {
		t.Fatalf("unpin results: %+v, %v", results, err)
	}
}
