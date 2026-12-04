//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"strings"
	"time"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

func searchableText(text string) string {
	return strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Mn, r) {
			return -1
		}
		return r
	}, norm.NFD.String(strings.ToLower(text)))
}

const insertSearchText = `
INSERT INTO message_search(owner, chat, id, body) VALUES(?,?,?,?)
ON CONFLICT(owner, chat, id) DO NOTHING`

func (store *historyStore) indexExisting(ctx context.Context, owner string) error {
	for {
		rows, err := store.db.QueryContext(ctx, `
SELECT t.chat, t.id, t.body FROM texts t
WHERE t.owner = ? AND NOT EXISTS (
	SELECT 1 FROM message_search s WHERE s.owner=t.owner AND s.chat=t.chat AND s.id=t.id
) LIMIT 250`, owner)
		if err != nil {
			return err
		}
		var batch []chatMessage
		for rows.Next() {
			var message chatMessage
			if err := rows.Scan(&message.Chat, &message.ID, &message.Text); err != nil {
				rows.Close()
				return err
			}
			batch = append(batch, message)
		}
		err = rows.Err()
		rows.Close()
		if err != nil || len(batch) == 0 {
			return err
		}
		if err := store.indexBatch(ctx, owner, batch); err != nil {
			return err
		}
	}
}

func (store *historyStore) indexBatch(ctx context.Context, owner string, messages []chatMessage) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	insert, err := tx.PrepareContext(ctx, insertSearchText)
	if err != nil {
		return err
	}
	defer insert.Close()
	for _, message := range messages {
		if _, err := insert.ExecContext(ctx, owner, message.Chat, message.ID, searchableText(message.Text)); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (store *historyStore) search(ctx context.Context, owner, chat, query string) ([]chatMessage, error) {
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil, err
	}
	terms := strings.Fields(searchableText(query))
	result := []chatMessage{}
	if len(terms) == 0 || len(terms) > 12 || len(query) > 256 {
		return result, nil
	}
	statement := `
SELECT t.chat, t.id, c.peer, t.body, t.sent_at, t.outgoing
FROM message_search s
JOIN texts t ON t.owner=s.owner AND t.chat=s.chat AND t.id=s.id
JOIN chats c ON c.owner=s.owner AND c.chat=s.chat
WHERE s.owner = ? AND NOT EXISTS (
	SELECT 1 FROM message_expiry e WHERE e.owner=s.owner AND e.chat=s.chat AND e.id=s.id
)`
	args := []any{owner}
	if chat != "" {
		statement += " AND s.chat = ?"
		args = append(args, chat)
	} else {
		statement += " AND NOT EXISTS (SELECT 1 FROM chat_options o WHERE o.owner=s.owner AND o.chat=s.chat AND o.locked=1)"
	}
	for _, term := range terms {
		statement += " AND instr(s.body, ?) > 0"
		args = append(args, term)
	}
	rows, err := store.db.QueryContext(ctx, statement+" ORDER BY t.sent_at DESC, t.id DESC LIMIT 60", args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var message chatMessage
		if err := rows.Scan(&message.Chat, &message.ID, &message.Peer, &message.Text, &message.Time, &message.Outgoing); err != nil {
			return nil, err
		}
		result = append(result, message)
	}
	return result, rows.Err()
}

//export SearchLinkMessages
func SearchLinkMessages(path, chat, query *C.char) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	matches, err := store.search(ctx, owner, C.GoString(chat), C.GoString(query))
	if err != nil {
		return nil
	}
	data, _ := json.Marshal(matches)
	return C.CString(string(data))
}

func (store *historyStore) around(ctx context.Context, owner, chat, id string) ([]chatMessage, error) {
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil, err
	}
	rows, err := store.db.QueryContext(ctx, `
WITH anchor AS (
	SELECT sent_at, id FROM texts WHERE owner = ? AND chat = ? AND id = ?
), before AS (
	SELECT t.* FROM texts t, anchor a WHERE t.owner = ? AND t.chat = ?
	AND (t.sent_at, t.id) <= (a.sent_at, a.id) ORDER BY t.sent_at DESC, t.id DESC LIMIT 30
), after AS (
	SELECT t.* FROM texts t, anchor a WHERE t.owner = ? AND t.chat = ?
	AND (t.sent_at, t.id) > (a.sent_at, a.id) ORDER BY t.sent_at, t.id LIMIT 30
)
SELECT t.id, t.remote, t.body, t.sent_at, t.outgoing, t.kind, t.filename, COALESCE(s.sender, '') AS sender,
(SELECT COALESCE(MAX(e.expires_at),0) FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id)
FROM (SELECT * FROM before UNION ALL SELECT * FROM after) t
LEFT JOIN message_senders s ON s.owner = t.owner AND s.chat = t.chat AND s.id = t.id
ORDER BY t.sent_at, t.id`, owner, chat, id, owner, chat, owner, chat)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result, err := scanHistoryRows(rows, chat)
	if err != nil {
		return nil, err
	}
	rows.Close()
	_ = store.addDelivery(ctx, owner, result)
	_ = store.decorateMessageActions(ctx, owner, result)
	return result, nil
}

//export ReadLinkHistoryAround
func ReadLinkHistoryAround(path, chat, id *C.char) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	messages, err := store.around(ctx, owner, C.GoString(chat), C.GoString(id))
	if err != nil {
		return nil
	}
	data, _ := json.Marshal(messages)
	return C.CString(string(data))
}
