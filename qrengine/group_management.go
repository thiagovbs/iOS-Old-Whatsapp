//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

type groupMember struct {
	JID   string `json:"jid"`
	Name  string `json:"name"`
	Admin bool   `json:"admin"`
	Self  bool   `json:"self"`
}

type groupReceipt struct {
	JID   string `json:"jid"`
	Name  string `json:"name"`
	Level int    `json:"level"`
}

type groupResult struct {
	Error        string         `json:"error,omitempty"`
	Warning      string         `json:"warning,omitempty"`
	Chat         string         `json:"chat,omitempty"`
	Name         string         `json:"name,omitempty"`
	Link         string         `json:"link,omitempty"`
	Participants []groupMember  `json:"participants,omitempty"`
	Receipts     []groupReceipt `json:"receipts,omitempty"`
}

func (result groupResult) bridge() *C.char {
	data, _ := json.Marshal(result)
	return C.CString(string(data))
}

func groupError(message string) *C.char {
	return (groupResult{Error: message}).bridge()
}

func groupSessionContext(account *accountSession) (*whatsmeow.Client, context.Context) {
	if account == nil {
		return nil, nil
	}
	account.Lock()
	defer account.Unlock()
	return account.client, account.context
}

func parseGroupJID(raw string) (types.JID, bool) {
	jid, err := types.ParseJID(raw)
	return jid, err == nil && jid.User != "" && jid.Server == types.GroupServer && jid.String() == raw && jid.ToNonAD() == jid
}

func parseGroupMemberJID(raw string) (types.JID, bool) {
	jid, err := types.ParseJID(raw)
	return jid, err == nil && jid.User != "" && jid.String() == raw && jid.ToNonAD() == jid &&
		(jid.Server == types.DefaultUserServer || jid.Server == types.HiddenUserServer)
}

func groupMemberName(ctx context.Context, client *whatsmeow.Client, store *historyStore, owner, chat string, jid types.JID, fallback string) string {
	lookup := jid
	if client != nil {
		lookup = canonicalChat(ctx, client, jid)
		if client.Store.Contacts != nil {
			for _, target := range []types.JID{lookup, jid} {
				contact, err := client.Store.Contacts.GetContact(ctx, target)
				if err == nil {
					for _, name := range []string{contact.FullName, contact.FirstName, contact.PushName, contact.BusinessName} {
						if name != "" {
							return name
						}
					}
				}
				if lookup == jid {
					break
				}
			}
		}
	}
	if fallback != "" {
		return fallback
	}
	name := ""
	_ = store.db.QueryRowContext(ctx, `
SELECT s.sender FROM message_actions a
JOIN message_senders s ON s.owner=a.owner AND s.chat=a.chat AND s.id=a.id
JOIN texts t ON t.owner=a.owner AND t.chat=a.chat AND t.id=a.id
WHERE a.owner=? AND a.chat=? AND a.sender IN (?,?) AND s.sender <> ''
ORDER BY t.sent_at DESC LIMIT 1`, owner, chat, lookup.String(), jid.String()).Scan(&name)
	if name != "" {
		return name
	}
	if lookup.Server == types.DefaultUserServer {
		return chatLabel(lookup, "")
	}
	return "Participante " + lookup.User
}

