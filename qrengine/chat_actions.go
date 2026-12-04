//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func (store *historyStore) applyChatAction(ctx context.Context, owner string, chats []string, action string, now int64) error {
	if action != "archive" && action != "restore" && action != "delete" {
		return errors.New("invalid chat action")
	}
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, chat := range chats {
		if action != "delete" {
			_, err = tx.ExecContext(ctx, `
INSERT INTO chat_flags(owner, chat, archived)
SELECT owner, chat, ? FROM chats WHERE owner = ? AND chat = ?
ON CONFLICT(owner, chat) DO UPDATE SET archived = excluded.archived`, action == "archive", owner, chat)
			if err != nil {
				return err
			}
			continue
		}
		_, err = tx.ExecContext(ctx, `
INSERT INTO chat_flags(owner, chat, archived, deleted_before)
SELECT owner, chat, 0, MAX(last_time, ?) FROM chats WHERE owner = ? AND chat = ?
ON CONFLICT(owner, chat) DO UPDATE SET
	archived = 0, deleted_before = MAX(chat_flags.deleted_before, excluded.deleted_before)`, now, owner, chat)
		if err != nil {
			return err
		}
		for _, table := range []string{"unread_messages", "message_senders", "message_search", "chat_options", "message_actions", "message_receipts", "message_expiry", "synced_stars", "synced_message_pins", "texts", "chats"} {
			if _, err = tx.ExecContext(ctx, "DELETE FROM "+table+" WHERE owner = ? AND chat = ?", owner, chat); err != nil {
				return err
			}
		}
	}
	return tx.Commit()
}

//export ApplyLinkChatAction
func ApplyLinkChatAction(path, action, selection *C.char) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("A conta selecionada ainda não está disponível.")
	}
	var chats []string
	if err := json.Unmarshal([]byte(C.GoString(selection)), &chats); err != nil || len(chats) == 0 {
		return C.CString("Selecione pelo menos uma conversa.")
	}
	for _, chat := range chats {
		jid, err := types.ParseJID(chat)
		if err != nil || !isSupportedChat(jid) || jid.Device != 0 {
			return C.CString("Uma das conversas selecionadas não é válida.")
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := store.applyChatAction(ctx, owner, chats, C.GoString(action), time.Now().Unix()); err != nil {
		return C.CString("Não foi possível atualizar as conversas selecionadas.")
	}
	return nil
}
