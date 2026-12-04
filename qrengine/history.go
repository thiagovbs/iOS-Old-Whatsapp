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
	Chat          string `json:"chat"`
	Peer          string `json:"peer"`
	Text          string `json:"text"`
	Time          int64  `json:"time"`
	Unread        int    `json:"unread"`
	Archived      bool   `json:"archived"`
	Pinned        bool   `json:"pinned"`
	Muted         bool   `json:"muted"`
	Locked        bool   `json:"locked"`
	Authoritative bool   `json:"-"`
}

func openHistory(ctx context.Context, sessionPath string) (*historyStore, error) {
	address := url.URL{Scheme: "file", Path: filepath.Join(filepath.Dir(sessionPath), "history.sqlite"),
		RawQuery: "_journal_mode=WAL&_busy_timeout=5000&_txlock=immediate"}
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
CREATE TABLE IF NOT EXISTS message_senders (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL, sender TEXT NOT NULL,
	PRIMARY KEY(owner, chat, id)
);
CREATE TABLE IF NOT EXISTS unread_messages (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL, sent_at INTEGER NOT NULL,
	PRIMARY KEY(owner, chat, id)
);
CREATE TABLE IF NOT EXISTS message_search (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL, body TEXT NOT NULL,
	PRIMARY KEY(owner, chat, id)
);
CREATE TABLE IF NOT EXISTS chat_flags (
	owner TEXT NOT NULL, chat TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0,
	deleted_before INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(owner, chat)
);
`+chatOptionsSchema+deliverySchema+expirySchema+syncMarksSchema)
	if err != nil {
		db.Close()
		return nil, err
	}
	if err = initMessageActions(ctx, db); err != nil {
		db.Close()
		return nil, err
	}
	return &historyStore{db: db}, nil
}

func (store *historyStore) save(ctx context.Context, owner string, previews []chatPreview, messages []chatMessage) (*chatMessage, error) {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	update, err := tx.PrepareContext(ctx, `
INSERT INTO chats(owner, chat, peer, last_time) VALUES(?,?,?,?)
ON CONFLICT(owner, chat) DO UPDATE SET
	peer = CASE WHEN ? THEN excluded.peer
		WHEN excluded.peer IN ('Contato', 'Grupo') OR
		(excluded.last_time < chats.last_time AND chats.peer NOT IN ('Contato', 'Grupo'))
		THEN chats.peer ELSE excluded.peer END,
	last_time = MAX(chats.last_time, excluded.last_time)`)
	if err != nil {
		return nil, err
	}
	defer update.Close()
	insert, err := tx.PrepareContext(ctx, `
INSERT INTO texts(owner, chat, id, remote, body, sent_at, outgoing, kind, filename, media) VALUES(?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner, chat, id) DO NOTHING`)
	if err != nil {
		return nil, err
	}
	defer insert.Close()
	index, err := tx.PrepareContext(ctx, insertSearchText)
	if err != nil {
		return nil, err
	}
	defer index.Close()
	cutoffs := make(map[string]int64)
	cutoffFor := func(chat string) (int64, error) {
		if cutoff, ok := cutoffs[chat]; ok {
			return cutoff, nil
		}
		var cutoff int64
		err := tx.QueryRowContext(ctx, `
SELECT COALESCE((SELECT deleted_before FROM chat_flags WHERE owner = ? AND chat = ?), 0)`,
			owner, chat).Scan(&cutoff)
		cutoffs[chat] = cutoff
		return cutoff, err
	}
	for _, chat := range previews {
		cutoff, err := cutoffFor(chat.Chat)
		if err != nil {
			return nil, err
		}
		if cutoff > 0 && chat.Time <= cutoff {
			continue
		}
		if _, err := update.ExecContext(ctx, owner, chat.Chat, chat.Peer, chat.Time, chat.Authoritative); err != nil {
			return nil, err
		}
	}
	var latest *chatMessage
	for i := range messages {
		message := &messages[i]
		now := time.Now().Unix()
		var expired bool
		if err := tx.QueryRowContext(ctx, `SELECT EXISTS (
SELECT 1 FROM message_expiry WHERE owner=? AND chat=? AND id=? AND expires_at<=?
)`, owner, message.Chat, message.ID, now).Scan(&expired); err != nil {
			return nil, err
		}
		if expired || (message.ExpiresAt > 0 && message.ExpiresAt <= now) {
			continue
		}
		cutoff, err := cutoffFor(message.Chat)
		if err != nil {
			return nil, err
		}
		if cutoff > 0 && message.Time <= cutoff {
			continue
		}
		if _, err := update.ExecContext(ctx, owner, message.Chat, message.Peer, message.Time, false); err != nil {
			return nil, err
		}
		result, err := insert.ExecContext(ctx, owner, message.Chat, message.ID, message.Remote, message.Text,
			message.Time, message.Outgoing, message.Kind, message.Filename, message.Media)
		if err != nil {
			return nil, err
		}
		if message.ExpiresAt > 0 {
			if _, err := tx.ExecContext(ctx, `INSERT INTO message_expiry(owner,chat,id,expires_at) VALUES(?,?,?,?)
ON CONFLICT(owner,chat,id) DO UPDATE SET expires_at=MIN(expires_at,excluded.expires_at)`,
				owner, message.Chat, message.ID, message.ExpiresAt); err != nil {
				return nil, err
			}
		}
		if _, err := index.ExecContext(ctx, owner, message.Chat, message.ID, searchableText(message.Text)); err != nil {
			return nil, err
		}
		if err := storeMessageActionSource(ctx, tx, owner, *message); err != nil {
			return nil, err
		}
		if message.Sender != "" {
			if _, err := tx.ExecContext(ctx, `
INSERT INTO message_senders(owner, chat, id, sender) VALUES(?,?,?,?)
ON CONFLICT(owner, chat, id) DO NOTHING`, owner, message.Chat, message.ID, message.Sender); err != nil {
				return nil, err
			}
		}
		if message.Unread {
			inserted, err := result.RowsAffected()
			if err != nil {
				return nil, err
			}
			if inserted == 1 {
				if _, err := tx.ExecContext(ctx, "INSERT INTO unread_messages(owner, chat, id, sent_at) VALUES(?,?,?,?)",
					owner, message.Chat, message.ID, message.Time); err != nil {
					return nil, err
				}
				if message.ExpiresAt == 0 {
					latest = message
				}
			}
		}
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return latest, nil
}

func (store *historyStore) previews(ctx context.Context, owner string) ([]chatPreview, error) {
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil, err
	}
	rows, err := store.db.QueryContext(ctx, `
SELECT c.chat, CASE WHEN o.locked=1 THEN 'Conversa protegida' ELSE c.peer END, CASE WHEN o.locked=1 THEN '' ELSE COALESCE((
	SELECT CASE WHEN EXISTS (
		SELECT 1 FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id
	) THEN 'Mensagem temporária' ELSE substr(t.body, 1, 140) END
	FROM texts t WHERE t.owner = c.owner AND t.chat = c.chat
	ORDER BY t.sent_at DESC, t.id DESC LIMIT 1
), '') END AS text, c.last_time, MAX(COALESCE(o.manual_unread, 0), (
	SELECT COUNT(*) FROM unread_messages u WHERE u.owner = c.owner AND u.chat = c.chat
)) AS unread, COALESCE(f.archived, 0), COALESCE(o.pinned, 0), COALESCE(o.muted, 0), COALESCE(o.locked, 0)
FROM chats c LEFT JOIN chat_flags f ON f.owner = c.owner AND f.chat = c.chat
LEFT JOIN chat_options o ON o.owner = c.owner AND o.chat = c.chat
WHERE c.owner = ? ORDER BY COALESCE(o.pinned, 0) DESC, c.last_time DESC, c.chat`, owner)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := []chatPreview{}
	for rows.Next() {
		var chat chatPreview
		if err := rows.Scan(&chat.Chat, &chat.Peer, &chat.Text, &chat.Time, &chat.Unread, &chat.Archived, &chat.Pinned, &chat.Muted, &chat.Locked); err != nil {
			return nil, err
		}
		result = append(result, chat)
	}
	return result, rows.Err()
}

func (store *historyStore) messages(ctx context.Context, owner, chat string, limit int) ([]chatMessage, bool, error) {
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil, false, err
	}
	rows, err := store.db.QueryContext(ctx, `
SELECT t.id, t.remote, t.body, t.sent_at, t.outgoing, t.kind, t.filename, COALESCE(s.sender, '') AS sender,
(SELECT COALESCE(MAX(e.expires_at),0) FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id)
FROM texts t LEFT JOIN message_senders s ON s.owner = t.owner AND s.chat = t.chat AND s.id = t.id
WHERE t.owner = ? AND t.chat = ? ORDER BY t.sent_at DESC, t.id DESC LIMIT ?`, owner, chat, limit+1)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	result, err := scanHistoryRows(rows, chat)
	if err != nil {
		return nil, false, err
	}
	more := len(result) > limit
	if more {
		result = result[:limit]
	}
	slices.Reverse(result)
	rows.Close()
	_ = store.addDelivery(ctx, owner, result)
	_ = store.decorateMessageActions(ctx, owner, result)
	return result, more, nil
}

func scanHistoryRows(rows *sql.Rows, chat string) ([]chatMessage, error) {
	result := []chatMessage{}
	for rows.Next() {
		message := chatMessage{Chat: chat}
		if err := rows.Scan(&message.ID, &message.Remote, &message.Text, &message.Time,
			&message.Outgoing, &message.Kind, &message.Filename, &message.Sender, &message.ExpiresAt); err != nil {
			return nil, err
		}
		result = append(result, message)
	}
	return result, rows.Err()
}

func (account *accountSession) importHistory(ctx context.Context, client *whatsmeow.Client, history *events.HistorySync) {
	for _, conversation := range history.Data.GetConversations() {
		if ctx.Err() != nil {
			return
		}
		remote, err := types.ParseJID(conversation.GetID())
		if err != nil || !isSupportedChat(remote) {
			continue
		}
		chat := canonicalChat(ctx, client, remote)
		if stamp := conversation.GetEphemeralSettingTimestamp(); stamp > 0 {
			account.saveChatExpiry(ctx, client, chat, conversation.GetEphemeralExpiration(), stamp)
		}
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
	if err != nil || !isSupportedChat(jid) {
		return C.CString("Não foi possível identificar a mensagem de referência.")
	}
	info := types.MessageInfo{MessageSource: types.MessageSource{Chat: jid, IsFromMe: anchor.Outgoing},
		ID: anchor.ID, Timestamp: time.Unix(anchor.Time, 0)}
	if _, err = client.SendPeerMessage(ctx, client.BuildHistorySyncRequest(&info, 50)); err != nil {
		return C.CString("O pedido de histórico não foi confirmado.")
	}
	return nil
}
