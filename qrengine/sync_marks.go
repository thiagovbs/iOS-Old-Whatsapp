//go:build ipod_link

package main

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const syncMarksSchema = `
CREATE TABLE IF NOT EXISTS synced_stars (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL,
	starred INTEGER NOT NULL, stamp INTEGER NOT NULL, PRIMARY KEY(owner,chat,id)
);
CREATE TABLE IF NOT EXISTS synced_message_pins (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL,
	until_at INTEGER NOT NULL, stamp INTEGER NOT NULL, PRIMARY KEY(owner,chat,id)
);`

const pinDurationSeconds uint32 = 7 * 24 * 60 * 60

func (store *historyStore) syncStar(ctx context.Context, owner, chat, id string, starred bool, stamp int64) error {
	_, err := store.db.ExecContext(ctx, `INSERT INTO synced_stars(owner,chat,id,starred,stamp)
VALUES(?,?,?,?,?) ON CONFLICT(owner,chat,id) DO UPDATE SET starred=excluded.starred,stamp=excluded.stamp
WHERE excluded.stamp>=synced_stars.stamp`, owner, chat, id, starred, stamp)
	return err
}

func (store *historyStore) syncMessagePin(ctx context.Context, owner, chat, id string, until, stamp int64) error {
	_, err := store.db.ExecContext(ctx, `INSERT INTO synced_message_pins(owner,chat,id,until_at,stamp)
VALUES(?,?,?,?,?) ON CONFLICT(owner,chat,id) DO UPDATE SET until_at=excluded.until_at,stamp=excluded.stamp
WHERE excluded.stamp>=synced_message_pins.stamp`, owner, chat, id, until, stamp)
	return err
}

func (store *historyStore) syncChatPin(ctx context.Context, owner, chat string, pinned bool) error {
	_, err := store.db.ExecContext(ctx, `INSERT INTO chat_options(owner,chat,pinned) VALUES(?,?,?)
ON CONFLICT(owner,chat) DO UPDATE SET pinned=excluded.pinned`, owner, chat, pinned)
	return err
}

func (account *accountSession) receiveSyncedMark(ctx context.Context, client *whatsmeow.Client, event any) {
	account.Lock()
	store, owner, sameClient := account.history, account.owner, account.client == client
	account.Unlock()
	if !sameClient || store == nil || owner == "" {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	switch value := event.(type) {
	case *events.Pin:
		if isSupportedChat(value.JID) && value.Action != nil {
			chat := canonicalChat(ctx, client, value.JID)
			_ = store.syncChatPin(ctx, owner, chat.String(), value.Action.GetPinned())
		}
	case *events.Star:
		if isSupportedChat(value.ChatJID) && value.Action != nil && value.MessageID != "" {
			chat := canonicalChat(ctx, client, value.ChatJID)
			_ = store.syncStar(ctx, owner, chat.String(), value.MessageID, value.Action.GetStarred(), value.Timestamp.UnixMilli())
		}
	}
}

func (account *accountSession) receiveMessagePin(ctx context.Context, client *whatsmeow.Client, event *events.Message) bool {
	pin := event.Message.GetPinInChatMessage()
	if pin == nil {
		return false
	}
	if !isSupportedChat(event.Info.Chat) || event.IsEphemeral || event.IsViewOnce || pin.GetKey().GetID() == "" {
		return true
	}
	account.Lock()
	store, owner, sameClient := account.history, account.owner, account.client == client
	account.Unlock()
	if !sameClient || store == nil || owner == "" {
		return true
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	chat := eventChat(ctx, client, event.Info.MessageSource)
	remote := pin.GetKey().GetRemoteJID()
	if remote != "" && remote != chat.String() && remote != event.Info.Chat.ToNonAD().String() {
		return true
	}
	stamp := event.Info.Timestamp.UnixMilli()
	var until int64
	switch pin.GetType() {
	case waE2E.PinInChatMessage_PIN_FOR_ALL:
		duration := event.Message.GetMessageContextInfo().GetMessageAddOnDurationInSecs()
		if duration == 0 || duration > 30*24*60*60 {
			return true
		}
		until = event.Info.Timestamp.Unix() + int64(duration)
	case waE2E.PinInChatMessage_UNPIN_FOR_ALL:
	default:
		return true
	}
	_ = store.syncMessagePin(ctx, owner, chat.String(), pin.GetKey().GetID(), until, stamp)
	return true
}

func syncOutgoingMark(ctx context.Context, client *whatsmeow.Client, store *historyStore, owner, action string, target chatMessage) string {
	destination, valid := actionJID(target.Remote)
	if !valid {
		return "Não foi possível identificar a conversa original."
	}
	sender := messageActionSender(client, target, destination)
	if sender.IsEmpty() {
		return "O WhatsApp ainda não identificou o autor desta mensagem antiga."
	}
	switch action {
	case "star", "unstar":
		if target.Outgoing {
			sender = destination
		}
		starred := action == "star"
		stamp := time.Now().UnixMilli()
		if err := client.SendAppState(ctx, appstate.BuildStar(destination, sender, target.ID, target.Outgoing, starred)); err != nil {
			return "Não foi possível sincronizar o favorito com o WhatsApp."
		}
		if err := store.syncStar(ctx, owner, target.Chat, target.ID, starred, stamp); err != nil {
			return "O WhatsApp confirmou o favorito, mas o iPod não atualizou o histórico."
		}
	case "pin", "unpin":
		kind := waE2E.PinInChatMessage_UNPIN_FOR_ALL
		duration := uint32(0)
		if action == "pin" {
			kind, duration = waE2E.PinInChatMessage_PIN_FOR_ALL, pinDurationSeconds
		}
		key := &waCommon.MessageKey{
			RemoteJID: proto.String(destination.String()), FromMe: proto.Bool(target.Outgoing), ID: proto.String(target.ID),
		}
		if !target.Outgoing && destination.Server == types.GroupServer {
			key.Participant = proto.String(sender.String())
		}
		response, err := client.SendMessage(ctx, destination, &waE2E.Message{
			PinInChatMessage:   &waE2E.PinInChatMessage{Key: key, Type: kind.Enum(), SenderTimestampMS: proto.Int64(time.Now().UnixMilli())},
			MessageContextInfo: &waE2E.MessageContextInfo{MessageAddOnDurationInSecs: proto.Uint32(duration)},
		})
		if err != nil {
			return "Não foi possível sincronizar a fixação com o WhatsApp."
		}
		var until int64
		if duration > 0 {
			until = response.Timestamp.Unix() + int64(duration)
		}
		if err := store.syncMessagePin(ctx, owner, target.Chat, target.ID, until, response.Timestamp.UnixMilli()); err != nil {
			return "O WhatsApp confirmou a fixação, mas o iPod não atualizou o histórico."
		}
	}
	return ""
}
