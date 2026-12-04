//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

//export ReadLinkGallery
func ReadLinkGallery(path, chat, category *C.char) *C.char {
	return conversationItems(path, chat, C.GoString(category))
}

//export ReadLinkMarkedMessages
func ReadLinkMarkedMessages(path, chat *C.char) *C.char {
	return conversationItems(path, chat, "marked")
}

func conversationItems(path, chat *C.char, category string) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := store.purgeExpired(ctx, owner); err != nil {
		return nil
	}
	var criteria, payload string
	payload = "NULL"
	switch category {
	case "media":
		criteria = `kind IN ('image','sticker','video','gif','audio','voice')`
		payload = "CASE WHEN length(media)<=65536 THEN media END"
	case "links":
		criteria = `(instr(lower(body),'http://')>0 OR instr(lower(body),'https://')>0)`
	case "documents":
		criteria = `kind='document'`
	case "marked":
		criteria = `NOT EXISTS(SELECT 1 FROM message_actions a WHERE a.owner=t.owner AND a.chat=t.chat AND a.id=t.id AND a.revoked=1)
AND (COALESCE((SELECT starred FROM synced_stars s WHERE s.owner=t.owner AND s.chat=t.chat AND s.id=t.id),
	(SELECT starred FROM message_actions a WHERE a.owner=t.owner AND a.chat=t.chat AND a.id=t.id),0)=1
OR COALESCE((SELECT until_at>strftime('%s','now')+0 FROM synced_message_pins p WHERE p.owner=t.owner AND p.chat=t.chat AND p.id=t.id),
	(SELECT pinned FROM message_actions a WHERE a.owner=t.owner AND a.chat=t.chat AND a.id=t.id),0)=1)`
	default:
		return nil
	}
	rows, err := store.db.QueryContext(ctx, `
SELECT id, body, sent_at, kind, filename, `+payload+`
FROM texts t WHERE owner=? AND chat=?
AND NOT EXISTS(SELECT 1 FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id)
AND `+criteria+` ORDER BY sent_at DESC, id DESC LIMIT 500`, owner, C.GoString(chat))
	if err != nil {
		return nil
	}
	defer rows.Close()
	type item struct {
		chatMessage
		Thumbnail []byte `json:"thumbnail,omitempty"`
	}
	items := []item{}
	for rows.Next() {
		var record item
		var media []byte
		record.Chat = C.GoString(chat)
		if err := rows.Scan(&record.ID, &record.Text, &record.Time, &record.Kind, &record.Filename, &media); err != nil {
			return nil
		}
		record.Thumbnail = galleryThumbnail(media)
		items = append(items, record)
	}
	if rows.Err() != nil {
		return nil
	}
	rows.Close()
	if category == "marked" {
		messages := make([]chatMessage, len(items))
		for i, record := range items {
			messages[i] = record.chatMessage
		}
		if err := store.decorateMessageActions(ctx, owner, messages); err != nil {
			return nil
		}
		for i, message := range messages {
			items[i].chatMessage = message
		}
	}
	data, err := json.Marshal(items)
	if err != nil {
		return nil
	}
	return C.CString(string(data))
}

func galleryThumbnail(media []byte) []byte {
	if len(media) == 0 {
		return nil
	}
	var message waE2E.Message
	if proto.Unmarshal(media, &message) != nil || hasViewOnceAttachment(&message) {
		return nil
	}
	thumb := message.GetImageMessage().GetJPEGThumbnail()
	if len(thumb) == 0 {
		thumb = message.GetVideoMessage().GetJPEGThumbnail()
	}
	if len(thumb) > 8192 {
		return nil
	}
	return thumb
}
