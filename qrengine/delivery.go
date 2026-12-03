//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

const (
	deliverySent = iota + 1
	deliveryDelivered
	deliveryRead
	deliveryGroupDelivered
	deliveryGroupRead
)

// Receipts may arrive before their local message is saved. Keep the recipient
// evidence independently and attach it only to a matching outgoing message.
const deliverySchema = `
CREATE TABLE IF NOT EXISTS message_receipts (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL,
	participant TEXT NOT NULL, level INTEGER NOT NULL,
	PRIMARY KEY(owner, chat, id, participant)
);
`

func eventChat(ctx context.Context, client *whatsmeow.Client, source types.MessageSource) types.JID {
	if source.Chat.Server != types.GroupServer && source.SenderAlt.Server == types.DefaultUserServer {
		return source.SenderAlt.ToNonAD()
	}
	return canonicalChat(ctx, client, source.Chat)
}

func isOwnParticipant(client *whatsmeow.Client, jid types.JID) bool {
	jid = jid.ToNonAD()
	return !jid.IsEmpty() && (jid == client.Store.GetJID().ToNonAD() || jid == client.Store.GetLID().ToNonAD())
}

func (account *accountSession) handleReceipt(ctx context.Context, client *whatsmeow.Client, receipt *events.Receipt) {
	if len(receipt.MessageIDs) == 0 || receipt.IsFromMe || !isSupportedChat(receipt.Chat) || receipt.Sender.IsEmpty() ||
		isOwnParticipant(client, receipt.Sender) || isOwnParticipant(client, receipt.SenderAlt) ||
		(!receipt.MessageSender.IsEmpty() && !isOwnParticipant(client, receipt.MessageSender)) {
		return
	}
	var level int
	switch receipt.Type {
	case types.ReceiptTypeDelivered, types.ReceiptTypeInactive:
		level = deliveryDelivered
	case types.ReceiptTypeRead:
		level = deliveryRead
	default:
		return
	}
	if receipt.Chat.Server == types.GroupServer {
		level += deliveryGroupDelivered - deliveryDelivered
	}
	account.Lock()
	store, owner := account.history, account.owner
	current := account.client == client
	account.Unlock()
	if !current || store == nil || owner == "" {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	chat := eventChat(ctx, client, receipt.MessageSource)
	remote := receipt.Chat.ToNonAD().String()
	if remote == chat.String() && chat.Server == types.DefaultUserServer {
		alternate := receipt.SenderAlt
		if alternate.Server != types.HiddenUserServer && client.Store.LIDs != nil {
			alternate, _ = client.Store.LIDs.GetLIDForPN(ctx, chat)
		}
		if alternate.Server == types.HiddenUserServer && !alternate.IsEmpty() {
			remote = alternate.ToNonAD().String()
		}
	}
	participant := canonicalChat(ctx, client, receipt.Sender).String()
	if receipt.SenderAlt.Server == types.DefaultUserServer {
		participant = receipt.SenderAlt.ToNonAD().String()
	}
	if err := store.recordReceipt(ctx, owner, chat.String(), remote, participant, level, receipt.MessageIDs); err != nil {
		account.Lock()
		if account.client == client && account.owner == owner {
			account.status.HistoryError = true
		}
		account.Unlock()
	}
}

func (store *historyStore) recordReceipt(ctx context.Context, owner, chat, remote, participant string, level int, ids []types.MessageID) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	upsert, err := tx.PrepareContext(ctx, `
INSERT INTO message_receipts(owner, chat, id, participant, level) VALUES(?,?,?,?,?)
ON CONFLICT(owner, chat, id, participant) DO UPDATE SET level = MAX(level, excluded.level)`)
	if err != nil {
		return err
	}
	defer upsert.Close()
	for _, id := range ids {
		if id == "" {
			continue
		}
		if _, err := upsert.ExecContext(ctx, owner, chat, id, participant, level); err != nil {
			return err
		}
		if remote != chat {
			if _, err := upsert.ExecContext(ctx, owner, remote, id, participant, level); err != nil {
				return err
			}
		}
	}
	return tx.Commit()
}

