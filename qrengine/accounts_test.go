//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow"
)

func TestMessagesStayWithTheirAccount(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "session.sqlite")
	store, err := openHistory(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { store.db.Close() }()
	firstClient := &whatsmeow.Client{}
	secondClient := &whatsmeow.Client{}
	first := &accountSession{client: firstClient, history: store, owner: "first", context: ctx}
	second := &accountSession{client: secondClient, history: store, owner: "second", context: ctx}
	first.saveMessages(firstClient, nil, []chatMessage{{ID: "2", Chat: "same-chat", Text: "primeira", Time: 20}})
	first.saveMessages(firstClient, nil, []chatMessage{{ID: "1", Chat: "same-chat", Text: "antiga", Time: 10}})
	first.saveMessages(firstClient, nil, []chatMessage{{ID: "2", Chat: "same-chat", Text: "duplicada", Time: 20}})
	first.saveMessages(firstClient, []chatPreview{{Chat: "without-text", Peer: "Outra conversa", Time: 5}}, nil)
	second.saveMessages(secondClient, nil, []chatMessage{{ID: "2", Chat: "same-chat", Text: "segunda", Time: 20}})
	first.saveMessages(secondClient, nil, []chatMessage{{ID: "3", Chat: "same-chat", Text: "conta incorreta"}})
	if err := store.db.Close(); err != nil {
		t.Fatal(err)
	}
	store, err = openHistory(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	one, _, err := store.messages(ctx, "first", "same-chat", 10)
	if err != nil {
		t.Fatal(err)
	}
	two, _, err := store.messages(ctx, "second", "same-chat", 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(one) != 2 || one[0].Text != "antiga" || one[1].Text != "primeira" ||
		len(two) != 1 || two[0].Text != "segunda" {
		t.Fatal("account message lists mixed")
	}
	previews, err := store.previews(ctx, "first")
	if err != nil || len(previews) != 2 || previews[0].Text != "primeira" ||
		previews[1].Chat != "without-text" || previews[1].Text != "" {
		t.Fatalf("history previews did not retain the latest text and an empty conversation: %v", err)
	}
	first.setStatus("logged_out", "")
	if first.owner != "" || second.owner != "second" {
		t.Fatal("logging out must hide only the corresponding account")
	}
}
