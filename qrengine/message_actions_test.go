//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

func TestMessageActionsPreserveAccountIsolationAndRevocation(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	message := chatMessage{ID: "first", Chat: "123@s.whatsapp.net", Remote: "123@s.whatsapp.net",
		Peer: "Contato", Text: "original", Time: 10, Outgoing: true, Quoted: "quoted text"}
	for _, owner := range []string{"a", "b"} {
		if _, err := store.save(ctx, owner, nil, []chatMessage{message}); err != nil {
			t.Fatal(err)
		}
	}
	for _, action := range []string{"star", "pin", "edit"} {
		if err := store.recordMessageAction(ctx, "a", message, action, "updated", 20000); err != nil {
			t.Fatal(err)
		}
	}
	if err := store.recordMessageAction(ctx, "a", message, "edit", "stale", 19000); err != nil {
		t.Fatal(err)
	}
	rows, _, err := store.messages(ctx, "a", message.Chat, 1)
	if err != nil || len(rows) != 1 || rows[0].Text != "updated" || !rows[0].Edited ||
		!rows[0].Starred || !rows[0].Pinned || rows[0].Quoted != "quoted text" {
		t.Fatalf("message action projection: %+v, %v", rows, err)
	}
	if err := store.recordMessageAction(ctx, "a", message, "revoke", "", 21000); err != nil {
		t.Fatal(err)
	}
	if _, err := store.save(ctx, "a", nil, []chatMessage{message}); err != nil {
		t.Fatal(err)
	}
	rows, _, err = store.messages(ctx, "a", message.Chat, 1)
	if err != nil || len(rows) != 1 || rows[0].Text != "Mensagem apagada" ||
		!rows[0].Revoked || rows[0].Starred || rows[0].Pinned || rows[0].Quoted != "" {
		t.Fatalf("revocation after history replay: %+v, %v", rows, err)
	}
	results, err := store.search(ctx, "a", message.Chat, "original")
	if err != nil || len(results) != 0 {
		t.Fatalf("revoked text still in search: %+v, %v", results, err)
	}
	rows, _, err = store.messages(ctx, "b", message.Chat, 1)
	if err != nil || len(rows) != 1 || rows[0].Text != "original" || rows[0].Revoked || rows[0].Edited {
		t.Fatalf("another account was affected: %+v, %v", rows, err)
	}
}

func TestForwardImageStripsContextAndHonorsRestrictions(t *testing.T) {
	image := &waE2E.ImageMessage{Caption: proto.String("caption"), MediaKey: []byte{1},
		ContextInfo: &waE2E.ContextInfo{Participant: proto.String("original@s.whatsapp.net")}}
	message := &waE2E.Message{ImageMessage: image}
	forward := func() *waE2E.ImageMessage {
		t.Helper()
		data, err := proto.Marshal(message)
		if err != nil {
			t.Fatal(err)
		}
		return forwardMessage(chatMessage{Kind: "image", Media: data}).GetImageMessage()
	}
	copy := forward()
	if copy == nil || copy.GetCaption() != "caption" || len(copy.GetMediaKey()) != 1 ||
		!copy.GetContextInfo().GetIsForwarded() || copy.GetContextInfo().GetParticipant() != "" {
		t.Fatalf("invalid image payload: %v", copy)
	}
	image.ContextInfo.Expiration = proto.Uint32(24 * 60 * 60)
	if forward() != nil {
		t.Fatal("expiring image was forwarded")
	}
	image.ContextInfo.Expiration = nil
	image.ViewOnce = proto.Bool(true)
	if forward() != nil {
		t.Fatal("view-once image was forwarded")
	}
}
