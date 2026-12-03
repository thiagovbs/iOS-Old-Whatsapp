//go:build ipod_link

package main

import "C"

import (
	"context"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

type chatMessage struct {
	ID       types.MessageID `json:"-"`
	Chat     string          `json:"chat"`
	Peer     string          `json:"peer"`
	Text     string          `json:"text"`
	Time     int64           `json:"time"`
	Outgoing bool            `json:"outgoing"`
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

func (account *accountSession) recordText(client *whatsmeow.Client, message chatMessage) {
	account.Lock()
	defer account.Unlock()
	if account.client != client {
		return
	}
	messages := account.status.Messages
	for _, prior := range messages {
		if message.ID != "" && prior.ID == message.ID && prior.Chat == message.Chat && prior.Outgoing == message.Outgoing {
			return
		}
	}
	const limit = 30
	if len(messages) == limit {
		copy(messages, messages[1:])
		messages = messages[:limit-1]
	}
	account.status.Messages = append(messages, message)
}

func (account *accountSession) recordIncomingText(ctx context.Context, client *whatsmeow.Client, event *events.Message) {
	source := event.Info.MessageSource
	if source.IsFromMe || source.IsGroup || event.SourceWebMsg != nil || event.IsViewOnce || event.IsEdit {
		return
	}
	if source.Chat.Server != types.DefaultUserServer && source.Chat.Server != types.HiddenUserServer {
		return
	}
	text := event.Message.GetConversation()
	if text == "" {
		text = event.Message.GetExtendedTextMessage().GetText()
	}
	if text == "" {
		return
	}
	chat := source.Chat.ToNonAD()
	if source.SenderAlt.Server == types.DefaultUserServer {
		chat = source.SenderAlt.ToNonAD()
	} else if chat.Server == types.HiddenUserServer && client.Store.LIDs != nil {
		if number, err := client.Store.LIDs.GetPNForLID(ctx, chat); err == nil && number.Server == types.DefaultUserServer {
			chat = number.ToNonAD()
		}
	}
	peer := event.Info.PushName
	if chat.Server == types.DefaultUserServer {
		peer = "+" + chat.User
	} else if peer == "" {
		peer = "Contato"
	}
	account.recordText(client, chatMessage{ID: event.Info.ID, Chat: chat.String(), Peer: peer, Text: text, Time: event.Info.Timestamp.Unix()})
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
	if err != nil || jid.User == "" || jid.Device != 0 ||
		(jid.Server != types.DefaultUserServer && jid.Server != types.HiddenUserServer) {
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
	account.Unlock()
	if client == nil || !client.IsLoggedIn() {
		return C.CString("Aguarde a conexão com o WhatsApp.")
	}

	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	response, err := client.SendMessage(ctx, jid, &waE2E.Message{Conversation: proto.String(text)})
	if err != nil {
		return C.CString("Envio não confirmado. Confira no celular antes de tentar novamente.")
	}
	peer := "Contato"
	if jid.Server == types.DefaultUserServer {
		peer = "+" + jid.User
	}
	account.recordText(client, chatMessage{ID: response.ID, Chat: jid.String(), Peer: peer, Text: text, Time: response.Timestamp.Unix(), Outgoing: true})
	return nil
}
