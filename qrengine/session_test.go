//go:build ipod_link

package main

import (
	"context"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/types"
)

func TestPairingIdentitySurvivesReopen(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "session #1.sqlite")
	container, device, err := openSession(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	if device.ID != nil {
		t.Fatal("new database already has a linked device")
	}
	id := types.NewJID("15550101010", types.DefaultUserServer)
	device.ID = &id
	device.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte{1},
		AccountSignature:    make([]byte, 64),
		AccountSignatureKey: make([]byte, 32),
		DeviceSignature:     make([]byte, 64),
	}
	if err := device.Save(ctx); err != nil {
		t.Fatal(err)
	}
	if err := container.Close(); err != nil {
		t.Fatal(err)
	}

	container, restored, err := openSession(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer container.Close()
	if restored.ID == nil || *restored.ID != id || *restored.IdentityKey.Pub != *device.IdentityKey.Pub {
		t.Fatal("saved device identity was not restored")
	}
}
