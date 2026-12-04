//go:build ipod_link

package main

import "C"

import (
	"errors"
	"os"
	"path/filepath"
	"time"
)

//export RemoveLocalLinkAccount
func RemoveLocalLinkAccount(path *C.char) *C.char {
	if message := removeLocalLinkAccount(C.GoString(path)); message != "" {
		return C.CString(message)
	}
	return nil
}

func removeLocalLinkAccount(key string) string {
	if !filepath.IsAbs(key) || filepath.Base(key) != "session.sqlite" {
		return "Armazenamento da conexão inválido."
	}
	value, _ := accounts.LoadOrStore(key, &accountSession{})
	account := value.(*accountSession)
	account.Lock()
	if account.removing {
		account.Unlock()
		return "A remoção desta conexão já está em andamento."
	}
	account.removing = true
	done, cancel := account.done, account.cancel
	account.Unlock()
	success := false
	defer func() {
		if success {
			accounts.CompareAndDelete(key, account)
			return
		}
		account.Lock()
		account.removing = false
		account.Unlock()
	}()
	if cancel != nil {
		cancel()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(20 * time.Second):
			return "A conexão ainda está encerrando. Tente remover novamente."
		}
	}
	account.Lock()
	history := account.history
	account.history = nil
	account.owner = ""
	account.status = linkStatus{State: "disconnected"}
	account.Unlock()
	if history != nil {
		if err := history.db.Close(); err != nil {
			return "Não foi possível fechar o histórico da conexão."
		}
	}
	for _, database := range []string{filepath.Join(filepath.Dir(key), "history.sqlite"), key} {
		for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
			if err := os.Remove(database + suffix); err != nil && !errors.Is(err, os.ErrNotExist) {
				return "Não foi possível apagar todos os dados locais da conexão."
			}
		}
	}
	success = true
	return ""
}