func (store *historyStore) addDelivery(ctx context.Context, owner string, messages []chatMessage) error {
	positions := make(map[types.MessageID]int)
	args := make([]any, 2, len(messages)+2)
	for i := range messages {
		if messages[i].Outgoing {
			messages[i].Delivery = deliverySent
			positions[messages[i].ID] = i
			args = append(args, messages[i].ID)
		}
	}
	if len(positions) == 0 {
		return nil
	}
	args[0], args[1] = owner, messages[0].Chat
	rows, err := store.db.QueryContext(ctx, `
SELECT t.id, MAX(r.level) FROM texts t JOIN message_receipts r
ON r.owner = t.owner AND r.chat IN (t.chat, t.remote) AND r.id = t.id
WHERE t.owner = ? AND t.chat = ? AND t.outgoing = 1 AND t.id IN (?`+
		strings.Repeat(",?", len(args)-3)+`) GROUP BY t.id`, args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id types.MessageID
		var level int
		if err := rows.Scan(&id, &level); err != nil {
			return err
		}
		messages[positions[id]].Delivery = level
	}
	return rows.Err()
}

const chatTypingTimeout = 8 * time.Second

// Access to the map is protected by the account session mutex.
type chatTypingState map[typingParticipant]time.Time

type typingParticipant struct {
	chat   string
	sender string
}

func (typing chatTypingState) prune(now time.Time) {
	for participant, until := range typing {
		if !now.Before(until) {
			delete(typing, participant)
		}
	}
}

func (account *accountSession) handleChatPresence(ctx context.Context, client *whatsmeow.Client, event *events.ChatPresence) {
	if event.IsFromMe || !isSupportedChat(event.Chat) || event.Sender.IsEmpty() ||
		isOwnParticipant(client, event.Sender) || isOwnParticipant(client, event.SenderAlt) ||
		(event.State != types.ChatPresenceComposing && event.State != types.ChatPresencePaused) {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	chat := eventChat(ctx, client, event.MessageSource)
	sender := canonicalChat(ctx, client, event.Sender)
	if event.SenderAlt.Server == types.DefaultUserServer {
		sender = event.SenderAlt.ToNonAD()
	}
	key := typingParticipant{chat.String(), sender.String()}
	account.Lock()
	defer account.Unlock()
	if account.client != client || account.owner == "" || account.status.State != "connected" {
		return
	}
	now := time.Now()
	account.typing.prune(now)
	if event.State == types.ChatPresencePaused || event.Media != types.ChatPresenceMediaText {
		delete(account.typing, key)
		return
	}
	if account.typing == nil {
		account.typing = make(chatTypingState)
	}
	account.typing[key] = now.Add(chatTypingTimeout)
}

func (account *accountSession) enableChatPresence(ctx context.Context, client *whatsmeow.Client) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		account.Lock()
		connected := account.client == client && account.status.State == "connected"
		account.Unlock()
		if !connected || !errors.Is(client.SendPresence(ctx, types.PresenceAvailable), whatsmeow.ErrNoPushName) {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

//export ReadLinkChatTyping
func ReadLinkChatTyping(path, chat *C.char) *C.char {
	value, ok := accounts.Load(C.GoString(path))
	if !ok {
		return nil
	}
	account := value.(*accountSession)
	chatID := C.GoString(chat)
	account.Lock()
	if account.owner == "" || account.status.State != "connected" {
		account.Unlock()
		return nil
	}
	account.typing.prune(time.Now())
	var senders []string
	for participant := range account.typing {
		if participant.chat == chatID {
			senders = append(senders, participant.sender)
		}
	}
	history, owner := account.history, account.owner
	account.Unlock()
	if len(senders) == 0 || history == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	names := make([]string, 0, len(senders))
	for _, sender := range senders {
		jid, _ := types.ParseJID(sender)
		name := chatLabel(jid, "")
		if name == "Contato" {
			name = "Participante"
		}
		if sender == chatID {
			_ = history.db.QueryRowContext(ctx, "SELECT peer FROM chats WHERE owner=? AND chat=?", owner, chatID).Scan(&name)
		} else {
			_ = history.db.QueryRowContext(ctx, `SELECT s.sender FROM message_actions a
JOIN message_senders s ON s.owner=a.owner AND s.chat=a.chat AND s.id=a.id
JOIN texts t ON t.owner=a.owner AND t.chat=a.chat AND t.id=a.id
WHERE a.owner=? AND a.chat=? AND a.sender=? ORDER BY t.sent_at DESC LIMIT 1`, owner, chatID, sender).Scan(&name)
		}
		names = append(names, name)
	}
	data, _ := json.Marshal(names)
	return C.CString(string(data))
}
