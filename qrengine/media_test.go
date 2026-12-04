//go:build ipod_link

package main

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func TestDescribeMedia(t *testing.T) {
	cases := []struct {
		kind, name, label string
		message           *waE2E.Message
	}{
		{"voice", "audio.ogg", "Mensagem de voz", &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
			Mimetype: proto.String("audio/ogg; codecs=opus"), PTT: proto.Bool(true),
		}}},
		{"video", "video.mp4", "Legenda", &waE2E.Message{VideoMessage: &waE2E.VideoMessage{Caption: proto.String(" Legenda ")}}},
		{"gif", "animacao.mp4", "GIF", &waE2E.Message{VideoMessage: &waE2E.VideoMessage{GifPlayback: proto.Bool(true)}}},
	}
	for _, test := range cases {
		t.Run(test.kind, func(t *testing.T) {
			var record chatMessage
			if !describeAttachment(&record, test.message) || record.Kind != test.kind || record.Filename != test.name || record.Text != test.label {
				t.Fatalf("unexpected attachment: %+v", record)
			}
			var decoded waE2E.Message
			if err := proto.Unmarshal(record.Media, &decoded); err != nil {
				t.Fatal(err)
			}
			if !proto.Equal(&decoded, test.message) {
				t.Fatalf("attachment reference changed: %v", &decoded)
			}
		})
	}
}

func TestConvertTemporaryAttachment(t *testing.T) {
	now := time.Now().Truncate(time.Second)
	event := &events.Message{
		IsEphemeral: true,
		Info: types.MessageInfo{ID: "attachment", Timestamp: now, MessageSource: types.MessageSource{
			Chat: types.NewJID("15551234567", types.DefaultUserServer),
		}},
		Message: &waE2E.Message{ImageMessage: &waE2E.ImageMessage{
			ContextInfo: &waE2E.ContextInfo{Expiration: proto.Uint32(86400)},
		}},
	}
	record, ok := convertMessage(context.Background(), nil, event)
	if !ok || record.Kind != "image" || len(record.Media) == 0 || record.ExpiresAt != now.Unix()+86400 {
		t.Fatalf("temporary attachment = %+v, accepted = %t", record, ok)
	}
	event.Info.Timestamp = now.Add(-48 * time.Hour)
	if _, ok := convertMessage(context.Background(), nil, event); ok {
		t.Fatal("accepted expired attachment")
	}
}

func TestAttachmentReferenceHonorsExpiryBeforePurge(t *testing.T) {
	ctx := context.Background()
	store, err := openHistory(ctx, filepath.Join(t.TempDir(), "session.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.db.Close()
	now := time.Now().Unix()
	const owner, chat = "owner", "15551234567@s.whatsapp.net"
	records := []chatMessage{
		{ID: "persistent", Chat: chat, Remote: chat, Kind: "image", Media: []byte("a"), Time: now},
		{ID: "timed", Chat: chat, Remote: chat, Kind: "image", Media: []byte("b"), Time: now, ExpiresAt: now + 600},
	}
	if _, err := store.save(ctx, owner, nil, records); err != nil {
		t.Fatal(err)
	}
	for _, record := range records {
		payload, expiresAt, err := store.attachmentReference(ctx, owner, chat, record.ID)
		if err != nil || expiresAt != record.ExpiresAt || string(payload) != string(record.Media) {
			t.Fatalf("%s reference = %q, %d, %v", record.ID, payload, expiresAt, err)
		}
	}
	if _, err := store.db.ExecContext(ctx, "UPDATE message_expiry SET expires_at=? WHERE id='timed'", now-1); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.attachmentReference(ctx, owner, chat, "timed"); !errors.Is(err, sql.ErrNoRows) {
		t.Fatalf("expired reference error = %v", err)
	}
}

func TestViewOnceMediaNeverCreatesDownloadReference(t *testing.T) {
	for _, message := range []*waE2E.Message{
		{AudioMessage: &waE2E.AudioMessage{ViewOnce: proto.Bool(true)}},
		{VideoMessage: &waE2E.VideoMessage{ViewOnce: proto.Bool(true)}},
		{ImageMessage: &waE2E.ImageMessage{ViewOnce: proto.Bool(true)}},
		{ViewOnceMessageV2: &waE2E.FutureProofMessage{Message: &waE2E.Message{VideoMessage: &waE2E.VideoMessage{}}}},
	} {
		var record chatMessage
		if describeAttachment(&record, message) || len(record.Media) != 0 {
			t.Fatal("view-once attachment was described")
		}
		if media, _, _ := downloadInfo(message); media != nil {
			t.Fatal("view-once attachment became downloadable")
		}
	}
}

func TestStaticLocation(t *testing.T) {
	for _, value := range []string{"", "NaN,0", "0,+Inf", "91,0", "0,-181", "0,0,0"} {
		if location := parseLocation(value); location != nil {
			t.Errorf("accepted invalid coordinates %q", value)
		}
	}
	location := parseLocation(" -23.55, -46.63 ")
	var record chatMessage
	if location == nil || !describeAttachment(&record, &waE2E.Message{LocationMessage: location}) ||
		record.Kind != "location" || record.Text != "Localização\n-23.550000, -46.630000" || len(record.Media) != 0 {
		t.Fatalf("unexpected static location: %+v", record)
	}
}
