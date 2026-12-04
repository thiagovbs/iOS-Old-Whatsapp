//go:build ipod_link

package main

import (
	"context"
	"encoding/binary"
	"testing"
)

func TestVoicePlaybackConvertsOggOpusToMonoWAV(t *testing.T) {
	page := func(flags byte, sequence uint32, granule uint64, packet []byte) []byte {
		header := make([]byte, 28)
		copy(header, "OggS")
		header[5] = flags
		binary.LittleEndian.PutUint64(header[6:], granule)
		binary.LittleEndian.PutUint32(header[14:], 100)
		binary.LittleEndian.PutUint32(header[18:], sequence)
		header[26], header[27] = 1, byte(len(packet))
		return append(header, packet...)
	}
	header := make([]byte, 19)
	copy(header, "OpusHead")
	header[8], header[9] = 1, 1
	ogg := page(2, 0, 0, header)
	ogg = append(ogg, page(0, 1, 0, []byte("OpusTags\x00\x00\x00\x00\x00\x00\x00\x00"))...)
	ogg = append(ogg, page(4, 2, 960, []byte{0xf8, 0xff, 0xfe})...)
	wav, err := voicePlaybackWAV(context.Background(), ogg)
	if err != nil {
		t.Fatal(err)
	}
	if len(wav) != 44+640 || string(wav[:4]) != "RIFF" ||
		binary.LittleEndian.Uint32(wav[24:]) != voicePlaybackRate {
		t.Fatalf("unexpected WAV format or length: %d", len(wav))
	}
	if _, err := voicePlaybackWAV(context.Background(), ogg[:len(ogg)-1]); err == nil {
		t.Fatal("accepted truncated Ogg packet")
	}
}
