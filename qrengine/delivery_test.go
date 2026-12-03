//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func TestDeliveryHistoryUsesRecipientEvidence(t *testing.T) {
	ctx := context.Background()
	history, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer history.db.Close()
	own := types.NewJID("123456789", types.DefaultUserServer)
	peer := types.NewJID("123456780", types.DefaultUserServer)
	lid := types.NewJID("20304050", types.HiddenUserServer)
	group := types.NewJID("900001", types.GroupServer)
	client := &whatsmeow.Client{Store: &store.Device{ID: &own}}
	account := &accountSession{client: client, history: history, owner: "first"}
	account.handleReceipt(ctx, client, &events.Receipt{
		MessageSource: types.MessageSource{Chat: lid, Sender: lid, SenderAlt: peer},
		MessageIDs:    []types.MessageID{"first-id", "incoming-id"},
		Type:          types.ReceiptTypeRead,
	})
	account.handleReceipt(ctx, client, &events.Receipt{
		MessageSource: types.MessageSource{Chat: lid, Sender: lid, SenderAlt: peer},
		MessageIDs:    []types.MessageID{"first-id"},
		Type:          types.ReceiptTypeDelivered,
	})
	account.handleReceipt(ctx, client, &events.Receipt{
		MessageSource: types.MessageSource{Chat: peer, Sender: peer},
		MessageIDs:    []types.MessageID{"sent-id"},
		Type:          types.ReceiptTypeReadSelf,
	})
	account.handleReceipt(ctx, client, &events.Receipt{
		MessageSource: types.MessageSource{Chat: group, Sender: own, IsGroup: true},
		MessageIDs:    []types.MessageID{"group-id"},
		Type:          types.ReceiptTypeRead,
	})
	account.handleReceipt(ctx, client, &events.Receipt{
		MessageSource: types.MessageSource{Chat: group, Sender: peer, IsGroup: true},
		MessageIDs:    []types.MessageID{"first-id"},
		Type:          types.ReceiptTypeRead,
	})
	messages := []chatMessage{
		{ID: "first-id", Chat: peer.String(), Remote: lid.String(), Time: 1, Outgoing: true},
		{ID: "incoming-id", Chat: peer.String(), Remote: lid.String(), Time: 2},
		{ID: "sent-id", Chat: peer.String(), Remote: peer.String(), Time: 3, Outgoing: true},
		{ID: "first-id", Chat: group.String(), Remote: group.String(), Time: 4, Outgoing: true},
		{ID: "group-id", Chat: group.String(), Remote: group.String(), Time: 5, Outgoing: true},
	}
	for _, owner := range []string{"first", "second"} {
		if _, err := history.save(ctx, owner, nil, messages); err != nil {
			t.Fatal(err)
		}
	}
	for _, check := range []struct {
		owner string
		chat  string
		want  []int
	}{
		{"first", peer.String(), []int{deliveryRead, 0, deliverySent}},
		{"first", group.String(), []int{deliveryGroupRead, deliverySent}},
		{"second", peer.String(), []int{deliverySent, 0, deliverySent}},
	} {
		got, _, err := history.messages(ctx, check.owner, check.chat, 10)
		if err != nil || len(got) != len(check.want) {
			t.Fatalf("messages for %s/%s: %v, %v", check.owner, check.chat, got, err)
		}
		for i, want := range check.want {
			if got[i].Delivery != want {
				t.Errorf("delivery for %s/%s/%s: got %d, want %d", check.owner, check.chat, got[i].ID, got[i].Delivery, want)
			}
		}
	}
}

func TestGroupTypingTracksParticipantsSeparately(t *testing.T) {
	ctx := context.Background()
	client := &whatsmeow.Client{Store: &store.Device{}}
	account := &accountSession{client: client, owner: "first", status: linkStatus{State: "connected"}}
	group := types.NewJID("900001", types.GroupServer)
	for _, user := range []string{"alice", "bob"} {
		account.handleChatPresence(ctx, client, &events.ChatPresence{
			MessageSource: types.MessageSource{Chat: group, Sender: types.NewJID(user, types.DefaultUserServer), IsGroup: true},
			State:         types.ChatPresenceComposing,
		})
	}
	account.handleChatPresence(ctx, client, &events.ChatPresence{
		MessageSource: types.MessageSource{Chat: group, Sender: types.NewJID("alice", types.DefaultUserServer), IsGroup: true},
		State:         types.ChatPresencePaused,
	})
	if len(account.typing) != 1 {
		t.Fatalf("expected only Bob to remain typing: %v", account.typing)
	}
	account.typing.prune(time.Now().Add(chatTypingTimeout))
	if len(account.typing) != 0 {
		t.Fatalf("typing status should expire: %v", account.typing)
	}
}
