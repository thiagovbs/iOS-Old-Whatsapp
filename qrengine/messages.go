//go:build ipod_link

package main

import "C"

import (
	"context"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

type chatMessage struct {
	ExpiresAt int64           `json:"-"`
	ID        types.MessageID `json:"id"`
	Remote    string          `json:"-"`
	Chat      string          `json:"chat"`
	Peer      string          `json:"peer"`
	Text      string          `json:"text"`
	Time      int64           `json:"time"`
	Outgoing  bool            `json:"outgoing"`
	Kind      string          `json:"kind,omitempty"`
	Filename  string          `json:"filename,omitempty"`
	Media     []byte          `json:"-"`
	Sender    string          `json:"sender,omitempty"`
	Unread    bool            `json:"-"`
	Delivery  int             `json:"delivery,omitempty"`
	SenderJID string          `json:"-"`
	Starred   bool            `json:"starred,omitempty"`
	Pinned    bool            `json:"pinned,omitempty"`
	Reaction  string          `json:"reaction,omitempty"`
	Revoked   bool            `json:"revoked,omitempty"`
	Quoted    string          `json:"quoted,omitempty"`
	QuoteID   string          `json:"-"`
	Edited    bool            `json:"edited,omitempty"`
}

func recipientNumber(input string) string {
	input = strings.TrimPrefix(strings.TrimSpace(input), "+")
	var digits strings.Builder
	for _, r := range input {
		switch {
		case r >= '0' && r <= '9':
			digits.WriteRune(r)
		case r == ' ' || r == '(' || r == ')' || r == '-':
		default:
			return ""
		}
	}
	number := digits.String()
	if len(number) < 7 || len(number) > 15 || number[0] == '0' {
		return ""
	}
	return number
}

func (account *accountSession) saveMessages(client *whatsmeow.Client, previews []chatPreview, messages []chatMessage) {
	account.Lock()
	if account.client != client || account.history == nil || account.owner == "" {
		account.Unlock()
		return
	}
	store, owner, ctx, path := account.history, account.owner, account.context, account.path
	account.Unlock()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	latest, err := store.save(ctx, owner, previews, messages)
	if err != nil {
		account.Lock()
		if account.client == client {
			account.status.HistoryError = true
		}
		account.Unlock()
	} else if latest != nil {
		var muted bool
		if err := store.db.QueryRowContext(ctx, "SELECT COALESCE((SELECT muted OR locked FROM chat_options WHERE owner = ? AND chat = ?), 0)", owner, latest.Chat).Scan(&muted); err != nil || muted {
			return
		}
		if latest.Sender != "" {
			_ = store.db.QueryRowContext(ctx, "SELECT peer FROM chats WHERE owner = ? AND chat = ?", owner, latest.Chat).
				Scan(&latest.Peer)
		}
		account.Lock()
		if account.client == client && account.owner == owner {
			publishLinkNotice(path, *latest)
		}
		account.Unlock()
	}
}

func isSupportedChat(jid types.JID) bool {
	return jid.User != "" && (jid.Server == types.DefaultUserServer ||
		jid.Server == types.HiddenUserServer || jid.Server == types.GroupServer)
}

func canonicalChat(ctx context.Context, client *whatsmeow.Client, jid types.JID) types.JID {
	jid = jid.ToNonAD()
	if jid.Server == types.HiddenUserServer && client.Store.LIDs != nil {
		if number, err := client.Store.LIDs.GetPNForLID(ctx, jid); err == nil && number.Server == types.DefaultUserServer {
			return number.ToNonAD()
		}
	}
	return jid
}

func chatLabel(chat types.JID, name string) string {
	if name != "" {
		return name
	}
	if chat.Server == types.DefaultUserServer {
		return "+" + chat.User
	}
	if chat.Server == types.GroupServer {
		return "Grupo"
	}
	return "Contato"
}

func convertMessage(ctx context.Context, client *whatsmeow.Client, event *events.Message) (chatMessage, bool) {
	source := event.Info.MessageSource
	if event.Message == nil || event.IsViewOnce || event.IsEdit || hasViewOnceAttachment(event.Message) ||
		!isSupportedChat(source.Chat) || event.Info.ID == "" || event.Info.Timestamp.Unix() <= 0 {
		return chatMessage{}, false
	}
	text := event.Message.GetConversation()
	if text == "" {
		text = event.Message.GetExtendedTextMessage().GetText()
	}
	chat := canonicalChat(ctx, client, source.Chat)
	peer := event.Info.PushName
	alt := source.SenderAlt
	if source.IsFromMe {
		alt = source.RecipientAlt
		peer = ""
	}
	sender := ""
	if chat.Server == types.GroupServer {
		if !source.IsFromMe {
			sender = chatLabel(canonicalChat(ctx, client, source.Sender), peer)
			if sender == "Contato" {
				sender = "Participante"
			}
		}
		peer = ""
	} else if alt.Server == types.DefaultUserServer {
		chat = alt.ToNonAD()
	}
	result := chatMessage{ID: event.Info.ID, Remote: source.Chat.ToNonAD().String(), Chat: chat.String(),
		Peer: chatLabel(chat, peer), Text: text, Time: event.Info.Timestamp.Unix(), Outgoing: source.IsFromMe, Sender: sender,
		SenderJID: source.Sender.ToNonAD().String(),
		QuoteID:   event.Message.GetExtendedTextMessage().GetContextInfo().GetStanzaID()}
	expiration := messageExpiration(event.Message)
	if event.IsEphemeral || expiration != 0 {
		if expiration == 0 || text == "" {
			return chatMessage{}, false
		}
		result.ExpiresAt = result.Time + int64(expiration)
		if result.ExpiresAt <= time.Now().Unix() {
			return chatMessage{}, false
		}
	}
	if result.Text == "" {
		ok := describeAttachment(&result, event.Message)
		return result, ok
	}
	return result, true
}

//export NormalizeLinkRecipient
func NormalizeLinkRecipient(recipient *C.char) *C.char {
	number := recipientNumber(C.GoString(recipient))
	if number == "" {
		return nil
	}
	return C.CString(types.NewJID(number, types.DefaultUserServer).String())
}

//export SendLinkText
func SendLinkText(path, recipient, body *C.char) *C.char {
	jid, err := types.ParseJID(C.GoString(recipient))
	if err != nil || !isSupportedChat(jid) || jid.Device != 0 {
		return C.CString("Destinatário inválido.")
	}
	text := strings.TrimSpace(C.GoString(body))
	if text == "" || len(text) > 4096 {
		return C.CString("Digite uma mensagem de texto curta.")
	}
	value, ok := accounts.Load(C.GoString(path))
	if !ok {
		return C.CString("Aguarde a conexão com o WhatsApp.")
	}
	account := value.(*accountSession)
	account.Lock()
	client := account.client
	ctx := account.context
	store, owner := account.history, account.owner
	account.Unlock()
	if client == nil || !client.IsLoggedIn() || store == nil || owner == "" {
		return C.CString("Aguarde a conexão com o WhatsApp.")
	}

	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	chat := canonicalChat(ctx, client, jid)
	seconds, changedAt, err := store.chatExpiry(ctx, owner, chat.String())
	if err != nil {
		return C.CString("Não foi possível consultar o prazo desta conversa.")
	}
	response, err := client.SendMessage(ctx, jid, timedText(text, seconds, changedAt))
	if err != nil {
		return C.CString("Envio não confirmado. Confira no celular antes de tentar novamente.")
	}
	remote := response.Chat
	if !isSupportedChat(remote) {
		remote = jid
	}
	var expiresAt int64
	if seconds != 0 {
		expiresAt = response.Timestamp.Unix() + int64(seconds)
	}
	account.saveMessages(client, nil, []chatMessage{{ID: response.ID, Remote: remote.ToNonAD().String(),
		Chat: chat.String(), Peer: chatLabel(chat, ""), Text: text, Time: response.Timestamp.Unix(), Outgoing: true, ExpiresAt: expiresAt}})
	return nil
}
