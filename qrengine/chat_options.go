//go:build ipod_link

package main

import "C"

import (
	"context"
	"time"
)

const chatOptionsSchema = `
CREATE TABLE IF NOT EXISTS chat_options (
	owner TEXT NOT NULL, chat TEXT NOT NULL,
	pinned INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0,
	manual_unread INTEGER NOT NULL DEFAULT 0, locked INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY(owner, chat)
);`

//export ApplyLinkChatOption
func ApplyLinkChatOption(path, chat, action *C.char) *C.char {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("Histórico indisponível.")
	}
	column, value := "", 1
	switch C.GoString(action) {
	case "pin":
		column = "pinned"
	case "unpin":
		column, value = "pinned", 0
	case "mute":
		column = "muted"
	case "unmute":
		column, value = "muted", 0
	case "unread":
		column = "manual_unread"
	case "lock":
		column = "locked"
	case "unlock":
		column, value = "locked", 0
	default:
		return C.CString("Ação desconhecida.")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, err := store.db.ExecContext(ctx, "INSERT INTO chat_options(owner,chat,"+column+") "+
		"SELECT owner,chat,? FROM chats WHERE owner=? AND chat=? "+
		"ON CONFLICT(owner,chat) DO UPDATE SET "+column+"=excluded."+column,
		value, owner, C.GoString(chat))
	if err != nil {
		return C.CString("Não foi possível atualizar a conversa.")
	}
	return nil
}

//export ReadLinkChatLock
func ReadLinkChatLock(path, chat *C.char) C.int {
	store, owner, _ := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return -1
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	var locked int
	err := store.db.QueryRowContext(ctx, "SELECT COALESCE((SELECT locked FROM chat_options WHERE owner=? AND chat=?),0)",
		owner, C.GoString(chat)).Scan(&locked)
	if err != nil {
		return -1
	}
	return C.int(locked)
}
