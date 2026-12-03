//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"time"
)

//export ReadLinkGallery
func ReadLinkGallery(path, chat *C.char) *C.char {
	return conversationItems(path, chat, false)
}

//export ReadLinkMarkedMessages
func ReadLinkMarkedMessages(path, chat *C.char) *C.char {
	return conversationItems(path, chat, true)
}

func conversationItems(path, chat *C.char, marked bool) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil
	}
	criteria := `(kind IN ('image','sticker','video','audio','gif','document') OR instr(lower(body),'http://')>0 OR instr(lower(body),'https://')>0)`
	if marked {
		criteria = `EXISTS(SELECT 1 FROM message_actions a WHERE a.owner=t.owner AND a.chat=t.chat AND a.id=t.id AND (a.starred=1 OR a.pinned=1))`
	}
	rows, err := store.db.QueryContext(ctx, `
SELECT id, remote, body, sent_at, outgoing, kind, filename, ''
FROM texts t WHERE owner=? AND chat=?
AND NOT EXISTS(SELECT 1 FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id)
AND `+criteria+` ORDER BY sent_at DESC, id DESC LIMIT 500`, owner, C.GoString(chat))
	if err != nil {
		return nil
	}
	defer rows.Close()
	messages, err := scanHistoryRows(rows, C.GoString(chat))
	if err != nil {
		return nil
	}
	rows.Close()
	if marked {
		if err := store.decorateMessageActions(ctx, owner, messages); err != nil {
			return nil
		}
	}
	data, err := json.Marshal(messages)
	if err != nil {
		return nil
	}
	return C.CString(string(data))
}
