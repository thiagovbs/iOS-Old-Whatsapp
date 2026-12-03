//go:build ipod_link

package main

import "C"

import (
	"context"
	"encoding/json"
	"net/url"
	"sync"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
)

func openSession(ctx context.Context, path string) (*sqlstore.Container, *store.Device, error) {
	address := url.URL{Scheme: "file", Path: path, RawQuery: "_foreign_keys=on&_busy_timeout=5000"}
	container, err := sqlstore.New(ctx, "sqlite3", address.String(), waLog.Noop)
	if err != nil {
		return nil, nil, err
	}
	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		_ = container.Close()
		return nil, nil, err
	}
	return container, device, nil
}

type linkStatus struct {
	State    string        `json:"state"`
	QR       string        `json:"qr,omitempty"`
	Busy     bool          `json:"busy"`
	Messages []chatMessage `json:"messages,omitempty"`
}

var linkSession struct {
	sync.Mutex
	status  linkStatus
	client  *whatsmeow.Client
	context context.Context
}

func setLinkStatus(state, qr string) {
	linkSession.Lock()
	linkSession.status.State = state
	linkSession.status.QR = qr
	linkSession.Unlock()
}

func runLinkSession(path string) {
	defer func() {
		linkSession.Lock()
		linkSession.status.Busy = false
		linkSession.client = nil
		linkSession.context = nil
		linkSession.Unlock()
	}()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	timer := time.AfterFunc(3*time.Minute, cancel)
	defer timer.Stop()
	openCtx, stopOpen := context.WithTimeout(ctx, 15*time.Second)
	container, device, err := openSession(openCtx, path)
	stopOpen()
	if err != nil {
		setLinkStatus("storage_error", "")
		return
	}
	defer container.Close()

	client := whatsmeow.NewClient(device, waLog.Noop)
	defer client.Disconnect()
	linkSession.Lock()
	linkSession.client = client
	linkSession.context = ctx
	linkSession.Unlock()
	var codes <-chan whatsmeow.QRChannelItem
	if device.ID == nil {
		codes, err = client.GetQRChannel(ctx)
		if err != nil {
			setLinkStatus("pairing_error", "")
			return
		}
	}

	connected := make(chan struct{}, 1)
	disconnected := make(chan struct{}, 1)
	failed := make(chan string, 1)
	client.AddEventHandler(func(event any) {
		switch value := event.(type) {
		case *events.Message:
			recordIncomingText(client, value)
		case *events.Connected:
			select {
			case connected <- struct{}{}:
			default:
			}
		case *events.Disconnected:
			select {
			case disconnected <- struct{}{}:
			default:
			}
		case *events.LoggedOut, *events.ConnectFailure, *events.ClientOutdated:
			state := "connection_error"
			switch event.(type) {
			case *events.LoggedOut:
				state = "logged_out"
			case *events.ClientOutdated:
				state = "outdated"
			}
			select {
			case failed <- state:
			default:
			}
		}
	})

	linked := device.ID != nil
	if err := client.ConnectContext(ctx); err != nil {
		setLinkStatus("connection_error", "")
		return
	}

	for {
		select {
		case <-connected:
			linked = true
			codes = nil
			timer.Stop()
			setLinkStatus("connected", "")
		case <-disconnected:
			if linked {
				setLinkStatus("reconnecting", "")
			}
		case state := <-failed:
			setLinkStatus(state, "")
			return
		case <-ctx.Done():
			setLinkStatus("expired", "")
			return
		case code, ok := <-codes:
			if !ok {
				setLinkStatus("expired", "")
				return
			}
			switch code.Event {
			case whatsmeow.QRChannelEventCode:
				setLinkStatus("qr", code.Code)
			case whatsmeow.QRChannelSuccess.Event:
				linked = true
				codes = nil
				setLinkStatus("linking", "")
			default:
				state := "pairing_error"
				if code.Event == whatsmeow.QRChannelTimeout.Event {
					state = "expired"
				} else if code.Event == whatsmeow.QRChannelClientOutdated.Event {
					state = "outdated"
				}
				setLinkStatus(state, "")
				return
			}
		}
	}
}

//export StartLinkSession
func StartLinkSession(path *C.char) {
	linkSession.Lock()
	defer linkSession.Unlock()
	if linkSession.status.Busy {
		return
	}
	linkSession.status = linkStatus{State: "connecting", Busy: true}
	go runLinkSession(C.GoString(path))
}

//export ReadLinkStatus
func ReadLinkStatus() *C.char {
	linkSession.Lock()
	defer linkSession.Unlock()
	data, _ := json.Marshal(linkSession.status)
	return C.CString(string(data))
}
