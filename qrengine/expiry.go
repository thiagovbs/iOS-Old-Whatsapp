//go:build ipod_link

package main

import "C"

import (
	"context"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const expirySchema = `
CREATE TABLE IF NOT EXISTS message_expiry (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL,
	expires_at INTEGER NOT NULL, purged INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(owner, chat, id)
);
CREATE INDEX IF NOT EXISTS expiry_due ON message_expiry(owner, purged, expires_at);
CREATE TABLE IF NOT EXISTS chat_expiry (
	owner TEXT NOT NULL, chat TEXT NOT NULL, seconds INTEGER NOT NULL,
	changed_at INTEGER NOT NULL, PRIMARY KEY(owner,chat)
);
`

func (store *historyStore) setChatExpiry(ctx context.Context, owner, chat string, seconds uint32, changedAt int64) error {
	_, err := store.db.ExecContext(ctx, `INSERT INTO chat_expiry(owner,chat,seconds,changed_at) VALUES(?,?,?,?)
ON CONFLICT(owner,chat) DO UPDATE SET seconds=excluded.seconds,changed_at=excluded.changed_at
WHERE excluded.changed_at>=chat_expiry.changed_at`, owner, chat, seconds, changedAt)
	return err
}

func (store *historyStore) chatExpiry(ctx context.Context, owner, chat string) (uint32, int64, error) {
	var seconds uint32
	var changedAt int64
	err := store.db.QueryRowContext(ctx, `SELECT
COALESCE((SELECT seconds FROM chat_expiry WHERE owner=?1 AND chat=?2),0),
COALESCE((SELECT changed_at FROM chat_expiry WHERE owner=?1 AND chat=?2),0)`, owner, chat).Scan(&seconds, &changedAt)
	return seconds, changedAt, err
}

func timedText(text string, seconds uint32, changedAt int64) *waE2E.Message {
	if seconds == 0 {
		return &waE2E.Message{Conversation: proto.String(text)}
	}
	return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text: proto.String(text), ContextInfo: expiryContext(seconds, changedAt),
	}}
}

func expiryContext(seconds uint32, changedAt int64) *waE2E.ContextInfo {
	if seconds == 0 {
		return nil
	}
	contextInfo := &waE2E.ContextInfo{Expiration: proto.Uint32(seconds)}
	if changedAt > 0 {
		contextInfo.EphemeralSettingTimestamp = proto.Int64(changedAt)
	}
	return contextInfo
}

func (account *accountSession) receiveChatExpiry(ctx context.Context, client *whatsmeow.Client, event *events.Message) bool {
	setting := event.Message.GetProtocolMessage()
	if setting == nil || setting.GetType() != waE2E.ProtocolMessage_EPHEMERAL_SETTING {
		return false
	}
	if !isSupportedChat(event.Info.Chat) {
		return true
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	stamp := setting.GetEphemeralSettingTimestamp()
	if stamp <= 0 {
		stamp = event.Info.Timestamp.Unix()
	}
	chat := eventChat(ctx, client, event.Info.MessageSource)
	account.saveChatExpiry(ctx, client, chat, setting.GetEphemeralExpiration(), stamp)
	return true
}

func (account *accountSession) saveChatExpiry(ctx context.Context, client *whatsmeow.Client, chat types.JID, seconds uint32, stamp int64) {
	account.Lock()
	store, owner, current := account.history, account.owner, account.client == client
	account.Unlock()
	if current && store != nil && owner != "" {
		_ = store.setChatExpiry(ctx, owner, chat.String(), seconds, stamp)
	}
}

//export SetLinkChatExpiry
func SetLinkChatExpiry(path, chatID *C.char, seconds C.int) *C.char {
	switch seconds {
	case 0, 86400, 604800, 7776000:
	default:
		return C.CString("Escolha um prazo válido.")
	}
	store, owner, account := historyAccount(C.GoString(path))
	jid, err := types.ParseJID(C.GoString(chatID))
	if store == nil || owner == "" || err != nil || !isSupportedChat(jid) {
		return C.CString("Conversa indisponível.")
	}
	account.Lock()
	client, session := account.client, account.context
	account.Unlock()
	if client == nil || session == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta para alterar o prazo.")
	}
	ctx, cancel := context.WithTimeout(session, 15*time.Second)
	defer cancel()
	now := time.Now()
	if err := client.SetDisappearingTimer(ctx, jid, time.Duration(seconds)*time.Second, now); err != nil {
		return C.CString("O WhatsApp não confirmou o prazo.")
	}
	if err := store.setChatExpiry(ctx, owner, jid.String(), uint32(seconds), now.Unix()); err != nil {
		return C.CString("O prazo foi confirmado, mas não pôde ser salvo neste iPod.")
	}
	return nil
}

func messageExpiration(message *waE2E.Message) uint32 {
	for _, content := range []interface{ GetContextInfo() *waE2E.ContextInfo }{
		message.GetExtendedTextMessage(), message.GetImageMessage(), message.GetVideoMessage(),
		message.GetAudioMessage(), message.GetDocumentMessage(), message.GetStickerMessage(),
		message.GetLocationMessage(),
	} {
		if expiration := content.GetContextInfo().GetExpiration(); expiration > 0 {
			return expiration
		}
	}
	return 0
}

func (store *historyStore) purgeExpired(ctx context.Context, owner string) error {
	now := time.Now().Unix()
	var due bool
	if err := store.db.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM message_expiry WHERE owner=? AND purged=0 AND expires_at<=?)", owner, now).Scan(&due); err != nil || !due {
		return err
	}
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, table := range []string{"unread_messages", "message_senders", "message_search", "message_actions", "message_receipts", "synced_stars", "synced_message_pins", "texts"} {
		_, err = tx.ExecContext(ctx, "DELETE FROM "+table+" WHERE owner=? AND (chat,id) IN "+
			"(SELECT chat,id FROM message_expiry WHERE owner=? AND purged=0 AND expires_at<=?)", owner, owner, now)
		if err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, "UPDATE message_expiry SET purged=1 WHERE owner=? AND purged=0 AND expires_at<=?", owner, now); err != nil {
		return err
	}
	return tx.Commit()
}
