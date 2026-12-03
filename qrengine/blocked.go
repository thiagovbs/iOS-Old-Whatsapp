//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"time"

	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

//export ReadLinkBlockedContacts
func ReadLinkBlockedContacts(path *C.char) *C.char {
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return nil
	}
	account.Lock()
	client, session := account.client, account.context
	account.Unlock()
	if client == nil || session == nil || !client.IsLoggedIn() {
		return nil
	}
	ctx, cancel := context.WithTimeout(session, 10*time.Second)
	defer cancel()
	blocked, err := client.GetBlocklist(ctx, "")
	if err != nil || blocked == nil {
		return nil
	}
	type contact struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	}
	list := make([]contact, 0, len(blocked.Items))
	for _, item := range blocked.Items {
		if !item.Active {
			continue
		}
		jid := item.PN
		if jid.IsEmpty() {
			jid = item.LID
		}
		if jid.IsEmpty() {
			continue
		}
		name := chatLabel(jid, "")
		_ = store.db.QueryRowContext(ctx, `SELECT c.peer FROM chats c
LEFT JOIN chat_options o ON o.owner=c.owner AND o.chat=c.chat
WHERE c.owner=? AND c.chat=? AND COALESCE(o.locked,0)=0`, owner, jid.String()).Scan(&name)
		list = append(list, contact{jid.String(), name})
	}
	data, _ := json.Marshal(list)
	return C.CString(string(data))
}

//export SetLinkContactBlocked
func SetLinkContactBlocked(path, chat *C.char, blocked C.int) *C.char {
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("Conta indisponível.")
	}
	jid, err := types.ParseJID(C.GoString(chat))
	if err != nil || jid.User == "" || (jid.Server != types.DefaultUserServer && jid.Server != types.HiddenUserServer) {
		return C.CString("Selecione um contato individual.")
	}
	account.Lock()
	client, session := account.client, account.context
	account.Unlock()
	if client == nil || session == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta para gerenciar contatos bloqueados.")
	}
	action := events.BlocklistChangeActionUnblock
	if blocked != 0 {
		action = events.BlocklistChangeActionBlock
	}
	ctx, cancel := context.WithTimeout(session, 10*time.Second)
	defer cancel()
	if _, err := client.UpdateBlocklist(ctx, jid.ToNonAD(), action, ""); err != nil {
		return C.CString("O WhatsApp não confirmou a alteração.")
	}
	return nil
}
