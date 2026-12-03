//go:build ipod_link

package main

import (
	"testing"

	"go.mau.fi/whatsmeow"
)

func TestMessagesStayWithTheirAccount(t *testing.T) {
	firstClient := &whatsmeow.Client{}
	secondClient := &whatsmeow.Client{}
	first := &accountSession{client: firstClient}
	second := &accountSession{client: secondClient}
	first.recordText(firstClient, chatMessage{ID: "1", Chat: "same-chat", Text: "primeira"})
	second.recordText(secondClient, chatMessage{ID: "1", Chat: "same-chat", Text: "segunda"})
	first.recordText(secondClient, chatMessage{ID: "2", Chat: "same-chat", Text: "conta incorreta"})
	if len(first.status.Messages) != 1 || first.status.Messages[0].Text != "primeira" ||
		len(second.status.Messages) != 1 || second.status.Messages[0].Text != "segunda" {
		t.Fatal("account message lists mixed")
	}
	first.setStatus("logged_out", "")
	if len(first.status.Messages) != 0 || len(second.status.Messages) != 1 {
		t.Fatal("logging out must clear only the corresponding account")
	}
}
