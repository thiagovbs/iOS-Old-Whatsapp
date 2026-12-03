//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
)

func TestArchiveAndDeleteSelectedChats(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	first := chatMessage{ID: "1", Chat: "first", Peer: "Primeira", Text: "Bom dia", Time: 10, Unread: true}
	second := chatMessage{ID: "2", Chat: "second", Peer: "Segunda", Text: "Boa tarde", Time: 11}
	for _, account := range []string{"a", "b"} {
		if _, err := store.save(ctx, account, nil, []chatMessage{first, second}); err != nil {
			t.Fatal(err)
		}
	}
	if err := store.applyChatAction(ctx, "a", []string{"first", "second"}, "archive", 12); err != nil {
		t.Fatal(err)
	}
	a, err := store.previews(ctx, "a")
	if err != nil || len(a) != 2 || !a[0].Archived || !a[1].Archived {
		t.Fatalf("selection was not archived: %v, %v", a, err)
	}
	if err := store.applyChatAction(ctx, "a", []string{"first"}, "restore", 12); err != nil {
		t.Fatal(err)
	}
	if err := store.applyChatAction(ctx, "a", []string{"second"}, "delete", 15); err != nil {
		t.Fatal(err)
	}
	if _, err := store.save(ctx, "a", []chatPreview{{Chat: "second", Peer: "Segunda", Time: 11}}, []chatMessage{second}); err != nil {
		t.Fatal(err)
	}
	a, err = store.previews(ctx, "a")
	if err != nil || len(a) != 1 || a[0].Chat != "first" || a[0].Archived {
		t.Fatalf("local deletion or restoration failed: %v, %v", a, err)
	}
	if matches, err := store.search(ctx, "a", "", "tarde"); err != nil || len(matches) != 0 {
		t.Fatalf("deleted message still searchable: %v, %v", matches, err)
	}
	b, err := store.previews(ctx, "b")
	if err != nil || len(b) != 2 || b[0].Archived || b[1].Archived {
		t.Fatalf("action leaked into other account: %v, %v", b, err)
	}
	second.ID, second.Time = "new", 16
	if _, err := store.save(ctx, "a", nil, []chatMessage{second}); err != nil {
		t.Fatal(err)
	}
	a, err = store.previews(ctx, "a")
	if err != nil || len(a) != 2 || a[0].Chat != "second" || a[0].Archived {
		t.Fatalf("a new message did not reopen the conversation: %v, %v", a, err)
	}
}
