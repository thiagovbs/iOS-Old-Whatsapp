//go:build ipod_link

package main

import "C"

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func initMessageActions(ctx context.Context, db *sql.DB) error {
	_, err := db.ExecContext(ctx, `
CREATE TABLE IF NOT EXISTS message_actions (
	owner TEXT NOT NULL, chat TEXT NOT NULL, id TEXT NOT NULL,
	sender TEXT NOT NULL DEFAULT '', quoted TEXT NOT NULL DEFAULT '', quote_id TEXT NOT NULL DEFAULT '',
	reaction TEXT NOT NULL DEFAULT '', starred INTEGER NOT NULL DEFAULT 0,
	pinned INTEGER NOT NULL DEFAULT 0, revoked INTEGER NOT NULL DEFAULT 0,
	edited_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(owner, chat, id)
);
`)
	return err
}

func storeMessageActionSource(ctx context.Context, tx *sql.Tx, owner string, message chatMessage) error {
	if message.SenderJID == "" && message.Quoted == "" && message.QuoteID == "" {
		return nil
	}
	_, err := tx.ExecContext(ctx, `
INSERT INTO message_actions(owner, chat, id, sender, quoted, quote_id) VALUES(?,?,?,?,?,?)
ON CONFLICT(owner, chat, id) DO UPDATE SET
	sender = CASE WHEN sender = '' THEN excluded.sender ELSE sender END,
	quoted = CASE WHEN revoked = 0 AND quoted = '' THEN excluded.quoted ELSE quoted END,
	quote_id = CASE WHEN revoked = 0 AND quote_id = '' THEN excluded.quote_id ELSE quote_id END`,
		owner, message.Chat, message.ID, message.SenderJID, message.Quoted, message.QuoteID)
	return err
}

func (store *historyStore) decorateMessageActions(ctx context.Context, owner string, messages []chatMessage) error {
	if len(messages) == 0 {
		return nil
	}
	byID := make(map[string]*chatMessage, len(messages))
	ids := make([]string, 0, len(messages))
	for i := range messages {
		message := &messages[i]
		byID[message.ID] = message
		ids = append(ids, message.ID)
	}
	selection, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	rows, err := store.db.QueryContext(ctx, `
SELECT m.id, CASE WHEN COALESCE(a.quote_id,'')='' THEN COALESCE(a.quoted,'') ELSE COALESCE((
	SELECT substr(t.body,1,180) FROM texts t WHERE t.owner=a.owner AND t.chat=a.chat AND t.id=a.quote_id
	AND NOT EXISTS (SELECT 1 FROM message_expiry e WHERE e.owner=t.owner AND e.chat=t.chat AND e.id=t.id)
), 'Mensagem citada') END, COALESCE(a.reaction,''), COALESCE(s.starred,a.starred,0),
COALESCE(p.until_at>strftime('%s','now')+0,a.pinned,0), COALESCE(a.revoked,0), COALESCE(a.edited_at>0,0)
FROM texts m LEFT JOIN message_actions a ON a.owner=m.owner AND a.chat=m.chat AND a.id=m.id
LEFT JOIN synced_stars s ON s.owner=m.owner AND s.chat=m.chat AND s.id=m.id
LEFT JOIN synced_message_pins p ON p.owner=m.owner AND p.chat=m.chat AND p.id=m.id
WHERE m.owner = ? AND m.chat = ? AND m.id IN (SELECT value FROM json_each(?))`,
		owner, messages[0].Chat, string(selection))
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id, quoted, reaction string
		var starred, pinned, revoked, edited bool
		if err := rows.Scan(&id, &quoted, &reaction, &starred, &pinned, &revoked, &edited); err != nil {
			return err
		}
		message := byID[id]
		message.Quoted, message.Reaction = quoted, reaction
		message.Starred, message.Pinned, message.Revoked, message.Edited = starred && !revoked, pinned && !revoked, revoked, edited
	}
	return rows.Err()
}