//export CreateLinkGroup
func CreateLinkGroup(path, rawName, rawMembers *C.char) *C.char {
	store, owner, account := historyAccount(C.GoString(path))
	client, session := groupSessionContext(account)
	if store == nil || owner == "" || client == nil || session == nil || !client.IsLoggedIn() {
		return groupError("Conecte a conta para criar um grupo.")
	}
	name := strings.TrimSpace(C.GoString(rawName))
	if name == "" || utf8.RuneCountInString(name) > 25 {
		return groupError("Informe um nome de grupo com até 25 caracteres.")
	}
	var raw []string
	if err := json.Unmarshal([]byte(C.GoString(rawMembers)), &raw); err != nil {
		return groupError("Selecione os contatos que vão participar do grupo.")
	}
	ctx, cancel := context.WithTimeout(session, 20*time.Second)
	defer cancel()
	members := make([]types.JID, 0, len(raw))
	seen := make(map[types.JID]bool, len(raw))
	for _, value := range raw {
		jid, ok := parseGroupMemberJID(value)
		if !ok {
			return groupError("Um dos contatos selecionados não é válido.")
		}
		canonical := canonicalChat(ctx, client, jid)
		if seen[canonical] || isOwnParticipant(client, jid) || isOwnParticipant(client, canonical) {
			continue
		}
		seen[canonical] = true
		members = append(members, canonical)
	}
	if len(members) == 0 {
		return groupError("Selecione pelo menos um contato para criar o grupo.")
	}
	info, err := client.CreateGroup(ctx, whatsmeow.ReqCreateGroup{Name: name, Participants: members})
	if err != nil || info == nil || info.JID.Server != types.GroupServer || info.JID.User == "" {
		return groupError("Não foi possível criar o grupo.")
	}
	if info.Name != "" {
		name = info.Name
	}
	account.saveGroupName(client, info.JID, name)
	result := groupResult{Chat: info.JID.String(), Name: name}
	for _, member := range info.Participants {
		if member.Error != 0 {
			result.Warning = "O grupo foi criado. Alguns contatos precisam receber um convite."
			break
		}
	}
	return result.bridge()
}

//export ReadLinkGroupParticipants
func ReadLinkGroupParticipants(path, chat *C.char) *C.char {
	jid, ok := parseGroupJID(C.GoString(chat))
	if !ok {
		return groupError("Selecione uma conversa de grupo.")
	}
	store, owner, account := historyAccount(C.GoString(path))
	client, session := groupSessionContext(account)
	if store == nil || owner == "" || client == nil || session == nil || !client.IsLoggedIn() {
		return groupError("Conecte a conta para consultar os participantes.")
	}
	ctx, cancel := context.WithTimeout(session, 15*time.Second)
	defer cancel()
	info, err := client.GetGroupInfo(ctx, jid)
	if err != nil || info == nil {
		return groupError("Não foi possível consultar os participantes.")
	}
	members := make([]groupMember, 0, len(info.Participants))
	for _, member := range info.Participants {
		memberJID := member.JID.ToNonAD()
		if _, valid := parseGroupMemberJID(memberJID.String()); !valid {
			continue
		}
		self := isOwnParticipant(client, memberJID) || isOwnParticipant(client, member.PhoneNumber) || isOwnParticipant(client, member.LID)
		name := "Você"
		if !self {
			name = groupMemberName(ctx, client, store, owner, jid.String(), memberJID, member.DisplayName)
		}
		members = append(members, groupMember{JID: memberJID.String(), Name: name, Admin: member.IsAdmin || member.IsSuperAdmin, Self: self})
	}
	sort.Slice(members, func(i, j int) bool {
		if members[i].Name == members[j].Name {
			return members[i].JID < members[j].JID
		}
		return strings.ToLower(members[i].Name) < strings.ToLower(members[j].Name)
	})
	return (groupResult{Chat: jid.String(), Name: info.Name, Participants: members}).bridge()
}

//export ReadLinkGroupInvite
func ReadLinkGroupInvite(path, chat *C.char) *C.char {
	jid, ok := parseGroupJID(C.GoString(chat))
	if !ok {
		return groupError("Selecione uma conversa de grupo.")
	}
	_, _, account := historyAccount(C.GoString(path))
	client, session := groupSessionContext(account)
	if client == nil || session == nil || !client.IsLoggedIn() {
		return groupError("Conecte a conta para obter o link de convite.")
	}
	ctx, cancel := context.WithTimeout(session, 15*time.Second)
	defer cancel()
	link, err := client.GetGroupInviteLink(ctx, jid, false)
	if err != nil || link == "" {
		return groupError("Não foi possível obter o link de convite. Confira suas permissões no grupo.")
	}
	return (groupResult{Link: link}).bridge()
}

