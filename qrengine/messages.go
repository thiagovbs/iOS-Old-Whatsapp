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
	Peer     string          `json:"peer"`
	Text     string          `json:"text"`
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

func recordText(client *whatsmeow.Client, message chatMessage) {
	linkSession.Lock()
	defer linkSession.Unlock()
	if linkSession.client != client {
		return
	}
	messages := linkSession.status.Messages
	for _, prior := range messages {
		if message.ID != "" && prior.ID == message.ID && prior.Peer == message.Peer && prior.Outgoing == message.Outgoing {
			return
		}
	}
	const limit = 30
	if len(messages) == limit {
		copy(messages, messages[1:])
		messages = messages[:limit-1]
	}
	linkSession.status.Messages = append(messages, message)
}

func recordIncomingText(client *whatsmeow.Client, event *events.Message) {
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
	peer := event.Info.PushName
	if source.Sender.Server == types.DefaultUserServer {
		peer = "+" + source.Sender.User
	} else if peer == "" {
		peer = "Contato"
	}
	recordText(client, chatMessage{ID: event.Info.ID, Peer: peer, Text: text})
}

//export SendLinkText
func SendLinkText(recipient, body *C.char) *C.char {
	number := recipientNumber(C.GoString(recipient))
	if number == "" {
		return C.CString("Digite o número com código do país e DDD.")
	}
	text := strings.TrimSpace(C.GoString(body))
	if text == "" || len(text) > 4096 {
		return C.CString("Digite uma mensagem de texto curta.")
	}
	linkSession.Lock()
	client := linkSession.client
	ctx := linkSession.context
	linkSession.Unlock()
	if client == nil || !client.IsLoggedIn() {
		return C.CString("Aguarde a conexão com o WhatsApp.")
	}

	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	jid := types.NewJID(number, types.DefaultUserServer)
	response, err := client.SendMessage(ctx, jid, &waE2E.Message{Conversation: proto.String(text)})
	if err != nil {
		return C.CString("Envio não confirmado. Confira no celular antes de tentar novamente.")
	}
	recordText(client, chatMessage{ID: response.ID, Peer: "+" + number, Text: text, Outgoing: true})
	return nil
}