func (store *historyStore) messageActionTarget(ctx context.Context, owner, chat, id string) (chatMessage, error) {
	message := chatMessage{Chat: chat, ID: id}
	err := store.db.QueryRowContext(ctx, `
SELECT t.remote, t.body, t.sent_at, t.outgoing, t.kind, t.media, COALESCE(a.sender, ''), COALESCE(a.revoked, 0)
FROM texts t LEFT JOIN message_actions a ON a.owner=t.owner AND a.chat=t.chat AND a.id=t.id
WHERE t.owner=? AND t.chat=? AND t.id=?`, owner, chat, id).
		Scan(&message.Remote, &message.Text, &message.Time, &message.Outgoing, &message.Kind,
			&message.Media, &message.SenderJID, &message.Revoked)
	return message, err
}

func (store *historyStore) recordMessageAction(ctx context.Context, owner string, message chatMessage, action, argument string, timestamp int64) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()

	_, err = tx.ExecContext(ctx, `
INSERT INTO message_actions(owner, chat, id)
SELECT owner, chat, id FROM texts WHERE owner=? AND chat=? AND id=?
ON CONFLICT(owner, chat, id) DO NOTHING`, owner, message.Chat, message.ID)
	if err != nil {
		return err
	}

	switch action {
	case "star", "unstar":
		_, err = tx.ExecContext(ctx, "UPDATE message_actions SET starred=? WHERE owner=? AND chat=? AND id=? AND revoked=0",
			action == "star", owner, message.Chat, message.ID)
	case "pin", "unpin":
		_, err = tx.ExecContext(ctx, "UPDATE message_actions SET pinned=? WHERE owner=? AND chat=? AND id=? AND revoked=0",
			action == "pin", owner, message.Chat, message.ID)
	case "react":
		_, err = tx.ExecContext(ctx, "UPDATE message_actions SET reaction=? WHERE owner=? AND chat=? AND id=? AND revoked=0",
			argument, owner, message.Chat, message.ID)
	case "edit", "revoke":
		var result sql.Result
		if action == "edit" {
			result, err = tx.ExecContext(ctx, `UPDATE message_actions SET edited_at=?
WHERE owner=? AND chat=? AND id=? AND revoked=0 AND edited_at < ?`,
				timestamp, owner, message.Chat, message.ID, timestamp)
		} else {
			argument = "Mensagem apagada"
			result, err = tx.ExecContext(ctx, `UPDATE message_actions SET revoked=1, starred=0, pinned=0, reaction='', quoted='', quote_id='', edited_at=0
WHERE owner=? AND chat=? AND id=? AND revoked=0`, owner, message.Chat, message.ID)
		}
		if err != nil {
			return err
		}
		updated, err := result.RowsAffected()
		if err != nil || updated == 0 {
			return err
		}
		if _, err := tx.ExecContext(ctx, `UPDATE texts SET body=?, kind='', filename='', media=NULL
WHERE owner=? AND chat=? AND id=?`, argument, owner, message.Chat, message.ID); err != nil {
			return err
		}
		indexBody := searchableText(argument)
		if action == "revoke" {
			indexBody = ""
			if _, err := tx.ExecContext(ctx, "DELETE FROM unread_messages WHERE owner=? AND chat=? AND id=?",
				owner, message.Chat, message.ID); err != nil {
				return err
			}
		}
		_, err = tx.ExecContext(ctx, `INSERT INTO message_search(owner, chat, id, body) VALUES(?,?,?,?)
ON CONFLICT(owner, chat, id) DO UPDATE SET body=excluded.body`, owner, message.Chat, message.ID, indexBody)
	default:
		return errors.New("invalid message action")
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}

func actionJID(value string) (types.JID, bool) {
	jid, err := types.ParseJID(value)
	return jid, err == nil && jid == jid.ToNonAD() && isSupportedChat(jid)
}

func messageActionSender(client *whatsmeow.Client, target chatMessage, chat types.JID) types.JID {
	if sender, valid := actionJID(target.SenderJID); valid && sender.Server != types.GroupServer {
		return sender
	}
	if target.Outgoing && client.Store.ID != nil {
		return client.Store.ID.ToNonAD()
	}
	if chat.Server != types.GroupServer {
		return chat
	}
	return types.EmptyJID
}

