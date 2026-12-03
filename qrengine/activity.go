//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

func (account *accountSession) loadGroups(ctx context.Context, client *whatsmeow.Client) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	requestedAt := time.Now().Unix()
	groups, err := client.GetJoinedGroups(ctx)
	if err != nil {
		return
	}
	previews := make([]chatPreview, 0, len(groups))
	for _, group := range groups {
		if group == nil || group.JID.Server != types.GroupServer {
			continue
		}
		seconds := group.DisappearingTimer
		if !group.IsEphemeral {
			seconds = 0
		}
		account.saveChatExpiry(ctx, client, group.JID, seconds, requestedAt)
		if group.Name != "" {
			previews = append(previews, chatPreview{Chat: group.JID.String(), Peer: group.Name, Authoritative: true})
		}
	}
	if len(previews) > 0 {
		account.saveMessages(client, previews, nil)
	}
}

func (account *accountSession) saveGroupName(client *whatsmeow.Client, jid types.JID, name string) {
	if jid.Server == types.GroupServer && name != "" {
		account.saveMessages(client, []chatPreview{{Chat: jid.String(), Peer: name, Authoritative: true}}, nil)
	}
}

type linkNotice struct {
	Sequence uint64 `json:"sequence"`
	Path     string `json:"path"`
	Chat     string `json:"chat"`
	Peer     string `json:"peer"`
	Text     string `json:"text"`
}

var activity struct {
	sync.Mutex
	latest    linkNotice
	createdAt time.Time
}

func publishLinkNotice(path string, message chatMessage) {
	if delta := time.Since(time.Unix(message.Time, 0)); path == "" || delta > 2*time.Minute || delta < -2*time.Minute {
		return
	}
	body := message.Text
	if message.Sender != "" {
		body = message.Sender + ": " + body
	}
	text := []rune(strings.Join(strings.Fields(body), " "))
	if len(text) > 90 {
		text = append(text[:89], '…')
	}
	activity.Lock()
	activity.latest = linkNotice{activity.latest.Sequence + 1, path, message.Chat, message.Peer, string(text)}
	activity.createdAt = time.Now()
	activity.Unlock()
}

//export ReadLatestLinkNotice
func ReadLatestLinkNotice() *C.char {
	activity.Lock()
	notice, createdAt := activity.latest, activity.createdAt
	activity.Unlock()
	if notice.Sequence == 0 || time.Since(createdAt) > 10*time.Second {
		return nil
	}
	data, _ := json.Marshal(notice)
	return C.CString(string(data))
}

func (store *historyStore) markRead(ctx context.Context, owner, chat string, until int64) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, "DELETE FROM unread_messages WHERE owner = ? AND chat = ? AND sent_at <= ?", owner, chat, until); err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, "UPDATE chat_options SET manual_unread = 0 WHERE owner = ? AND chat = ? AND manual_unread = 1", owner, chat); err != nil {
		return err
	}
	return tx.Commit()
}

func (store *historyStore) unread(ctx context.Context, owner string) (int, error) {
	var count int
	if err := store.purgeExpired(ctx, owner); err != nil {
		return 0, err
	}
	err := store.db.QueryRowContext(ctx, `
SELECT (SELECT COUNT(*) FROM unread_messages WHERE owner = ?) +
       (SELECT COUNT(*) FROM chat_options o WHERE o.owner=? AND o.manual_unread=1 AND NOT EXISTS (
           SELECT 1 FROM unread_messages u WHERE u.owner=o.owner AND u.chat=o.chat
       ))`, owner, owner).Scan(&count)
	return count, err
}

//export MarkLinkChatRead
func MarkLinkChatRead(path, chat *C.char, until C.longlong) {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" || until <= 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = store.markRead(ctx, owner, C.GoString(chat), int64(until))
}

//export ReadLinkUnread
func ReadLinkUnread(path *C.char) C.int {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return 0
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	count, _ := store.unread(ctx, owner)
	return C.int(count)
}
