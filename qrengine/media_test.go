//go:build ipod_link

package main

import (
	"testing"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

func TestDescribeMedia(t *testing.T) {
	cases := []struct {
		kind, name, label string
		message           *waE2E.Message
	}{
		{"audio", "audio.ogg", "Mensagem de voz", &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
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