func forwardMessage(target chatMessage) *waE2E.Message {
	info := &waE2E.ContextInfo{IsForwarded: proto.Bool(true), ForwardingScore: proto.Uint32(1)}
	if target.Kind == "" {
		return &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String(target.Text), ContextInfo: info}}
	}
	var original waE2E.Message
	if err := proto.Unmarshal(target.Media, &original); err != nil {
		return nil
	}
	if original.GetEphemeralMessage() != nil || original.GetViewOnceMessage() != nil ||
		original.GetViewOnceMessageV2() != nil || original.GetViewOnceMessageV2Extension() != nil ||
		len(original.ProtoReflect().GetUnknown()) != 0 {
		return nil
	}
	switch target.Kind {
	case "image":
		image := original.GetImageMessage()
		if image != nil && !image.GetViewOnce() && canForwardAttachment(image, image.GetContextInfo()) {
			image.ContextInfo = info
			return &waE2E.Message{ImageMessage: image}
		}
	case "document":
		document := original.GetDocumentMessage()
		if document != nil && canForwardAttachment(document, document.GetContextInfo()) {
			document.ContextInfo = info
			return &waE2E.Message{DocumentMessage: document}
		}
	case "sticker":
		sticker := original.GetStickerMessage()
		if sticker != nil && canForwardAttachment(sticker, sticker.GetContextInfo()) {
			sticker.ContextInfo = info
			return &waE2E.Message{StickerMessage: sticker}
		}
	case "audio":
		audio := original.GetAudioMessage()
		if audio != nil && !audio.GetViewOnce() && canForwardAttachment(audio, audio.GetContextInfo()) {
			audio.ContextInfo = info
			return &waE2E.Message{AudioMessage: audio}
		}
	case "video", "gif":
		video := original.GetVideoMessage()
		if video != nil && !video.GetViewOnce() && canForwardAttachment(video, video.GetContextInfo()) {
			video.ContextInfo = info
			return &waE2E.Message{VideoMessage: video}
		}
	}
	return nil
}

func canForwardAttachment(attachment proto.Message, info *waE2E.ContextInfo) bool {
	return len(attachment.ProtoReflect().GetUnknown()) == 0 &&
		(info == nil || (info.GetExpiration() == 0 && len(info.ProtoReflect().GetUnknown()) == 0))
}

func (account *accountSession) applyMessageProtocol(ctx context.Context, client *whatsmeow.Client, event *events.Message) bool {
	if event.IsEphemeral || event.IsViewOnce || event.Message == nil {
		return false
	}
	protocol := event.Message.GetProtocolMessage()
	if protocol == nil || protocol.Type == nil || (protocol.GetType() != waE2E.ProtocolMessage_REVOKE &&
		protocol.GetType() != waE2E.ProtocolMessage_MESSAGE_EDIT) {
		return false
	}
	key := protocol.GetKey()
	remote := event.Info.Chat.ToNonAD()
	if key.GetID() == "" || !isSupportedChat(remote) {
		return true
	}
	account.Lock()
	store, owner, sameClient := account.history, account.owner, account.client == client
	account.Unlock()
	if !sameClient || store == nil || owner == "" {
		return true
	}
	// A protocol message can refer to the same conversation through its phone-number or LID alias.
	chat := canonicalChat(ctx, client, remote)
	if alternate := event.Info.SenderAlt; !event.Info.IsFromMe && alternate.Server == types.DefaultUserServer && remote.Server != types.GroupServer {
		chat = alternate.ToNonAD()
	} else if alternate := event.Info.RecipientAlt; event.Info.IsFromMe && alternate.Server == types.DefaultUserServer && remote.Server != types.GroupServer {
		chat = alternate.ToNonAD()
	}
	lookup, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	target, err := store.messageActionTarget(lookup, owner, chat.String(), key.GetID())
	if err != nil || target.Revoked || target.Outgoing != event.Info.IsFromMe {
		return true
	}
	if !target.Outgoing && remote.Server == types.GroupServer {
		sender, valid := actionJID(target.SenderJID)
		if !valid || (sender != event.Info.Sender.ToNonAD() && sender != event.Info.SenderAlt.ToNonAD()) {
			return true
		}
	}
	action, text := "revoke", ""
	if protocol.GetType() == waE2E.ProtocolMessage_MESSAGE_EDIT {
		action = "edit"
		content := protocol.GetEditedMessage()
		text = content.GetConversation()
		if text == "" {
			text = content.GetExtendedTextMessage().GetText()
		}
		if target.Kind != "" || strings.TrimSpace(text) == "" {
			return true
		}
	}
	timestamp := protocol.GetTimestampMS()
	if timestamp <= 0 {
		timestamp = event.Info.Timestamp.UnixMilli()
	}
	_ = store.recordMessageAction(lookup, owner, target, action, text, timestamp)
	return true
}

