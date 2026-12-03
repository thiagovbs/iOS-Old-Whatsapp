package main

import "C"

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"time"

	"go.mau.fi/util/random"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/util/keys"
	waLog "go.mau.fi/whatsmeow/util/log"
)

func requestQR() (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	noStore := &store.NoopStore{Error: errors.New("persistent storage is disabled")}
	device := &store.Device{
		Log:            waLog.Noop,
		Container:      noStore,
		LIDs:           noStore,
		NoiseKey:       keys.NewKeyPair(),
		IdentityKey:    keys.NewKeyPair(),
		RegistrationID: binary.BigEndian.Uint32(random.Bytes(4)),
		AdvSecretKey:   random.Bytes(32),
	}
	device.SignedPreKey = device.IdentityKey.CreateSignedPreKey(1)
	device.SetAllStores(noStore)

	client := whatsmeow.NewClient(device, waLog.Noop)
	client.EnableAutoReconnect = false
	defer client.Disconnect()

	events, err := client.GetQRChannel(ctx)
	if err != nil {
		return "", err
	}
	if err := client.ConnectContext(ctx); err != nil {
		return "", err
	}

	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case event, ok := <-events:
		if !ok {
			return "", errors.New("QR channel closed before receiving a code")
		}
		if event.Error != nil {
			return "", event.Error
		}
		if event.Event != whatsmeow.QRChannelEventCode || event.Code == "" {
			return "", fmt.Errorf("unexpected QR event: %s", event.Event)
		}
		return event.Code, nil
	}
}

//export RequestProbeQR
func RequestProbeQR(qr **C.char) *C.char {
	*qr = nil
	code, err := requestQR()
	if err != nil {
		return C.CString(err.Error())
	}
	*qr = C.CString(code)
	return nil
}

func main() {}