//export UpdateLinkGroupParticipant
func UpdateLinkGroupParticipant(path, chat, participant, rawAction *C.char) *C.char {
	jid, validChat := parseGroupJID(C.GoString(chat))
	member, validMember := parseGroupMemberJID(C.GoString(participant))
	if !validChat || !validMember {
		return groupError("Selecione um grupo e um contato válidos.")
	}
	action := C.GoString(rawAction)
	switch action {
	case "add", "remove", "promote", "demote":
	default:
		return groupError("Ação desconhecida.")
	}
	_, _, account := historyAccount(C.GoString(path))
	client, session := groupSessionContext(account)
	if client == nil || session == nil || !client.IsLoggedIn() {
		return groupError("Conecte a conta para gerenciar participantes.")
	}
	ctx, cancel := context.WithTimeout(session, 15*time.Second)
	defer cancel()
	canonical := canonicalChat(ctx, client, member)
	if isOwnParticipant(client, member) || isOwnParticipant(client, canonical) {
		return groupError("Selecione outro participante do grupo.")
	}
	if action == "add" {
		member = canonical
	}
	changes, err := client.UpdateGroupParticipants(ctx, jid, []types.JID{member}, whatsmeow.ParticipantChange(action))
	if err != nil || len(changes) == 0 {
		return groupError("Não foi possível alterar esse participante. Confira suas permissões no grupo.")
	}
	for _, change := range changes {
		if change.AddRequest != nil {
			return groupError("Esse contato precisa aceitar um convite para entrar. Compartilhe o link do grupo.")
		}
		if change.Error != 0 {
			return groupError("O WhatsApp recusou a alteração desse participante.")
		}
	}
	return (groupResult{Chat: jid.String()}).bridge()
}

func (store *historyStore) groupMessageReceipts(ctx context.Context, owner, chat, id string) ([]groupReceipt, error) {
	rows, err := store.db.QueryContext(ctx, `
SELECT r.participant, MAX(r.level) FROM texts t
JOIN message_receipts r ON r.owner=t.owner AND r.chat IN (t.chat,t.remote) AND r.id=t.id
WHERE t.owner=? AND t.chat=? AND t.id=? AND t.outgoing=1 AND r.level IN (?,?)
GROUP BY r.participant ORDER BY MAX(r.level) DESC, r.participant`, owner, chat, id, deliveryGroupDelivered, deliveryGroupRead)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	receipts := make([]groupReceipt, 0)
	for rows.Next() {
		var receipt groupReceipt
		if err := rows.Scan(&receipt.JID, &receipt.Level); err != nil {
			return nil, err
		}
		receipts = append(receipts, receipt)
	}
	return receipts, rows.Err()
}

//export ReadLinkGroupReceipts
func ReadLinkGroupReceipts(path, chat, messageID *C.char) *C.char {
	jid, valid := parseGroupJID(C.GoString(chat))
	id := C.GoString(messageID)
	if !valid || id == "" {
		return groupError("Selecione uma mensagem do grupo.")
	}
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return groupError("Histórico indisponível.")
	}
	client, _ := groupSessionContext(account)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	receipts, err := store.groupMessageReceipts(ctx, owner, jid.String(), id)
	if err != nil {
		return groupError("Não foi possível consultar as confirmações da mensagem.")
	}
	seen := make(map[types.JID]bool, len(receipts))
	result := groupResult{Receipts: make([]groupReceipt, 0, len(receipts))}
	for _, receipt := range receipts {
		participant, ok := parseGroupMemberJID(receipt.JID)
		if !ok {
			continue
		}
		if client != nil {
			participant = canonicalChat(ctx, client, participant)
		}
		if seen[participant] {
			continue
		}
		seen[participant] = true
		receipt.JID = participant.String()
		receipt.Name = groupMemberName(ctx, client, store, owner, jid.String(), participant, "")
		result.Receipts = append(result.Receipts, receipt)
	}
	return result.bridge()
}
