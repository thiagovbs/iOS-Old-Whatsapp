//go:build ipod_link

package main

import "C"

import (
	"context"
	"database/sql"
	"encoding/json"
	"net/url"
	"path/filepath"
	"slices"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type historyStore struct{ db *sql.DB }

type chatPreview struct {
	Chat string `json:"chat"`
	Peer string `json:"peer"`
	Text string `json:"text"`
	Time int64  `json:"time"`
}

func openHistory(ctx context.Context, sessionPath string) (*historyStore, error) {
	address := url.URL{Scheme: "file", Path: filepath.Join(filepath.Dir(sessionPath), "history.sqlite"),
		RawQuery: "_journal_mode=WAL&_busy_timeout=5000"}
	db, err := sql.Open("sqlite3", address.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(3)
	_, err = db.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS chats (
	owner TEXT NOT NULL, chat TEXT NOT NULL, peer TEXT NOT NULL,
	last_time INTEGER NOT NULL, PRIMARY KEY(owner, chat)
);
CREATE INDEX IF NOT EXISTS chats_recent ON chats(owner, last_time DESC, chat);
CREATE TABLE IF NOT EXISTS texts (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL, remote TEXT NOT NULL,
	body TEXT NOT NULL, sent_at INTEGER NOT NULL, outgoing INTEGER NOT NULL,
	kind TEXT NOT NULL, filename TEXT NOT NULL, media BLOB,
	PRIMARY KEY(owner, chat, id)
);
CREATE INDEX IF NOT EXISTS texts_recent ON texts(owner, chat, sent_at DESC, id DESC);
`)
	if err != nil {
		db.Close()
		return nil, err
	}
	return &historyStore{db: db}, nil
}

func (store *historyStore) save(ctx context.Context, owner string, previews []chatPreview, messages []chatMessage) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	update, err := tx.PrepareContext(ctx, `
INSERT INTO chats(owner, chat, peer, last_time) VALUES(?,?,?,?)
ON CONFLICT(owner, chat) DO UPDATE SET
	peer = CASE WHEN excluded.peer = 'Contato' OR
		(excluded.last_time < chats.last_time AND chats.peer != 'Contato')
		THEN chats.peer ELSE excluded.peer END,
	last_time = MAX(chats.last_time, excluded.last_time)`)
	if err != nil {
		return err
	}
	defer update.Close()
	insert, err := tx.PrepareContext(ctx, `
INSERT INTO texts(owner, chat, id, remote, body, sent_at, outgoing, kind, filename, media) VALUES(?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner, chat, id) DO NOTHING`)
	if err != nil {
		return err
	}
	defer insert.Close()
	for _, chat := range previews {
		if _, err := update.ExecContext(ctx, owner, chat.Chat, chat.Peer, chat.Time); err != nil {
			return err
		}
	}
	for _, message := range messages {
		if _, err := update.ExecContext(ctx, owner, message.Chat, message.Peer, message.Time); err != nil {
			return err
		}
		if _, err := insert.ExecContext(ctx, owner, message.Chat, message.ID, message.Remote, message.Text,
			message.Time, message.Outgoing, message.Kind, message.Filename, message.Media); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (store *historyStore) previews(ctx context.Context, owner string) ([]chatPreview, error) {
	rows, err := store.db.QueryContext(ctx, `
SELECT c.chat, c.peer, COALESCE((
	SELECT substr(t.body, 1, 140) FROM texts t WHERE t.owner = c.owner AND t.chat = c.chat
	ORDER BY t.sent_at DESC, t.id DESC LIMIT 1
), '') AS text, c.last_time FROM chats c WHERE c.owner = ?
ORDER BY c.last_time DESC, c.chat`, owner)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := []chatPreview{}
	for rows.Next() {
		var chat chatPreview
		if err := rows.Scan(&chat.Chat, &chat.Peer, &chat.Text, &chat.Time); err != nil {
			return nil, err
		}
		result = append(result, chat)
	}
	return result, rows.Err()
}

func (store *historyStore) messages(ctx context.Context, owner, chat string, limit int) ([]chatMessage, bool, error) {
	rows, err := store.db.QueryContext(ctx, `
SELECT id, remote, body, sent_at, outgoing, kind, filename FROM texts WHERE owner = ? AND chat = ?
ORDER BY sent_at DESC, id DESC LIMIT ?`, owner, chat, limit+1)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	result := []chatMessage{}
	for rows.Next() {
		message := chatMessage{Chat: chat}
		if err := rows.Scan(&message.ID, &message.Remote, &message.Text, &message.Time,
			&message.Outgoing, &message.Kind, &message.Filename); err != nil {
			return nil, false, err
		}
		result = append(result, message)
	}
	more := len(result) > limit
	if more {
		result = result[:limit]
	}
	slices.Reverse(result)
	return result, more, rows.Err()
}

func (account *accountSession) importHistory(ctx context.Context, client *whatsmeow.Client, history *events.HistorySync) {
	for _, conversation := range history.Data.GetConversations() {
		if ctx.Err() != nil {
			return
		}
		remote, err := types.ParseJID(conversation.GetID())
		if err != nil || !isDirectChat(remote) {
			continue
		}
		chat := canonicalChat(ctx, client, remote)
		peer := chatLabel(chat, conversation.GetName())
		preview := chatPreview{Chat: chat.String(), Peer: peer, Time: int64(conversation.GetConversationTimestamp())}
		messages := make([]chatMessage, 0, len(conversation.GetMessages()))
		for _, item := range conversation.GetMessages() {
			if item.GetMessage() == nil {
				continue
			}
			event, err := client.ParseWebMessage(remote, item.GetMessage())
			if err != nil {
				continue
			}
			if message, ok := convertMessage(ctx, client, event); ok {
				message.Chat = preview.Chat
				message.Peer = peer
				messages = append(messages, message)
			}
		}
		account.saveMessages(client, []chatPreview{preview}, messages)
	}
}

func historyAccount(path string) (*historyStore, string, *accountSession) {
	value, ok := accounts.Load(path)
	if !ok {
		return nil, "", nil
	}
	account := value.(*accountSession)
	account.Lock()
	defer account.Unlock()
	return account.history, account.owner, account
}

//export ReadLinkChats
func ReadLinkChats(path *C.char) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	chats, err := store.previews(ctx, owner)
	if err != nil {
		return nil
	}
	data, _ := json.Marshal(chats)
	return C.CString(string(data))
}

//export ReadLinkHistory
func ReadLinkHistory(path, chat *C.char, count C.int) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	messages, more, err := store.messages(ctx, owner, C.GoString(chat), max(1, min(int(count), 1000)))
	if err != nil {
		return nil
	}
	result := struct {
		Messages []chatMessage `json:"messages"`
		More     bool          `json:"more"`
	}{messages, more}
	data, _ := json.Marshal(result)
	return C.CString(string(data))
}

//export RequestLinkHistory
func RequestLinkHistory(path, chat *C.char) *C.char {
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("O histórico da conta ainda não está disponível.")
	}
	account.Lock()
	client, ctx := account.client, account.context
	sameOwner := account.owner == owner
	account.Unlock()
	if !sameOwner || client == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta antes de buscar mensagens antigas.")
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	var anchor chatMessage
	err := store.db.QueryRowContext(ctx, `
SELECT id, remote, sent_at, outgoing FROM texts WHERE owner = ? AND chat = ?
ORDER BY sent_at ASC, id ASC LIMIT 1`, owner, C.GoString(chat)).
		Scan(&anchor.ID, &anchor.Remote, &anchor.Time, &anchor.Outgoing)
	if err != nil || anchor.Time <= 0 {
		return C.CString("Esta conversa precisa ter pelo menos uma mensagem conhecida.")
	}
	jid, err := types.ParseJID(anchor.Remote)
	if err != nil || !isDirectChat(jid) {
		return C.CString("Não foi possível identificar a mensagem de referência.")
	}
	info := types.MessageInfo{MessageSource: types.MessageSource{Chat: jid, IsFromMe: anchor.Outgoing},
		ID: anchor.ID, Timestamp: time.Unix(anchor.Time, 0)}
	if _, err = client.SendPeerMessage(ctx, client.BuildHistorySyncRequest(&info, 50)); err != nil {
		return C.CString("O pedido de histórico não foi confirmado.")
	}
	return nil
}
