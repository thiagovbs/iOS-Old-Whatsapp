//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"
)

func TestSearchMessageContextAndAccountIsolation(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	fixtures := []chatMessage{
		{ID: "early", Chat: "grupo@g.us", Peer: "Turma", Text: "Até amanhã", Time: 10},
		{ID: "hit", Chat: "grupo@g.us", Peer: "Turma", Text: "Reunião às quatro", Time: 20},
		{ID: "late", Chat: "grupo@g.us", Peer: "Turma", Text: "Confirmado", Time: 30},
		{ID: "other-chat", Chat: "other@s.whatsapp.net", Peer: "Outro", Text: "Outra reunião", Time: 40},
	}
	if _, err := store.save(ctx, "a", nil, fixtures); err != nil {
		t.Fatal(err)
	}
	if _, err := store.save(ctx, "b", nil, fixtures[1:2]); err != nil {
		t.Fatal(err)
	}
	if _, err := store.db.ExecContext(ctx, "DELETE FROM message_search WHERE owner=? AND id=?", "a", "hit"); err != nil {
		t.Fatal(err)
	}
	if err := store.indexExisting(ctx, "a"); err != nil {
		t.Fatal(err)
	}
	matches, err := store.search(ctx, "a", "", "REUNIAO")
	if err != nil || len(matches) != 2 {
		t.Fatalf("unexpected account search: %v, %v", matches, err)
	}
	matches, err = store.search(ctx, "a", "grupo@g.us", "reuniao QUATRO")
	if err != nil || len(matches) != 1 || matches[0].ID != "hit" {
		t.Fatalf("unexpected conversation search: %v, %v", matches, err)
	}
	window, err := store.around(ctx, "a", matches[0].Chat, matches[0].ID)
	if err != nil || len(window) != 3 || window[0].ID != "early" || window[2].ID != "late" {
		t.Fatalf("unexpected message context: %v, %v", window, err)
	}
}
