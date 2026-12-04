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
	State        string `json:"state"`
	QR           string `json:"qr,omitempty"`
	Busy         bool   `json:"busy"`
	HistoryError bool   `json:"history_error,omitempty"`
}

type accountSession struct {
	sync.Mutex
	status   linkStatus
	client   *whatsmeow.Client
	context  context.Context
	history  *historyStore
	owner    string
	path     string
	typing   chatTypingState
	cancel   context.CancelFunc
	done     chan struct{}
	removing bool
}

var accounts sync.Map

func (account *accountSession) setStatus(state, qr string) {
	account.Lock()
	account.status.State = state
	account.status.QR = qr
	if state == "logged_out" {
		account.owner = ""
	}
	account.Unlock()
}

func (account *accountSession) run(ctx context.Context, cancel context.CancelFunc, path string) {
	defer func() {
		account.Lock()
		account.status.Busy = false
		account.client = nil
		account.context = nil
		account.cancel = nil
		close(account.done)
		account.Unlock()
	}()

	defer cancel()
	timer := time.AfterFunc(3*time.Minute, cancel)
	defer timer.Stop()
	openCtx, stopOpen := context.WithTimeout(ctx, 15*time.Second)
	container, device, err := openSession(openCtx, path)
	stopOpen()
	if err != nil {
		account.setStatus("storage_error", "")
		return
	}
	defer container.Close()

	account.Lock()
	history := account.history
	account.Unlock()
	if history == nil {
		storageCtx, stopStorage := context.WithTimeout(ctx, 15*time.Second)
		history, err = openHistory(storageCtx, path)
		stopStorage()
		if err != nil {
			account.setStatus("storage_error", "")
			return
		}
	}
	client := whatsmeow.NewClient(device, waLog.Noop)
	defer client.Disconnect()
	account.Lock()
	account.history = history
	account.path = path
	account.owner = ""
	if device.ID != nil {
		account.owner = device.ID.String()
	}
	account.client = client
	account.context = ctx
	account.Unlock()
	var codes <-chan whatsmeow.QRChannelItem
	if device.ID == nil {
		codes, err = client.GetQRChannel(ctx)
		if err != nil {
			account.setStatus("pairing_error", "")
			return
		}
	}

	connected := make(chan struct{}, 1)
	disconnected := make(chan struct{}, 1)
	failed := make(chan string, 1)
	client.AddEventHandler(func(event any) {
		switch value := event.(type) {
		case *events.Message:
			if account.receiveChatExpiry(ctx, client, value) || account.receiveMessagePin(ctx, client, value) ||
				account.applyMessageProtocol(ctx, client, value) {
				return
			}
			if message, ok := convertMessage(ctx, client, value); ok {
				message.Unread = !message.Outgoing && value.SourceWebMsg == nil
				account.saveMessages(client, nil, []chatMessage{message})
			}
		case *events.Receipt:
			account.handleReceipt(ctx, client, value)
		case *events.ChatPresence:
			account.handleChatPresence(ctx, client, value)
		case *events.Pin, *events.Star:
			account.receiveSyncedMark(ctx, client, value)
		case *events.JoinedGroup:
			account.saveGroupName(client, value.JID, value.Name)
		case *events.GroupInfo:
			if value.Name != nil {
				account.saveGroupName(client, value.JID, value.Name.Name)
			}
			if value.Ephemeral != nil {
				eventCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
				seconds := value.Ephemeral.DisappearingTimer
				if !value.Ephemeral.IsEphemeral {
					seconds = 0
				}
				account.saveChatExpiry(eventCtx, client, value.JID, seconds, value.Timestamp.Unix())
				cancel()
			}
		case *events.HistorySync:
			account.importHistory(ctx, client, value)
		case *events.PairSuccess:
			account.Lock()
			if account.client == client {
				account.owner = value.ID.String()
			}
			account.Unlock()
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
	groupsLoaded := false
	if err := client.ConnectContext(ctx); err != nil {
		account.setStatus("connection_error", "")
		return
	}

	expiryTicker := time.NewTicker(30 * time.Second)
	defer expiryTicker.Stop()
	for {
		select {
		case <-expiryTicker.C:
			account.Lock()
			owner := account.owner
			account.Unlock()
			if owner != "" {
				expiryCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
				_ = history.purgeExpired(expiryCtx, owner)
				cancel()
			}
		case <-connected:
			linked = true
			codes = nil
			timer.Stop()
			account.setStatus("connected", "")
			go account.enableChatPresence(ctx, client)
			if !groupsLoaded {
				groupsLoaded = true
				go account.loadGroups(ctx, client)
				account.Lock()
				owner := account.owner
				account.Unlock()
				if owner != "" {
					go history.indexExisting(ctx, owner)
				}
			}
		case <-disconnected:
			account.Lock()
			account.typing = nil
			account.Unlock()
			if linked {
				account.setStatus("reconnecting", "")
			}
		case state := <-failed:
			account.setStatus(state, "")
			return
		case <-ctx.Done():
			account.setStatus("expired", "")
			return
		case code, ok := <-codes:
			if !ok {
				account.setStatus("expired", "")
				return
			}
			switch code.Event {
			case whatsmeow.QRChannelEventCode:
				account.setStatus("qr", code.Code)
			case whatsmeow.QRChannelSuccess.Event:
				linked = true
				codes = nil
				account.setStatus("linking", "")
			default:
				state := "pairing_error"
				if code.Event == whatsmeow.QRChannelTimeout.Event {
					state = "expired"
				} else if code.Event == whatsmeow.QRChannelClientOutdated.Event {
					state = "outdated"
				}
				account.setStatus(state, "")
				return
			}
		}
	}
}

//export StartLinkSession
func StartLinkSession(path *C.char) {
	key := C.GoString(path)
	value, _ := accounts.LoadOrStore(key, &accountSession{})
	account := value.(*accountSession)
	account.Lock()
	defer account.Unlock()
	if account.status.Busy || account.removing {
		return
	}
	account.status.State = "connecting"
	account.status.QR = ""
	account.status.Busy = true
	account.status.HistoryError = false
	ctx, cancel := context.WithCancel(context.Background())
	account.cancel = cancel
	account.done = make(chan struct{})
	go account.run(ctx, cancel, key)
}

//export ReadLinkStatus
func ReadLinkStatus(path *C.char) *C.char {
	value, ok := accounts.Load(C.GoString(path))
	if !ok {
		return nil
	}
	account := value.(*accountSession)
	account.Lock()
	defer account.Unlock()
	data, _ := json.Marshal(account.status)
	return C.CString(string(data))
}