//export ApplyLinkMessageAction
func ApplyLinkMessageAction(path, chat, id, actionName, arg *C.char) *C.char {
	store, owner, account := historyAccount(C.GoString(path))
	if store == nil || owner == "" {
		return C.CString("A conta selecionada ainda não está disponível.")
	}
	action, argument := C.GoString(actionName), strings.TrimSpace(C.GoString(arg))
	messageID, chatID := C.GoString(id), C.GoString(chat)
	if _, valid := actionJID(chatID); !valid || messageID == "" {
		return C.CString("Selecione uma mensagem válida.")
	}

	account.Lock()
	client, sessionContext, sameOwner := account.client, account.context, account.owner == owner
	account.Unlock()
	if !sameOwner {
		return C.CString("A conta selecionada ainda não está disponível.")
	}
	read, stopRead := context.WithTimeout(context.Background(), 5*time.Second)
	defer stopRead()
	var temporary bool
	err := store.db.QueryRowContext(read, "SELECT EXISTS(SELECT 1 FROM message_expiry WHERE owner=? AND chat=? AND id=?)",
		owner, chatID, messageID).Scan(&temporary)
	if err != nil || temporary {
		return C.CString("Ações indisponíveis para esta mensagem.")
	}
	target, err := store.messageActionTarget(read, owner, chatID, messageID)
	stopRead()
	if err != nil || target.Revoked {
		return C.CString("Esta mensagem já não está disponível.")
	}
	switch action {
	case "star", "unstar", "pin", "unpin":
		if client == nil || sessionContext == nil || !client.IsLoggedIn() {
			return C.CString("Conecte a conta para sincronizar a alteração.")
		}
		write, stopWrite := context.WithTimeout(sessionContext, 20*time.Second)
		defer stopWrite()
		if message := syncOutgoingMark(write, client, store, owner, action, target); message != "" {
			return C.CString(message)
		}
		return nil
	case "reply", "edit":
		if argument == "" || len(argument) > 4096 {
			return C.CString("Digite uma mensagem de texto curta.")
		}
	case "react":
		if len(argument) > 128 {
			return C.CString("Escolha uma reação curta.")
		}
	case "forward", "revoke":
	default:
		return C.CString("Ação de mensagem inválida.")
	}
	if client == nil || sessionContext == nil || !client.IsLoggedIn() {
		return C.CString("Conecte a conta ao WhatsApp para continuar.")
	}
	destination, valid := actionJID(target.Remote)
	if !valid {
		return C.CString("Não foi possível identificar a conversa original.")
	}
	ctx, cancel := context.WithTimeout(sessionContext, 20*time.Second)
	defer cancel()

	var payload *waE2E.Message
	var quoted string
	switch action {
	case "reply", "react":
		sender := messageActionSender(client, target, destination)
		if sender.IsEmpty() {
			return C.CString("O WhatsApp ainda não identificou o autor desta mensagem antiga.")
		}
		if action == "react" {
			payload = client.BuildReaction(destination, sender, messageID, argument)
			payload.ReactionMessage.Key.FromMe = proto.Bool(target.Outgoing)
			if !target.Outgoing && destination.Server == types.GroupServer {
				payload.ReactionMessage.Key.Participant = proto.String(sender.String())
			}
		} else {
			quoted = target.Text
			payload = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
				Text: proto.String(argument), ContextInfo: &waE2E.ContextInfo{
					StanzaID: proto.String(messageID), Participant: proto.String(sender.String()),
					QuotedMessage: &waE2E.Message{Conversation: proto.String(quoted)},
				},
			}}
		}
	case "forward":
		destination, valid = actionJID(argument)
		if !valid {
			return C.CString("Escolha uma conversa válida para encaminhar.")
		}
		payload = forwardMessage(target)
		if payload == nil {
			return C.CString("Este anexo não pode ser encaminhado pelo RetroZap.")
		}
	case "edit":
		if !target.Outgoing || target.Kind != "" {
			return C.CString("Você pode editar apenas suas mensagens de texto.")
		}
		if time.Since(time.Unix(target.Time, 0)) > whatsmeow.EditWindow {
			return C.CString("O prazo para editar esta mensagem expirou.")
		}
		payload = client.BuildEdit(destination, messageID, &waE2E.Message{Conversation: proto.String(argument)})
	case "revoke":
		if !target.Outgoing {
			return C.CString("Você pode apagar para todos apenas as mensagens que enviou.")
		}
		payload = client.BuildRevoke(destination, types.EmptyJID, messageID)
	}
	var expiration uint32
	if action == "reply" || action == "forward" {
		receiver := canonicalChat(ctx, client, destination).String()
		if action == "reply" {
			receiver = chatID
		}
		seconds, changedAt, err := store.chatExpiry(ctx, owner, receiver)
		if err != nil {
			return C.CString("Não foi possível consultar o prazo desta conversa.")
		}
		expiration = seconds
		if expiration > 0 {
			info := payload.GetExtendedTextMessage().GetContextInfo()
			if info == nil {
				return C.CString("Apenas mensagens de texto podem ser enviadas com prazo de expiração.")
			}
			info.Expiration = proto.Uint32(expiration)
			info.EphemeralSettingTimestamp = proto.Int64(changedAt)
		}
	}
	response, err := client.SendMessage(ctx, destination, payload)
	if err != nil {
		return C.CString("O WhatsApp não confirmou a ação. Confira no celular antes de tentar novamente.")
	}
	switch action {
	case "edit", "revoke", "react":
		write, stopWrite := context.WithTimeout(sessionContext, 5*time.Second)
		defer stopWrite()
		timestamp := response.Timestamp.UnixMilli()
		if action == "edit" {
			timestamp = payload.GetEditedMessage().GetMessage().GetProtocolMessage().GetTimestampMS()
		}
		if err := store.recordMessageAction(write, owner, target, action, argument, timestamp); err != nil {
			return C.CString("O WhatsApp confirmou a ação, mas o RetroZap não conseguiu atualizar o histórico local.")
		}
	case "reply", "forward":
		remote := response.Chat
		if !isSupportedChat(remote) {
			remote = destination
		}
		localChat := canonicalChat(ctx, client, destination)
		if action == "reply" {
			localChat, _ = actionJID(chatID)
		}
		record := chatMessage{ID: response.ID, Remote: remote.ToNonAD().String(), Chat: localChat.String(),
			Peer: chatLabel(localChat, ""), Time: response.Timestamp.Unix(), Outgoing: true,
			Text: payload.GetExtendedTextMessage().GetText(), QuoteID: payload.GetExtendedTextMessage().GetContextInfo().GetStanzaID()}
		if expiration > 0 {
			record.ExpiresAt = response.Timestamp.Unix() + int64(expiration)
		}
		if action == "forward" && target.Kind != "" {
			describeAttachment(&record, payload)
		}
		account.saveMessages(client, nil, []chatMessage{record})
	}
	return nil
}
