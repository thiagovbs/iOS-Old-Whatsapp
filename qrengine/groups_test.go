//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func TestGroupHistoryAndUnread(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()

	jid := types.NewJID("1234567890", types.GroupServer)
	if !isSupportedChat(jid) || isSupportedChat(types.NewJID("status", types.BroadcastServer)) {
		t.Fatal("only supported conversation types should be accepted")
	}
	chat := jid.String()
	message := chatMessage{ID: "m1", Chat: chat, Remote: chat, Peer: "Grupo", Sender: "Ana",
		Text: "Olá", Time: time.Now().Unix(), Unread: true}
	if _, err := store.save(ctx, "account", []chatPreview{{Chat: chat, Peer: "Turma", Authoritative: true}}, nil); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		latest, err := store.save(ctx, "account", nil, []chatMessage{message})
		if err != nil || (latest != nil) != (i == 0) {
			t.Fatalf("arrival %d: message must count only once: %v", i, err)
		}
	}
	previews, err := store.previews(ctx, "account")
	if err != nil || len(previews) != 1 || previews[0].Peer != "Turma" || previews[0].Unread != 1 {
		t.Fatalf("group name or unread count not preserved: %v, %v", previews, err)
	}
	messages, _, err := store.messages(ctx, "account", chat, 10)
	if err != nil || len(messages) != 1 || messages[0].Sender != "Ana" {
		t.Fatalf("group sender not restored: %v, %v", messages, err)
	}
	if err := store.markRead(ctx, "account", chat, message.Time); err != nil {
		t.Fatal(err)
	}
	count, err := store.unread(ctx, "account")
	if err != nil || count != 0 {
		t.Fatalf("unread count = %d, %v", count, err)
	}
}
