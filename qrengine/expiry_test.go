//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
	"time"
)

func TestChatExpiryUsesLatestSetting(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	const chat = "15551234567@s.whatsapp.net"
	if err := store.setChatExpiry(ctx, "first", chat, 86400, 100); err != nil {
		t.Fatal(err)
	}
	if err := store.setChatExpiry(ctx, "first", chat, 0, 90); err != nil {
		t.Fatal(err)
	}
	seconds, changedAt, err := store.chatExpiry(ctx, "first", chat)
	if err != nil || seconds != 86400 || changedAt != 100 {
		t.Fatalf("timer = %d at %d, error %v", seconds, changedAt, err)
	}
	if expiration := messageExpiration(timedText("hello", seconds, changedAt)); expiration != seconds {
		t.Fatalf("encoded expiration = %d", expiration)
	}
	if other, _, err := store.chatExpiry(ctx, "second", chat); err != nil || other != 0 {
		t.Fatalf("other account timer = %d, error %v", other, err)
	}
}

func TestExpiryRemovesLocalHistoryWithoutAffectingOtherAccounts(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	const chat = "15551234567@s.whatsapp.net"
	now := time.Now().Unix()
	message := chatMessage{ID: "temporary", Chat: chat, Remote: chat, Text: "Temporary text",
		Time: now, ExpiresAt: now + 100, Unread: true, Sender: "Contato", SenderJID: chat}
	for _, owner := range []string{"first", "second"} {
		if _, err := store.save(ctx, owner, nil, []chatMessage{message}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := store.db.ExecContext(ctx, "UPDATE message_expiry SET expires_at=? WHERE owner='first'", now-1); err != nil {
		t.Fatal(err)
	}
	expired, _, err := store.messages(ctx, "first", chat, 10)
	if err != nil || len(expired) != 0 {
		t.Fatalf("expired history = %v, error %v", expired, err)
	}
	active, _, err := store.messages(ctx, "second", chat, 10)
	if err != nil || len(active) != 1 {
		t.Fatalf("active history = %v, error %v", active, err)
	}
	message.ExpiresAt = 0
	if _, err := store.save(ctx, "first", nil, []chatMessage{message}); err != nil {
		t.Fatal(err)
	}
	for _, table := range []string{"unread_messages", "message_senders", "message_search", "message_actions", "texts"} {
		var count int
		if err := store.db.QueryRowContext(ctx, "SELECT COUNT(*) FROM "+table+" WHERE owner='first'").Scan(&count); err != nil || count != 0 {
			t.Errorf("%s expired rows = %d, error %v", table, count, err)
		}
	}
}
