//go:build ipod_link

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"math"

	"github.com/pion/opus"
)

const voicePlaybackRate = 16000
const maxDecodedVoiceSamples = 10 * 60 * voicePlaybackRate

// Decode Ogg Opus into mono PCM so the iOS 12 audio player can open it.
func voicePlaybackWAV(ctx context.Context, ogg []byte) ([]byte, error) {
	decoder, err := opus.NewDecoderWithOutput(voicePlaybackRate, 1)
	if err != nil {
		return nil, err
	}
	const headerLength = 44
	wav := make([]byte, headerLength, headerLength+128*1024)
	frame := make([]int16, 120*voicePlaybackRate/1000)
	packet := make([]byte, 0, 4096)
	var packetIndex, skip, preskip int
	var serial, sequence uint32
	var finalGranule uint64
	ended := false
	for len(ogg) > 0 {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if ended || len(ogg) < 27 || string(ogg[:4]) != "OggS" || ogg[4] != 0 {
			return nil, errors.New("invalid Ogg page")
		}
		flags, count := ogg[5], int(ogg[26])
		currentSerial := binary.LittleEndian.Uint32(ogg[14:18])
		currentSequence := binary.LittleEndian.Uint32(ogg[18:22])
		if flags&2 != 0 {
			if sequence != 0 || currentSequence != 0 {
				return nil, errors.New("unexpected Ogg stream")
			}
			serial = currentSerial
		} else if sequence == 0 || currentSerial != serial || currentSequence != sequence {
			return nil, errors.New("incomplete Ogg stream")
		}
		sequence++
		if (flags&1 != 0) != (len(packet) != 0) || len(ogg) < 27+count {
			return nil, errors.New("invalid Ogg segment table")
		}
		lacing, payload := ogg[27:27+count], ogg[27+count:]
		for _, length := range lacing {
			size := int(length)
			if size > len(payload) || len(packet)+size > 64*1024 {
				return nil, errors.New("invalid Ogg packet length")
			}
			packet = append(packet, payload[:size]...)
			payload = payload[size:]
			if size == 255 {
				continue
			}
			switch packetIndex {
			case 0:
				if len(packet) < 19 || !bytes.HasPrefix(packet, []byte("OpusHead")) || packet[8] != 1 ||
					packet[9] < 1 || packet[9] > 2 || packet[18] != 0 {
					return nil, errors.New("unsupported Opus header")
				}
				preskip = int(binary.LittleEndian.Uint16(packet[10:12]))
				skip = preskip * voicePlaybackRate / 48000
			case 1:
				if !bytes.HasPrefix(packet, []byte("OpusTags")) {
					return nil, errors.New("missing Opus tags")
				}
			default:
				if len(packet) == 0 {
					return nil, errors.New("empty Opus frame")
				}
				samples, err := decoder.DecodeToInt16(packet, frame)
				if err != nil || samples <= 0 || samples > len(frame) {
					return nil, errors.New("unsupported Opus frame")
				}
				offset := min(skip, samples)
				skip -= offset
				if (len(wav)-headerLength)/2+samples-offset > maxDecodedVoiceSamples {
					return nil, errors.New("voice note exceeds playback limit")
				}
				for _, value := range frame[offset:samples] {
					wav = binary.LittleEndian.AppendUint16(wav, uint16(value))
				}
			}
			packetIndex++
			packet = packet[:0]
		}
		if flags&4 != 0 {
			ended = true
			finalGranule = binary.LittleEndian.Uint64(ogg[6:14])
		}
		ogg = payload
	}
	if !ended || len(packet) != 0 || len(wav) <= headerLength {
		return nil, errors.New("incomplete voice note")
	}
	if finalGranule != math.MaxUint64 && finalGranule > uint64(preskip) {
		samples := (finalGranule - uint64(preskip)) / (48000 / voicePlaybackRate)
		if samples < uint64((len(wav)-headerLength)/2) {
			wav = wav[:headerLength+int(samples)*2]
		}
	}
	copy(wav, "RIFF")
	binary.LittleEndian.PutUint32(wav[4:], uint32(len(wav)-8))
	copy(wav[8:], "WAVEfmt ")
	binary.LittleEndian.PutUint32(wav[16:], 16)
	binary.LittleEndian.PutUint16(wav[20:], 1)
	binary.LittleEndian.PutUint16(wav[22:], 1)
	binary.LittleEndian.PutUint32(wav[24:], voicePlaybackRate)
	binary.LittleEndian.PutUint32(wav[28:], voicePlaybackRate*2)
	binary.LittleEndian.PutUint16(wav[32:], 2)
	binary.LittleEndian.PutUint16(wav[34:], 16)
	copy(wav[36:], "data")
	binary.LittleEndian.PutUint32(wav[40:], uint32(len(wav)-headerLength))
	return wav, nil
}
